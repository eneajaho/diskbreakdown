import Foundation

/// How careful the user has to be with a cleanup target.
enum Safety: String, Sendable, Codable, CaseIterable {
    /// Rebuilt automatically by the app or tool that made it (caches, build products). Preselected.
    case safe
    /// Can be removed, but it is the user's data or costs something to get back. Nothing preselected.
    case review
    /// DiskBreakdown only measures it and explains where to clean it (another app owns it).
    case manual

    var title: String {
        switch self {
        case .safe: "Safe to remove"
        case .review: "Review first"
        case .manual: "Clean up elsewhere"
        }
    }
}

/// A fixed command DiskBreakdown may run. There is deliberately no way to run anything else.
enum SafeCommand: String, Sendable, Codable {
    /// `xcrun simctl delete unavailable`: removes simulators whose runtime is no longer installed.
    case deleteUnavailableSimulators

    var executable: String { "/usr/bin/xcrun" }

    var arguments: [String] {
        switch self {
        case .deleteUnavailableSimulators: ["simctl", "delete", "unavailable"]
        }
    }

    var displayString: String { ([("xcrun")] + arguments).joined(separator: " ") }
}

enum CleanupAction: Sendable, Equatable {
    /// List the folder's direct children; the user picks which ones go to the Trash.
    case trashChildren
    /// Run one fixed command.
    case command(SafeCommand)
    /// Measure only.
    case none
}

/// Grouping in the sidebar and overview.
enum TargetGroup: String, Sendable, CaseIterable {
    case developer = "Xcode and simulators"
    case packages = "Package caches"
    case system = "Caches and logs"
    case personal = "Your files"
    case tools = "Tools, browsers and AI"
    case apps = "Other apps"
}

