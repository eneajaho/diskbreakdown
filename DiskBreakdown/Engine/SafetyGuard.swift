import Foundation

/// Decides whether an item may be moved to the Trash. Every removal goes through `check`.
///
/// Rules:
/// 1. The item must be strictly inside an allowed root (never the root itself).
/// 2. The comparison uses real paths (symbolic links in parent folders resolved), so a link
///    cannot smuggle an outside path in. A link that is itself the item is trashed as a link.
/// 3. Protected folders (the home folder, its standard top-level folders, system locations)
///    can never be removed, whatever the root says, and neither can a folder that contains one.
///    Names are compared with Unicode case folding, as the Mac's disk does (so "ſ" counts as "s").
/// 4. The whole disk allows nothing. An allowed root reached through a link counts only when it leads to an
///    ordinary folder inside the home folder or on another disk, never onto or into personal or system folders.
struct SafetyGuard: Sendable {
    enum Refusal: Error, Equatable, CustomStringConvertible {
        case outsideAllowedFolders(String)
        case protectedLocation(String)
        case isAllowedRootItself(String)
        case doesNotExist(String)

        var description: String {
            switch self {
            case .outsideAllowedFolders(let p): "\(p) is outside the folders DiskBreakdown may clean."
            case .protectedLocation(let p): "\(p) is a protected folder."
            case .isAllowedRootItself(let p): "\(p) is a whole cleanup location; DiskBreakdown only removes items inside it."
            case .doesNotExist(let p): "\(p) no longer exists."
            }
        }
    }

    let home: URL

