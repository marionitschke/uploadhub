import AppKit
import Observation

/// „Kanal-Videos“: brings title and description of private videos already on a channel in line with
/// the template. The title rules (underscores, „Aus dem Titel entfernen“, date, band name) apply to the
/// current title,
/// the description comes from the template. Nothing changes before „Ändern“, the old texts are saved
/// to a file first, and only title and description change: tags, category, language and visibility
/// go back as they were.
@MainActor @Observable
final class ChannelEditor {
    enum Outcome: Equatable {
        case working, done, failed(String)
    }

    struct Proposal: Equatable {
        var title: String
        var description: String
    }

    /// Each change costs 50 of the 10,000 daily units of the YouTube API.
    static let unitsPerChange = 50
    static let changesPerDay = 10_000 / unitsPerChange

    /// The channel whose videos are loaded; switching it clears the list.
    var channelID: String? {
        didSet {
            guard channelID != oldValue else { return }
            videos = []
            others = 0
            loadedAt = nil
            outcomes = [:]
            deselected = []
            problem = nil
        }
    }
    private(set) var videos: [RemoteVideo] = []
    /// Public and unlisted videos of the channel; not offered.
    private(set) var others = 0
    private(set) var loadedAt: Date?
    private(set) var loading = false
    private(set) var applying = false
    private(set) var outcomes: [String: Outcome] = [:]
    /// Why loading or changing stopped.
    private(set) var problem: String?
    private(set) var progress: (done: Int, total: Int)?
    /// Changes made on the current YouTube day (in this app session).
    private(set) var changesToday = QuotaCounter()
    /// Videos with a change the user does not want.
    private var deselected: Set<String> = []
    @ObservationIgnored private var task: Task<Void, Never>?

    private var model: AppModel { AppModel.shared }

    // MARK: Queries

    var account: Account? { model.account(channelID) }
    var canEdit: Bool { account?.mayEdit == true }
    var busy: Bool { loading || applying }

    func proposal(_ video: RemoteVideo) -> Proposal {
        let settings = model.settings
        let title = Metadata.title(base: video.title, rules: settings.titleRules)
        let description = Metadata.description(template: settings.descriptionTemplate, title: title,
                                               fileName: video.fileName ?? title)
        return Proposal(title: title, description: description)
    }

    func hasChange(_ video: RemoteVideo) -> Bool {
        let proposal = proposal(video)
        return proposal.title != video.title || proposal.description != video.description
    }

    func problems(_ video: RemoteVideo) -> [String] {
        let proposal = proposal(video)
        return Metadata.titleProblems(proposal.title) + Metadata.descriptionProblems(proposal.description)
    }

    /// Shown: videos with a change, and those changed or failed in this session.
    var listed: [RemoteVideo] { videos.filter { hasChange($0) || outcomes[$0.id] != nil } }
    /// Videos that already match the template.
    var fitting: Int { videos.filter { !hasChange($0) && outcomes[$0.id] == nil }.count }

    func isSelected(_ video: RemoteVideo) -> Bool {
        hasChange(video) && problems(video).isEmpty && !deselected.contains(video.id)
    }

    var selected: [RemoteVideo] { videos.filter(isSelected) }

    func setSelected(_ video: RemoteVideo, _ on: Bool) {
        if on { deselected.remove(video.id) } else { deselected.insert(video.id) }
    }

    func selectAll(_ on: Bool) {
        deselected = on ? [] : Set(listed.map(\.id))
    }

    static var backupFolder: URL { AppPaths.support.appendingPathComponent("Sicherungen", isDirectory: true) }

    // MARK: Actions

