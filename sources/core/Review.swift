import Foundation

// The parts of a pull request review that need no UI: reading the URLs, turning what
// GitHub and Jira return into Markdown for Claude, the instructions, and reading the
// events `claude -p --output-format stream-json` prints.

struct PullRequestRef: Equatable {
    let host: String
    let owner: String
    let repo: String
    let number: Int

    /// The form `gh -R` takes.
    var ghRepo: String { return "\(host)/\(owner)/\(repo)" }
    var label: String { return "\(owner)/\(repo)#\(number)" }
    /// Folder name for this PR inside the review folder.
    var slug: String { return "\(repo)-\(number)" }
}

struct JiraRef: Equatable {
    /// Everything before /browse/, e.g. https://jira.example.com/jira
    let base: String
    let key: String

    var apiURL: String { return "\(base)/rest/api/2/issue/\(key)?expand=names" }
}

struct ReviewTargets: Equatable {
    var pullRequests: [PullRequestRef] = []
    var jira: JiraRef?

    /// Reads URLs separated by whitespace or commas. Pull requests on any GitHub host, and at
    /// most one Jira issue. Throws a message for the user on anything else.
    static func parse(_ text: String) throws -> ReviewTargets {
        var targets = ReviewTargets()
        let words = text.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
        for word in words {
            guard let url = URLComponents(string: word), let scheme = url.scheme,
                  scheme == "https" || scheme == "http", let host = url.host else {
                throw ReviewError("Not a URL: \(word)")
            }
            let parts = url.path.split(separator: "/").map(String.init)
            if parts.count >= 4, parts[2] == "pull", let number = Int(parts[3]) {
                let pr = PullRequestRef(host: host, owner: parts[0], repo: parts[1], number: number)
                if !targets.pullRequests.contains(pr) { targets.pullRequests.append(pr) }
            } else if let browse = parts.firstIndex(of: "browse"), browse + 1 < parts.count,
                      isIssueKey(parts[browse + 1]) {
                var base = "\(scheme)://\(host)"
                if let port = url.port { base += ":\(port)" }
                for part in parts[..<browse] { base += "/" + part }
                let jira = JiraRef(base: base, key: parts[browse + 1])
                if let existing = targets.jira, existing != jira {
                    throw ReviewError("More than one Jira issue: \(existing.key) and \(jira.key)")
                }
                targets.jira = jira
            } else {
                throw ReviewError("Not a pull request or Jira issue: \(word)")
            }
        }
        if targets.pullRequests.isEmpty { throw ReviewError("Give at least one pull request URL.") }
        return targets
    }

    private static func isIssueKey(_ s: String) -> Bool {
        let parts = s.split(separator: "-")
        guard parts.count == 2, let first = parts[0].first, first.isUppercase,
              parts[0].allSatisfy({ $0.isUppercase || $0.isNumber || $0 == "_" }),
              !parts[1].isEmpty, parts[1].allSatisfy({ $0.isNumber }) else { return false }
        return true
    }
}

/// Branches are named `<type>/<KEY>-<ID>_<description>` after the Jira issue they implement,
/// e.g. feature/ABC-123_short_description.
enum BranchName {
    static let pattern = "<type>/<KEY>-<ID>_<description>"
    static let example = "feature/ABC-123_short_description"

    static func follows(_ branch: String) -> Bool {
        return branch.range(of: "^[a-z]+/[A-Z][A-Z0-9]+-[0-9]+_[A-Za-z0-9_]+$", options: .regularExpression) != nil
    }

    /// The issue key in a branch name, also in one that does not quite follow the pattern.
    static func jiraKey(_ branch: String) -> String? {
        guard let r = branch.range(of: "[A-Za-z][A-Za-z0-9]+-[0-9]+", options: .regularExpression) else { return nil }
        return branch[r].uppercased()
    }

    /// The issue the pull requests' branches point to, when no Jira URL was given, on the Jira
    /// at `base`. Nil when no branch names one; an error when they name different ones.
    static func jira(fromBranches branches: [String], base: String) throws -> JiraRef? {
        var keys: [String] = []
        for key in branches.compactMap(jiraKey) where !keys.contains(key) { keys.append(key) }
        if keys.count > 1 {
            throw ReviewError("The branches point to different Jira issues (\(keys.joined(separator: ", "))). Add the Jira issue URL.")
        }
        return keys.first.map { JiraRef(base: base, key: $0) }
    }
}

