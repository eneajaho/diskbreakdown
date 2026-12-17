import Foundation

/// Asks git about folders: tracked or ignored, and a worktree's branch and uncommitted work. Hardened, because
/// a repository's own config could otherwise make git run a program: fixed /usr/bin/git, fixed arguments, no
/// shell, literal case-insensitive pathspecs for ls-files (check-ignore takes plain paths), fsmonitor, hooks, submodule
/// recursion and external diff off, every filter driver blanked before `git status` reads file contents (or no
/// `git status` at all), no fetching from remotes (lazy fetch, every transport), no optional locks, no prompts, a
/// timeout, a cap on the output, NUL-separated output.
enum GitInspector {
    enum Status: Sendable, Equatable {
        /// Ignored by the repo and no tracked file inside.
        case ignoredAndUntracked
        /// Something inside is tracked: never offered.
        case tracked
        /// Not ignored, nothing tracked (new, uncommitted folder).
        case untrackedNotIgnored
        /// No repository at or above the folder: the rule's own no-git level applies.
        case notInRepository
        /// In a repository, but git is not installed, failed or took too long. Nothing is known, so nothing is safe.
        case unanswered
    }

    static let gitPath = "/usr/bin/git"

    /// Whether Xcode or the Command Line Tools are installed, asked once. Without them /usr/bin/git is only a
    /// stand-in that opens Apple's installer, so git is never run then.
    static let isInstalled = developerToolsInstalled()

    /// `xcode-select -p` exits 0 when developer tools are installed, and opens nothing when they aren't.
    static func developerToolsInstalled(checker: String = "/usr/bin/xcode-select") -> Bool {
        let process = Process()
        process.executableURL = URL(filePath: checker)
        process.arguments = ["-p"]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// The nearest folder at or above `folder` that contains `.git` (a folder, or a file in a worktree or
    /// submodule). Goes all the way up, past the folder a search started in, because that may itself be inside
    /// a repository. Pass a real path (links resolved), so the repository is where the folder really is.
    /// Walks path text, not URLs: going up from some URLs (one listed by `contentsOfDirectory`) never stops at "/".
    static func repositoryRoot(for folder: URL) -> URL? {
        var path = folder.standardizedFileURL.path(percentEncoded: false)
        while !path.isEmpty {
            if FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent(".git")) {
                return URL(filePath: path, directoryHint: .isDirectory)
            }
            let parent = (path as NSString).deletingLastPathComponent
            if parent == path { return nil }
            path = parent
        }
        return nil
    }

    static func status(of folder: URL, repoRoot: URL, toolsInstalled: Bool = isInstalled) -> Status {
        statuses(of: [folder], repoRoot: repoRoot, toolsInstalled: toolsInstalled)[folder] ?? .unanswered
    }

