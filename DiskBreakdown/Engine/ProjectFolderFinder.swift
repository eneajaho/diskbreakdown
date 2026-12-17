import Foundation
import Synchronization

/// A regenerable folder found inside a project.
struct ProjectFolder: Identifiable, Sendable, Equatable, Hashable {
    var id: URL { item.url }
    let item: SizedItem
    let rule: ProjectFolderRule
    let git: GitInspector.Status
    /// Changed in the last 10 minutes: a build or install may be running.
    let recentlyChanged: Bool

    var safety: Safety {
        switch git {
        case .ignoredAndUntracked: rule.safety
        case .notInRepository, .untrackedNotIgnored: rule.safetyWithoutGit
        // In a repository git couldn't answer for, nothing is known, so nothing may be called safe.
        case .unanswered, .tracked: .review
        }
    }
    /// Preselected only when safe and not being written right now.
    /// Never when it is reached through a link: the user decides, and the confirmation list shows where it really is.
    var preselect: Bool { safety == .safe && !recentlyChanged && !SafetyGuard.isLinked(item.url) }

    static func == (a: ProjectFolder, b: ProjectFolder) -> Bool { a.item == b.item && a.git == b.git }
    func hash(into hasher: inout Hasher) { hasher.combine(item.url) }
}

enum ProjectFolderFinder {
    /// Searches `roots` (up to `maxDepth` levels) for folders matching `ProjectFolderRule.rules`, measures them,
    /// and drops anything git tracks. Largest first. `home` is where a dotfiles repository would live;
    /// `toolsInstalled` says whether git may run at all (tests pass false to act as a Mac without developer tools).
    static func find(under roots: [URL], maxDepth: Int = 8, cache: DirSizeCache? = nil,
                     home: URL = URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory),
                     toolsInstalled: Bool = GitInspector.isInstalled) async -> [ProjectFolder] {
        let matches = await Task.detached(priority: .utility) { () -> [(URL, ProjectFolderRule)] in
            var found: [(URL, ProjectFolderRule)] = []
            for root in roots { walk(root, depth: 0, maxDepth: maxDepth, into: &found) }
            // Search folders may overlap (one inside another, or a link to one), so a folder can turn up twice.
            var seen = Set<String>()
            return found.filter { seen.insert(SafetyGuard.realPath($0.0)).inserted }
        }.value

        // Git status per repository in one batch (two git calls per repository, not per folder).
        let statuses = await Task.detached(priority: .utility) { () -> [URL: GitInspector.Status] in
            // The repository is looked up where the folder really is (links resolved), all the way up.
            var byRepo: [URL: [(url: URL, real: URL)]] = [:]
            var outside: [URL: GitInspector.Status] = [:]
            for (url, _) in matches {
                let real = URL(filePath: SafetyGuard.realPath(url), directoryHint: .isDirectory)
                if let repo = GitInspector.repositoryRoot(for: real.deletingLastPathComponent()) {
                    byRepo[repo, default: []].append((url, real))
                } else {
                    outside[url] = .notInRepository
                }
            }
            let repos = Array(byRepo)
            let all = Mutex(outside)
            DispatchQueue.concurrentPerform(iterations: repos.count) { i in
                let (repo, folders) = repos[i]
                let found = GitInspector.statuses(of: folders.map(\.real), repoRoot: repo, toolsInstalled: toolsInstalled)
                let mapped = folders.map { ($0.url, judged(found[$0.real] ?? .unanswered, repo: repo, home: home)) }
                all.withLock { $0.merge(mapped) { $1 } }
            }
            return all.withLock { $0 }
        }.value

        return await withTaskGroup(of: ProjectFolder?.self) { group in
            for (url, rule) in matches {
                // A match without an answer is treated as unknown, never as "not in a repository".
                let git = statuses[url] ?? .unanswered
                if git == .tracked { continue }
                group.addTask(priority: .utility) {
                    // Measured off Swift's shared threads (`walkAsync` with its limiter): a blocking walk per match
                    // here starved the thread pool and hung on big searches.
                    let size = await SizeScanner.measure(url, cache: cache)
                    let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    return ProjectFolder(item: SizedItem(url: url, bytes: size.bytes, isDirectory: true,
                                                         modified: modified, freeable: size.freeable),
                                         rule: rule, git: git,
                                         recentlyChanged: modified.map { Date.now.timeIntervalSince($0) < 600 } ?? false)
                }
            }
            var folders: [ProjectFolder] = []
            for await folder in group { if let folder, folder.item.bytes > 0 { folders.append(folder) } }
            return folders.sorted { $0.item.bytes > $1.item.bytes }
        }
    }

    /// Checks one candidate again right before it goes to the Trash (the scan may be minutes old).
    static func revalidate(_ folder: ProjectFolder, scanRoots: [URL],
                           home: URL = URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory),
                           toolsInstalled: Bool = GitInspector.isInstalled) -> Bool {
        // The project folder: one level up for "node_modules", two for "Carthage/Build".
        let levels = folder.rule.name.split(separator: "/").count
        let parent = (0..<levels).reduce(folder.item.url) { url, _ in url.deletingLastPathComponent() }
        let parentPath = parent.standardizedFileURL.path
        guard scanRoots.contains(where: { root in
                  let rootPath = root.standardizedFileURL.path
                  return parentPath == rootPath || parentPath.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/")
              }),
              matchedRule(for: folder.item.url, parent: parent) == folder.rule,
              let fresh = evaluate(folder.item.url, rule: folder.rule, home: home, toolsInstalled: toolsInstalled,
                                   measure: false) else { return false }
        return fresh.git != .tracked && fresh.safety == folder.safety
    }

    /// A repository somewhere inside (a library checked out into vendor/, a package being worked on) may hold
    /// work that exists nowhere else, so such a folder is never moved. Looks a few levels down, at most
    /// `limit` folders, and says yes when it can't finish: better to keep a folder than to guess.
    static func containsNestedRepository(_ folder: URL, depth: Int = 2, limit: Int = 100_000) -> Bool {
        let markers: Set<String> = [".git", ".hg", ".svn", ".jj"]
        var queue: [(URL, Int)] = [(folder, 0)]
        var seen = 0
        while let (current, level) = queue.popLast() {
            // A folder it can't read could hide a repository: keep the whole thing.
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: current.path) else { return true }
            for name in names {
                if markers.contains(SafetyGuard.fold(name)) { return true }
                guard level < depth else { continue }
                let child = current.appending(path: name, directoryHint: .isDirectory)
                var info = stat()
                guard lstat(child.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
                seen += 1
                if seen > limit { return true }
                queue.append((child, level + 1))
            }
        }
        return false
    }

    // MARK: Walking

    private static func walk(_ folder: URL, depth: Int, maxDepth: Int, into found: inout [(URL, ProjectFolderRule)]) {
        guard depth <= maxDepth, !Task.isCancelled else { return }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []) else { return }
        for entry in entries where isRealDirectory(entry) {
            let name = entry.lastPathComponent
            var matched = false
            if !ProjectFolderRule.neverRegenerable.contains(name) {
                if let rule = matchedRule(for: entry, parent: folder) {
                    found.append((entry, rule))
                    matched = true
                } else {
                    // Sub-path rules ("Carthage/Build", ".angular/cache") rooted at this entry.
                    for subRule in subPathRules where NamePattern.matches(name, subRule.firstComponent) {
                        let candidate = folder.appending(path: subRule.name, directoryHint: .isDirectory)
                        if let rule = matchedRule(for: candidate, parent: folder), !found.contains(where: { $0.0 == candidate }) {
                            found.append((candidate, rule))
                        }
                    }
                }
            }
            if matched || ProjectFolderRule.doNotDescend.contains(name) { continue }
            walk(entry, depth: depth + 1, maxDepth: maxDepth, into: &found)
        }
    }

    private static let subPathRules = ProjectFolderRule.rules.filter { $0.name.contains("/") }
    private static let exactNames = Set(ProjectFolderRule.rules.map(\.name).filter { !$0.contains("/") && !$0.contains("*") })
    private static let globNames = Set(ProjectFolderRule.rules.map(\.name).filter { !$0.contains("/") && $0.contains("*") })

    /// The first rule whose name, marker and signature all match `candidate`.
    /// For sub-path rules (e.g. "Carthage/Build"), markers are looked up in the project folder (`parent`).
    static func matchedRule(for candidate: URL, parent: URL) -> ProjectFolderRule? {
        let name = candidate.lastPathComponent
        // Most folders ("src", "app") can't match any rule: say so before touching the disk.
        let isSubPath = subPathRules.contains { candidate.standardizedFileURL.path == parent.appending(path: $0.name).standardizedFileURL.path }
        guard isSubPath || exactNames.contains(name) || globNames.contains(where: { NamePattern.matches(name, $0) }) else { return nil }
        guard isRealDirectory(candidate), !ProjectFolderRule.neverRegenerable.contains(name),
              !containsRepository(candidate) else { return nil }
        let parentNames = Set((try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? [])
        for rule in ProjectFolderRule.rules {
            let expected = parent.appending(path: rule.name).standardizedFileURL.path
            let isSubPath = rule.name.contains("/")
            if isSubPath {
                guard candidate.standardizedFileURL.path == expected else { continue }
            } else {
                guard NamePattern.matches(name, rule.name), candidate.deletingLastPathComponent().standardizedFileURL.path
                        == parent.standardizedFileURL.path else { continue }
            }
            guard rule.markers.isEmpty || rule.markers.contains(where: { marker(marker: $0, in: parent, names: parentNames) }) else { continue }
            guard rule.inside.isEmpty || hasSignature(rule.inside, in: candidate) else { continue }
            return rule
        }
        return nil
    }

    private static func evaluate(_ url: URL, rule: ProjectFolderRule, home: URL, toolsInstalled: Bool,
                                 measure: Bool = true) -> ProjectFolder? {
        // Links in parent folders are resolved first: the repository is where the folder really is.
        let real = URL(filePath: SafetyGuard.realPath(url), directoryHint: .isDirectory)
        var git = GitInspector.Status.notInRepository
        if let repo = GitInspector.repositoryRoot(for: real.deletingLastPathComponent()) {
            git = judged(GitInspector.status(of: real, repoRoot: repo, toolsInstalled: toolsInstalled), repo: repo, home: home)
        }
        if git == .tracked { return nil }
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        let modified = values?.contentModificationDate
        let recent = modified.map { Date.now.timeIntervalSince($0) < 600 } ?? false
        let size = measure ? SizeScanner.measureSync(url) : Measurement(bytes: 1)
        return ProjectFolder(item: SizedItem(url: url, bytes: size.bytes, isDirectory: true, modified: modified,
                                             freeable: size.freeable),
                             rule: rule, git: git, recentlyChanged: recent)
    }

    /// A dotfiles repository at the home folder (`git init` in ~ with a `.gitignore` of `*`) calls everything
    /// ignored, which says nothing about a project: there, "ignored" counts as not being in git. What it tracks
    /// stays tracked, and a question it couldn't answer stays unanswered.
    static func judged(_ status: GitInspector.Status, repo: URL, home: URL) -> GitInspector.Status {
        guard status == .ignoredAndUntracked, SafetyGuard.realPath(repo) == SafetyGuard.realPath(home) else { return status }
        return .notInRepository
    }

    // MARK: Checks

    private static func marker(marker: String, in parent: URL, names: Set<String>) -> Bool {
        if marker.hasSuffix("/") {
            return isRealDirectory(parent.appending(path: String(marker.dropLast()), directoryHint: .isDirectory))
        }
        if marker.contains("/") { return FileManager.default.fileExists(atPath: parent.appending(path: marker).path) }
        if marker.contains("*") { return names.contains { NamePattern.matches($0, marker) } }
        return names.contains(marker)
    }

    private static func hasSignature(_ patterns: [String], in folder: URL) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for pattern in patterns {
            if pattern == "CACHEDIR.TAG" {
                if isValidCacheDirTag(folder.appending(path: pattern)) { return true }
                continue
            }
            if names.contains(where: { NamePattern.matches($0, pattern) }) { return true }
        }
        return false
    }

    /// A regular file whose first 43 bytes are the CACHEDIR.TAG signature (bford.info/cachedir).
    static func isValidCacheDirTag(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 43)) ?? Data()
        return String(decoding: data, as: UTF8.self) == "Signature: 8a477f597d28d172789f06886806bc55"
    }

    private static func containsRepository(_ folder: URL) -> Bool {
        [".git", ".hg", ".svn", ".jj"].contains { FileManager.default.fileExists(atPath: folder.appending(path: $0).path) }
    }

    private static func isRealDirectory(_ url: URL) -> Bool {
        guard let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return v.isDirectory == true && v.isSymbolicLink != true
    }
}
