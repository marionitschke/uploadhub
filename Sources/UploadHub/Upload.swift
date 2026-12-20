import Foundation

/// One upload attempt for one video, with YouTube's resumable upload protocol:
///
/// 1. Without a session, `POST …/videos?uploadType=resumable` sends title, description and status
///    and returns the session URL (Location). The model saves it before any byte goes out.
/// 2. With a session, `PUT <session>` with `Content-Range: bytes */<size>` asks how much Google
///    already has (308 + `Range`), or returns the finished video (200/201).
/// 3. The file goes out in chunks (multiples of 256 KiB); after each chunk Google confirms what it
///    stored. A dropped connection loses at most the chunk in flight.
///
/// 401 refreshes the access token once per request; 404/410 means Google forgot the session.
final class Upload: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    enum Outcome: Equatable {
        case finished(videoID: String)
        case cancelled
        case needsLogin(String)
        /// Daily quota or the channel's upload limit: wait until Google resets it.
        case limit(String)
        /// Google no longer knows the session: start over with a new one.
        case sessionLost
        /// `retry: false` when waiting won't help.
        case failed(String, retry: Bool)
    }

    enum Event {
        /// A new session; from now on title and description are fixed.
        case session(URL)
        /// Bytes Google confirmed.
        case confirmed(Int64)
        /// Bytes confirmed plus the part of the running chunk already sent.
        case progress(Int64)
    }

    struct Job {
        var file: URL
        var size: Int64
        var modified: Date
        var sessionURL: URL?
        var channelID: String
        var title: String
        var description: String
        var tags: [String]
        var categoryID: String
        var privacy: String
        var madeForKids: Bool
        var language: String
        var notifySubscribers: Bool
    }

    /// 8 MiB; tests make it smaller with UPLOADHUB_CHUNK.
    static let chunkSize: Int64 = {
        if AppPaths.isTest, let value = ProcessInfo.processInfo.environment["UPLOADHUB_CHUNK"].flatMap({ Int64($0) }) {
            return max(256 << 10, value / (256 << 10) * (256 << 10))
        }
        return 8 << 20
    }()

    private struct Stop: Error {
        let outcome: Outcome
    }

    private enum Answer {
        case done(String)
        case offset(Int64)
    }

    private let job: Job
    private let client: GoogleClient
    private let onEvent: @MainActor (Event) -> Void
    private let session: URLSession
    private var chunkStart: Int64 = 0
    private var lastProgress = Date.distantPast
    private var token = ""

    init(job: Job, client: GoogleClient, onEvent: @escaping @MainActor (Event) -> Void) {
        self.job = job
        self.client = client
        self.onEvent = onEvent
        let config = URLSessionConfiguration.ephemeral
        // Time without any data flowing before the attempt counts as dropped.
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 24 * 3600
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        session = URLSession(configuration: config)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    func run() async -> Outcome {
        do {
            guard let info = Store.fileInfo(job.file) else {
                return .failed("Datei nicht gefunden: \(Fmt.path(job.file)). Ist das Laufwerk angeschlossen?", retry: false)
            }
            guard info.size == job.size, abs(info.modified.timeIntervalSince(job.modified)) < 2 else {
                return .failed("Die Datei hat sich seit dem Hinzufügen geändert. Bitte entfernen und neu hinzufügen.",
                               retry: false)
            }
            token = try await accessToken(force: false)
            let sessionURL: URL
            var offset: Int64
            if let existing = job.sessionURL {
                sessionURL = existing
                switch try await exchange({ self.statusRequest(existing) }) {
                case .done(let id): return .finished(videoID: id)
                case .offset(let confirmed): offset = confirmed
                }
            } else {
                sessionURL = try await createSession()
                await onEvent(.session(sessionURL))
                offset = 0
            }
            await onEvent(.confirmed(offset))

            while offset < job.size {
                try Task.checkCancellation()
                let end = min(offset + Self.chunkSize, job.size)
                let chunk = try read(offset..<end)
                chunkStart = offset
                let start = offset
                switch try await exchange({ self.chunkRequest(sessionURL, start: start, end: end) }, body: chunk) {
                case .done(let id): return .finished(videoID: id)
                case .offset(let confirmed):
                    offset = confirmed
                    await onEvent(.confirmed(confirmed))
                    // Nothing new stored: wait before the next attempt instead of sending the same part in a loop.
                    guard confirmed > start else {
                        return .failed("YouTube hat den gesendeten Teil nicht gespeichert", retry: true)
                    }
                }
            }
            // Everything confirmed but no final answer: ask once more.
            switch try await exchange({ self.statusRequest(sessionURL) }) {
            case .done(let id): return .finished(videoID: id)
            case .offset: return .failed("YouTube hat das Video nicht abgeschlossen", retry: true)
            }
        } catch let stop as Stop {
            return stop.outcome
        } catch is CancellationError {
            return .cancelled
        } catch let error as URLError where error.code == .cancelled {
            return .cancelled
        } catch {
            return Task.isCancelled ? .cancelled : .failed(Self.describe(error), retry: true)
        }
    }

    // MARK: Requests

    private func createSession() async throws -> URL {
        var snippet: [String: Any] = ["title": job.title, "description": job.description, "categoryId": job.categoryID]
        if !job.tags.isEmpty { snippet["tags"] = job.tags }
        if !job.language.isEmpty {
            snippet["defaultLanguage"] = job.language
            snippet["defaultAudioLanguage"] = job.language
        }
        let metadata: [String: Any] = [
            "snippet": snippet,
            "status": ["privacyStatus": job.privacy, "selfDeclaredMadeForKids": job.madeForKids],
        ]
        let body = try JSONSerialization.data(withJSONObject: metadata)
        var components = URLComponents(string: "\(Endpoints.upload)/videos")!
        components.queryItems = [
            URLQueryItem(name: "uploadType", value: "resumable"),
            URLQueryItem(name: "part", value: "snippet,status"),
            URLQueryItem(name: "notifySubscribers", value: job.notifySubscribers ? "true" : "false"),
        ]
        for attempt in 0..<2 {
            var request = URLRequest(url: components.url!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            request.setValue(String(job.size), forHTTPHeaderField: "X-Upload-Content-Length")
            request.setValue("video/*", forHTTPHeaderField: "X-Upload-Content-Type")
            let (data, response) = try await session.upload(for: request, from: body)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 && attempt == 0 {
                token = try await accessToken(force: true)
                continue
            }
            guard status == 200 || status == 201 else { throw Stop(outcome: Self.outcome(status: status, data: data)) }
            guard let location = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"),
                  let url = URL(string: location) else {
                throw Stop(outcome: .failed("YouTube hat keine Upload-Adresse geschickt", retry: true))
            }
            return url
        }
        throw Stop(outcome: .needsLogin("Google nimmt die Anmeldung nicht an."))
    }

    private func statusRequest(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("bytes */\(job.size)", forHTTPHeaderField: "Content-Range")
        return request
    }

    private func chunkRequest(_ url: URL, start: Int64, end: Int64) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("video/*", forHTTPHeaderField: "Content-Type")
        request.setValue("bytes \(start)-\(end - 1)/\(job.size)", forHTTPHeaderField: "Content-Range")
        return request
    }

    /// Sends a PUT to the session and interprets the answer; one retry with a fresh token on 401.
    private func exchange(_ build: () -> URLRequest, body: Data = Data()) async throws -> Answer {
        for attempt in 0..<2 {
            let (data, response) = try await session.upload(for: build(), from: body, delegate: body.isEmpty ? nil : self)
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            switch status {
            case 200, 201:
                let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                guard let id = json?["id"] as? String else {
                    throw Stop(outcome: .failed("YouTube meldet das Video als fertig, aber ohne Video-ID", retry: false))
                }
                return .done(id)
            case 308:
                return .offset(Self.confirmedBytes(http?.value(forHTTPHeaderField: "Range")))
            case 401 where attempt == 0:
                token = try await accessToken(force: true)
            case 404, 410:
                throw Stop(outcome: .sessionLost)
            default:
                throw Stop(outcome: Self.outcome(status: status, data: data))
            }
        }
        throw Stop(outcome: .needsLogin("Google nimmt die Anmeldung nicht an."))
    }

    private func accessToken(force: Bool) async throws -> String {
        do {
            return try await GoogleAuth.shared.accessToken(channelID: job.channelID, client: client, forceRefresh: force)
        } catch let error as AuthError {
            switch error {
            case .needsLogin(let text), .keychain(let text): throw Stop(outcome: .needsLogin(text))
            case .network(let text): throw Stop(outcome: .failed(text, retry: true))
            case .failed(let text): throw Stop(outcome: .failed(text, retry: false))
            case .cancelled: throw Stop(outcome: .cancelled)
            }
        }
    }

    private func read(_ range: Range<Int64>) throws -> Data {
        do {
            let handle = try FileHandle(forReadingFrom: job.file)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(range.lowerBound))
            let data = try handle.read(upToCount: Int(range.count)) ?? Data()
            guard data.count == range.count else {
                throw Stop(outcome: .failed("Die Datei ist kürzer als beim Hinzufügen", retry: false))
            }
            return data
        } catch let stop as Stop {
            throw stop
        } catch {
            throw Stop(outcome: .failed("Datei lässt sich nicht lesen: \(error.localizedDescription)", retry: false))
        }
    }

    // MARK: URLSessionTaskDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        let now = Date()
        guard now.timeIntervalSince(lastProgress) >= 0.25 else { return }
        lastProgress = now
        let bytes = chunkStart + totalBytesSent
        let onEvent = onEvent
        Task { @MainActor in onEvent(.progress(bytes)) }
    }

    // MARK: Helpers

    /// "bytes=0-524287" → 524288; no header: nothing stored yet.
    static func confirmedBytes(_ range: String?) -> Int64 {
        guard let range, let last = range.split(separator: "-").last, let end = Int64(last) else { return 0 }
        return end + 1
    }

    static func outcome(status: Int, data: Data) -> Outcome {
        let error = GoogleError(status: status, data: data)
        switch error.reason {
        case "quotaExceeded", "uploadLimitExceeded":
            return .limit(error.text)
        case "rateLimitExceeded", "userRateLimitExceeded", "backendError", "internalError":
            return .failed(error.text, retry: true)
        case "insufficientPermissions", "ACCESS_TOKEN_SCOPE_INSUFFICIENT", "authError":
            return .needsLogin(error.text)
        default:
            // Rejected even with a fresh token.
            if status == 401 { return .needsLogin("Google nimmt die Anmeldung für diesen Kanal nicht mehr an.") }
            return .failed(error.text, retry: status >= 500 || status == 429 || status == 408 || status == 0)
        }
    }

    static func describe(_ error: Error) -> String {
        guard let urlError = error as? URLError else { return error.localizedDescription }
        switch urlError.code {
        case .notConnectedToInternet: return "Keine Internetverbindung"
        case .networkConnectionLost: return "Verbindung abgebrochen"
        case .timedOut: return "Keine Antwort mehr (Zeitüberschreitung)"
        case .cannotFindHost, .dnsLookupFailed: return "Server nicht erreichbar"
        case .cannotConnectToHost: return "Verbindung zum Server fehlgeschlagen"
        case .secureConnectionFailed: return "Sichere Verbindung fehlgeschlagen"
        default: return urlError.localizedDescription
        }
    }
}
