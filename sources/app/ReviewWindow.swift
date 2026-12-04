import AppKit
import SwiftUI

// "Review pull requests…": collects the PRs and the Jira issue into a folder, then has Claude
// Code review them from the customer's project folder, so it works with that project's
// CLAUDE.md and memory. The only part of the app that talks to the network.

/// Remembered choices of the review window.
enum ReviewSettings {
    static let models: [(id: String, label: String)] = [
        ("", "Claude Code default"),
        ("claude-opus-5-5", "Opus 5.5"),
        ("claude-sonnet-5-5", "Sonnet 5.5"),
        ("claude-fable-5-2", "Fable 5.2"),
        ("claude-haiku-5-5", "Haiku 5.5"),
    ]

    static var model: String {
        get { return UserDefaults.standard.string(forKey: "review.model") ?? "claude-opus-5-5" }
        set { UserDefaults.standard.set(newValue, forKey: "review.model") }
    }
    static var customer: String? {
        get { return UserDefaults.standard.string(forKey: "review.customer") }
        set { UserDefaults.standard.set(newValue, forKey: "review.customer") }
    }
    static var checkouts: Bool {
        get { return UserDefaults.standard.object(forKey: "review.checkouts") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "review.checkouts") }
    }

    /// The folder Claude runs in for a customer; its CLAUDE.md and memory come with it.
    static func projectFolder(for customer: String) -> String {
        let all = UserDefaults.standard.dictionary(forKey: "review.projects") as? [String: String] ?? [:]
        return all[customer] ?? NSHomeDirectory()
    }

    /// The Jira of the last issue URL given (everything before /browse/), so that later reviews
    /// can find the issue from a branch name alone.
    static var jiraBase: String? {
        get { return UserDefaults.standard.string(forKey: "review.jiraBase") }
        set { UserDefaults.standard.set(newValue, forKey: "review.jiraBase") }
    }

    static func setProjectFolder(_ folder: String, for customer: String) {
        var all = UserDefaults.standard.dictionary(forKey: "review.projects") as? [String: String] ?? [:]
        all[customer] = folder
        UserDefaults.standard.set(all, forKey: "review.projects")
    }

    static var reviewsFolder: String {
        return (NSHomeDirectory() as NSString).appendingPathComponent("reviews")
    }
}

/// Runs command line tools through a login shell, so gh, git and claude are found on the
/// PATH the user has in Terminal (an app started from Finder gets a bare one).
final class Shell {
    private let lock = NSLock()
    private var running: Process?
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        running?.terminate()
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    /// Runs `script` with `args` as $1…, waits, and returns stdout. Throws stderr on failure.
    /// `onLine` gets stdout line by line as it comes, when given.
    @discardableResult
    func run(_ script: String, _ args: [String], cwd: String? = nil, stdin: String? = nil,
             onLine: ((String) -> Void)? = nil) throws -> Data {
        if isCancelled { throw ReviewError("Cancelled.") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", script, "zsh"] + args
        if let cwd = cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let out = Pipe(), err = Pipe(), input = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = input

        var outData = Data(), errData = Data(), pending = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            let handle = out.fileHandleForReading
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                outData.append(chunk)
                guard let onLine = onLine else { continue }
                pending.append(chunk)
                while let nl = pending.firstIndex(of: 0x0A) {
                    let line = pending[pending.startIndex..<nl]
                    pending.removeSubrange(pending.startIndex...nl)
                    if let s = String(data: line, encoding: .utf8) { onLine(s) }
                }
            }
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            errData = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        lock.lock()
        if cancelled { lock.unlock(); throw ReviewError("Cancelled.") }
        do { try p.run() } catch { lock.unlock(); throw error }
        running = p
        lock.unlock()
        if let text = stdin { input.fileHandleForWriting.write(text.data(using: .utf8)!) }
        try? input.fileHandleForWriting.close()
        p.waitUntilExit()
        group.wait()
        lock.lock(); running = nil; lock.unlock()

        if isCancelled { throw ReviewError("Cancelled.") }
        guard p.terminationStatus == 0 else {
            let message = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw ReviewError(message.isEmpty ? "Exited with status \(p.terminationStatus)." : message)
        }
        return outData
    }
}

