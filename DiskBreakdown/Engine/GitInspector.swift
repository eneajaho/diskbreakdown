import Foundation

/// Asks git about folders: tracked or ignored, and a worktree's branch and uncommitted work. Hardened, because
/// a repository's own config could otherwise make git run a program: fixed /usr/bin/git, fixed arguments, no
/// shell, literal pathspecs for ls-files (check-ignore takes plain paths), fsmonitor, hooks, submodule recursion and external diff off, every filter driver
/// blanked before `git status` reads file contents, no fetching from remotes (lazy fetch, every transport), no optional
/// locks, no prompts, a timeout, NUL-separated output.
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
        guard toolsInstalled, FileManager.default.isExecutableFile(atPath: gitPath) else { return .unanswered }
        let root = repoRoot.standardizedFileURL.path
        let path = folder.standardizedFileURL.path
        guard path.hasPrefix(root + "/") else { return .unanswered }
        let relative = String(path.dropFirst(root.count + 1))

        guard let tracked = run(["--literal-pathspecs", "ls-files", "-z", "--", relative], cwd: repoRoot,
                                toolsInstalled: toolsInstalled) else { return .unanswered }
        if tracked.status != 0 { return .unanswered }
        if !tracked.output.isEmpty { return .tracked }

        guard let ignored = run(["check-ignore", "-q", "--", relative + "/"], cwd: repoRoot,
                                toolsInstalled: toolsInstalled) else { return .unanswered }
        switch ignored.status {
        case 0: return .ignoredAndUntracked
        case 1: return .untrackedNotIgnored
        default: return .unanswered
        }
    }

    /// The status of many folders of one repository with two git calls in total (a search finds hundreds of
    /// folders; two calls each took most of a minute). A folder git gives no answer for stays `.unanswered`.
    static func statuses(of folders: [URL], repoRoot: URL, toolsInstalled: Bool = isInstalled) -> [URL: Status] {
        var result = Dictionary(folders.map { ($0, Status.unanswered) }) { first, _ in first }
        guard toolsInstalled, FileManager.default.isExecutableFile(atPath: gitPath) else { return result }
        let root = repoRoot.standardizedFileURL.path
        var relative: [String: URL] = [:]
        for folder in folders {
            let path = folder.standardizedFileURL.path
            guard path.hasPrefix(root + "/") else { continue }
            relative[String(path.dropFirst(root.count + 1))] = folder
        }
        guard !relative.isEmpty else { return result }
        let paths = relative.keys.sorted()

        guard let tracked = run(["--literal-pathspecs", "ls-files", "-z", "--"] + paths, cwd: repoRoot, toolsInstalled: toolsInstalled),
              tracked.status == 0 else { return result }
        var trackedFolders = Set<String>()
        for file in tracked.output.split(separator: 0).map({ String(decoding: $0, as: UTF8.self) }) {
            // Walk up from each tracked file to find which searched folder holds it.
            var current = Substring(file)
            while let slash = current.lastIndex(of: "/") {
                current = current[..<slash]
                if relative[String(current)] != nil { trackedFolders.insert(String(current)) }
            }
            if relative[file] != nil { trackedFolders.insert(file) }
        }
        for path in trackedFolders { if let url = relative[path] { result[url] = .tracked } }

        let rest = paths.filter { !trackedFolders.contains($0) }
        let input = Data(rest.map { $0 + "/" }.joined(separator: "\0").utf8) + Data([0])
        guard !rest.isEmpty, let ignored = run(["check-ignore", "-z", "--stdin"], cwd: repoRoot, input: input,
                                               toolsInstalled: toolsInstalled),
              ignored.status == 0 || ignored.status == 1 else { return result }
        let ignoredPaths = Set(ignored.output.split(separator: 0).map {
            String(decoding: $0, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        })
        for path in rest {
            if let url = relative[path] { result[url] = ignoredPaths.contains(path) ? .ignoredAndUntracked : .untrackedNotIgnored }
        }
        return result
    }

    /// What would be lost by deleting a git worktree folder.
    struct WorktreeState: Sendable, Equatable {
        /// nil when HEAD is detached.
        var branch: String?
        /// Files changed but not committed (staged, unstaged, or new and not ignored).
        var changedFiles: Int
        /// HEAD is already in the main branch (main or master, local or on origin).
        var merged: Bool
        /// HEAD is on a remote branch.
        var pushed: Bool

        /// Deleting it would lose work that exists nowhere else.
        var losesWork: Bool { changedFiles > 0 || (!merged && !pushed) }

        var summary: String {
            var parts = [branch.map { "branch \($0)" } ?? "detached HEAD"]
            parts.append(merged ? "merged" : pushed ? "pushed, not merged" : "not merged or pushed")
            parts.append(changedFiles == 0 ? "nothing uncommitted"
                         : "\(changedFiles) uncommitted file\(changedFiles == 1 ? "" : "s")")
            return parts.joined(separator: " · ")
        }
    }

    /// The state of the worktree (or repository) checked out in `folder`, or nil when it isn't one or git can't say
    /// (also when developer tools aren't installed: the row then says git couldn't check it).
    static func worktreeState(_ folder: URL, toolsInstalled: Bool = isInstalled) -> WorktreeState? {
        guard toolsInstalled, FileManager.default.isExecutableFile(atPath: gitPath),
              FileManager.default.fileExists(atPath: folder.appending(path: ".git").path),
              let head = run(["rev-parse", "--abbrev-ref", "HEAD"], cwd: folder), head.status == 0,
              // No list of filter drivers, no status: git status must never run with a driver left on.
              let filters = filtersOff(in: folder),
              let status = run(["status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignore-submodules=all"],
                               cwd: folder, timeout: 10, config: filters),
              status.status == 0 else { return nil }
        let name = String(decoding: head.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        // Entries look like "XY path"; a rename adds its old path as an extra entry without the "XY " prefix.
        let changed = status.output.split(separator: 0).filter { $0.count > 3 && $0[$0.startIndex + 2] == UInt8(ascii: " ") }.count
        let merged = ["origin/main", "origin/master", "main", "master"].contains { ref in
            run(["merge-base", "--is-ancestor", "HEAD", ref], cwd: folder)?.status == 0
        }
        let remote = run(["branch", "-r", "--contains", "HEAD"], cwd: folder)
        let pushed = remote?.status == 0 && !(remote?.output.isEmpty ?? true)
        return WorktreeState(branch: name == "HEAD" ? nil : name, changedFiles: changed, merged: merged, pushed: pushed)
    }

    struct Result { let status: Int32; let output: Data }

    /// `git status` hashes files whose timestamps changed, and a filter driver from the repository's config
    /// (`filter.<name>.clean` / `.process`, wired up by `.gitattributes`) would run as a program then. Reading
    /// the config runs nothing, so list every driver and blank it for the call. Git skips a blank filter.
    /// The overrides go through the environment, where key and value stay apart even when a driver's name
    /// contains `=` (on a `-c` command line that would split in the wrong place).
    /// nil when git couldn't list them (timeout, error): the caller then skips `git status` altogether.
    static func filtersOff(in folder: URL) -> [(key: String, value: String)]? {
        // Exit 1 means no filter is configured; anything else but 0 is an error.
        guard let config = run(["config", "--name-only", "-z", "--get-regexp", "^filter\\."], cwd: folder),
              config.status == 0 || config.status == 1 else { return nil }
        let names = Set(config.output.split(separator: 0).compactMap { key -> String? in
            let text = String(decoding: key, as: UTF8.self)
            guard text.hasPrefix("filter."), let dot = text.lastIndex(of: "."), dot > text.index(text.startIndex, offsetBy: 6) else { return nil }
            return String(text[text.index(text.startIndex, offsetBy: 7)..<dot])
        })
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

    /// Runs git, or answers nil without running anything when developer tools aren't installed (`toolsInstalled`).
    static func run(_ arguments: [String], cwd: URL, timeout: TimeInterval = 5, input: Data? = nil,
                    config: [(key: String, value: String)] = [], toolsInstalled: Bool = isInstalled) -> Result? {
        guard toolsInstalled else { return nil }
        let process = Process()
        process.executableURL = URL(filePath: gitPath)
        process.arguments = fixedArguments + arguments
        process.currentDirectoryURL = cwd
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
        process.environment = environment
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        let inputPipe = input.map { _ in Pipe() }
        process.standardInput = inputPipe ?? FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return nil }
        if let input, let writer = inputPipe?.fileHandleForWriting {
            // Written from another thread so a big input can't block while git waits for us to read its output.
            DispatchQueue.global(qos: .utility).async {
                try? writer.write(contentsOf: input)
                try? writer.close()
            }
        }
        // Read on another thread, so the timeout below still fires when git hangs with its output open.
        let box = OutputBox()
        let reader = out.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            box.data = reader.readDataToEndOfFile()
            box.done.signal()
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + 1) == .timedOut { kill(process.processIdentifier, SIGKILL) }
            return nil
        }
        guard box.done.wait(timeout: .now() + 2) == .success else { return nil }
        return Result(status: process.terminationStatus, output: box.data)
    }
}

/// Hands git's output from the reading thread to the caller; `done` orders the write before the read.
private final class OutputBox: @unchecked Sendable {
    var data = Data()
    let done = DispatchSemaphore(value: 0)
}