    /// The status of many folders of one repository with two git calls in total (a search finds hundreds of
    /// folders; two calls each took most of a minute). A folder git gives no answer for stays `.unanswered`.
    ///
    /// The Mac's disk ignores case and Unicode normalization, git's index doesn't: `Web/dist` may be in the index
    /// while the folder on disk is spelled `web/dist`, or an accented name may be stored decomposed. So ls-files
    /// gets case-insensitive literal pathspecs, a name with non-ASCII letters (which git can't compare without
    /// case) is asked about through its nearest plain-ASCII parent, and every answer is matched back folded.
    static func statuses(of folders: [URL], repoRoot: URL, toolsInstalled: Bool = isInstalled) -> [URL: Status] {
        var result = Dictionary(folders.map { ($0, Status.unanswered) }) { first, _ in first }
        guard toolsInstalled, FileManager.default.isExecutableFile(atPath: gitPath) else { return result }
        let root = repoRoot.standardizedFileURL.path(percentEncoded: false)
        let rootPrefix = root.hasSuffix("/") ? root : root + "/"
        // Folded relative path -> the folders spelled that way (two on a disk that does tell case apart).
        var relative: [String: [URL]] = [:]
        var spelled: [String: Set<String>] = [:]
        for folder in folders {
            var path = folder.standardizedFileURL.path(percentEncoded: false)
            if path.count > 1, path.hasSuffix("/") { path.removeLast() }
            guard path.hasPrefix(rootPrefix), path.count > rootPrefix.count else { continue }
            let rel = String(path.dropFirst(rootPrefix.count))
            relative[SafetyGuard.fold(rel), default: []].append(folder)
            spelled[SafetyGuard.fold(rel), default: []].insert(rel)
        }
        guard !relative.isEmpty else { return result }
        let keys = relative.keys.sorted()

        let pathspecs = Set(spelled.values.flatMap { $0 }.map { ":(icase,literal)" + asciiPrefix($0) }).sorted()
        guard let tracked = run(["ls-files", "-z", "--"] + pathspecs, cwd: repoRoot, toolsInstalled: toolsInstalled),
              tracked.status == 0 else { return result }
        var trackedKeys = Set<String>()
        for entry in tracked.output.split(separator: 0) {
            // Walk up from each tracked file to find which searched folder holds it. Every "/" scalar counts:
            // Swift joins "/" and a combining mark after it into one Character, which would hide that folder.
            let file = SafetyGuard.fold(String(decoding: entry, as: UTF8.self))
            if relative[file] != nil { trackedKeys.insert(file) }
            let scalars = file.unicodeScalars
            for slash in scalars.indices where scalars[slash] == "/" {
                let folder = String(String.UnicodeScalarView(scalars[..<slash]))
                if relative[folder] != nil { trackedKeys.insert(folder) }
            }
        }
        for key in trackedKeys { for url in relative[key] ?? [] { result[url] = .tracked } }

        let rest = keys.filter { !trackedKeys.contains($0) }
        guard !rest.isEmpty else { return result }
        let asked = rest.flatMap { (spelled[$0] ?? []).sorted() }
        let input = Data(asked.map { $0 + "/" }.joined(separator: "\0").utf8) + Data([0])
        guard let ignored = run(["check-ignore", "-z", "--stdin"], cwd: repoRoot, input: input, toolsInstalled: toolsInstalled),
              ignored.status == 0 || ignored.status == 1 else { return result }
        // Git echoes each path it calls ignored (maybe precomposed: Swift compares strings canonically).
        let ignoredPaths = Set(ignored.output.split(separator: 0).map {
            String(decoding: $0, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        })
        for key in rest {
            // Ignored only when every spelling of it is (two spellings exist only on a disk that tells case apart).
            let isIgnored = (spelled[key] ?? []).allSatisfy { ignoredPaths.contains($0) }
            for url in relative[key] ?? [] { result[url] = isIgnored ? .ignoredAndUntracked : .untrackedNotIgnored }
        }
        return result
    }

    /// The leading folders of `relative` whose names are plain ASCII (all of it when it is). Git compares
    /// pathspecs without case only for ASCII letters, and spells accented names as stored (composed or not),
    /// so a name with other letters is looked up through its parent and matched back folded here instead.
    /// "." (the whole repository) when even the first name isn't plain ASCII.
    static func asciiPrefix(_ relative: String) -> String {
        let parts = relative.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false)
        let plain = parts.prefix { $0.allSatisfy(\.isASCII) }.map { String(String.UnicodeScalarView($0)) }
        return plain.isEmpty ? "." : plain.joined(separator: "/")
    }

    /// What would be lost by deleting a git worktree folder.
    struct WorktreeState: Sendable, Equatable {
        /// nil when HEAD is detached.
        var branch: String?
        /// Files changed but not committed (staged, unstaged, or new and not ignored).
        var changedFiles: Int
        /// HEAD is already in the main branch (main or master; for a standalone repository only as on origin).
        var merged: Bool
        /// HEAD is on a remote branch.
        var pushed: Bool
        /// A standalone repository (its own `.git` folder, not a linked worktree) takes every branch, tag and
        /// stash with it: commits reachable from any of them (or HEAD) that are on no remote branch.
        var localOnlyCommits = 0
        /// A standalone repository has stashed changes (a linked worktree shares the main repository's stash).
        var hasStash = false
        /// Has submodules, whose own uncommitted work and commits aren't checked.
        var hasSubmodules = false

        /// Deleting it would lose work that exists nowhere else (or that wasn't checked).
        var losesWork: Bool {
            changedFiles > 0 || (!merged && !pushed) || localOnlyCommits > 0 || hasStash || hasSubmodules
        }

        var summary: String {
            var parts = [branch.map { "branch \($0)" } ?? "detached HEAD"]
            parts.append(merged ? "merged" : pushed ? "pushed, not merged" : "not merged or pushed")
            parts.append(changedFiles == 0 ? "nothing uncommitted"
                         : "\(changedFiles) uncommitted file\(changedFiles == 1 ? "" : "s")")
            if localOnlyCommits > 0 {
                parts.append("\(localOnlyCommits) commit\(localOnlyCommits == 1 ? "" : "s") on no remote")
            }
            if hasStash { parts.append("stashed changes") }
            if hasSubmodules { parts.append("submodules not checked") }
            return parts.joined(separator: " · ")
        }

