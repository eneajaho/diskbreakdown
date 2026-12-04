import Foundation

/// Space DiskBreakdown does not clean, split into pieces people recognise, so the disk picture has no unexplained grey
/// block. Each piece is measured with the cleanup locations inside it taken out; whatever is left after all
/// pieces is macOS itself and everything else.
struct DiskPiece: Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let symbol: String
    /// What it holds, in a few words (shown on hover).
    let note: String
    /// Folders relative to the home folder; absolute ones start with "/". `.*` stands for every hidden folder in
    /// the home folder.
    let paths: [String]

    func roots(home: URL) -> [URL] {
        paths.flatMap { path -> [URL] in
            if path == ".*" {
                let entries = (try? FileManager.default.contentsOfDirectory(
                    at: home, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? []
                return entries.filter {
                    let v = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    return $0.lastPathComponent.hasPrefix(".") && v?.isDirectory == true && v?.isSymbolicLink != true
                }
                .map { URL(filePath: $0.path(percentEncoded: false), directoryHint: .isDirectory) }
                .sorted { $0.path < $1.path }
            }
            if path.hasPrefix("/") { return [URL(filePath: path, directoryHint: .isDirectory)] }
            return [home.appending(path: path, directoryHint: .isDirectory)]
        }
    }

    static let catalog: [DiskPiece] = [
        DiskPiece(id: "media", title: "Photos, videos and music", symbol: "photo.on.rectangle",
                  note: "Pictures (with the Photos library), Movies and Music folders. Photos copied into the Photos library share space with the originals, so this can read high",
                  paths: ["Pictures", "Movies", "Music"]),
        DiskPiece(id: "documents", title: "Documents and Desktop", symbol: "doc.on.doc",
                  note: "Your documents, projects and files on the desktop", paths: ["Documents", "Desktop"]),
        DiskPiece(id: "hidden", title: "Developer tools and hidden folders", symbol: "chevron.left.forwardslash.chevron.right",
                  note: "Folders starting with a dot in your home folder: SDKs, tool versions, AI models, app data. In Finder, ⌘⇧. shows them",
                  paths: [".*"]),
        DiskPiece(id: "app-data", title: "App data", symbol: "externaldrive",
                  note: "Application Support: what apps keep for your account", paths: ["Library/Application Support"]),
        DiskPiece(id: "apps", title: "Apps", symbol: "square.grid.3x3",
                  note: "Installed apps", paths: ["/Applications", "Applications"]),
    ]
}
