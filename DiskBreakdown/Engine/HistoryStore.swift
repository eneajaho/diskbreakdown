import Foundation

/// One reading of the disk, kept so the app can show free space over time.
struct UsageSample: Codable, Sendable, Equatable, Identifiable {
    var id: Date { date }
    let date: Date
    let used: Int64
    let available: Int64
}

/// A small JSON file in Application Support. At most one sample per hour, newest 2,000 kept.
struct HistoryStore: Sendable {
    let fileURL: URL

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            self.fileURL = ScanCache.folder.appending(path: "history.json")
        }
    }

    func load() -> [UsageSample] {
        guard let data = try? Data(contentsOf: fileURL),
              let samples = try? JSONDecoder().decode([UsageSample].self, from: data) else { return [] }
        return samples.sorted { $0.date < $1.date }
    }

    /// Adds `sample` unless the newest one is less than an hour old (then it replaces it).
    @discardableResult
    func record(_ sample: UsageSample, existing: [UsageSample]? = nil) -> [UsageSample] {
        var samples = existing ?? load()
        if let last = samples.last, sample.date.timeIntervalSince(last.date) < 3600 {
            samples[samples.count - 1] = sample
        } else {
            samples.append(sample)
        }
        if samples.count > 2000 { samples.removeFirst(samples.count - 2000) }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(samples).write(to: fileURL, options: .atomic)
        } catch {
            // History is a nicety; the app works without it.
        }
        return samples
    }
}

/// Buckets used by the large-file charts.
enum FileKind: String, CaseIterable, Sendable {
    case video = "Video"
    case diskImage = "Disk images & installers"
    case archive = "Archives"
    case virtualMachine = "Virtual machines"
    case other = "Other"

    static func of(_ url: URL) -> FileKind {
        switch url.pathExtension.lowercased() {
        case "mov", "mp4", "m4v", "mkv", "avi", "webm", "prores": .video
        case "dmg", "pkg", "iso", "ipa", "xip", "img", "app": .diskImage
        case "zip", "gz", "tgz", "tar", "rar", "7z", "bz2", "xz", "xcarchive": .archive
        case "vmdk", "vdi", "qcow2", "raw", "utm", "vhd", "vhdx", "hdd": .virtualMachine
        default: .other
        }
    }
}

enum AgeBucket: String, CaseIterable, Sendable {
    case month = "< 1 month"
    case halfYear = "1–6 months"
    case year = "6–12 months"
    case twoYears = "1–2 years"
    case older = "> 2 years"

    static func of(_ date: Date?, now: Date = .now) -> AgeBucket {
        guard let date else { return .older }
        let days = now.timeIntervalSince(date) / 86_400
        switch days {
        case ..<30: return .month
        case ..<182: return .halfYear
        case ..<365: return .year
        case ..<730: return .twoYears
        default: return .older
        }
    }
}