        /// Something that would be lost now and wasn't when `earlier` was read: more uncommitted files or
        /// unpushed commits, a stash, no longer merged or pushed, another branch, or git can't answer any more.
        /// When git couldn't answer then either, the user already saw (and accepted) that nothing is known.
        static func gotWorse(from earlier: WorktreeState?, to now: WorktreeState?) -> Bool {
            guard let earlier else { return false }
            guard let now else { return true }
            return now.changedFiles > earlier.changedFiles
                || now.localOnlyCommits > earlier.localOnlyCommits
                || (now.hasStash && !earlier.hasStash)
                || (now.hasSubmodules && !earlier.hasSubmodules)
                || (earlier.merged && !now.merged) || (earlier.pushed && !now.pushed)
                || now.branch != earlier.branch
        }
    }

    /// The state of the worktree (or repository) checked out in `folder`, or nil when it isn't one or git can't say
    /// (also when developer tools aren't installed: the row then says git couldn't check it).
    static func worktreeState(_ folder: URL, toolsInstalled: Bool = isInstalled) -> WorktreeState? {
        var info = stat()
        guard toolsInstalled, FileManager.default.isExecutableFile(atPath: gitPath),
              lstat(folder.appending(path: ".git").path(percentEncoded: false), &info) == 0,
              let head = run(["rev-parse", "--abbrev-ref", "HEAD"], cwd: folder, toolsInstalled: toolsInstalled),
              head.status == 0,
              // No list of filter drivers, no status: git status must never run with a driver left on.
              let filters = filtersOff(in: folder, toolsInstalled: toolsInstalled),
              let status = run(["status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignore-submodules=all"],
                               cwd: folder, timeout: 10, config: filters, toolsInstalled: toolsInstalled),
              status.status == 0 else { return nil }
        // A linked worktree has a `.git` file; anything else is a repository of its own, whose branches, tags
        // and stash go with the folder.
        let standalone = info.st_mode & S_IFMT != S_IFREG
        let name = String(decoding: head.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        // Entries look like "XY path"; a rename adds its old path as an extra entry without the "XY " prefix.
        let changed = status.output.split(separator: 0).filter { $0.count > 3 && $0[$0.startIndex + 2] == UInt8(ascii: " ") }.count
        // A standalone repository's own main says nothing (a clone on main with unpushed commits is "in main"):
        // only what is on the remote counts there.
        let mainBranches = standalone ? ["origin/main", "origin/master"] : ["origin/main", "origin/master", "main", "master"]
        let merged = mainBranches.contains { ref in
            run(["merge-base", "--is-ancestor", "HEAD", ref], cwd: folder, toolsInstalled: toolsInstalled)?.status == 0
        }
        let remote = run(["branch", "-r", "--contains", "HEAD"], cwd: folder, toolsInstalled: toolsInstalled)
        let pushed = remote?.status == 0 && !(remote?.output.isEmpty ?? true)
        var state = WorktreeState(branch: name == "HEAD" ? nil : name, changedFiles: changed, merged: merged, pushed: pushed)
        state.hasSubmodules = FileManager.default.fileExists(atPath: folder.appending(path: ".gitmodules").path(percentEncoded: false))
        if standalone {
            // Every commit reachable from a branch, tag, the stash or HEAD that no remote branch has. No answer, no state.
            guard let local = run(["rev-list", "--count", "--all", "HEAD", "--not", "--remotes"], cwd: folder,
                                  toolsInstalled: toolsInstalled), local.status == 0,
                  let count = Int(String(decoding: local.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
                  let stash = run(["rev-parse", "--verify", "--quiet", "refs/stash"], cwd: folder, toolsInstalled: toolsInstalled),
                  stash.status == 0 || stash.status == 1 else { return nil }
            state.localOnlyCommits = count
            state.hasStash = stash.status == 0
        }
        return state
    }

    /// Checks a worktree again right before it moves, against what the confirmation list showed (`shown`, nil
    /// when git couldn't check it then). Returns why it must stay, or nil when it may go.
    static func recheck(_ folder: URL, shown: WorktreeState?, toolsInstalled: Bool = isInstalled) -> String? {
        let now = worktreeState(folder, toolsInstalled: toolsInstalled)
        guard WorktreeState.gotWorse(from: shown, to: now) else { return nil }
        guard let now else {
            return "git couldn't check it again right before the move, so it may hold uncommitted or unpushed work"
        }
        return "it changed since the list was shown (now \(now.summary)); look at it again"
    }

    struct Result { let status: Int32; let output: Data }

    /// `git status` hashes files whose timestamps changed, and a filter driver from the repository's config
    /// (`filter.<name>.clean` / `.process`, wired up by `.gitattributes`) would run as a program then. Reading
    /// the config runs nothing, so list every driver and blank it for the call. Git skips a blank filter.
    /// The overrides go through the environment, where key and value stay apart even when a driver's name
    /// contains `=` (on a `-c` command line that would split in the wrong place).
    /// nil when git couldn't list them (timeout, error), and when a driver's name isn't plain ASCII: a name that
    /// isn't valid UTF-8, or that the environment might spell differently, could leave the real driver on.
    /// The caller then skips `git status` altogether.
    static func filtersOff(in folder: URL, toolsInstalled: Bool = isInstalled) -> [(key: String, value: String)]? {
        // Exit 1 means no filter is configured; anything else but 0 is an error.
        guard let config = run(["config", "--name-only", "-z", "--get-regexp", "^filter\\."], cwd: folder,
                               toolsInstalled: toolsInstalled),
              config.status == 0 || config.status == 1 else { return nil }
        var names = Set<String>()
        for key in config.output.split(separator: 0) {
            guard key.allSatisfy({ $0 < 0x80 }), let text = String(validating: key, as: UTF8.self) else { return nil }
            guard text.hasPrefix("filter."), let dot = text.lastIndex(of: "."),
                  dot > text.index(text.startIndex, offsetBy: 6) else { continue }
            names.insert(String(text[text.index(text.startIndex, offsetBy: 7)..<dot]))
        }
        return names.sorted().flatMap { name in
            ["clean", "smudge", "process"].map { (key: "filter.\(name).\($0)", value: "") }
                + [(key: "filter.\(name).required", value: "false")]
        }
    }

    /// Settings that keep git from starting other programs, on every call. A partial clone with a missing
    /// object would otherwise fetch it, and a crafted remote (`ext::`, `core.sshCommand`) runs a program then;
    /// `run` also sets GIT_NO_LAZY_FETCH and an empty GIT_ALLOW_PROTOCOL, so git never talks to a remote.
    static let fixedArguments = [
        "--no-pager",
        "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "submodule.recurse=false",
        "-c", "diff.external=", "-c", "core.pager=cat", "-c", "credential.helper=",
        "-c", "protocol.allow=never", "-c", "core.sshCommand=false", "-c", "fetch.recurseSubmodules=false",
    ]

    /// The most git may print for one question. Answers are a few lines or file lists; more than this fails closed.
    static let maxOutput = 16 << 20

    /// Runs git, or answers nil without running anything when developer tools aren't installed (`toolsInstalled`).
    /// nil too when git doesn't finish in `timeout` seconds or prints more than `maxOutput` bytes.
    static func run(_ arguments: [String], cwd: URL, timeout: TimeInterval = 5, input: Data? = nil,
                    config: [(key: String, value: String)] = [], maxOutput: Int = maxOutput,
                    toolsInstalled: Bool = isInstalled) -> Result? {
        guard toolsInstalled else { return nil }
        var environment = ["GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C",
                           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                           // Never fetch: no lazy fetch of missing objects, and no transport allowed at all.
                           "GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": "", "GIT_PROTOCOL_FROM_USER": "0"]
        if let home = ProcessInfo.processInfo.environment["HOME"] { environment["HOME"] = home }
        if !config.isEmpty {
            environment["GIT_CONFIG_COUNT"] = String(config.count)
            for (index, entry) in config.enumerated() {
                environment["GIT_CONFIG_KEY_\(index)"] = entry.key
                environment["GIT_CONFIG_VALUE_\(index)"] = entry.value
            }
        }
        guard case .success(let output) = ProcessRunner.run(executable: gitPath, arguments: fixedArguments + arguments,
                                                            environment: environment, cwd: cwd, input: input,
                                                            timeout: timeout, maxOutput: maxOutput) else { return nil }
        return Result(status: output.status, output: output.data)
    }
}