    /// Reads the private videos of the channel; changes nothing.
    func load() {
        guard let channelID, let client = model.client, !busy else { return }
        let channelTitle = account?.channelTitle ?? channelID
        loading = true
        problem = nil
        model.log("Kanal „\(channelTitle)“: private Videos werden geladen")
        task = Task {
            defer { loading = false }
            do {
                let result = try await YouTubeAPI.privateVideos(channelID: channelID, client: client)
                guard self.channelID == channelID else { return }
                videos = result.videos
                others = result.others
                loadedAt = Date()
                outcomes = [:]
                deselected = []
                model.log("Kanal „\(channelTitle)“: \(videos.count) private Videos, \(listed.count) mit Änderungen")
            } catch let error as YouTubeAPI.ChannelError {
                problem = error.text
                model.log("WARNUNG: Kanal-Videos nicht geladen – \(error.text)")
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    /// Changes the selected videos one after another. Stops on a missing permission, sign-in,
    /// quota or connection; a video YouTube refuses is marked and the next one goes on.
    func apply() {
        guard let channelID, let client = model.client, !busy else { return }
        let targets = selected.map { ($0, proposal($0)) }
        guard !targets.isEmpty else { return }
        let channelTitle = account?.channelTitle ?? channelID
        do {
            let file = try writeBackup(targets, channelID: channelID, channelTitle: channelTitle)
            model.log("Bisherige Titel und Beschreibungen gesichert: \(file.lastPathComponent)")
        } catch {
            problem = "Die bisherigen Texte konnten nicht gesichert werden, deshalb wurde nichts geändert: "
                + error.localizedDescription
            model.log("WARNUNG: \(problem!)")
            return
        }
        applying = true
        problem = nil
        progress = (0, targets.count)
        model.log("Kanal „\(channelTitle)“: \(targets.count) \(targets.count == 1 ? "Video wird" : "Videos werden") geändert")
        task = Task {
            var changed = 0
            for (offset, (video, proposal)) in targets.enumerated() {
                if Task.isCancelled { break }
                outcomes[video.id] = .working
                do {
                    let updated = try await YouTubeAPI.updateSnippet(video, title: proposal.title,
                                                                     description: proposal.description,
                                                                     channelID: channelID, client: client)
                    if let index = videos.firstIndex(where: { $0.id == video.id }) { videos[index] = updated }
                    outcomes[video.id] = .done
                    changesToday.count()
                    changed += 1
                    model.log("Geändert: „\(video.title)“ → „\(proposal.title)“")
                } catch {
                    if Task.isCancelled {
                        outcomes[video.id] = nil
                        break
                    }
                    let failure = error as? YouTubeAPI.ChannelError ?? .failed(error.localizedDescription)
                    outcomes[video.id] = .failed(failure.text)
                    model.log("WARNUNG: „\(video.title)“ nicht geändert – \(failure.text)")
                    if case .failed = failure {
                        // Only this video; the next one may well work.
                    } else {
                        problem = stopText(failure)
                        break
                    }
                }
                progress = (offset + 1, targets.count)
            }
            applying = false
            progress = nil
            let text = "\(changed) von \(targets.count) \(targets.count == 1 ? "Video" : "Videos") geändert"
            model.log("Kanal „\(channelTitle)“: \(text)")
            model.showBanner(text)
        }
    }

    /// Stops after the video being changed.
    func stop() {
        task?.cancel()
    }

    func openBackups() {
        let folder = Self.backupFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    func openInStudio(_ video: RemoteVideo) {
        NSWorkspace.shared.open(video.studioURL)
    }

    // MARK: Helpers

    private func stopText(_ error: YouTubeAPI.ChannelError) -> String {
        switch error {
        case .quota:
            return "Das Tageskontingent der YouTube-API ist aufgebraucht. Ab \(Fmt.moment(QuotaCounter.nextReset(after: Date()))) "
                + "geht es mit „Ändern“ für die übrigen Videos weiter."
        case .network(let text):
            return "\(text) – „Ändern“ macht mit den übrigen Videos weiter, sobald die Verbindung steht."
        case .needsLogin(let text):
            return "\(text) Bitte den Kanal unter „Google-Konto“ neu anmelden."
        case .permission, .failed:
            return error.text
        }
    }

    /// One JSON file per run with the old and the new texts, so every change can be undone by hand.
    private func writeBackup(_ targets: [(RemoteVideo, Proposal)], channelID: String, channelTitle: String) throws -> URL {
        let folder = Self.backupFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        var url = folder.appendingPathComponent("Kanal-Videos \(formatter.string(from: Date())).json")
        var suffix = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("Kanal-Videos \(formatter.string(from: Date())) \(suffix).json")
            suffix += 1
        }
        let entries: [[String: Any]] = targets.map { video, proposal in
            ["id": video.id, "studio": video.studioURL.absoluteString,
             "alterTitel": video.title, "alteBeschreibung": video.description,
             "neuerTitel": proposal.title, "neueBeschreibung": proposal.description,
             "tags": video.tags ?? [], "kategorie": video.categoryID]
        }
        let json: [String: Any] = ["kanal": channelTitle, "kanalID": channelID,
                                   "gesichert": ISO8601DateFormatter().string(from: Date()), "videos": entries]
        let data = try JSONSerialization.data(withJSONObject: json,
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
        return url
    }
}