/// Reads a Jira issue through the user's own browser. Company single sign-on often lets only
/// managed apps through (device compliance checks), so a web view inside trackme may not be
/// able to sign in. Instead the issue's REST URL is opened in the default
/// browser, where the user is signed in already, and the user copies the JSON there; the
/// clipboard is watched for it.
final class JiraFromBrowser {
    let ref: JiraRef
    private var changeCount = NSPasteboard.general.changeCount
    private var timer: Timer?
    private var done: ((Data) -> Void)?

    init(_ ref: JiraRef) { self.ref = ref }

    /// Calls back on the main thread, once, with the issue JSON.
    func start(_ completion: @escaping (Data) -> Void) {
        done = completion
        openInBrowser()
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func openInBrowser() {
        if let url = URL(string: ref.apiURL) { NSWorkspace.shared.open(url) }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        done = nil
    }

    private func poll() {
        let board = NSPasteboard.general
        guard board.changeCount != changeCount else { return }
        changeCount = board.changeCount
        guard let text = board.string(forType: .string),
              let data = ReviewMarkdown.jiraIssueJSON(in: Data(text.utf8), key: ref.key) else { return }
        let callback = done
        stop()
        callback?(data)
    }
}

final class ReviewModel: ObservableObject {
    enum Phase { case editing, running, done, failed }

    @Published var urls = ""
    @Published var customer: String {
        didSet { projectFolder = ReviewSettings.projectFolder(for: customer) }
    }
    @Published var model = ReviewSettings.model
    @Published var checkouts = ReviewSettings.checkouts
    @Published var projectFolder: String

    @Published var phase = Phase.editing
    @Published var steps: [String] = []
    @Published var error: String?
    /// A command that fixes the error, offered as a button that runs it in Terminal.
    @Published var fixCommand: String?
    @Published var review = ""
    @Published var cost: Double?
    @Published var folder: String?
    @Published var sessionID: String?
    /// Set while waiting for the user to copy the issue in the browser.
    @Published var jiraWaiting: JiraRef?

    weak var window: NSWindow?
    let customers: [String]
    private var jiraReader: JiraFromBrowser?
    private var pending: (targets: ReviewTargets, dir: String, branches: [String: String])?
    private var shell = Shell()
    private let queue = DispatchQueue(label: "local.trackme.review", qos: .userInitiated)

    init(customers: [String]) {
        let list = customers.isEmpty ? ["vm"] : customers
        self.customers = list
        let c = ReviewSettings.customer.flatMap { list.contains($0) ? $0 : nil } ?? list[0]
        customer = c
        projectFolder = ReviewSettings.projectFolder(for: c)
    }

    var title: String {
        if let t = try? ReviewTargets.parse(urls), let key = t.jira?.key { return "Review \(key)" }
        return "Review pull requests"
    }

    func start() {
        let targets: ReviewTargets
        do { targets = try ReviewTargets.parse(urls) } catch {
            self.error = "\(error)"
            return
        }
        ReviewSettings.model = model
        if let jira = targets.jira { ReviewSettings.jiraBase = jira.base }
        ReviewSettings.customer = customer
        ReviewSettings.checkouts = checkouts
        ReviewSettings.setProjectFolder(projectFolder, for: customer)

        shell = Shell()
        error = nil
        fixCommand = nil
        steps = []
        review = ""
        cost = nil
        sessionID = nil
        folder = nil
        phase = .running
        queue.async { self.readPullRequests(targets) }
    }

    func openJiraAgain() {
        jiraReader?.openInBrowser()
    }

    /// Reviews the pull requests on their own descriptions.
    func continueWithoutJira() {
        guard let p = pending, jiraWaiting != nil else { return }
        jiraReader?.stop()
        jiraReader = nil
        jiraWaiting = nil
        var targets = p.targets
        targets.jira = nil
        step("Continuing without the Jira issue")
        queue.async { self.prepareAndRun(targets, dir: p.dir, jira: nil, branches: p.branches) }
    }

    func cancel() {
        jiraReader?.stop()
        jiraReader = nil
        jiraWaiting = nil
        shell.cancel()
        if phase == .running { fail("Cancelled.") }
    }

