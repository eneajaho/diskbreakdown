import Foundation
import Synchronization

/// A regenerable folder found inside a project.
struct ProjectFolder: Identifiable, Sendable, Equatable, Hashable {
    var id: URL { item.url }
    let item: SizedItem
    let rule: ProjectFolderRule
    let git: GitInspector.Status
    /// Something inside changed in the last 10 minutes: a build or install may be running.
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
        // What git tracks is never listed, so it isn't searched for repositories either.
        let untracked = matches.filter { statuses[$0.0] != .tracked }

        // A repository anywhere inside (a library checked out into vendor/, a package being worked on) means
        // the folder is never moved, so it isn't listed either: the list never offers what the last step refuses.
        // Each search walks a whole folder, so they share the walk limiter and stop when the search is cancelled.
        let nested = await withTaskGroup(of: URL?.self) { group in
            for (url, _) in untracked {
                group.addTask(priority: .utility) {
                    await BulkWalker.limited { stop in
                        containsNestedRepository(url, isCancelled: { stop.isSet }) ? url : nil
                    }
                }
            }
            var found = Set<URL>()
            for await url in group { if let url { found.insert(url) } }
            return found
        }
        guard !Task.isCancelled else { return [] }

        return await withTaskGroup(of: ProjectFolder?.self) { group in
            for (url, rule) in untracked {
                // A match without an answer is treated as unknown, never as "not in a repository".
                let git = statuses[url] ?? .unanswered
                if nested.contains(url) { continue }
                group.addTask(priority: .utility) {
                    // Measured off Swift's shared threads (`walkAsync` with its limiter): a blocking walk per match
                    // here starved the thread pool and hung on big searches.
                    let size = await SizeScanner.measure(url, cache: cache)
                    let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    // The newest change anywhere inside, not the folder's own date: a build writes deep down
                    // (target/debug/deps) without touching the top folder.
                    let item = SizedItem(url: url, bytes: size.bytes, isDirectory: true, modified: modified,
                                         newest: size.newest, freeable: size.freeable)
                    return ProjectFolder(item: item, rule: rule, git: git, recentlyChanged: isRecent(item.lastChanged))
                }
            }
            var folders: [ProjectFolder] = []
            for await folder in group { if let folder, folder.item.bytes > 0 { folders.append(folder) } }
            return folders.sorted { $0.item.bytes > $1.item.bytes }
        }
    }

    /// Written to in the last 10 minutes.
    static func isRecent(_ date: Date?) -> Bool { date.map { Date.now.timeIntervalSince($0) < 600 } ?? false }

    /// Checks one candidate again right before it goes to the Trash (the scan may be minutes old). Blocks while
    /// it walks the folder: call it off the main thread.
    static func revalidate(_ folder: ProjectFolder, scanRoots: [URL],
                           home: URL = URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory),
                           toolsInstalled: Bool = GitInspector.isInstalled) -> Bool {
        // Never anything inside an app or another package (an Electron app ships its own node_modules).
        guard !isInsidePackage(folder.item.url) else { return false }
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
        guard fresh.git != .tracked, fresh.safety == folder.safety else { return false }
        // Written to since the search: a build or install may be running right now.
        if let seen = folder.item.lastChanged {
            let modified = (try? folder.item.url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            let now = SizedItem(url: folder.item.url, bytes: 0, isDirectory: true, modified: modified,
                                newest: SizeScanner.measureSync(folder.item.url, measureFreeable: false).newest)
            if let changed = now.lastChanged, changed > seen { return false }
        }
        return true
    }

    /// Bundles and document packages (an app's own files, a library, a project package) are never searched and
    /// never moved from: removing a folder inside one breaks it. The same rule as the last check
    /// (`SafetyGuard.isPackage`), so nothing is listed that the last check refuses as part of a package.
    static func isPackage(_ url: URL) -> Bool {
        SafetyGuard.isPackage(url.standardizedFileURL.path(percentEncoded: false))
    }

    /// The folder is a package or sits inside one, at any level.
    static func isInsidePackage(_ url: URL) -> Bool {
        var current = URL(filePath: SafetyGuard.realPath(url), directoryHint: .isDirectory)
        while current.path(percentEncoded: false) != "/" {
            if isPackage(current) { return true }
            let parent = current.deletingLastPathComponent()
            if parent.path(percentEncoded: false) == current.path(percentEncoded: false) { break }
            current = parent
        }
        return false
    }

    /// A repository somewhere inside (a library checked out into vendor/, a package being worked on) may hold
    /// work that exists nowhere else, so such a folder is never moved. Looks all the way down, through at most
    /// `limit` folders, and says yes when it can't finish or can't read a folder: better to keep a folder than
    /// to guess. The checkouts SwiftPM and Xcode manage themselves (`.build/checkouts/<package>`,
    /// `SourcePackages/checkouts/<package>`) are git clones of published packages that the tool replaces at will,
    /// so their `.git` doesn't count and they aren't searched. Links are never followed (a link to another
    /// repository is not inside, and a link loop can't trap the walk). A cancelled search also says yes.
    static func containsNestedRepository(_ folder: URL, limit: Int = 1_000_000,
                                         isCancelled: () -> Bool = { false }) -> Bool {
        let markers: Set<String> = [".git", ".hg", ".svn", ".jj"]
        var queue = [folder.standardizedFileURL.path(percentEncoded: false)]
        if queue[0].count > 1, queue[0].hasSuffix("/") { queue[0].removeLast() }
        var seen = 0
        while let current = queue.popLast() {
            if isCancelled() { return true }
            if isToolManagedCheckout(current) { continue }
            // A folder it can't read could hide a repository: keep the whole thing.
            guard let dir = opendir(current) else { return true }
            defer { closedir(dir) }
            while let entry = readdir(dir) {
                let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                    String(decoding: raw.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
                }
                if name == "." || name == ".." { continue }
                // Only a short dot name can be a marker; folding every name would slow a big node_modules down.
                if name.hasPrefix("."), name.utf8.count <= 16, markers.contains(SafetyGuard.fold(name)) { return true }
                let child = current + "/" + name
                var isDirectory = entry.pointee.d_type == DT_DIR
                if entry.pointee.d_type == DT_UNKNOWN {
                    var info = stat()
                    isDirectory = lstat(child, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
                }
                guard isDirectory else { continue }
                seen += 1
                if seen > limit { return true }
                queue.append(child)
            }
        }
        return false
    }

    /// `<…>/.build/checkouts/<package>` or `<…>/SourcePackages/checkouts/<package>`, compared folded.
    static func isToolManagedCheckout(_ path: String) -> Bool {
        let parts = SafetyGuard.components(path).suffix(3).map(SafetyGuard.fold)
        return parts.count == 3 && parts[1] == "checkouts" && [".build", "sourcepackages"].contains(parts[0])
    }

    // MARK: Walking

    private static func walk(_ folder: URL, depth: Int, maxDepth: Int, into found: inout [(URL, ProjectFolderRule)]) {
        guard depth <= maxDepth, !Task.isCancelled else { return }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey], options: []) else { return }
        // Apps and other packages are never searched: what is inside belongs to them.
        for entry in entries where isRealDirectory(entry) && !isPackage(entry) {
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
            let found = { (m: String) in marker(marker: m, in: parent, names: parentNames) }
            guard rule.markers.isEmpty || (rule.allMarkers ? rule.markers.allSatisfy(found) : rule.markers.contains(where: found)) else { continue }
            guard rule.inside.isEmpty || hasSignature(rule.inside, in: candidate) else { continue }
            return rule
        }
        return nil
    }

    /// Names a rule can end in: the exact names and the last part of each sub-path rule ("cache" of ".angular/cache").
    private static let lastNames = exactNames.union(subPathRules.compactMap { $0.name.split(separator: "/").last.map(String.init) })

    /// A project's regenerable folder (build output, dependencies, caches) by the same rules the Project build folders
    /// page uses: the name, the project's marker file beside it, and what is inside, so a `build` folder of photos
    /// with no project around it is an ordinary folder. Git is not asked, and the folder is not measured. Answers from
    /// the name alone for almost every folder (no disk access), so a walk can ask about each one it meets.
    static func isBuildFolder(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        guard lastNames.contains(name) || globNames.contains(where: { NamePattern.matches(name, $0) }) else { return false }
        let url = URL(filePath: path, directoryHint: .isDirectory)
        if matchedRule(for: url, parent: url.deletingLastPathComponent()) != nil { return true }
        // "tmp/cache" next to config/application.rb: the markers sit beside the first part of the rule's path.
        for rule in subPathRules where path.hasSuffix("/" + rule.name) {
            let parent = (0..<rule.name.split(separator: "/").count).reduce(url) { folder, _ in folder.deletingLastPathComponent() }
            if matchedRule(for: url, parent: parent) != nil { return true }
        }
        return false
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
        let recent = isRecent(modified)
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
            // A folder spelled exactly so (Unity writes "Assets" and "ProjectSettings"): the disk would also
            // find "assets", which a website or app has for its images.
            let folderName = String(marker.dropLast())
            return names.contains(folderName) && isRealDirectory(parent.appending(path: folderName, directoryHint: .isDirectory))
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
