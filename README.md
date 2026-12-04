# trackme

A macOS menu bar app that shows what your Claude Code sessions cost, for pay-per-token API use.

- **Menu bar:** the spend of the chosen customer, all time or since the chosen day, as the menu bar item itself.
- **Widget:** click the figure for a popup with today, 7-day and 30-day spend and the active sessions, with tabs to switch between customers. It closes when you click anywhere else.
- **Menu:** right-click the figure for the settings (customers, since day, prices, keep awake, launch at login, quit). The same menu opens on a right-click inside the popup.
- **Keep awake:** holds off system sleep while a Claude Code session is working, and for a few minutes after, so a long task is not cut off when you walk away. The screen still locks.
- **Status line:** a script for Claude Code's status line that shows the context fill, model, folder, git branch, and the customer's spend today and in total, taken from the app.

Everything is computed on your Mac from files Claude Code already writes. The app makes no network requests, except when you start a pull request review.

## Build and run

Needs macOS 12 or later and the Xcode command line tools (`xcode-select --install`).

```sh
./build.sh            # build and launch from ./build
./build.sh install    # build, copy to /Applications, launch from there
./build.sh test       # run the engine tests
```

All `*.sh` scripts in the project are executable; `./build.sh test` runs `tests/run.sh`, which needs only a Swift compiler and can also be run on its own.

Use `install` before turning on **Launch at login** in the menu bar menu, so the login item points at a stable location.

## Where the numbers come from

Claude Code writes one transcript per session to `~/.claude/projects/<project>/<session>.jsonl` (also checked: `~/.config/claude`, and `CLAUDE_CONFIG_DIR` if the app inherits it). Each assistant line records the model and the token counts the API reported. The app:

1. Reads those lines, including subagent transcripts stored under `<session>/subagents/`.
2. Counts each API response once. Streaming writes a response more than once and resumed sessions can replay history, so duplicates are matched on message ID plus request ID.
3. Multiplies tokens by the prices in the price table.

Days are your local calendar days. A session's active time ignores gaps longer than five minutes.

## Customers

To see spend per customer, give each customer's sessions a name. The simplest way is one start script per customer:

```sh
#!/bin/sh
# claude-acme
exec claude --name "Acme" "$@"
```

Two such scripts, `scripts/vm-claude.sh` and `scripts/ps-claude.sh`, are in the project; copy them somewhere on your `PATH` or run them by path.

The name is written into the session's transcript, and trackme groups sessions by the part of the name before the first colon. So `--name "Acme"` and `--name "Acme: billing"` both count as Acme, and renaming a session with `/rename` keeps it with its customer as long as the prefix stays. Sessions with no name are grouped as "Other".

The widget has a tab per customer. **vm** and **ps** are listed from the start; change that list with **Customers…** in the menu bar menu. Any other name found in the transcripts gets a tab of its own, and sessions with no name are grouped under **Other**. Click a tab to see that customer's today, 7-day and 30-day spend; **All** shows everything together.

## Spend since a day

Choose **Since…** in the menu bar menu to pick a day. The big figure then shows the spend from the start of that day until now (for the selected customer), in place of today's figure, and the status line's total becomes the spend since that day as well. **Reset since date** goes back to the normal view. The date is kept until it is reset.

## Keeping the Mac awake

A long Claude Code task dies when the Mac goes to sleep and loses its network. trackme can hold a power assertion of the kind `caffeinate -i` uses while any session is working: the display still dims, sleeps and locks on your usual schedule, but the Mac and its network stay up. The widget shows a small bolt while the assertion is held, and `pmset -g assertions` lists it as "trackme: Claude Code is working".

Knowing when a session is working takes a Claude Code hook. Choose **Keep awake ▸ Install hook** in the menu bar menu. That adds trackme to the `hooks` section of `~/.claude/settings.json` (or the first folder in `CLAUDE_CONFIG_DIR`) for every event that marks the start or end of work, leaving any hooks already there in place. The file as it was before the first change is kept as `settings.json.before-trackme`; the keys in the rewritten file come out sorted. Sessions already running pick the hook up when they are restarted. **Remove hook** takes trackme out again.