    func reset() {
        phase = .editing
        error = nil
        fixCommand = nil
    }

    // MARK: Work

    /// On `queue`: reads each PR, which also gives its branch, and so the Jira issue when no
    /// URL named one. Then gets the issue from the browser and goes on.
    private func readPullRequests(_ given: ReviewTargets) {
        var targets = given
        do {
            for host in Set(targets.pullRequests.map { $0.host }).sorted() {
                do {
                    try shell.run(#"gh auth status --hostname "$1""#, [host])
                } catch {
                    if shell.isCancelled { throw error }
                    let command = "gh auth login --hostname \(host)"
                    DispatchQueue.main.async { self.fixCommand = command }
                    throw ReviewError("gh is not signed in to \(host). Sign in once with: \(command)")
                }
            }

            var views: [(PullRequestRef, Data)] = []
            var branches: [String: String] = [:]
            for pr in targets.pullRequests {
                step("Reading \(pr.label)")
                let json = try shell.run(#"gh pr view "$1" -R "$2" --json "$3""#, [
                    String(pr.number), pr.ghRepo,
                    "number,title,url,author,state,baseRefName,headRefName,body,files,commits,comments,reviews"])
                views.append((pr, json))
                if let obj = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
                   let branch = obj["headRefName"] as? String {
                    branches[pr.label] = branch
                    step("  branch \(branch)" + (BranchName.follows(branch) ? "" : " (does not follow \(BranchName.pattern))"))
                }
            }

            if targets.jira == nil {
                let ordered = targets.pullRequests.compactMap { branches[$0.label] }
                let keys = ordered.compactMap(BranchName.jiraKey)
                guard keys.isEmpty || ReviewSettings.jiraBase != nil else {
                    throw ReviewError("The branch names \(keys[0]), but trackme does not know your Jira yet. Add the issue's Jira URL once; it is remembered for later reviews.")
                }
                if let jira = try BranchName.jira(fromBranches: ordered, base: ReviewSettings.jiraBase ?? "") {
                    targets.jira = jira
                    step("Jira issue \(jira.key), from the branch name")
                } else {
                    step("No Jira issue in the branch names; reviewing without one")
                }
            }

            let stamp = DateFormatter()
            stamp.dateFormat = "yyyyMMdd-HHmmss"
            let dir = (ReviewSettings.reviewsFolder as NSString)
                .appendingPathComponent("\(targets.jira?.key ?? "pr-review")-\(stamp.string(from: Date()))")
            DispatchQueue.main.async { self.folder = dir }
            for (pr, json) in views {
                let pdir = "\(dir)/prs/\(pr.slug)"
                try FileManager.default.createDirectory(atPath: pdir, withIntermediateDirectories: true)
                try json.write(to: URL(fileURLWithPath: pdir + "/pr.json"))
                try ReviewMarkdown.pullRequest(json).write(toFile: pdir + "/pr.md", atomically: true, encoding: .utf8)
            }

            let found = targets
            DispatchQueue.main.async { self.fetchJira(found, dir: dir, branches: branches) }
        } catch {
            DispatchQueue.main.async { self.fail("\(error)") }
        }
    }

    /// On the main thread.
    private func fetchJira(_ targets: ReviewTargets, dir: String, branches: [String: String]) {
        guard phase == .running else { return }
        guard let jira = targets.jira else {
            queue.async { self.prepareAndRun(targets, dir: dir, jira: nil, branches: branches) }
            return
        }
        step("Waiting for \(jira.key) from the browser")
        pending = (targets, dir, branches)
        jiraWaiting = jira
        let reader = JiraFromBrowser(jira)
        jiraReader = reader
        reader.start { [weak self] data in
            guard let self = self, self.phase == .running else { return }
            self.jiraReader = nil
            self.jiraWaiting = nil
            self.step("Read \(jira.key)")
            NSApp.activate(ignoringOtherApps: true)
            self.window?.makeKeyAndOrderFront(nil)
            self.queue.async { self.prepareAndRun(targets, dir: dir, jira: data, branches: branches) }
        }
    }