/// One place on disk that commonly fills up, with an explanation and a cleanup rule.
struct CleanupTarget: Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let group: TargetGroup
    let symbol: String
    /// Paths relative to the home folder. Missing ones are skipped. A path ending in `/*` stands for every folder
    /// inside it (one location per folder); a path starting with `@user-cache/` is inside the per-user cache folder
    /// macOS keeps in /var/folders.
    let relativePaths: [String]
    let safety: Safety
    let action: CleanupAction
    /// What it is, in one or two sentences.
    let explanation: String
    /// What happens after removal / how it comes back.
    let consequence: String
    /// The tool's own cleanup command, shown for the user to copy. DiskBreakdown never runs it.
    var command: String? = nil
    /// Inside another app's private container: measuring triggers a macOS permission prompt,
    /// so it is only measured when the user asks.
    var measureOnRequest = false
    /// Treat direct children as other apps' caches: Apple's and those of open apps (named after their bundle
    /// identifier) are not ticked. Children that are or hold another target's location are left out for every
    /// target (see `childrenLeftOut`), so "App caches" doesn't count Yarn twice.
    var excludesOtherTargets = false
    /// Bundle identifiers of the apps that write here (each also covers identifiers inside its namespace). While one
    /// is open, nothing here is ticked, and an item it writes to is skipped right before the move.
    var owners: [String] = []
    /// Names of children that are never listed or moved, whatever their safety level (JetBrains' LocalHistory).
    var keptChildren: [String] = []

    /// Whether the measured size is space the user can get back here. A fixed command picks what it removes
    /// itself, so the folder's size would promise too much; a place DiskBreakdown only measures frees nothing here.
    var countsAsReclaimable: Bool { action == .trashChildren && safety != .manual }

    /// What cleaning every target of one safety level gives back: only targets that count as reclaimable.
    static func reclaimable(_ safety: Safety, in targets: [CleanupTarget], frees: (CleanupTarget) -> Int64) -> Int64 {
        targets.filter { $0.countsAsReclaimable && $0.safety == safety }.reduce(0) { $0 + frees($1) }
    }

    /// The disk space one safety level takes up, as the overview's bar and the treemap show it: what goes to the
    /// Trash counts what it frees, and a place cleaned by a fixed command (Simulator devices) counts its whole
    /// measured size, so it shows in its own colour instead of under "Your files, apps and macOS".
    static func space(_ safety: Safety, in targets: [CleanupTarget], frees: (CleanupTarget) -> Int64,
                      total: (CleanupTarget) -> Int64) -> Int64 {
        guard safety != .manual else { return targets.filter { $0.safety == .manual }.reduce(0) { $0 + total($1) } }
        return reclaimable(safety, in: targets, frees: frees)
            + targets.filter { $0.safety == safety && !$0.countsAsReclaimable }.reduce(0) { $0 + total($1) }
    }

    func roots(home: URL) -> [URL] {
        relativePaths.flatMap { path -> [URL] in
            if path.hasPrefix(Self.userCachePrefix) {
                guard let cache = Self.userCacheFolder else { return [] }
                return [cache.appending(path: String(path.dropFirst(Self.userCachePrefix.count)), directoryHint: .isDirectory)]
            }
            if path.hasSuffix("/*") {
                let parent = home.appending(path: String(path.dropLast(2)), directoryHint: .isDirectory)
                let children = (try? FileManager.default.contentsOfDirectory(
                    at: parent, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? []
                return children.filter {
                    let v = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    return v?.isDirectory == true && v?.isSymbolicLink != true
                }
                .map { URL(filePath: $0.path(percentEncoded: false), directoryHint: .isDirectory) }
                .sorted { $0.path < $1.path }
            }
            return [home.appending(path: path, directoryHint: .isDirectory)]
        }
    }

    static let userCachePrefix = "@user-cache/"

    /// macOS's per-user cache folder (`/var/folders/…/C`), where system services such as the wallpaper keep caches.
    static var userCacheFolder: URL? {
        let size = confstr(_CS_DARWIN_USER_CACHE_DIR, nil, 0)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard confstr(_CS_DARWIN_USER_CACHE_DIR, &buffer, size) > 0 else { return nil }
        let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return URL(filePath: SafetyGuard.realPath(URL(filePath: path)), directoryHint: .isDirectory)
    }
}

extension CleanupTarget {
    private static func t(_ id: String, _ title: String, _ group: TargetGroup, _ symbol: String, _ paths: [String],
                          _ safety: Safety, _ explanation: String, _ consequence: String, command: String? = nil,
                          action: CleanupAction? = nil, onRequest: Bool = false, excludes: Bool = false,
                          owners: [String] = [], keeps: [String] = []) -> CleanupTarget {
        CleanupTarget(id: id, title: title, group: group, symbol: symbol, relativePaths: paths, safety: safety,
                      action: action ?? (safety == .manual ? .none : .trashChildren), explanation: explanation,
                      consequence: consequence, command: command, measureOnRequest: onRequest, excludesOtherTargets: excludes,
                      owners: owners, keptChildren: keeps)
    }

    private static let xcode = ["com.apple.dt.Xcode"]
    /// JetBrains IDEs (not Toolbox, which stays open in the menu bar and writes elsewhere).
    private static let jetBrainsIDEs = ["com.jetbrains.intellij", "com.jetbrains.WebStorm", "com.jetbrains.pycharm",
                                        "com.jetbrains.goland", "com.jetbrains.rider", "com.jetbrains.CLion",
                                        "com.jetbrains.datagrip", "com.jetbrains.rubymine", "com.jetbrains.PhpStorm",
                                        "com.jetbrains.rustrover", "com.jetbrains.fleet", "com.jetbrains.dataspell",
                                        "com.jetbrains.AppCode", "com.jetbrains.gateway", "com.jetbrains.aqua",
                                        "com.jetbrains.writerside"]

    /// Everything DiskBreakdown knows about.
    static let catalog: [CleanupTarget] = [
        // Xcode and simulators
        t("xcode-derived-data", "Xcode build data (DerivedData)", .developer, "hammer", ["Library/Developer/Xcode/DerivedData"], .safe,
          "Intermediate build products and indexes for every project you have opened in Xcode.",
          "Xcode rebuilds what it needs on the next build; the first build and indexing take longer.", owners: xcode),
        t("xcode-previews", "SwiftUI preview data", .developer, "rectangle.on.rectangle", ["Library/Developer/Xcode/UserData/Previews"], .safe,
          "Simulator devices and build products Xcode made for SwiftUI previews.", "Recreated the next time a preview runs.",
          owners: xcode),
        t("xcode-cache", "Xcode cache", .developer, "hammer.circle", ["Library/Caches/com.apple.dt.Xcode"], .safe,
          "Xcode's own download and documentation cache.", "Quit Xcode first; it rebuilds the cache.", owners: xcode),
        t("simulator-caches", "Simulator caches", .developer, "iphone", ["Library/Developer/CoreSimulator/Caches"], .safe,
          "Dyld and other caches the simulators build at boot.", "Rebuilt the next time a simulator boots (the first boot is slower).",
          owners: ["com.apple.iphonesimulator"]),
        CleanupTarget(
            id: "simulator-unavailable", title: "Simulator devices", group: .developer, symbol: "iphone.slash",
            relativePaths: ["Library/Developer/CoreSimulator/Devices"], safety: .review,
            action: .command(.deleteUnavailableSimulators),
            explanation: "Every simulator device with its apps and data. The button removes only devices whose iOS or watchOS runtime is no longer installed, so less than this size may come back, or nothing.",
            consequence: "Runs `xcrun simctl delete unavailable`. To remove others, use Xcode → Window → Devices and Simulators; they are recreated on demand.",
            command: "xcrun simctl delete unavailable"),
        t("test-simulators", "Xcode test simulators", .developer, "checkmark.seal", ["Library/Developer/XCTestDevices", "Library/Developer/XCPGDevices"], .safe,
          "Simulator clones Xcode makes for parallel testing and playgrounds.", "Recreated when tests or playgrounds run again.",
          owners: xcode),
        t("device-support", "Device support files", .developer, "cable.connector", [
            "Library/Developer/Xcode/iOS DeviceSupport", "Library/Developer/Xcode/watchOS DeviceSupport",
            "Library/Developer/Xcode/visionOS DeviceSupport", "Library/Developer/Xcode/tvOS DeviceSupport"], .review,
          "Debug symbols Xcode copied from each OS version of every device you connected.",
          "Copied again (a few minutes) the next time you debug a device on that version. Keep the newest version per device."),
        t("xcode-archives", "Xcode archives", .developer, "archivebox", ["Library/Developer/Xcode/Archives"], .review,
          "Every build you archived for TestFlight or the App Store, grouped by date.",
          "An archive holds the debug symbols that make crash reports readable. Keep the ones for versions people still use."),
        t("xcode-downloads", "Xcode downloads", .developer, "arrow.down.app", ["Library/Developer/DVTDownloads"], .review,
          "Platform and component downloads Xcode staged.", "Xcode downloads them again if it still needs them."),

        // Package caches
        t("npm-cache", "npm cache", .packages, "shippingbox", [".npm/_cacache", ".npm/_npx"], .safe,
          "Every package npm ever downloaded, kept so installs are faster.", "npm downloads packages again when a project needs them.",
          command: "npm cache clean --force"),
        t("yarn-cache", "Yarn cache", .packages, "shippingbox", ["Library/Caches/Yarn", ".yarn/berry/cache"], .safe,
          "Packages Yarn 1 and Yarn Berry keep for offline and faster installs.", "Downloaded again on the next install.",
          command: "yarn cache clean"),
        t("pnpm-store", "pnpm store", .packages, "shippingbox", ["Library/pnpm/store"], .manual,
          "pnpm's shared package store. Projects link to these files, so moving it to the Trash frees little while projects use it.",
          "Run `pnpm store prune` in Terminal: it removes only packages no project uses.", command: "pnpm store prune"),
        t("pnpm-cache", "pnpm metadata cache", .packages, "shippingbox", ["Library/Caches/pnpm"], .safe,
          "Package metadata pnpm caches.", "Fetched again on the next install."),
        t("bun-cache", "Bun cache", .packages, "shippingbox", [".bun/install/cache"], .safe,
          "Packages Bun downloaded.", "Downloaded again on the next install.", command: "bun pm cache rm"),
        t("pip-cache", "Python package caches", .packages, "shippingbox", [
            "Library/Caches/pip", ".cache/uv", "Library/Caches/pypoetry/cache", "Library/Caches/pypoetry/artifacts"], .safe,
          "Wheels and downloads kept by pip, uv and Poetry.", "Downloaded again when needed. Environments made by uv are copied out of its cache, so less space may come back.",
          command: "pip cache purge · uv cache prune"),
        t("cargo-cache", "Rust (Cargo) cache", .packages, "shippingbox", [".cargo/registry", ".cargo/git"], .safe,
          "Crates and git dependencies Cargo downloaded.", "Cargo downloads them again on the next build. Installed tools in ~/.cargo/bin are not touched."),
        t("go-cache", "Go build cache", .packages, "shippingbox", ["Library/Caches/go-build"], .safe,
          "Compiled Go packages.", "Rebuilt on the next go build.", command: "go clean -cache"),
        t("go-modules", "Go module cache", .packages, "shippingbox", ["go/pkg/mod"], .manual,
          "Go modules your projects use. The files are read-only, so use Go's own command.", "Run `go clean -modcache`; modules download again.",
          command: "go clean -modcache"),
        t("gradle-cache", "Gradle caches", .packages, "shippingbox", [".gradle/caches", ".gradle/wrapper/dists"], .safe,
          "Dependencies and Gradle versions downloaded for Android and Java builds.", "Run `./gradlew --stop` first; everything downloads again on the next build."),
        t("maven-repo", "Maven repository", .packages, "shippingbox", [".m2/repository"], .review,
          "Java dependencies Maven downloaded.", "Artifacts you installed locally or from a private repository may not come back."),
        t("cocoapods-cache", "CocoaPods cache", .packages, "shippingbox", ["Library/Caches/CocoaPods", ".cocoapods/repos"], .safe,
          "Pods and spec repositories CocoaPods downloaded.", "Downloaded again on the next pod install.", command: "pod cache clean --all"),
        t("swiftpm-cache", "Swift package cache", .packages, "shippingbox", ["Library/Caches/org.swift.swiftpm"], .safe,
          "Package checkouts SwiftPM caches.", "Resolved again on the next build. Your SwiftPM settings live elsewhere and are not touched."),
        t("homebrew-cache", "Homebrew downloads", .packages, "mug", ["Library/Caches/Homebrew"], .safe,
          "Bottles and source archives Homebrew downloaded.", "Homebrew downloads them again if needed.", command: "brew cleanup --prune=all"),
        t("dart-pub", "Dart and Flutter packages", .packages, "shippingbox", [".pub-cache"], .review,
          "Packages and globally activated tools for Dart and Flutter.", "Run `dart pub get` again; global tools need re-activating.",
          command: "dart pub cache clean"),
        t("deno-cache", "Deno cache", .packages, "shippingbox", ["Library/Caches/deno"], .safe,
          "Remote modules Deno downloaded.", "Downloaded again on the next run.", command: "deno clean"),

        // Caches and logs
        t("user-caches", "Other app caches", .system, "tray.full", ["Library/Caches"], .safe,
          "Files apps store to start and load faster. Apple's own caches and those of apps that are running are not preselected.",
          "Apps recreate what they need. Quit an app before removing its cache.", excludes: true),
        t("logs", "Logs", .system, "doc.text", ["Library/Logs"], .safe,
          "Diagnostic logs written by apps and by macOS for your account.", "Only useful when debugging a problem; new logs are written as needed."),
        t("wallpaper-cache", "macOS wallpaper cache", .system, "photo", ["@user-cache/com.apple.wallpaper.caches"], .safe,
          "Pictures and videos macOS renders and downloads for desktop wallpapers and screen savers. On some Macs it grows to tens of gigabytes and is never trimmed.",
          "macOS renders your current wallpaper again (it may look plain for a moment) and downloads an aerial video again if you use one."),

        // Tools, browsers and AI
        // Listed one level down, per IDE version, because each version folder also holds Local History (the IDE's own
        // record of your edits), which is never listed or moved.
        t("jetbrains-cache", "JetBrains caches", .tools, "wrench.and.screwdriver", ["Library/Caches/JetBrains/*"], .safe,
          "Indexes, caches and logs of JetBrains IDEs and Toolbox, listed for each IDE version, old versions included. Local History (the IDE's record of your edits) is never listed or moved.",
          "Quit the IDE first; it re-indexes your project. Local History stays.", owners: jetBrainsIDEs, keeps: ["LocalHistory"]),
        t("vscode-cache", "VS Code and Cursor caches", .tools, "chevron.left.forwardslash.chevron.right", [
            "Library/Application Support/Code/Cache", "Library/Application Support/Code/CachedData",
            "Library/Application Support/Code/CachedExtensionVSIXs", "Library/Application Support/Cursor/Cache",
            "Library/Application Support/Cursor/CachedData"], .safe,
          "Web caches and downloaded extension packages.", "Quit the editor first. Your settings and workspaces are not touched.",
          owners: ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92"]),
        t("browser-test-cache", "Test browsers (Playwright, Puppeteer, Cypress)", .tools, "safari", [
            "Library/Caches/ms-playwright", ".cache/puppeteer", "Library/Caches/Cypress"], .safe,
          "Browsers test tools downloaded for automated tests.", "Installed again by `npx playwright install` or the next test run.",
          command: "npx playwright uninstall --all"),
        t("electron-cache", "Electron and native build caches", .tools, "bolt", [
            "Library/Caches/electron", "Library/Caches/electron-builder", "Library/Caches/node-gyp"], .safe,
          "Electron binaries and Node header files downloaded for builds.", "Downloaded again on the next build."),
        t("ollama", "Ollama models", .tools, "brain", [".ollama/models"], .manual,
          "Local AI models. Their files are shared between models, so remove models with Ollama.", "Run `ollama list`, then `ollama rm <model>`.",
          command: "ollama rm <model>"),
        t("huggingface", "Hugging Face models", .tools, "brain.head.profile", [".cache/huggingface/hub"], .review,
          "Models and datasets downloaded from Hugging Face.", "Downloaded again when a script needs them (can be large).",
          command: "hf cache prune"),
        t("lmstudio", "LM Studio models", .tools, "brain.head.profile", [".lmstudio/models"], .review,
          "Local AI models for LM Studio.", "Quit LM Studio first; download them again from LM Studio."),
        t("agent-worktrees", "Coding-agent worktrees", .tools, "arrow.triangle.branch", [
            ".t3/worktrees/*", ".codex/worktrees/*", ".cursor/worktrees/*"], .review,
          "Extra checkouts that coding agents (T3 Code, Codex, Cursor) create for each task, each with its own installed packages and build output.",
          "Changes that were never committed are lost; commits stay in the main repository. Remove worktrees whose task is finished, then run `git worktree prune` in that repository.",
          command: "git worktree prune"),
        t("android-sdk", "Android emulator images", .tools, "apps.iphone", ["Library/Android/sdk/system-images", ".android/avd"], .manual,
          "Android system images and emulators.", "Remove them in Android Studio → SDK Manager and Device Manager."),

        // Your files
        t("downloads", "Downloads", .personal, "arrow.down.circle", ["Downloads"], .review,
          "Everything you downloaded. Installers (.dmg, .pkg, .zip) are usually safe to remove once installed.",
          "Your own files: pick only what you no longer need."),
        t("ios-backups", "iPhone and iPad backups", .personal, "iphone.and.arrow.forward", ["Library/Application Support/MobileSync/Backup"], .review,
          "Full local backups of your iPhone or iPad made by Finder.",
          "A backup cannot be recreated. Remove only backups of devices you no longer own or that are also backed up to iCloud."),
        t("trash", "Trash", .personal, "trash", [".Trash"], .manual,
          "Items already in the Trash still use space until the Trash is emptied.",
          "Open the Trash in Finder and choose Empty Trash when you are sure."),

        // Other apps
        t("chat-caches", "Slack and Discord caches", .apps, "bubble.left.and.bubble.right", [
            "Library/Application Support/Slack/Cache", "Library/Application Support/Slack/Code Cache",
            "Library/Application Support/discord/Cache", "Library/Application Support/discord/Code Cache"], .safe,
          "Images and web data the chat apps cache.", "Quit the app first; your messages are not touched.",
          owners: ["com.tinyspeck.slackmacgap", "com.hnc.Discord"]),
        t("mail-downloads", "Mail attachments opened", .apps, "envelope",
          ["Library/Containers/com.apple.mail/Data/Library/Mail Downloads"], .review,
          "Copies of attachments you opened from Mail. The originals stay in your mailbox, but if you edited an opened attachment and saved it, your changes may exist only here.",
          "Mail makes a new copy the next time you open the attachment. Open anything you may have edited first, and save it elsewhere if you need it.",
          onRequest: true),
        t("docker", "Docker Desktop data", .apps, "cube.box", ["Library/Containers/com.docker.docker/Data"], .manual,
          "Docker's virtual disk with your images, containers and volumes.",
          "Clean it from Docker: `docker system prune` or Docker Desktop → Troubleshoot. Deleting the file directly would destroy every container.",
          command: "docker system prune", onRequest: true),
    ]
}
