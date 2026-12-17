import Foundation
import Synchronization
import UniformTypeIdentifiers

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
/// 5. Nothing inside a package (an app, a library, a virtual machine, a document bundle) that lies inside the allowed
///    root: removing one file from it can break the whole package. The package itself may go as one item.
/// 6. Paths are compared by Unicode scalars after canonical decomposition, never by Swift `Character`s: Swift joins
///    "/" and a combining mark that follows it into one Character, which would hide a name such as ".ssh/\u{301}id".
struct SafetyGuard: Sendable {
    enum Refusal: Error, Equatable, CustomStringConvertible {
        case outsideAllowedFolders(String)
        case protectedLocation(String)
        case isAllowedRootItself(String)
        case doesNotExist(String)
        case insidePackage(String)

        var description: String {
            switch self {
            case .outsideAllowedFolders(let p): "\(p) is outside the folders DiskBreakdown may clean."
            case .protectedLocation(let p): "\(p) is a protected folder."
            case .isAllowedRootItself(let p): "\(p) is a whole cleanup location; DiskBreakdown only removes items inside it."
            case .doesNotExist(let p): "\(p) no longer exists."
            case .insidePackage(let p): "\(p) is inside an app, library or document package; removing part of it could break the whole package."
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
                   "Library/Application Support/MobileSync/Backup", "Library/Containers", "Library/Group Containers",
                   // The JetBrains caches folder and ~/Library/Caches hold IDE Local History (see `check`).
                   "Library/Caches", "Library/Caches/JetBrains"]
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
            // Virtual disks holding every container and volume, cloud-drive storage, and Docker's credentials.
            "Library/Containers/com.docker.docker/Data", "Library/Application Support/FileProvider",
            ".docker", ".orbstack", ".colima", ".lima",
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
        let paths = protectedPaths.map(Self.fold)
        let subtrees = protectedSubtrees.map(Self.fold)
        if paths.contains(where: { Self.same(lower, $0) }) { throw .protectedLocation(display) }
        if subtrees.contains(where: { Self.same(lower, $0) || Self.isInside(lower, $0) }) { throw .protectedLocation(display) }
        let components = Self.components(lower)
        if components.contains(where: { [".git", ".hg", ".svn", ".jj"].contains($0) || $0.hasSuffix(".photoslibrary") }) {
            throw .protectedLocation(display)
        }
        // JetBrains IDEs keep Local History (their own record of every edit) inside their cache folder: it never
        // goes, and neither does an IDE's folder that holds it.
        let jetbrains = Self.fold(Self.realPath(home.appending(path: "Library/Caches/JetBrains")))
        if Self.isInside(lower, jetbrains) {
            let inside = Self.components(lower).dropFirst(Self.components(jetbrains).count)
            if inside.count <= 1 || inside.contains("localhistory") { throw .protectedLocation(display) }
        }
        // Inside Apple's app containers only Mail's opened-attachment copies may go.
        let containers = Self.fold(Self.realPath(home.appending(path: "Library/Containers"))) + "/com.apple."
        let mailDownloads = Self.fold(Self.realPath(home.appending(path: "Library/Containers/com.apple.mail/Data/Library/Mail Downloads")))
        if Self.scalars(lower).starts(with: Self.scalars(containers)), !Self.isInside(lower, mailDownloads) {
            throw .protectedLocation(display)
        }
        // Device backups go whole, never file by file.
        let backups = Self.fold(Self.realPath(home.appending(path: "Library/Application Support/MobileSync/Backup")))
        if Self.isInside(lower, backups), Self.components(lower).count > Self.components(backups).count + 1 {
            throw .protectedLocation(display)
        }
        // A folder that holds a protected one is as protected as what it holds.
        if paths.contains(where: { Self.isInside($0, lower) }) || subtrees.contains(where: { Self.isInside($0, lower) }) {
            throw .protectedLocation(display)
        }

        let roots = allowedRoots.compactMap { root -> String? in
            let resolved = Self.realPath(root)
            // The whole disk is never a cleanup location.
            if resolved == "/" { return nil }
            if Self.isLinked(root), !linkedRootIsOrdinary(resolved) { return nil }
            return Self.fold(resolved)
        }
        if roots.contains(where: { Self.same(lower, $0) }) { throw .isAllowedRootItself(display) }
        guard let root = roots.first(where: { Self.isInside(lower, $0) }) else {
            throw .outsideAllowedFolders(display)
        }
        // Never a part of a package inside the allowed root (a file inside Talk.key, Windows.utm, Tool.app).
        var ancestor = (real as NSString).deletingLastPathComponent
        while ancestor.count > 1, Self.isInside(Self.fold(ancestor), root) {
            if Self.isPackage(ancestor) { throw .insidePackage(display) }
            ancestor = (ancestor as NSString).deletingLastPathComponent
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
        if Self.isInside(target, home) {
            return !personalFolders.contains { Self.same(target, $0) || Self.isInside(target, $0) || Self.isInside($0, target) }
        }
        // Another disk: only a folder inside it, never the disk itself, and never a home folder or system
        // folder on it (a backup disk holds other copies of Documents).
        let parts = Self.components(target)
        let systemTop: Set<String> = ["users", "system", "library", "applications", "private", "backups.backupdb"]
        return parts.count >= 3 && parts[0] == "volumes" && !systemTop.contains(parts[2])
            && !parts.contains { $0.hasSuffix(".backup") || $0.hasSuffix(".sparsebundle") }
    }


    /// Unicode case folding, as APFS compares names: "COM.APPLE.TCC", ".GIT" and "1Paſſword" fold to the
    /// same text as "com.apple.tcc", ".git" and "1password".
    /// A fixed locale, so a Turkish or Lithuanian Mac folds "I" and "i" the same way the disk does.
    static func fold(_ path: String) -> String { path.folding(options: .caseInsensitive, locale: posix) }
    static let posix = Locale(identifier: "en_US_POSIX")

    // MARK: Comparing paths

    /// The path's Unicode scalars after canonical decomposition, so "é" and "e\u{301}" compare equal (as on APFS)
    /// while a combining mark right after "/" stays a separate scalar instead of hiding the "/".
    static func scalars(_ path: String) -> [Unicode.Scalar] { Array(path.decomposedStringWithCanonicalMapping.unicodeScalars) }

    /// True when `path` is strictly inside `folder` (both already folded).
    static func isInside(_ path: String, _ folder: String) -> Bool {
        let base = scalars(folder)
        let prefix = base.last == "/" ? base : base + ["/"]
        let all = scalars(path)
        return all.count > prefix.count && all.starts(with: prefix)
    }

    /// True when both spell the same path, scalar by scalar after decomposition.
    static func same(_ a: String, _ b: String) -> Bool {
        var x = scalars(a), y = scalars(b)
        if x.count > 1, x.last == "/" { x.removeLast() }
        if y.count > 1, y.last == "/" { y.removeLast() }
        return x == y
    }

    /// The names along a path, split at every "/" scalar (never at Swift `Character`s).
    static func components(_ path: String) -> [String] {
        path.decomposedStringWithCanonicalMapping.unicodeScalars.split(separator: "/").map { String(String.UnicodeScalarView($0)) }
    }

    // MARK: Packages

    /// Folder endings that are packages even on a Mac without the app that registers them (Keynote, Scrivener, UTM…).
    /// A name counts only when something comes before the ending: a folder called just `.bundle` (Ruby's Bundler
    /// settings) or `.swiftpm` (SwiftPM's) is an ordinary folder. `ProjectFolderFinder` uses this list too.
    static let packageSuffixes = [".photoslibrary", ".photolibrary", ".musiclibrary", ".tvlibrary", ".imovielibrary",
                                  ".fcpbundle", ".logicx", ".band", ".app", ".framework", ".bundle", ".plugin", ".appex",
                                  ".xpc", ".xcarchive", ".xcodeproj", ".xcworkspace", ".playground", ".swiftpm",
                                  ".vmwarevm", ".pvm", ".utm", ".vbvm", ".sparsebundle", ".lrdata", ".key", ".pages",
                                  ".numbers", ".scriv", ".rtfd", ".kext", ".dsym", ".docarchive", ".pkg", ".mpkg"]

    /// Extensions macOS registers as package types that name ordinary folders far more often. `.dist` is an
    /// installer distribution file (a file, never a folder package), while `app.dist` and `foo.dist` are the
    /// output folders of build tools such as Nuitka.
    static let notPackageExtensions: Set<String> = ["dist"]

    private static let packageExtensions = Mutex<[String: Bool]>([:])

    /// True when a folder with this name is a package, judged by its name only (fast enough for a walk): one of
    /// `packageSuffixes` after at least one other character, or an extension macOS knows as a package type.
    /// Case is ignored. A name ending in `.app` counts here; `isPackage` also looks inside it.
    static func isPackageName(_ name: String) -> Bool {
        let folded = fold(name)
        if packageSuffixes.contains(where: { hasSuffix(folded, $0) }) { return true }
        guard let dot = folded.lastIndex(of: "."), dot != folded.startIndex else { return false }
        let ext = String(folded[folded.index(after: dot)...])
        guard !ext.isEmpty, ext.count <= 40, !ext.contains(" "), !notPackageExtensions.contains(ext) else { return false }
        if let known = packageExtensions.withLock({ $0[ext] }) { return known }
        let known = UTType(filenameExtension: ext, conformingTo: .package).map { !$0.isDynamic } ?? false
        packageExtensions.withLock { $0[ext] = known }
        return known
    }

    /// `name` (folded) ends with `suffix` and has something before it.
    private static func hasSuffix(_ name: String, _ suffix: String) -> Bool {
        name.hasSuffix(suffix) && name.unicodeScalars.count > suffix.unicodeScalars.count
    }

    /// True when the folder at `path` is a package: by its name, or because its Finder bundle bit is set.
    /// A folder named like an app (`linear.app`, `com.foo.app`, as projects and app data folders often are) is a
    /// package only when it looks like one inside (`looksLikeAppBundle`) or has the bundle bit: every real app
    /// has `Contents/` (a Mac app), `Info.plist` at the top (an iPhone or simulator app) or `Wrapper/` (an iPhone
    /// app on a Mac). Not `URLResourceValues.isPackage`: it calls every folder ending in `.app` or `.dist` one.
    /// (The walks for Large files and Duplicates judge by name and bundle bit only, so they skip every `.app`.)
    static func isPackage(_ path: String) -> Bool {
        let folded = fold((path as NSString).lastPathComponent)
        if hasSuffix(folded, ".app") { return hasBundleBit(path) || looksLikeAppBundle(path) }
        return isPackageName(folded) || hasBundleBit(path)
    }

    /// The folder holds what every app bundle has. Fails closed: a path that is missing, not a plain folder, or
    /// can't be looked into counts as an app.
    static func looksLikeAppBundle(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return true }
        for marker in ["Contents", "Info.plist", "Wrapper", "WrappedBundle", "_CodeSignature"] {
            var child = stat()
            if lstat(path + "/" + marker, &child) == 0 || errno != ENOENT { return true }
        }
        return false
    }