    /// On `queue`: diffs, checkouts, instructions, Claude.
    private func prepareAndRun(_ targets: ReviewTargets, dir: String, jira: Data?, branches: [String: String]) {
        let fm = FileManager.default
        do {
            if let data = jira, let key = targets.jira?.key {
                let (md, json) = try ReviewMarkdown.jira(data)
                try fm.createDirectory(atPath: dir + "/jira", withIntermediateDirectories: true)
                try md.write(toFile: "\(dir)/jira/\(key).md", atomically: true, encoding: .utf8)
                try json.write(to: URL(fileURLWithPath: "\(dir)/jira/\(key).json"))
            }

            for pr in targets.pullRequests {
                let pdir = "\(dir)/prs/\(pr.slug)"
                let diff = try shell.run(#"gh pr diff "$1" -R "$2""#, [String(pr.number), pr.ghRepo])
                try diff.write(to: URL(fileURLWithPath: pdir + "/pr.diff"))

                if checkouts {
                    step("Checking out \(pr.label)")
                    let rdir = "\(dir)/repos/\(pr.slug)"
                    try shell.run(#"gh repo clone "$1" "$2" -- --filter=blob:none --quiet && cd "$2" && gh pr checkout "$3" --detach"#,
                                  [pr.ghRepo, rdir, String(pr.number)])
                }
            }

            let text = ReviewMarkdown.instructions(targets: targets, folder: dir, checkouts: checkouts, branches: branches)
            try text.write(toFile: dir + "/instructions.md", atomically: true, encoding: .utf8)
            try runClaude(dir: dir)
        } catch {
            DispatchQueue.main.async { self.fail("\(error)") }
        }
    }

    /// Starts Claude through the customer's start script when there is one on the PATH
    /// (scripts/vm-claude.sh), otherwise as `claude --name <customer>`; either way trackme
    /// books the cost to that customer.
    private func runClaude(dir: String) throws {
        step("Starting Claude in \(projectFolder)")
        var args = [customer, "--add-dir", dir,
                    "--allowedTools", "Read", "Grep", "Glob",
                    "Bash(git log:*)", "Bash(git show:*)", "Bash(git diff:*)", "Bash(git blame:*)",
                    // The project's own allow rules come along (a project may allow `git *`,
                    // `kubectl exec *`, …); a review must not change anything, and deny wins.
                    "--disallowedTools", "Edit", "Write", "NotebookEdit",
                    "Bash(git push *)", "Bash(git commit *)", "Bash(git reset *)", "Bash(git checkout *)",
                    "Bash(git switch *)", "Bash(git stash *)", "Bash(git rebase *)", "Bash(git merge *)",
                    "Bash(git pull *)", "Bash(git clean *)", "Bash(git branch *)", "Bash(git tag *)",
                    // `git -C dir push` would slip past the rules above; cd first instead.
                    "Bash(git -*)",
                    "Bash(gh *)", "Bash(kubectl *)", "Bash(docker *)", "Bash(helm *)", "Bash(curl *)",
                    "Bash(rm *)", "Bash(mv *)",
                    "--output-format", "stream-json", "--verbose"]
        if !model.isEmpty { args += ["--model", model] }
        args.append("-p")
        let script = """
            c="$1"; shift
            if command -v "$c-claude.sh" >/dev/null 2>&1; then exec "$c-claude.sh" "$@"; fi
            exec claude --name "$c" "$@"
            """
        var final: ClaudeEvent?
        try shell.run(script, args, cwd: projectFolder,
                      stdin: "Read \(dir)/instructions.md and do what it says.") { [weak self] line in
            guard let self = self, let event = ClaudeEvent.parse(line, folder: dir) else { return }
            switch event {
            case .started(let id, let model):
                DispatchQueue.main.async { self.sessionID = id }
                self.step("Claude is reviewing (\(model))")
            case .tool(let name, let detail):
                self.step(detail.isEmpty ? name : "\(name) \(detail)")
            case .finished:
                final = event
            }
        }
        guard case .finished(let text, let cost, let isError)? = final else {
            throw ReviewError("Claude ended without a result.")
        }
        if isError { throw ReviewError("Claude: \(text)") }
        try? text.write(toFile: dir + "/review.md", atomically: true, encoding: .utf8)
        DispatchQueue.main.async {
            self.review = text
            self.cost = cost
            self.phase = .done
        }
    }

    private func step(_ text: String) {
        DispatchQueue.main.async { self.steps.append(text) }
    }

    private func fail(_ message: String) {
        error = message
        phase = .failed
    }

    // MARK: Actions on the result

    func copyReview() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(review, forType: .string)
    }