The hook is the app itself, run as `trackme --hook`. It reads the event from stdin, writes one small file per session in `~/Library/Application Support/trackme/sessions/`, and exits in a few milliseconds. The states:

- **working** after a prompt is submitted, before and after each tool call, through compaction, and while subagents run;
- **waiting** when Claude Code is blocked on a permission prompt or a question;
- **idle** when a turn ends or the session starts, and the file is removed when the session ends.

The app re-reads these files every 15 seconds. The Mac is kept awake while any session is working, and for a grace period after the last one stops (**Linger for**: 2, 5, 15 or 30 minutes; 5 by default). Two more switches: **Approving**, off by default because nothing happens until you answer; and **On battery**, off by default so a MacBook does not drain itself.

Two guards keep a crashed session from holding the Mac awake forever: the hook records the Claude Code process ID, and a session whose process is gone is dropped; and a "working" state that has not been refreshed for 30 minutes is treated as abandoned. Claude Code reports at least once per tool call, so a live session never goes that long in silence. A MacBook with its lid closed sleeps regardless of any assertion unless it is on power with an external display; leave the lid open.

## Status line

`scripts/statusline.sh` is a Claude Code status line. It prints two lines:

```
42% 84K/200K │ Opus │ vm $3.20 today · $148.40 total
~/devtools/trackme (main ✔)
```

The first line is the context window fill (percent and tokens used of the window; green under 50%, yellow under 80%, red above), the model, and the spend of the session's customer today and over all the transcripts kept (or since the day chosen with **Since…**, which the line then names). The second is the folder Claude Code runs in, with the home folder shortened to `~`, and the git branch with ✔ for a clean tree or ✗ when there are uncommitted changes. Install it with

```sh
./scripts/statusline.sh install
```

which points the `statusLine` setting in `~/.claude/settings.json` (or the first folder in `CLAUDE_CONFIG_DIR`) at the script, keeping the file as it was in `settings.json.before-trackme` the first time. Claude Code has one status line, so a status line already configured is replaced; `remove` takes the script out again. Sessions already running pick it up when restarted.

Claude Code runs the script after every assistant message and gives it the context, model and folder on stdin. The script reads the branch and whether the tree is clean with git. The spend comes from the app: after every scan, and whenever the since day changes, it writes each customer's today and all-time (or since-day) totals, and which customer each session belongs to, to `~/Library/Application Support/trackme/status.json`. The script only reads that file, so it never scans a transcript and finishes in well under a tenth of a second. The customer is the one the app grouped the session under; a session the app has not scanned yet is placed by its `--name`. When the app is not running the line shows the session's own cost instead, and **stale** appears when the file is more than two minutes old.

The script needs `jq`, which macOS 15 and later include.

## Reviewing pull requests against a Jira issue

Click the magnifier icon in the top right of the popup, or choose **Review pull requests…** in the menu bar menu. Paste the pull request URLs and, optionally, the Jira issue they implement, one per line:

```
https://github.example.com/acme/billing-service/pull/62
https://github.example.com/acme/billing-worker/pull/137
https://jira.example.com/jira/browse/ABC-123
```

pick the customer and the model, and click **Start review**. Reviews are always written in English and kept short: a one-line verdict and a numbered list of what should be fixed (Blocking or Should fix, with file and line), with no nits, praise or summaries. The window shows each step while it works and the review at the end, with its cost. **Continue in Terminal** opens the same Claude session to ask follow-up questions; **Open folder** shows everything that was collected. Several reviews can run at once, each in its own window.

What happens:

