import Foundation

/// Where UploadHub keeps its data. With `UPLOADHUB_HOME` (tests only), state, log, client file and
/// token all go into that folder and the real data stays untouched.
enum AppPaths {
    static let testHome: URL? = ProcessInfo.processInfo.environment["UPLOADHUB_HOME"]
        .map { URL(fileURLWithPath: $0, isDirectory: true) }
    static var isTest: Bool { testHome != nil }

    private static var home: URL { testHome ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true) }

    static var support: URL {
        testHome?.appendingPathComponent("support", isDirectory: true)
            ?? home.appendingPathComponent("Library/Application Support/UploadHub", isDirectory: true)
    }

    static var stateFile: URL { support.appendingPathComponent("state.json") }
    /// Copy of the OAuth client from the Cloud Console (client ID and secret of a desktop client).
    static var clientFile: URL { support.appendingPathComponent("google-client.json") }

    static var logFile: URL {
        testHome?.appendingPathComponent("UploadHub.log")
            ?? home.appendingPathComponent("Library/Logs/UploadHub.log")
    }
}

/// A video file in the list, from "ready" (not started) to "done".
struct VideoItem: Codable, Identifiable, Equatable {
    enum State: String, Codable {
        /// In the list, not started yet: title and description can still change.
        case ready
        case queued
        case running
        case paused
        /// Connection or server error: retries after a delay or once the network is back.
        case waiting
        /// Google wants a new sign-in.
        case needsLogin
        /// An error that waiting won't fix (rejected title, file changed, …).
        case failed
        case done
    }

    var id = UUID()
    var path: String
    var fileSize: Int64
    var modified: Date
    /// Own title or description for this video; nil follows the template.
    var customTitle: String?
    var customDescription: String?
    var state: State = .ready
    var message: String?
    /// Upload session at Google (resumable upload). Title and description are fixed from then on.
    var sessionURL: URL?
    var sessionStarted: Date?
    var sentTitle: String?
    var sentDescription: String?
    /// Bytes Google has confirmed.
    var sentBytes: Int64 = 0
    /// Target channel, fixed when the video is queued; a running session belongs to this channel.
    var channelID: String?
    var videoID: String?
    var addedAt = Date()
    var finishedAt: Date?

    var url: URL { URL(fileURLWithPath: path) }
    var fileName: String { url.lastPathComponent }

    var fraction: Double {
        guard fileSize > 0 else { return state == .done ? 1 : 0 }
        return state == .done ? 1 : min(1, Double(sentBytes) / Double(fileSize))
    }

    /// Queued, running or waiting for a retry.
    var isActive: Bool { state == .running || state == .queued || state == .waiting }
    /// Title and description can still be changed: Google gets them when the session starts.
    var isEditable: Bool { sessionURL == nil && state != .done }

    var studioURL: URL? { videoID.map { URL(string: "https://studio.youtube.com/video/\($0)/edit")! } }

    static let videoExtensions: Set<String> = [
        "mp4", "m4v", "mov", "qt", "avi", "mkv", "webm", "wmv", "flv", "mpg", "mpeg", "mpe", "m2v", "3gp", "3g2",
        "mts", "m2ts", "ts", "vob", "ogv", "mxf", "dv",
    ]

    static func isVideo(_ url: URL) -> Bool {
        videoExtensions.contains(url.pathExtension.lowercased())
    }
}

/// A YouTube channel UploadHub is signed in to. A Google account with several channels (brand
/// accounts) needs one sign-in per channel: Google binds each token to the channel chosen there.
struct Account: Codable, Equatable, Identifiable {
    var channelID: String
    var channelTitle: String
    var signedInAt = Date()
    /// Granted „YouTube-Konto verwalten“, needed under „Kanal-Videos“. Optional so that accounts stored
    /// before it existed still load (nil: not granted).
    var canEdit: Bool?
    var id: String { channelID }
    var mayEdit: Bool { canEdit == true }
}

/// Uploads started per YouTube quota day (midnight to midnight Pacific Time), for display only:
/// the authoritative limit is the one Google reports.
struct QuotaCounter: Codable, Equatable {
    var day = ""
    var uploads = 0

    static let pacific = TimeZone(identifier: "America/Los_Angeles")!

    static func dayKey(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = pacific
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Next midnight Pacific Time, when Google resets the daily quota.
    static func nextReset(after date: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = pacific
        let start = calendar.startOfDay(for: date)
        return calendar.date(byAdding: .day, value: 1, to: start) ?? date.addingTimeInterval(24 * 3600)
    }

    func today(_ now: Date = Date()) -> Int {
        day == Self.dayKey(now) ? uploads : 0
    }

    mutating func count(_ now: Date = Date()) {
        let key = Self.dayKey(now)
        if day != key {
            day = key
            uploads = 0
        }
        uploads += 1
    }
}

struct Settings: Codable, Equatable {
    enum Privacy: String, Codable, CaseIterable, Identifiable {
        case `private`, unlisted, `public`
        var id: String { rawValue }
        var label: String {
            switch self {
            case .private: return "Privat (Entwurf)"
            case .unlisted: return "Nicht gelistet"
            case .public: return "Öffentlich"
            }
        }
    }

    /// "_" in the file name becomes a space in the title.
    var underscoresAsSpaces = true
    /// Comma-separated texts taken out of every title, e.g. "+kamera video+".
    var removeFromTitle = ""
    /// "02 04 05" and "02.04.05" in the title become "02.04.2005".
    var expandDates = true
    /// Everything before the date in capitals (the band name).
    var bandUppercase = true
    var descriptionTemplate = "{titel}\n\n© {jahr} – Alle Rechte vorbehalten."
    /// Comma-separated.
    var tags = ""
    var categoryID = "22"
    var privacy = Privacy.private
    var madeForKids = false
    /// Language of title, description and audio; empty: not set.
    var language = "de"
    var notifySubscribers = false
    var keepAwake = true
    /// Channel that "Alle hochladen" uses.
    var targetChannelID: String?