    func openFolder() {
        if let f = folder { NSWorkspace.shared.open(URL(fileURLWithPath: f)) }
    }

    /// Opens the same Claude session in Terminal to ask follow-up questions.
    func continueInTerminal() {
        guard let dir = folder, let id = sessionID else { return }
        runInTerminal("cd \(quote(projectFolder)) && exec claude --resume \(quote(id)) --add-dir \(quote(dir))",
                      file: dir + "/continue.command")
    }

    func runFixCommand() {
        guard let command = fixCommand else { return }
        let file = NSTemporaryDirectory() + "trackme-fix.command"
        runInTerminal(command + "; echo; echo 'Done. You can close this window and start the review again.'", file: file)
    }

    /// A .command file opens in Terminal without asking for automation rights.
    private func runInTerminal(_ command: String, file: String) {
        let text = "#!/bin/zsh -l\n" + command + "\n"
        try? text.write(toFile: file, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file)
        NSWorkspace.shared.open(URL(fileURLWithPath: file))
    }

    private func quote(_ s: String) -> String {
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// MARK: Window

enum ReviewWindows {
    private static var open: [NSWindow] = []

    static func show(customers: [String]) {
        let model = ReviewModel(customers: customers)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 620),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Review pull requests"
        window.isReleasedWhenClosed = false
        model.window = window
        let hosting = NSHostingView(rootView: ReviewView(model: model, window: window))
        // The window keeps the size it is given or dragged to; by default the content's ideal
        // size would resize it as the view changes (to two screens high at the Jira step).
        if #available(macOS 13.0, *) { hosting.sizingOptions = [] }
        window.contentView = hosting
        window.minSize = NSSize(width: 600, height: 460)
        window.center()
        window.setFrameAutosaveName("trackme.review")
        // A size saved while the window grew with its content may not fit; keep it on screen.
        if let screen = (window.screen ?? NSScreen.main)?.visibleFrame,
           window.frame.height > screen.height || window.frame.width > screen.width {
            window.setFrame(NSRect(x: 0, y: 0, width: min(780, screen.width), height: min(620, screen.height)), display: false)
            window.center()
        }
        open.append(window)
        final class Box { var token: NSObjectProtocol? }
        let box = Box()
        box.token = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window,
                                                           queue: .main) { _ in
            model.cancel()
            open.removeAll { $0 === window }
            // The checkouts are only needed while the review is open (Continue in Terminal
            // reads them); the review, diffs and issue stay. A moment's wait lets a clone that
            // was just cancelled stop writing.
            if let folder = model.folder {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                    ReviewFolders.removeCheckouts(folder)
                }
            }
            if let t = box.token { NotificationCenter.default.removeObserver(t) }
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

struct ReviewView: View {
    @ObservedObject var model: ReviewModel
    let window: NSWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch model.phase {
            case .editing: form
            case .running: progress
            case .done: result
            case .failed: failure
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: model.urls) { _ in window.title = model.title }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            Eyebrow(text: "Pull requests and Jira issue")
            TextEditor(text: $model.urls)
                .font(.system(size: 12, design: .monospaced))
                .frame(minHeight: 110)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
            Text("One URL per line: the pull requests, and the Jira issue they implement. Without a Jira URL, the issue is taken from the branch name (\(BranchName.pattern)). Reviews are written in English.")
                .font(.caption).foregroundColor(.secondary)

            HStack(spacing: 16) {
                Picker("Customer", selection: $model.customer) {
                    ForEach(model.customers, id: \.self) { Text($0).tag($0) }
                }
                .frame(width: 170)
                Picker("Model", selection: $model.model) {
                    ForEach(ReviewSettings.models, id: \.id) { Text($0.label).tag($0.id) }
                }
                .frame(width: 250)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Project folder:")
                    Text(abbreviated(model.projectFolder)).foregroundColor(Theme.accent).lineLimit(1)
                    Button("Choose…", action: chooseFolder)
                }
                Text("Claude runs here, so it uses this project's CLAUDE.md and memory.")
                    .font(.caption).foregroundColor(.secondary)
            }

            Toggle("Check out the pull requests, so Claude can read the code around the diff", isOn: $model.checkouts)

            if let e = model.error {
                Text(e).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            HStack {
                Spacer()
                Button("Start review", action: model.start)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.urls.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let ref = model.jiraWaiting { jiraPrompt(ref) }
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(model.steps.last ?? "Starting…").lineLimit(1)
                Spacer()
                Button("Cancel", action: model.cancel).keyboardShortcut(.cancelAction)
            }
            stepList
        }
    }