1. **Branches and the Jira issue.** Each PR's branch is read first. Branches are expected to be named `<type>/<KEY>-<ID>_<description>` after their Jira issue, for example `feature/ABC-123_short_description`. Without a Jira URL, the issue is taken from the branch names, on the Jira of the last issue URL you gave (so give one once); if the PRs' branches name different issues, add the Jira URL. A branch that does not follow the pattern, or names another issue than the one reviewed, is listed in the instructions and reported in the review under Should fix.
2. **Jira.** Company single sign-on often lets only managed apps through, so trackme does not sign in itself. It opens the issue's REST URL in your default browser, where you are signed in already, and waits: click **Copy** in Firefox's JSON viewer (or press ⌘A, ⌘C in Chrome and Safari), and trackme picks the issue up from the clipboard and goes on. **Open again** reopens the tab; **Continue without Jira** reviews the PRs on their descriptions alone. Fields are saved with their names, so custom fields such as acceptance criteria are readable.
3. **Pull requests.** Each PR's description, comments, commits and diff are read with `gh`, and the PR's head is cloned (a light, blob-less clone) so Claude can read the code around the change. Uncheck **Check out the pull requests** to skip that. Your own clones are not touched.
4. **Claude.** Everything goes into `~/reviews/<issue>-<time>/`, and Claude Code runs in the customer's **project folder** (your home folder until you pick one with **Choose…**; it is remembered per customer). Running there means the review uses that project's `CLAUDE.md` and Claude's memory of the project. The review folder is added with `--add-dir`. Claude is started through `<customer>-claude.sh` when that script is on your `PATH`, otherwise as `claude --name <customer>`, so trackme books the cost to the customer. The review is saved as `review.md` in the review folder.

**Clean-up.** The code checkouts (about 150 MB a review) are deleted when you close the review window; the review, the instructions, the diffs and the issue stay. When the app starts, it removes checkouts left behind (after a crash, say) and whole review folders older than 30 days. Only folders named like a review (`<issue>-<yyyyMMdd>-<HHmmss>`) are touched. Claude Code keeps the session itself, and removes it after its own 30 days.

The review session may read files but not change anything: on top of the project's own permission rules, editing and writing files, `gh`, `kubectl`, `docker`, `helm`, `curl`, `rm`, `mv` and every git command that changes something (and any `git -C …`) are denied for it.

Needs `gh` signed in to each PR host. If it is not, the window says so and **Sign in in Terminal** runs `gh auth login --hostname <host>` for you; `gh` keeps one sign-in per host, so github.com and the enterprise host work side by side.

## Prices

Built-in prices are Anthropic's API list prices as read on 2026-10-03 from
<https://platform.claude.com/docs/en/about-claude/pricing>. To change them, choose **Prices…** in the menu bar menu. That creates `~/Library/Application Support/trackme/prices.json`; the app picks up edits within 15 seconds. **Reset to built-in prices** deletes the file.

Each entry's `match` is looked for inside the model ID, and the longest match wins. A model with no entry is counted in tokens but not in dollars, and the footer names it.

## Limits

- **It is an estimate, not your bill.** It uses list prices. It does not apply the 1.1x US-only inference multiplier, the legacy long-context surcharge on Sonnet 4 and 4.5, or any discount on your account. The Claude Console is the authority on what you were charged.
- **History is as long as the transcripts.** Claude Code deletes transcripts after 30 days by default (`cleanupPeriodDays` in its settings). The app keeps no history of its own.
- **The transcript format is internal to Claude Code** and can change between versions. The parser ignores anything it does not recognise, so a format change shows up as missing usage, not a crash.
- A session that runs past midnight is listed with its whole cost, while the day totals split it by day.
- Keep awake only knows about sessions started after the hook was installed, and cannot help if the network is switched off by something other than the Mac sleeping.

## Layout

```
sources/core   engine: parsing, prices, totals, hook states, settings merge, status line export, review inputs (no UI; builds on any platform)
sources/app    menu bar item, widget popover, views, sleep assertion, hook command, review window
tests          engine tests with hand-computed expected totals; tests/run.sh compiles and runs them
scripts        start scripts that name a session after a customer, and the Claude Code status line
build.sh       compiles and packages the .app
```
