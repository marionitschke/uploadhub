import AppKit
import Network
import Observation

enum Pane: String, CaseIterable, Identifiable {
    case account, template, videos, channel
    var id: String { rawValue }
}

struct Notice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

struct Banner: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let until: Date
}

/// Runs the upload queue, one video at a time: on a slow line parallel uploads only slow each
/// other down, and one at a time keeps the order of the list.
///
/// Connection errors retry after 10 s, 30 s, 1 min, then every 2 min, and right away once the
/// network is back; the next attempt asks Google how much it already has and continues there.
/// When Google reports the daily limit, nothing starts until the quota resets (midnight Pacific
/// Time); a missing sign-in stops the queue until the channel is signed in again.
@MainActor @Observable
final class AppModel {
    static let shared = AppModel()

    /// Delays between attempts; tests shorten them with UPLOADHUB_RETRY_SCALE.
    static let retryDelays: [Double] = {
        let scale = AppPaths.isTest
            ? Double(ProcessInfo.processInfo.environment["UPLOADHUB_RETRY_SCALE"] ?? "") ?? 1 : 1
        return [10, 30, 60, 120].map { $0 * scale }
    }()

    var pane: Pane?
    private(set) var items: [VideoItem]
    var settings: Settings {
        didSet {
            guard settings != oldValue else { return }
            if settings.keepAwake != oldValue.keepAwake { activityToken = nil }
            save()
            updateActivity()
        }
    }
    private(set) var accounts: [Account]
    private(set) var client: GoogleClient?
    private(set) var quota: QuotaCounter
    private(set) var limitUntil: Date?
    private(set) var limitReason: String?
    /// A channel needs a new sign-in; the queue waits.
    private(set) var loginProblem: String?
    private(set) var signingIn = false
    var notice: Notice?
    var banner: Banner?
    /// Bytes per second of the running upload, averaged over the last 30 s.
    private(set) var speed: Double?
    /// Bytes of the running video including the chunk in flight.
    private(set) var liveBytes: Int64?
    private(set) var retryAt: [UUID: Date] = [:]
    private(set) var online = true
    private(set) var logLines: [String]
    /// „Kanal-Videos“.
    let editor = ChannelEditor()

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private(set) var activeID: UUID?
    @ObservationIgnored private var attemptStartBytes: Int64 = 0
    @ObservationIgnored private var failures = 0
    /// Sessions Google forgot in a row without taking any bytes, per video. Every new session costs
    /// quota, so a video does not start over endlessly.
    @ObservationIgnored private var sessionLosses: [UUID: Int] = [:]
    @ObservationIgnored private var samples: [(time: Date, bytes: Int64)] = []
    @ObservationIgnored private var activityToken: NSObjectProtocol? {
        didSet { if let oldValue, oldValue !== activityToken { ProcessInfo.processInfo.endActivity(oldValue) } }
    }
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var ticker: Timer?
    /// After `prepareForQuit` the saved state must stay as it is.
    @ObservationIgnored private var quitting = false

