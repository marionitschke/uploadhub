import Foundation

/// Google's addresses. Tests point all of them to a local server (`UPLOADHUB_GOOGLE`, only together
/// with `UPLOADHUB_HOME`), so a test run never reaches Google.
enum Endpoints {
    static let testBase: String? = AppPaths.isTest ? ProcessInfo.processInfo.environment["UPLOADHUB_GOOGLE"] : nil

    static var authorize: URL { URL(string: (testBase ?? "https://accounts.google.com") + "/o/oauth2/v2/auth")! }
    static var token: URL { URL(string: testBase.map { "\($0)/token" } ?? "https://oauth2.googleapis.com/token")! }
    static var revoke: URL { URL(string: testBase.map { "\($0)/revoke" } ?? "https://oauth2.googleapis.com/revoke")! }
    static var api: String { (testBase ?? "https://www.googleapis.com") + "/youtube/v3" }
    static var upload: String { (testBase ?? "https://www.googleapis.com") + "/upload/youtube/v3" }
}

/// An error answer of a Google API: `{"error": {"code": 403, "message": …, "errors": [{"reason": …}]}}`.
struct GoogleError {
    var status: Int
    var reason: String?
    var message: String?

    init(status: Int, data: Data) {
        self.status = status
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let error = json?["error"] as? [String: Any]
        message = error?["message"] as? String
        reason = (error?["errors"] as? [[String: Any]])?.first?["reason"] as? String
            ?? (error?["status"] as? String)
    }

    /// Short German text for the log and the list.
    var text: String {
        switch reason {
        case "quotaExceeded": return "Tageskontingent der YouTube-API aufgebraucht"
        case "uploadLimitExceeded": return "Upload-Limit des Kanals erreicht"
        case "rateLimitExceeded", "userRateLimitExceeded": return "Zu viele Anfragen in kurzer Zeit"
        case "accessNotConfigured", "SERVICE_DISABLED":
            return "Die YouTube Data API v3 ist im Cloud-Projekt nicht aktiviert"
        case "youtubeSignupRequired": return "Zu diesem Konto gibt es keinen YouTube-Kanal"
        case "invalidTitle": return "YouTube lehnt den Titel ab"
        case "invalidDescription": return "YouTube lehnt die Beschreibung ab"
        case "invalidTags": return "YouTube lehnt die Tags ab"
        case "invalidCategoryId": return "YouTube lehnt die Kategorie ab"
        case "insufficientPermissions", "ACCESS_TOKEN_SCOPE_INSUFFICIENT":
            return "Der Anmeldung fehlt die Berechtigung zum Hochladen"
        default:
            let detail = message.map { ": \($0)" } ?? ""
            return "YouTube antwortet mit HTTP \(status)\(reason.map { " (\($0))" } ?? "")\(detail)"
        }
    }
}

enum YouTubeAPI {
    /// For short API calls (sign-in, channel); uploads have their own session.
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    /// The channel the token belongs to (`channels.list` with `mine=true`, 1 quota unit).
    static func myChannel(accessToken: String) async throws -> (id: String, title: String) {
        var request = URLRequest(url: URL(string: "\(Endpoints.api)/channels?part=snippet&mine=true")!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw AuthError.network(Upload.describe(error))
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw AuthError.failed(GoogleError(status: status, data: data).text) }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard let item = (json?["items"] as? [[String: Any]])?.first, let id = item["id"] as? String else {
            throw AuthError.failed("Zu diesem Konto gibt es keinen YouTube-Kanal. Bei der Anmeldung den Kanal wählen, "
                                   + "auf den hochgeladen werden soll.")
        }
        let title = (item["snippet"] as? [String: Any])?["title"] as? String ?? id
        return (id, title)
    }

    // MARK: Videos already on the channel

    /// What went wrong while reading or changing videos on the channel.
    enum ChannelError: Error, Equatable {
        case needsLogin(String)
        case network(String)
        /// The API's daily units are used up (resets at midnight Pacific Time).
        case quota
        /// The sign-in lacks „YouTube-Konto verwalten“.
        case permission
        case failed(String)