    private func jiraPrompt(_ ref: JiraRef) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Eyebrow(text: "Copy \(ref.key) in your browser", color: Theme.accent)
            Text("trackme opened the issue in your browser, where you are signed in to Jira. Click **Copy** in the bar above the issue (in Chrome or Safari: ⌘A, then ⌘C). trackme picks it up and goes on by itself.")
                .fixedSize(horizontal: false, vertical: true)
            Text("If the browser asks you to sign in, do so; the issue opens after that.")
                .font(.caption).foregroundColor(.secondary)
            HStack {
                Button("Open again", action: model.openJiraAgain)
                Button("Continue without Jira", action: model.continueWithoutJira)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.accent.opacity(0.5)))
    }

    private var stepList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(model.steps.enumerated()), id: \.offset) { index, line in
                        Text(line).font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.secondary).id(index)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: model.steps.count) { count in proxy.scrollTo(count - 1, anchor: .bottom) }
        }
    }

    private var result: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Eyebrow(text: "Review")
                Spacer()
                if let c = model.cost {
                    Text(Format.money(c)).font(Theme.figure(15)).foregroundColor(Theme.accent)
                }
            }
            MarkdownText(text: model.review)
            HStack {
                Button("Copy", action: model.copyReview)
                Button("Open folder", action: model.openFolder)
                Button("Continue in Terminal", action: model.continueInTerminal)
                    .disabled(model.sessionID == nil)
                Spacer()
                Button("New review", action: model.reset)
            }
        }
    }

    private var failure: some View {
        VStack(alignment: .leading, spacing: 12) {
            Eyebrow(text: "Review stopped")
            Text(model.error ?? "").foregroundColor(.red).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            stepList
            HStack {
                if model.fixCommand != nil {
                    Button("Sign in in Terminal", action: model.runFixCommand)
                }
                if model.folder.map({ FileManager.default.fileExists(atPath: $0) }) == true {
                    Button("Open folder", action: model.openFolder)
                }
                Spacer()
                Button("Back", action: model.reset).keyboardShortcut(.defaultAction)
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: model.projectFolder)
        panel.prompt = "Use"
        if panel.runModal() == .OK, let url = panel.url { model.projectFolder = url.path }
    }

    private func abbreviated(_ path: String) -> String {
        return (path as NSString).abbreviatingWithTildeInPath
    }
}

/// The review, selectable, with Markdown's inline styles (bold, code, links) applied.
struct MarkdownText: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isSelectable = true
            view.textContainerInset = NSSize(width: 6, height: 8)
            view.drawsBackground = false
        }
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let styled = (try? NSMutableAttributedString(markdown: text, options: options))
            ?? NSMutableAttributedString(string: text)
        let whole = NSRange(location: 0, length: styled.length)
        styled.addAttribute(.foregroundColor, value: NSColor.labelColor, range: whole)
        styled.enumerateAttribute(.font, in: whole) { value, range, _ in
            let base = NSFont.systemFont(ofSize: 13)
            guard let font = value as? NSFont else {
                styled.addAttribute(.font, value: base, range: range)
                return
            }
            let traits = font.fontDescriptor.symbolicTraits
            var sized = NSFont(descriptor: font.fontDescriptor, size: 13) ?? base
            if traits.contains(.monoSpace) { sized = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular) }
            styled.addAttribute(.font, value: sized, range: range)
        }
        if view.string != styled.string { view.textStorage?.setAttributedString(styled) }
    }
}