struct ReviewError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

enum ReviewMarkdown {
    /// The issue as Jira's REST API returns it with ?expand=names, made readable: field ids are
    /// replaced by their names (so "Acceptance Criteria" shows as such), empty fields dropped.
    /// Returns the Markdown and the cleaned-up JSON.
    static func jira(_ data: Data) throws -> (markdown: String, json: Data) {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fields = root["fields"] as? [String: Any] else {
            throw ReviewError("Jira did not return an issue.")
        }
        let names = root["names"] as? [String: String] ?? [:]
        let key = root["key"] as? String ?? "?"
        var named: [String: Any] = [:]
        for (id, value) in fields where !isEmpty(value) {
            named[names[id] ?? id] = value
        }

        func name(_ id: String) -> String? {
            return (fields[id] as? [String: Any])?["name"] as? String
        }
        var lines = ["# \(key): \(fields["summary"] as? String ?? "")", ""]
        lines.append("- Type: \(name("issuetype") ?? "?")")
        lines.append("- Status: \(name("status") ?? "?")")
        if let p = name("priority") { lines.append("- Priority: \(p)") }
        if let labels = fields["labels"] as? [String], !labels.isEmpty {
            lines.append("- Labels: \(labels.joined(separator: ", "))")
        }
        lines += ["", "## Description", "", nonEmpty(fields["description"] as? String) ?? "(none)", ""]

        // Text custom fields are where teams keep acceptance criteria and the like.
        let custom = fields.keys.filter { $0.hasPrefix("customfield_") }.compactMap { id -> (String, String)? in
            guard let text = nonEmpty(fields[id] as? String), text.count > 1 else { return nil }
            return (names[id] ?? id, text)
        }.sorted { $0.0 < $1.0 }
        for (title, text) in custom {
            lines += ["## \(title)", "", text, ""]
        }

        let comments = ((fields["comment"] as? [String: Any])?["comments"] as? [[String: Any]]) ?? []
        if !comments.isEmpty {
            lines += ["## Comments", ""]
            for c in comments {
                let author = (c["author"] as? [String: Any])?["displayName"] as? String ?? "?"
                let created = String((c["created"] as? String ?? "").prefix(10))
                lines += ["### \(author) (\(created))", "", c["body"] as? String ?? "", ""]
            }
        }
        let json = try JSONSerialization.data(withJSONObject: ["key": key, "fields": named],
                                              options: [.prettyPrinted, .sortedKeys])
        return (lines.joined(separator: "\n"), json)
    }

    /// Finds the issue in what the user copied or saved from the browser: the REST answer for
    /// `key`, possibly with some page text around it. Nil for anything else, including an
    /// answer for another issue or Jira's error JSON.
    static func jiraIssueJSON(in data: Data, key: String) -> Data? {
        func issue(_ d: Data) -> Data? {
            guard let root = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  (root["key"] as? String)?.uppercased() == key.uppercased(),
                  root["fields"] is [String: Any] else { return nil }
            return d
        }
        if let d = issue(data) { return d }
        guard let text = String(data: data, encoding: .utf8),
              let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close else { return nil }
        return issue(Data(text[open...close].utf8))
    }