    /// ATTR_CMN_FNDRINFO and the kHasBundle Finder flag (big-endian at byte 8 of the Finder info).
    static let finderInfoAttribute: UInt32 = 0x0000_4000
    static let hasBundleFlag: UInt16 = 0x2000

    /// The Finder bundle bit, which makes any folder a package whatever its name. Never follows a link.
    static func hasBundleBit(_ path: String) -> Bool {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = finderInfoAttribute
        var buffer = [UInt8](repeating: 0, count: 4 + 32)
        guard getattrlist(path, &request, &buffer, buffer.count, UInt32(FSOPT_NOFOLLOW)) == 0 else { return false }
        return bundleFlag(buffer[4...])
    }

    /// The kHasBundle flag of 32 bytes of Finder info, which the file system returns as stored (big-endian).
    static func bundleFlag(_ finderInfo: ArraySlice<UInt8>) -> Bool {
        guard finderInfo.count >= 10 else { return false }
        let start = finderInfo.startIndex
        let flags = UInt16(finderInfo[start + 8]) << 8 | UInt16(finderInfo[start + 9])
        return flags & hasBundleFlag != 0
    }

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
        // Split at every "/" scalar: a combining mark right after "/" would hide it from a split by Character.
        for component in url.standardizedFileURL.path(percentEncoded: false).unicodeScalars.split(separator: "/") {
            path += "/" + String(String.UnicodeScalarView(component))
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