        /// YouTube answered, but said no (as opposed to no answer, no sign-in or no quota).
        var isRefusal: Bool {
            switch self {
            case .failed, .permission: return true
            case .needsLogin, .network, .quota: return false
            }
        }

        var text: String {
            switch self {
            case .needsLogin(let text), .network(let text), .failed(let text): return text
            case .quota: return "Das Tageskontingent der YouTube-API ist aufgebraucht."
            case .permission:
                return "Der Anmeldung fehlt die Berechtigung „YouTube-Konto verwalten“. Bitte den Kanal neu anmelden "
                    + "und auf Googles Seite alle Häkchen setzen."
            }
        }
    }

    /// Reads all videos of the channel (uploads playlist, then the videos in batches of 50; about
    /// 1 unit per 25 videos) and returns the private ones, newest first, plus how many others exist.
    static func privateVideos(channelID: String, client: GoogleClient) async throws -> (videos: [RemoteVideo], others: Int) {
        let channels = try await call("GET", "channels?part=contentDetails&mine=true", channelID: channelID, client: client)
        guard let channel = (channels["items"] as? [[String: Any]])?.first,
              let uploads = ((channel["contentDetails"] as? [String: Any])?["relatedPlaylists"] as? [String: Any])?["uploads"]
                as? String else {
            throw ChannelError.failed("YouTube nennt für diesen Kanal keine Liste der hochgeladenen Videos.")
        }
        var ids: [String] = []
        var pageToken: String?
        repeat {
            var path = "playlistItems?part=contentDetails&maxResults=50&playlistId=\(escape(uploads))"
            if let pageToken { path += "&pageToken=\(escape(pageToken))" }
            // A channel without any upload has no such playlist (404): an empty list, not an error.
            let page = try await call("GET", path, missingIsEmpty: true, channelID: channelID, client: client)
            for item in page["items"] as? [[String: Any]] ?? [] {
                if let id = (item["contentDetails"] as? [String: Any])?["videoId"] as? String, !ids.contains(id) {
                    ids.append(id)
                }
            }
            pageToken = page["nextPageToken"] as? String
        } while pageToken != nil

        var videos: [RemoteVideo] = []
        var others = 0
        // The file name (fileDetails) is a nice-to-have; if YouTube refuses that part, read without it.
        var parts = "snippet,status,fileDetails"
        for start in stride(from: 0, to: ids.count, by: 50) {
            let batch = ids[start..<min(start + 50, ids.count)].joined(separator: ",")
            let page: [String: Any]
            do {
                page = try await call("GET", "videos?part=\(parts)&maxResults=50&id=\(escape(batch))",
                                      channelID: channelID, client: client)
            } catch let error as ChannelError {
                guard parts.hasSuffix("fileDetails"), error.isRefusal else { throw error }
                parts = "snippet,status"
                page = try await call("GET", "videos?part=\(parts)&maxResults=50&id=\(escape(batch))",
                                      channelID: channelID, client: client)
            }
            for item in page["items"] as? [[String: Any]] ?? [] {
                guard let video = RemoteVideo(item) else { continue }
                if video.privacy == "private" { videos.append(video) } else { others += 1 }
            }
        }
        videos.sort { ($0.published ?? .distantPast) > ($1.published ?? .distantPast) }
        return (videos, others)
    }

    /// Sets title and description (`videos.update`, 50 units). `part=snippet` replaces the whole
    /// snippet, so tags, category and language go back unchanged; anything left out would be deleted.
    static func updateSnippet(_ video: RemoteVideo, title: String, description: String,
                              channelID: String, client: GoogleClient) async throws -> RemoteVideo {
        var snippet: [String: Any] = ["title": title, "description": description, "categoryId": video.categoryID]
        if let tags = video.tags { snippet["tags"] = tags }
        if let language = video.defaultLanguage { snippet["defaultLanguage"] = language }
        if let language = video.defaultAudioLanguage { snippet["defaultAudioLanguage"] = language }
        let body = try JSONSerialization.data(withJSONObject: ["id": video.id, "snippet": snippet])
        let answer = try await call("PUT", "videos?part=snippet", body: body, channelID: channelID, client: client)
        var updated = video
        let returned = answer["snippet"] as? [String: Any]
        updated.title = returned?["title"] as? String ?? title
        updated.description = returned?["description"] as? String ?? description
        return updated
    }