    /// `gh pr view --json number,title,url,author,state,baseRefName,headRefName,body,files,commits,comments,reviews`
    static func pullRequest(_ data: Data) throws -> String {
        guard let pr = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ReviewError("gh did not return a pull request.")
        }
        func login(_ any: Any?) -> String { return (any as? [String: Any])?["login"] as? String ?? "?" }
        var lines = ["# \(pr["title"] as? String ?? "") (#\(pr["number"] as? Int ?? 0))", ""]
        lines.append("- URL: \(pr["url"] as? String ?? "")")
        lines.append("- Author: \(login(pr["author"]))")
        lines.append("- State: \(pr["state"] as? String ?? "?")")
        lines.append("- Branch: \(pr["headRefName"] as? String ?? "?") -> \(pr["baseRefName"] as? String ?? "?")")
        lines += ["", "## Description", "", nonEmpty(pr["body"] as? String) ?? "(none)", "", "## Files", ""]
        for f in pr["files"] as? [[String: Any]] ?? [] {
            lines.append("- \(f["path"] as? String ?? "?") (+\(f["additions"] as? Int ?? 0) -\(f["deletions"] as? Int ?? 0))")
        }
        lines += ["", "## Commits", ""]
        for c in pr["commits"] as? [[String: Any]] ?? [] {
            lines.append("- \((c["oid"] as? String ?? "").prefix(8)) \(c["messageHeadline"] as? String ?? "")")
        }
        var discussion: [String] = []
        for c in pr["comments"] as? [[String: Any]] ?? [] {
            discussion.append("- \(login(c["author"])): \(c["body"] as? String ?? "")")
        }
        for r in pr["reviews"] as? [[String: Any]] ?? [] {
            guard let body = nonEmpty(r["body"] as? String) else { continue }
            discussion.append("- \(login(r["author"])) [\(r["state"] as? String ?? "")]: \(body)")
        }
        if !discussion.isEmpty { lines += ["", "## Comments and reviews so far", ""] + discussion }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The instructions Claude gets, written to instructions.md in the review folder (not REVIEW.md: on a case-insensitive disk that is review.md, the result).
    /// `branches` maps each PR's label to its head branch.
    static func instructions(targets: ReviewTargets, folder: String, checkouts: Bool,
                             branches: [String: String] = [:]) -> String {
        var lines: [String] = []
        let f = folder
        if let jira = targets.jira {
            lines.append("Review the pull request(s) below against Jira issue \(jira.key). Everything you need is in \(f):")
            lines += ["", "Jira issue \(jira.key): \(f)/jira/\(jira.key).md (all fields, including custom ones such as acceptance criteria, in \(f)/jira/\(jira.key).json)"]
        } else {
            lines.append("Review the pull request(s) below. No Jira issue was given; judge the change by the PR descriptions. Everything you need is in \(f).")
        }
        lines += ["", "Pull requests:"]
        for pr in targets.pullRequests {
            let code = checkouts ? "code at \(f)/repos/\(pr.slug)" : "no checkout"
            lines.append("- \(pr.label): \(f)/prs/\(pr.slug)/pr.md, \(f)/prs/\(pr.slug)/pr.diff, \(code)")
        }
        if !branches.isEmpty {
            lines += ["", "Branch names must follow \(BranchName.pattern), for example \(BranchName.example), with the ID of the Jira issue. Report every branch below that does not as a Should fix finding:"]
            for pr in targets.pullRequests {
                guard let branch = branches[pr.label] else { continue }
                var problems: [String] = []
                if !BranchName.follows(branch) { problems.append("does not follow the pattern") }
                if let jira = targets.jira, let key = BranchName.jiraKey(branch), key != jira.key {
                    problems.append("names \(key), not \(jira.key)")
                } else if targets.jira != nil && BranchName.jiraKey(branch) == nil {
                    problems.append("names no Jira issue")
                }
                lines.append("- \(pr.label): \(branch)" + (problems.isEmpty ? " (ok)" : " (" + problems.joined(separator: "; ") + ")"))
            }
        }
        if checkouts {
            lines += ["", "The checkouts are at each PR's head commit; use them to read the code around the diff (callers, contracts, tests, config). Clones in the current project folder may be on other branches; for the changed code, trust the checkouts. Git commands are blocked in this review; the commits are listed in each pr.md and the changes are in pr.diff."]
        }
        lines += ["""

        Do not change any files, do not push, and do not comment on the PRs or the issue.

        Work through it thoroughly: what the issue asks for, whether each requirement / acceptance criterion is met by the PRs together, bugs, missing error handling, security and performance problems, missing or weak tests, and mismatches between the PRs (API contracts, message formats, config keys, versions the services share). Use what you know about this project from its CLAUDE.md and your memory.

        Your final message is the review, and it must be compact: only what should be fixed. Write it in English, in Markdown, exactly in this shape:

        **Verdict:** approve, approve with comments, or request changes, in one line.

        Then a numbered list of the things to fix, most important first. Each item is one or two lines: **Blocking** or **Should fix**, the place (repo/file:line), what is wrong, and the fix. A requirement the PRs miss or only partly meet is an item too. Leave out nits, praise, summaries of the change, and anything that is fine. If nothing needs fixing, write only the verdict and "Nothing to fix."

        Base every item on code you read; if you are unsure about one, say so in the item.
        """]
        return lines.joined(separator: "\n") + "\n"
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s = s, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return s
    }