    init() {}

    /// Missing keys (older `state.json`) fall back to the defaults; otherwise loading would drop the whole
    /// state including the queue.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Settings()
        underscoresAsSpaces = try container.decodeIfPresent(Bool.self, forKey: .underscoresAsSpaces) ?? defaults.underscoresAsSpaces
        removeFromTitle = try container.decodeIfPresent(String.self, forKey: .removeFromTitle) ?? defaults.removeFromTitle
        expandDates = try container.decodeIfPresent(Bool.self, forKey: .expandDates) ?? defaults.expandDates
        bandUppercase = try container.decodeIfPresent(Bool.self, forKey: .bandUppercase) ?? defaults.bandUppercase
        descriptionTemplate = try container.decodeIfPresent(String.self, forKey: .descriptionTemplate) ?? defaults.descriptionTemplate
        tags = try container.decodeIfPresent(String.self, forKey: .tags) ?? defaults.tags
        categoryID = try container.decodeIfPresent(String.self, forKey: .categoryID) ?? defaults.categoryID
        privacy = (try? container.decodeIfPresent(Privacy.self, forKey: .privacy)) ?? defaults.privacy
        madeForKids = try container.decodeIfPresent(Bool.self, forKey: .madeForKids) ?? defaults.madeForKids
        language = try container.decodeIfPresent(String.self, forKey: .language) ?? defaults.language
        notifySubscribers = try container.decodeIfPresent(Bool.self, forKey: .notifySubscribers) ?? defaults.notifySubscribers
        keepAwake = try container.decodeIfPresent(Bool.self, forKey: .keepAwake) ?? defaults.keepAwake
        targetChannelID = try container.decodeIfPresent(String.self, forKey: .targetChannelID)
    }

    var titleRules: Metadata.TitleRules {
        Metadata.TitleRules(underscores: underscoresAsSpaces, removing: Metadata.removals(removeFromTitle),
                            dates: expandDates, bandUppercase: bandUppercase)
    }

    /// YouTube's video categories that can be assigned to uploads (IDs as in the API).
    static let categories: [(id: String, name: String)] = [
        ("1", "Film & Animation"), ("2", "Autos & Fahrzeuge"), ("10", "Musik"), ("15", "Haustiere & Tiere"),
        ("17", "Sport"), ("19", "Reisen & Events"), ("20", "Gaming"), ("22", "Menschen & Blogs"), ("23", "Comedy"),
        ("24", "Unterhaltung"), ("25", "Nachrichten & Politik"), ("26", "Praktische Tipps & Styling"),
        ("27", "Bildung"), ("28", "Wissenschaft & Technik"), ("29", "Soziales Engagement"),
    ]

    static let languages: [(code: String, name: String)] = [
        ("de", "Deutsch"), ("en", "Englisch"), ("fr", "Französisch"), ("es", "Spanisch"), ("it", "Italienisch"),
        ("nl", "Niederländisch"), ("", "Keine Angabe"),
    ]
}

/// State on disk: one JSON file, written atomically.
enum Store {
    struct Snapshot: Codable {
        var items: [VideoItem] = []
        var settings = Settings()
        var accounts: [Account] = []
        var quota = QuotaCounter()
        /// Google reported the daily limit; nothing starts before this time.
        var limitUntil: Date?
        var limitReason: String?

        init() {}

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            items = try container.decodeIfPresent([VideoItem].self, forKey: .items) ?? []
            settings = try container.decodeIfPresent(Settings.self, forKey: .settings) ?? Settings()
            accounts = try container.decodeIfPresent([Account].self, forKey: .accounts) ?? []
            quota = try container.decodeIfPresent(QuotaCounter.self, forKey: .quota) ?? QuotaCounter()
            limitUntil = try container.decodeIfPresent(Date.self, forKey: .limitUntil)
            limitReason = try container.decodeIfPresent(String.self, forKey: .limitReason)
        }
    }

    static func load() -> Snapshot {
        guard let data = try? Data(contentsOf: AppPaths.stateFile) else { return Snapshot() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let snapshot = try? decoder.decode(Snapshot.self, from: data) { return snapshot }
        // The next save would replace it with an empty list; keep it next to the new one instead.
        let stamp = Fmt.stamp.string(from: Date()).replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: " ", with: "_")
        let backup = AppPaths.support.appendingPathComponent("state-defekt-\(stamp).json")
        let kept = (try? FileManager.default.moveItem(at: AppPaths.stateFile, to: backup)) != nil
        LogFile.append("\(Fmt.stamp.string(from: Date())) WARNUNG: state.json ließ sich nicht lesen"
                       + (kept ? " und liegt jetzt als \(backup.lastPathComponent) daneben" : "")
                       + ". Liste und Einstellungen beginnen neu.")
        return Snapshot()
    }

    static func save(_ snapshot: Snapshot) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: AppPaths.support, withIntermediateDirectories: true)
        try? data.write(to: AppPaths.stateFile, options: .atomic)
    }

    static func fileInfo(_ url: URL) -> (size: Int64, modified: Date)? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return (size, modified)
    }
}

/// Log at `~/Library/Logs/UploadHub.log`, lines `YYYY-MM-DD hh:mm:ss text`. Never contains tokens or
/// the client secret.
enum LogFile {
    static func append(_ line: String) {
        let url = AppPaths.logFile
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }

    static func tail(limit: Int = 300) -> [String] {
        guard let text = try? String(contentsOf: AppPaths.logFile, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).suffix(limit).map(String.init)
    }
}