    private static func escape(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? text
    }

    /// One authorized JSON request; a token Google rejects is refreshed once.
    private static func call(_ method: String, _ path: String, body: Data? = nil, missingIsEmpty: Bool = false,
                             channelID: String, client: GoogleClient) async throws -> [String: Any] {
        for attempt in 0..<2 {
            let token: String
            do {
                token = try await GoogleAuth.shared.accessToken(channelID: channelID, client: client,
                                                                forceRefresh: attempt > 0)
            } catch let error as AuthError {
                switch error {
                case .needsLogin(let text): throw ChannelError.needsLogin(text)
                case .network(let text): throw ChannelError.network(text)
                default: throw ChannelError.failed(error.text)
                }
            }
            var request = URLRequest(url: URL(string: "\(Endpoints.api)/\(path)")!)
            request.httpMethod = method
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let body {
                request.httpBody = body
                request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            }
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                throw ChannelError.network(Upload.describe(error))
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 && attempt == 0 { continue }
            if (200..<300).contains(status) {
                return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            }
            if status == 404 && missingIsEmpty { return [:] }
            let error = GoogleError(status: status, data: data)
            switch (status, error.reason) {
            case (401, _): throw ChannelError.needsLogin("Google nimmt die Anmeldung für diesen Kanal nicht mehr an.")
            case (_, "quotaExceeded"), (_, "dailyLimitExceeded"): throw ChannelError.quota
            case (_, "insufficientPermissions"), (_, "ACCESS_TOKEN_SCOPE_INSUFFICIENT"): throw ChannelError.permission
            case (_, "forbidden") where method != "GET": throw ChannelError.permission
            default: throw ChannelError.failed(error.text)
            }
        }
        throw ChannelError.needsLogin("Google nimmt die Anmeldung für diesen Kanal nicht mehr an.")
    }
}

/// A video already on the channel, as `videos.list` returns it.
struct RemoteVideo: Identifiable, Equatable {
    var id: String
    var title: String
    var description: String
    var tags: [String]?
    var categoryID: String
    var defaultLanguage: String?
    var defaultAudioLanguage: String?
    var privacy: String
    /// The name of the uploaded file; YouTube gives it only to the channel owner.
    var fileName: String?
    var published: Date?

    var studioURL: URL { URL(string: "https://studio.youtube.com/video/\(id)/edit")! }

    init(id: String, title: String, description: String = "", tags: [String]? = nil, categoryID: String = "22",
         defaultLanguage: String? = nil, defaultAudioLanguage: String? = nil, privacy: String = "private",
         fileName: String? = nil, published: Date? = nil) {
        self.id = id
        self.title = title
        self.description = description
        self.tags = tags
        self.categoryID = categoryID
        self.defaultLanguage = defaultLanguage
        self.defaultAudioLanguage = defaultAudioLanguage
        self.privacy = privacy
        self.fileName = fileName
        self.published = published
    }

    init?(_ item: [String: Any]) {
        guard let id = item["id"] as? String, let snippet = item["snippet"] as? [String: Any] else { return nil }
        let status = item["status"] as? [String: Any]
        let file = (item["fileDetails"] as? [String: Any])?["fileName"] as? String
        self.init(id: id,
                  title: snippet["title"] as? String ?? "",
                  description: snippet["description"] as? String ?? "",
                  tags: snippet["tags"] as? [String],
                  categoryID: snippet["categoryId"] as? String ?? "22",
                  defaultLanguage: snippet["defaultLanguage"] as? String,
                  defaultAudioLanguage: snippet["defaultAudioLanguage"] as? String,
                  privacy: status?["privacyStatus"] as? String ?? "",
                  fileName: file.flatMap { $0.isEmpty ? nil : $0 },
                  published: (snippet["publishedAt"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) })
    }
}

private extension CharacterSet {
    /// Query values: unreserved characters plus "," (lists of IDs stay readable).
    static let urlQueryValueAllowed: CharacterSet = {
        CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~,")
    }()
}