    private static func isEmpty(_ value: Any) -> Bool {
        if value is NSNull { return true }
        if let s = value as? String { return s.isEmpty }
        if let a = value as? [Any] { return a.isEmpty }
        return false
    }
}

/// One line of `claude -p --output-format stream-json --verbose`, reduced to what the review
/// window shows.
enum ClaudeEvent: Equatable {
    case started(sessionID: String, model: String)
    /// A tool call, e.g. ("Read", "repos/x/Foo.java").
    case tool(name: String, detail: String)
    case finished(text: String, cost: Double?, isError: Bool)

    static func parse(_ line: String, folder: String? = nil) -> ClaudeEvent? {
        guard let data = line.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = obj["type"] as? String else { return nil }
        switch type {
        case "system" where obj["subtype"] as? String == "init":
            return .started(sessionID: obj["session_id"] as? String ?? "", model: obj["model"] as? String ?? "")
        case "assistant":
            let content = (obj["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            guard let use = content.first(where: { $0["type"] as? String == "tool_use" }) else { return nil }
            let input = use["input"] as? [String: Any] ?? [:]
            var detail = (input["file_path"] ?? input["pattern"] ?? input["command"] ?? input["path"]) as? String ?? ""
            if let folder = folder, detail.hasPrefix(folder + "/") {
                detail = String(detail.dropFirst(folder.count + 1))
            }
            return .tool(name: use["name"] as? String ?? "?", detail: detail)
        case "result":
            let isError = obj["is_error"] as? Bool ?? (obj["subtype"] as? String != "success")
            let text = obj["result"] as? String ?? (obj["subtype"] as? String ?? "")
            return .finished(text: text, cost: obj["total_cost_usd"] as? Double, isError: isError)
        default:
            return nil
        }
    }
}

/// Keeps ~/reviews small. A review folder is `<issue or pr-review>-yyyyMMdd-HHmmss`; only
/// folders named like that are touched, so anything else kept there is left alone.
enum ReviewFolders {
    static let maxAgeDays = 30

    /// The time in a review folder's name, nil for a folder that is not one.
    static func date(of name: String) -> Date? {
        guard name.count > 16 else { return nil }
        let stamp = String(name.suffix(15))
        guard name.dropLast(15).hasSuffix("-") else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.date(from: stamp)
    }

    /// Removes the code checkouts of every review folder except `keep` (reviews still open),
    /// and whole review folders older than `maxAgeDays`. Returns what was removed.
    @discardableResult
    static func cleanUp(root: String, now: Date = Date(), keep: Set<String> = []) -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root) else { return [] }
        var removed: [String] = []
        let cutoff = now.addingTimeInterval(-Double(maxAgeDays) * 86_400)
        for name in names.sorted() {
            guard let date = date(of: name) else { continue }
            let path = (root as NSString).appendingPathComponent(name)
            if keep.contains(path) { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { continue }
            if date < cutoff {
                if (try? fm.removeItem(atPath: path)) != nil { removed.append(path) }
            } else if removeCheckouts(path) {
                removed.append(path + "/repos")
            }
        }
        return removed
    }

    /// Removes one review's code checkouts; the review, diffs and the issue stay.
    @discardableResult
    static func removeCheckouts(_ folder: String) -> Bool {
        let repos = (folder as NSString).appendingPathComponent("repos")
        guard FileManager.default.fileExists(atPath: repos) else { return false }
        return (try? FileManager.default.removeItem(atPath: repos)) != nil
    }
}