    init(home: URL = URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory)) {
        self.home = home
    }

    /// Never removable, even when inside an allowed root.
    var protectedPaths: Set<String> {
        let top = ["", "Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures", "Public",
                   "Applications", "Library/Mobile Documents", "Library/CloudStorage", ".ssh", ".gnupg",
                   "Library/Application Support", "Library/Application Support/MobileSync",
                   "Library/Application Support/MobileSync/Backup", "Library/Containers", "Library/Group Containers"]
        var set = Set(top.map { Self.realPath(home.appending(path: $0)) })
        for system in ["/", "/System", "/Library", "/Applications", "/Users", "/private", "/usr", "/bin", "/sbin",
                       "/etc", "/var", "/Volumes", "/opt"] {
            set.insert(Self.realPath(URL(filePath: system)))
        }
        return set
    }

    /// Never removable, and nothing inside them either.
    var protectedSubtrees: [String] {
        let relative = [
            "Library/Mobile Documents", "Library/CloudStorage", "Library/Keychains", "Library/Mail", "Library/Messages",
            "Library/Safari", "Library/Cookies", "Library/Accounts", "Library/Calendars", "Library/Reminders",
            "Library/Preferences", "Library/LaunchAgents", "Library/Group Containers", "Library/org.swift.swiftpm",
            "Library/Application Support/AddressBook", "Library/Application Support/com.apple.TCC",
            "Library/Application Support/1Password", "Library/Application Support/Bitwarden",
            "Music/Music", ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".config/gcloud",
            ".cargo/bin", "go/bin", ".local/bin", ".bun/bin", ".deno/bin",
        ]
        return relative.map { Self.realPath(home.appending(path: $0)) }
            + ["/System", "/usr", "/bin", "/sbin", "/private/var/vm", "/private/var/db", "/Library"].map { Self.realPath(URL(filePath: $0)) }
    }

    /// Returns the real path of `item` when it may be trashed, otherwise throws why not.
    @discardableResult
    func check(_ item: URL, allowedRoots: [URL]) throws(Refusal) -> String {
        let display = item.path(percentEncoded: false)
        var isDir: ObjCBool = false
        // fileExists follows links; a dangling link still has lstat info, so check that too.
        var info = stat()
        guard FileManager.default.fileExists(atPath: item.path, isDirectory: &isDir)
                || lstat(item.path, &info) == 0 else { throw .doesNotExist(display) }

        // Resolve the parent, keep the last component as is (so a link item stays a link).
        let parent = Self.realPath(item.deletingLastPathComponent())
        let real = (parent as NSString).appendingPathComponent(item.lastPathComponent)
        if item.lastPathComponent == ".." || item.lastPathComponent == "." { throw .outsideAllowedFolders(display) }

        // The Mac's disk ignores case, so "COM.APPLE.TCC", ".GIT" or "1Paſſword" must not slip past the lists.
        let lower = Self.fold(real)
        let paths = Set(protectedPaths.map(Self.fold))
        let subtrees = protectedSubtrees.map(Self.fold)
        if paths.contains(lower) { throw .protectedLocation(display) }
        if subtrees.contains(where: { lower == $0 || lower.hasPrefix($0 + "/") }) { throw .protectedLocation(display) }
        let components = lower.split(separator: "/")
        if components.contains(where: { [".git", ".hg", ".svn", ".jj"].contains($0) || $0.hasSuffix(".photoslibrary") }) {
            throw .protectedLocation(display)
        }
        // Inside Apple's app containers only Mail's opened-attachment copies may go.
        let containers = Self.fold(Self.realPath(home.appending(path: "Library/Containers"))) + "/com.apple."
        let mailDownloads = Self.fold(Self.realPath(home.appending(path: "Library/Containers/com.apple.mail/Data/Library/Mail Downloads"))) + "/"
        if lower.hasPrefix(containers), !lower.hasPrefix(mailDownloads) { throw .protectedLocation(display) }
        // Device backups go whole, never file by file.
        let backups = Self.fold(Self.realPath(home.appending(path: "Library/Application Support/MobileSync/Backup"))) + "/"
        if lower.hasPrefix(backups), lower.dropFirst(backups.count).contains("/") { throw .protectedLocation(display) }
        // A folder that holds a protected one is as protected as what it holds.
        if paths.contains(where: { $0.hasPrefix(lower + "/") }) || subtrees.contains(where: { $0.hasPrefix(lower + "/") }) {
            throw .protectedLocation(display)
        }

        let roots = allowedRoots.compactMap { root -> String? in
            let resolved = Self.realPath(root)
            // The whole disk is never a cleanup location.
            if resolved == "/" { return nil }
            if Self.isLinked(root), !linkedRootIsOrdinary(resolved) { return nil }
            return Self.fold(resolved)
        }
        if roots.contains(lower) { throw .isAllowedRootItself(display) }
        guard roots.contains(where: { lower.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }) else {
            throw .outsideAllowedFolders(display)
        }
        return real
    }

    /// Folders a cleanup location must never lead onto, into or above when it is reached through a link.
    private var personalFolders: [String] {
        ["Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Public", "Applications",
         "Library/Application Support", "Library/Containers", "Library/Group Containers", "Library/Mobile Documents",
         "Library/CloudStorage", "Library/Mail", "Library/Messages", "Library/Keychains", "Library/Preferences",
         ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".config"]
            .map { Self.fold(Self.realPath(home.appending(path: $0))) }
    }

    /// A cache folder moved elsewhere and replaced by a link (DerivedData on an external disk, say) still works.
    /// A link that leads onto, into or above a personal folder, into system folders, another user's home or a
    /// whole disk allows nothing: a crafted link must not turn ~/Documents/Taxes into a "cache".
    private func linkedRootIsOrdinary(_ resolved: String) -> Bool {
        let target = Self.fold(resolved)
        let home = Self.fold(Self.realPath(home))
        if target.hasPrefix(home + "/") {
            return !personalFolders.contains { target == $0 || target.hasPrefix($0 + "/") || $0.hasPrefix(target + "/") }
        }
        // Another disk: only a folder inside it, never the disk itself, and never a home folder or system
        // folder on it (a backup disk holds other copies of Documents).
        let parts = target.split(separator: "/")
        let systemTop: Set<Substring> = ["users", "system", "library", "applications", "private", "backups.backupdb"]
        return parts.count >= 3 && parts[0] == "volumes" && !systemTop.contains(parts[2])
            && !parts.contains { $0.hasSuffix(".backup") || $0.hasSuffix(".sparsebundle") }
    }


    /// Unicode case folding, as APFS compares names: "COM.APPLE.TCC", ".GIT" and "1Paſſword" fold to the
    /// same text as "com.apple.tcc", ".git" and "1password".
    /// A fixed locale, so a Turkish or Lithuanian Mac folds "I" and "i" the same way the disk does.
    static func fold(_ path: String) -> String { path.folding(options: .caseInsensitive, locale: posix) }
    static let posix = Locale(identifier: "en_US_POSIX")

    /// The path as written (standardized, no links resolved), spelled the way `realPath` spells /private.
    static func literalPath(_ url: URL) -> String {
        var path = url.standardizedFileURL.path(percentEncoded: false)
        if path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        for prefix in ["/private/var/", "/private/tmp/", "/private/etc/"] where path.hasPrefix(prefix) {
            path.removeFirst("/private".count)
        }
        return path
    }

    /// A link may spell a folder through the data volume (/System/Volumes/Data/Users/…). When the usual
    /// spelling is the very same folder (same disk and inode), use it, so the lists and roots match.
    private static func withoutDataVolume(_ path: String) -> String {
        guard let range = path.range(of: "/System/Volumes/Data/", options: [.anchored, .caseInsensitive]) else { return path }
        var plain = "/" + path[range.upperBound...]
        var a = stat(), b = stat()
        guard stat(path, &a) == 0, stat(plain, &b) == 0, a.st_dev == b.st_dev, a.st_ino == b.st_ino else { return path }
        for prefix in ["/private/var/", "/private/tmp/", "/private/etc/"] where plain.hasPrefix(prefix) {
            plain.removeFirst("/private".count)
        }
        return plain
    }

    /// True when reaching `url` goes through a symbolic link somewhere along its path, the item itself included.
    /// Walks the path one folder at a time, so a link above a part that doesn't exist yet still counts. The
    /// system's own /var, /tmp and /etc links don't.
    static func isLinked(_ url: URL) -> Bool {
        var path = ""
        for component in url.standardizedFileURL.path(percentEncoded: false).split(separator: "/") {
            path += "/" + component
            var info = stat()
            guard lstat(path, &info) == 0 else { return false }
            if info.st_mode & S_IFMT == S_IFLNK, !["/var", "/tmp", "/etc"].contains(path) { return true }
        }
        return false
    }

    /// The path with every link resolved. The part that exists is resolved by the system and any part that
    /// doesn't exist yet is added back as written, so a linked folder above a missing file still resolves.
    static func realPath(_ url: URL) -> String {
        var existing = url.standardizedFileURL
        var missing: [String] = []
        var info = stat()
        while stat(existing.path(percentEncoded: false), &info) != 0 {
            let parent = existing.deletingLastPathComponent()
            if parent.path == existing.path { break }
            missing.insert(existing.lastPathComponent, at: 0)
            existing = parent
        }
        var resolved = withoutDataVolume(existing.resolvingSymlinksInPath().path(percentEncoded: false))
        if resolved.count > 1 && resolved.hasSuffix("/") { resolved.removeLast() }
        for name in missing { resolved = (resolved as NSString).appendingPathComponent(name) }
        return resolved
    }
}