    private init() {
        let snapshot = Store.load()
        settings = snapshot.settings
        accounts = snapshot.accounts
        quota = snapshot.quota
        limitUntil = snapshot.limitUntil
        limitReason = snapshot.limitReason
        client = GoogleClient.load()
        logLines = LogFile.tail()
        items = snapshot.items.map { stored in
            var item = stored
            // Interrupted uploads continue after launch.
            if item.state == .running || item.state == .waiting { item.state = .queued }
            return item
        }
        pane = accounts.isEmpty ? .account : .videos
        if settings.targetChannelID == nil || !accounts.contains(where: { $0.channelID == settings.targetChannelID }) {
            settings.targetChannelID = accounts.first?.channelID
        }

        monitor.pathUpdateHandler = { path in
            let ok = path.status == .satisfied
            DispatchQueue.main.async { AppModel.shared.networkChanged(ok) }
        }
        monitor.start(queue: DispatchQueue(label: "UploadHub.Network"))
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Task { @MainActor in AppModel.shared.tick() }
        }
        if items.contains(where: { $0.state == .queued }) {
            log("Unterbrochene Uploads werden fortgesetzt")
        }
        DispatchQueue.main.async { AppModel.shared.pump() }
    }

    // MARK: UI queries

    var isUploading: Bool { activeID != nil }
    var activeItem: VideoItem? { activeID.flatMap(item) }
    func item(_ id: UUID) -> VideoItem? { items.first { $0.id == id } }

    func account(_ channelID: String?) -> Account? {
        channelID.flatMap { id in accounts.first { $0.channelID == id } }
    }

    var targetAccount: Account? { account(settings.targetChannelID) }

    func title(_ item: VideoItem) -> String {
        item.sentTitle ?? item.customTitle ?? templateTitle(item.fileName)
    }

    /// The title the template makes from a file name.
    func templateTitle(_ fileName: String) -> String {
        Metadata.title(fileName: fileName, rules: settings.titleRules)
    }

    func description(_ item: VideoItem) -> String {
        item.sentDescription ?? item.customDescription
            ?? Metadata.description(template: settings.descriptionTemplate, title: title(item), fileName: item.fileName)
    }

    var tags: [String] { Metadata.tags(settings.tags) }

    /// What YouTube would reject; only for videos whose metadata is not fixed yet.
    func problems(_ item: VideoItem) -> [String] {
        guard item.isEditable else { return [] }
        return Metadata.titleProblems(title(item)) + Metadata.descriptionProblems(description(item))
            + Metadata.tagProblems(tags)
    }

    /// Bytes sent of a video, with the running chunk for the active one.
    func sentBytes(_ item: VideoItem) -> Int64 {
        if item.state == .done { return item.fileSize }
        if item.id == activeID, let liveBytes { return max(item.sentBytes, liveBytes) }
        return item.sentBytes
    }

    var pending: [VideoItem] { items.filter { $0.state != .done } }
    var totalBytes: Int64 { items.reduce(0) { $0 + $1.fileSize } }
    var uploadedBytes: Int64 { items.reduce(0) { $0 + sentBytes($1) } }
    /// Still to send for queued, running and waiting videos.
    var remainingBytes: Int64 {
        items.filter(\.isActive).reduce(0) { $0 + max(0, $1.fileSize - sentBytes($1)) }
    }

    var eta: Double? {
        guard let speed, speed > 0 else { return nil }
        return Double(remainingBytes) / speed
    }

    /// Videos "Alle hochladen" would queue: not started, paused or failed, without problems.
    var startable: [VideoItem] {
        items.filter { [.ready, .paused, .failed, .needsLogin].contains($0.state) && problems($0).isEmpty }
    }

    var canPauseAll: Bool { items.contains { $0.isActive } }
    var canResumeAll: Bool { items.contains { [.paused, .failed, .needsLogin, .waiting].contains($0.state) } }
    var uploadsToday: Int { quota.today() }

    // MARK: Google client and sign-in

    func chooseClientFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.json]
        panel.prompt = "Einlesen"
        panel.message = "Die aus der Google Cloud Console heruntergeladene Datei client_secret_….json"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importClient(from: url)
    }

    func importClient(from url: URL) {
        do {
            let client = try GoogleClient.read(from: url)
            try client.save()
            if let old = self.client, old.clientID != client.clientID, !accounts.isEmpty {
                log("Neuer Google-Client – bitte die Kanäle neu anmelden")
            }
            self.client = client
            log("Google-Client eingelesen\(client.projectID.map { " (Projekt \($0))" } ?? "")")
            showBanner("Client-Datei eingelesen. Die Originaldatei wird nicht mehr gebraucht.")
        } catch let error as AuthError {
            notice = Notice(title: "Client-Datei passt nicht", message: error.text)
        } catch {
            notice = Notice(title: "Client-Datei passt nicht", message: error.localizedDescription)
        }
    }

    /// Opens Google's sign-in in the browser; there the account and the channel are chosen.
    func signIn() {
        guard let client, !signingIn else { return }
        signingIn = true
        log("Anmeldung im Browser gestartet")
        Task {
            defer { signingIn = false }
            do {
                let signedIn = try await GoogleAuth.shared.signIn(client: client)
                if let index = accounts.firstIndex(where: { $0.channelID == signedIn.channelID }) {
                    accounts[index] = signedIn
                    log("Kanal „\(signedIn.channelTitle)“ neu angemeldet")
                } else {
                    accounts.append(signedIn)
                    log("Kanal „\(signedIn.channelTitle)“ angemeldet")
                }
                if targetAccount == nil { settings.targetChannelID = signedIn.channelID }
                showBanner("Angemeldet: \(signedIn.channelTitle)")
                // Uploads waiting for this channel go on.
                var resumed = 0
                for index in items.indices where items[index].state == .needsLogin
                    && items[index].channelID == signedIn.channelID {
                    items[index].state = .queued
                    items[index].message = nil
                    resumed += 1
                }
                if !items.contains(where: { $0.state == .needsLogin }) { loginProblem = nil }
                if resumed > 0 { log("\(resumed) Upload(s) gehen nach der Anmeldung weiter") }
                save()
                pump()
            } catch AuthError.cancelled {
                log("Anmeldung abgebrochen")
            } catch let error as AuthError {
                log("WARNUNG: Anmeldung fehlgeschlagen – \(error.text)")
                notice = Notice(title: "Anmeldung fehlgeschlagen", message: error.text)
            } catch {
                log("WARNUNG: Anmeldung fehlgeschlagen – \(error.localizedDescription)")
                notice = Notice(title: "Anmeldung fehlgeschlagen", message: error.localizedDescription)
            }
        }
    }

    func cancelSignIn() {
        GoogleAuth.shared.cancelSignIn()
    }

    func signOut(_ channelID: String) {
        guard let account = account(channelID) else { return }
        if let activeItem, activeItem.channelID == channelID { pause(activeItem.id) }
        accounts.removeAll { $0.channelID == channelID }
        if editor.channelID == channelID { editor.channelID = nil }
        if settings.targetChannelID == channelID { settings.targetChannelID = accounts.first?.channelID }
        for index in items.indices where items[index].channelID == channelID && items[index].isActive {
            items[index].state = .paused
        }
        // Videos waiting for a new sign-in of this channel no longer do: the channel is gone.
        for index in items.indices where items[index].channelID == channelID && items[index].state == .needsLogin {
            items[index].state = .paused
        }
        clearLoginProblemIfSolved()
        log("Kanal „\(account.channelTitle)“ abgemeldet")
        save()
        Task { await GoogleAuth.shared.signOut(channelID: channelID) }
    }

    // MARK: Videos

    func chooseVideos() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie, .avi, .folder]
        panel.prompt = "Hinzufügen"
        panel.message = "Videos oder Ordner mit Videos (ohne Unterordner)"
        guard panel.runModal() == .OK else { return }
        add(panel.urls)
    }

    /// Adds video files, and the videos directly inside folders, sorted by name. Files already in
    /// the list are skipped.
    func add(_ urls: [URL]) {
        var files: [URL] = []
        var ignored = 0
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                let contents = (try? FileManager.default.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])) ?? []
                for file in contents where (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    if VideoItem.isVideo(file) { files.append(file) } else { ignored += 1 }
                }
            } else if VideoItem.isVideo(url) {
                files.append(url)
            } else {
                ignored += 1
            }
        }
        files.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        var known = Set(items.map(\.path))
        var added = 0
        var duplicates = 0
        for file in files {
            let path = file.standardizedFileURL.path
            guard !known.contains(path) else {
                duplicates += 1
                continue
            }
            guard let info = Store.fileInfo(file), info.size > 0 else {
                ignored += 1
                continue
            }
            items.append(VideoItem(path: path, fileSize: info.size, modified: info.modified))
            // A file chosen together with its folder comes twice.
            known.insert(path)
            added += 1
        }
        var parts = ["\(added) \(added == 1 ? "Video" : "Videos") hinzugefügt"]
        if duplicates > 0 { parts.append("\(duplicates) schon in der Liste") }
        if ignored > 0 { parts.append("\(ignored) andere \(ignored == 1 ? "Datei" : "Dateien") übersprungen") }
        let text = parts.joined(separator: ", ")
        log(text)
        showBanner(text)
        save()
    }

    func setMetadata(_ id: UUID, title: String?, description: String?) {
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].isEditable else { return }
        let fromTemplateTitle = templateTitle(items[index].fileName)
        let newTitle = title.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        items[index].customTitle = newTitle == fromTemplateTitle ? nil : newTitle
        let effectiveTitle = items[index].customTitle ?? fromTemplateTitle
        let fromTemplateDescription = Metadata.description(template: settings.descriptionTemplate, title: effectiveTitle,
                                                           fileName: items[index].fileName)
        let newDescription = description.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        items[index].customDescription = newDescription == fromTemplateDescription ? nil : newDescription
        save()
    }

    func setChannel(_ id: UUID, channelID: String) {
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].sessionURL == nil,
              items[index].state != .done, items[index].state != .running else { return }
        items[index].channelID = channelID
        save()
    }

    // MARK: Controls

    /// Queues every startable video for the chosen channel (videos with a session keep theirs).
    func startAll() {
        guard let target = targetAccount else {
            notice = Notice(title: "Kein Kanal gewählt", message: "Bitte zuerst unter „Google-Konto“ einen Kanal anmelden.")
            return
        }
        let list = startable
        let skipped = items.filter { $0.isEditable && !problems($0).isEmpty && $0.state != .done }.count
        for item in list {
            guard let index = items.firstIndex(where: { $0.id == item.id }) else { continue }
            if items[index].sessionURL == nil { items[index].channelID = target.channelID }
            items[index].state = .queued
            items[index].message = nil
            retryAt[item.id] = nil
        }
        failures = 0
        clearLoginProblemIfSolved()
        log("\(list.count) Video(s) eingereiht für „\(target.channelTitle)“"
            + (skipped > 0 ? ", \(skipped) mit Problemen bleiben stehen" : ""))
        if skipped > 0 {
            showBanner("\(skipped) \(skipped == 1 ? "Video bleibt" : "Videos bleiben") stehen: Titel oder Beschreibung "
                       + "würde YouTube ablehnen.")
        }
        save()
        pump()
    }

    func start(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }), problems(items[index]).isEmpty,
              [.ready, .paused, .failed, .needsLogin].contains(items[index].state) else { return }
        if items[index].sessionURL == nil || items[index].channelID == nil {
            guard let target = account(items[index].channelID) ?? targetAccount else {
                notice = Notice(title: "Kein Kanal gewählt", message: "Bitte zuerst unter „Google-Konto“ einen Kanal anmelden.")
                return
            }
            items[index].channelID = target.channelID
        }
        items[index].state = .queued
        items[index].message = nil
        retryAt[id] = nil
        failures = 0
        sessionLosses[id] = nil
        clearLoginProblemIfSolved()
        save()
        pump()
    }

    /// The hint about a new sign-in goes once no video waits for one any more.
    private func clearLoginProblemIfSolved() {
        if !items.contains(where: { $0.state == .needsLogin }) { loginProblem = nil }
    }

    func pause(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].isActive else { return }
        items[index].state = .paused
        retryAt[id] = nil
        if activeID == id { task?.cancel() }
        save()
        updateActivity()
    }

    func pauseAll() {
        for item in items where item.isActive { pause(item.id) }
    }

    func resumeAll() {
        for item in items where [.paused, .failed, .needsLogin, .waiting].contains(item.state) {
            if item.state == .waiting {
                retryAt[item.id] = Date()
            } else {
                start(item.id)
            }
        }
    }

    /// Ignores the reported daily limit and tries right away.
    func tryAgainNow() {
        limitUntil = nil
        limitReason = nil
        failures = 0
        for item in items where item.state == .waiting { retryAt[item.id] = Date() }
        save()
        pump()
    }

    func remove(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items.remove(at: index)
        retryAt[id] = nil
        sessionLosses[id] = nil
        clearLoginProblemIfSolved()
        if activeID == id { task?.cancel() }
        log("\(item.fileName): aus der Liste entfernt")
        save()
        pump()
    }

    func removeDone() {
        let count = items.filter { $0.state == .done }.count
        items.removeAll { $0.state == .done }
        log("\(count) fertige Video(s) aus der Liste entfernt")
        save()
    }

    // MARK: Queue

    private func pump() {
        defer { updateActivity() }
        guard !quitting, activeID == nil, online, client != nil else { return }
        if let limitUntil, limitUntil > Date() { return }
        // Keeps the order of the list: while an earlier video waits for its next attempt, nothing
        // overtakes it (YouTube sorts uploads by time).
        guard let next = items.first(where: { $0.state == .queued || $0.state == .waiting }),
              next.state == .queued else { return }
        begin(next.id)
    }

    private func begin(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }), let client else { return }
        var item = items[index]
        guard let channelID = item.channelID, let account = account(channelID) else {
            items[index].state = .needsLogin
            items[index].message = "Der Zielkanal ist nicht mehr angemeldet."
            log("\(item.fileName): Zielkanal nicht angemeldet")
            save()
            pump()
            return
        }
        let title = self.title(item)
        let description = self.description(item)
        item.state = .running
        item.message = nil
        items[index] = item

        activeID = id
        attemptStartBytes = item.sentBytes
        samples = []
        speed = nil
        liveBytes = nil
        log("\(item.fileName): \(item.sessionURL == nil ? "Upload beginnt" : "wird fortgesetzt") → „\(account.channelTitle)“")
        save()

        let job = Upload.Job(
            file: item.url, size: item.fileSize, modified: item.modified, sessionURL: item.sessionURL,
            channelID: channelID, title: title, description: description, tags: tags, categoryID: settings.categoryID,
            privacy: settings.privacy.rawValue, madeForKids: settings.madeForKids, language: settings.language,
            notifySubscribers: settings.notifySubscribers)
        let upload = Upload(job: job, client: client) { event in AppModel.shared.event(id, event, title, description) }
        task = Task {
            let outcome = await upload.run()
            AppModel.shared.finish(id, outcome)
        }
    }

    private func event(_ id: UUID, _ event: Upload.Event, _ title: String, _ description: String) {
        guard activeID == id, let index = items.firstIndex(where: { $0.id == id }) else { return }
        let now = Date()
        switch event {
        case .session(let url):
            items[index].sessionURL = url
            items[index].sessionStarted = now
            items[index].sentTitle = title
            items[index].sentDescription = description
            items[index].sentBytes = 0
            quota.count(now)
            save()
            return
        case .confirmed(let bytes):
            items[index].sentBytes = bytes
            liveBytes = bytes
            save()
        case .progress(let bytes):
            liveBytes = bytes
        }
        let bytes = liveBytes ?? items[index].sentBytes
        samples.append((now, bytes))
        samples.removeAll { now.timeIntervalSince($0.time) > 30 }
        if let first = samples.first, now.timeIntervalSince(first.time) >= 2 {
            speed = max(0, Double(bytes - first.bytes) / now.timeIntervalSince(first.time))
        }
        updateBadge()
    }

    private func finish(_ id: UUID, _ outcome: Upload.Outcome) {
        guard activeID == id, !quitting else { return }
        task = nil
        activeID = nil
        speed = nil
        liveBytes = nil
        samples = []
        defer {
            save()
            updateBadge()
            pump()
        }
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let name = items[index].fileName
        if items[index].sentBytes > attemptStartBytes {
            failures = 0
            sessionLosses[id] = nil
        }

        switch outcome {
        case .finished(let videoID):
            items[index].state = .done
            items[index].videoID = videoID
            items[index].sentBytes = items[index].fileSize
            items[index].finishedAt = Date()
            items[index].message = nil
            items[index].sessionURL = nil
            failures = 0
            sessionLosses[id] = nil
            log("\(name): fertig, Video-ID \(videoID)")
            if !items.contains(where: { $0.isActive }) {
                NSApp?.requestUserAttention(.informationalRequest)
            }
        case .cancelled:
            if items[index].state == .running { items[index].state = .paused }
            log("\(name): angehalten bei \(Fmt.size(items[index].sentBytes))")
        case .sessionLost:
            items[index].sessionURL = nil
            items[index].sessionStarted = nil
            items[index].sentTitle = nil
            items[index].sentDescription = nil
            items[index].sentBytes = 0
            let losses = (sessionLosses[id] ?? 0) + 1
            sessionLosses[id] = losses
            if losses >= 3 {
                sessionLosses[id] = nil
                if items[index].state == .running { items[index].state = .failed }
                items[index].message = "YouTube verwirft die Upload-Sitzung immer wieder."
                log("\(name): WARNUNG: YouTube kennt die Upload-Sitzung zum \(losses). Mal nicht mehr – angehalten")
            } else {
                if items[index].state == .running { items[index].state = .queued }
                log("\(name): YouTube kennt die Upload-Sitzung nicht mehr, beginnt von vorn")
            }
        case .limit(let text):
            let until = QuotaCounter.nextReset(after: Date()).addingTimeInterval(5 * 60)
            limitUntil = until
            limitReason = text
            if items[index].state == .running { items[index].state = .queued }
            log("\(name): \(text) – weiter ab \(Fmt.moment(until))")
        case .needsLogin(let text):
            // The other videos of this channel would fail the same way; other channels go on.
            let channelID = items[index].channelID
            for other in items.indices where other == index
                || (items[other].channelID == channelID && [.queued, .waiting].contains(items[other].state)) {
                items[other].state = .needsLogin
                items[other].message = text
                retryAt[items[other].id] = nil
            }
            let channel = account(channelID)?.channelTitle ?? "den Kanal"
            loginProblem = "„\(channel)“ muss neu angemeldet werden. \(text)"
            log("\(name): WARNUNG: \(text)")
            notice = Notice(title: "Neue Anmeldung nötig",
                            message: "\(text)\n\nUnter „Google-Konto“ auf „Neu anmelden“ klicken und dort „\(channel)“ "
                                + "wählen. Der Upload geht danach an derselben Stelle weiter.")
        case .failed(let text, let retry):
            if retry && items[index].state == .running {
                let delay = Self.retryDelays[min(failures, Self.retryDelays.count - 1)]
                failures += 1
                items[index].state = .waiting
                items[index].message = text
                retryAt[id] = Date().addingTimeInterval(delay)
                log("\(name): \(text) bei \(Fmt.size(items[index].sentBytes)) – neuer Versuch in \(Fmt.duration(delay))")
            } else if !retry {
                items[index].state = .failed
                items[index].message = text
                log("\(name): WARNUNG: \(text)")
            }
        }
    }

    private func tick() {
        let now = Date()
        if online {
            for (id, date) in retryAt where date <= now {
                retryAt[id] = nil
                if let index = items.firstIndex(where: { $0.id == id }), items[index].state == .waiting {
                    items[index].state = .queued
                }
            }
        }
        if let limitUntil, limitUntil <= now {
            self.limitUntil = nil
            limitReason = nil
            log("Neuer YouTube-Tag – Uploads gehen weiter")
            save()
        }
        if let banner, banner.until <= now { self.banner = nil }
        // Without progress the shown rate falls towards zero instead of freezing.
        if activeID != nil, let last = samples.last, now.timeIntervalSince(last.time) > 5 {
            samples.append((now, last.bytes))
            samples.removeAll { now.timeIntervalSince($0.time) > 30 }
            if let first = samples.first, now.timeIntervalSince(first.time) > 0 {
                speed = max(0, Double(last.bytes - first.bytes) / now.timeIntervalSince(first.time))
            }
        }
        pump()
    }

    private func networkChanged(_ ok: Bool) {
        guard ok != online else { return }
        online = ok
        log(ok ? "Internetverbindung wieder da" : "Keine Internetverbindung")
        if ok {
            let soon = Date().addingTimeInterval(3)
            for item in items where item.state == .waiting { retryAt[item.id] = soon }
            failures = 0
        }
    }

    /// Prevents idle sleep (or just App Nap) while there is work to do.
    private func updateActivity() {
        guard items.contains(where: { $0.isActive }) else {
            activityToken = nil
            return
        }
        guard activityToken == nil else { return }
        let options: ProcessInfo.ActivityOptions = settings.keepAwake
            ? [.userInitiated, .idleSystemSleepDisabled]
            : .userInitiatedAllowingIdleSystemSleep
        activityToken = ProcessInfo.processInfo.beginActivity(options: options, reason: "YouTube-Upload")
    }

    private func updateBadge() {
        guard let app = NSApp else { return }
        let label = activeItem.map { Fmt.percent(Double(sentBytes($0)) / Double(max($0.fileSize, 1))) }
        if app.dockTile.badgeLabel != label { app.dockTile.badgeLabel = label }
    }

    /// Queues the running upload again so it continues on the next launch.
    func prepareForQuit() {
        quitting = true
        if let activeID, let index = items.firstIndex(where: { $0.id == activeID }) {
            items[index].state = .queued
            log("\(items[index].fileName): beim Beenden unterbrochen bei \(Fmt.size(items[index].sentBytes))")
        }
        task?.cancel()
        save()
    }

    // MARK: Finder and YouTube

    func reveal(_ item: VideoItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    func openOnYouTube(_ item: VideoItem) {
        if let url = item.studioURL { NSWorkspace.shared.open(url) }
    }

    func openLog() {
        NSWorkspace.shared.open(AppPaths.logFile)
    }

    func showBanner(_ text: String) {
        banner = Banner(text: text, until: Date().addingTimeInterval(7))
    }

    // MARK: Helpers

    func log(_ message: String) {
        let line = "\(Fmt.stamp.string(from: Date())) \(message)"
        LogFile.append(line)
        logLines.append(line)
        if logLines.count > 300 { logLines.removeFirst(logLines.count - 300) }
    }

    private func save() {
        var snapshot = Store.Snapshot()
        snapshot.items = items
        snapshot.settings = settings
        snapshot.accounts = accounts
        snapshot.quota = quota
        snapshot.limitUntil = limitUntil
        snapshot.limitReason = limitReason
        Store.save(snapshot)
    }
}
