import AppKit
import CryptoKit
import Foundation
import Network

enum AuthError: Error, Equatable {
    /// No valid sign-in for the channel (none stored, expired, revoked).
    case needsLogin(String)
    /// Connection problem; trying again later may help.
    case network(String)
    /// Everything else, e.g. a rejected client or a missing permission.
    case failed(String)
    case keychain(String)
    case cancelled

    var text: String {
        switch self {
        case .needsLogin(let text), .network(let text), .failed(let text), .keychain(let text): return text
        case .cancelled: return "Anmeldung abgebrochen."
        }
    }
}

/// The OAuth client of a desktop app from the Cloud Console ("installed" in the downloaded JSON).
struct GoogleClient: Codable, Equatable {
    var clientID: String
    var clientSecret: String
    var projectID: String?

    static func read(from url: URL) throws -> GoogleClient {
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AuthError.failed("Die Datei ist keine JSON-Datei aus der Google Cloud Console.")
        }
        if json["web"] != nil {
            throw AuthError.failed("Das ist ein Client vom Typ „Webanwendung“. UploadHub braucht einen Client vom Typ "
                                   + "„Desktopanwendung“ (Google Auth Platform → Clients → Client erstellen).")
        }
        guard let installed = json["installed"] as? [String: Any],
              let id = installed["client_id"] as? String, !id.isEmpty,
              let secret = installed["client_secret"] as? String, !secret.isEmpty else {
            throw AuthError.failed("In der Datei fehlt ein Desktop-Client mit Client-ID und Clientschlüssel.")
        }
        return GoogleClient(clientID: id, clientSecret: secret, projectID: installed["project_id"] as? String)
    }

    static func load() -> GoogleClient? {
        guard let data = try? Data(contentsOf: AppPaths.clientFile) else { return nil }
        return try? JSONDecoder().decode(GoogleClient.self, from: data)
    }

    /// Only readable by the user.
    func save() throws {
        try FileManager.default.createDirectory(at: AppPaths.support, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: AppPaths.clientFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: AppPaths.clientFile.path)
    }
}

/// Sign-in with Google for installed apps: the system browser shows Google's page (account and
/// channel choice, consent), Google redirects to a one-time listener on 127.0.0.1, and the code is
/// exchanged with PKCE for an access and a refresh token. Google does not allow this sign-in inside
/// embedded web views.
@MainActor
final class GoogleAuth {
    static let shared = GoogleAuth()

    /// Opens the sign-in page; tests replace it with a request of their own.
    static var openBrowser: (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// Uploading needs the first; the last („YouTube-Konto verwalten“) is only for changing title and
    /// description of videos already on the channel, so a sign-in without it still uploads.
    static let scopes = ["https://www.googleapis.com/auth/youtube.upload",
                         "https://www.googleapis.com/auth/youtube.readonly",
                         manageScope]
    static let manageScope = "https://www.googleapis.com/auth/youtube"
    /// How long the sign-in waits for the browser.
    static var signInTimeout: Double = 600

    private var accessTokens: [String: (token: String, expires: Date)] = [:]
    private var refreshing: [String: Task<String, Error>] = [:]
    private var receiver: LoopbackReceiver?

    // MARK: Sign-in

    /// Signs in one channel (the one chosen on Google's page) and stores its refresh token.
    func signIn(client: GoogleClient) async throws -> Account {
        receiver?.cancel()
        let receiver = LoopbackReceiver()
        self.receiver = receiver
        defer { if self.receiver === receiver { self.receiver = nil } }

        let state = Self.randomString(24)
        let verifier = Self.randomString(64)
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let port = try await receiver.start(state: state)
        let redirect = "http://127.0.0.1:\(port)"

        var components = URLComponents(url: Endpoints.authorize, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: client.clientID),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: Self.scopes.joined(separator: " ")),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "access_type", value: "offline"),
            // Always show the account/channel choice and the consent, so a second channel can be added
            // and Google hands out a new refresh token.
            URLQueryItem(name: "prompt", value: "select_account consent"),
        ]
        Self.openBrowser(components.url!)
        let timeout = Self.signInTimeout
        Task {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            receiver.cancel(AuthError.failed("Keine Antwort aus dem Browser – die Anmeldung wurde nach "
                                             + "\(Int(timeout / 60)) Minuten abgebrochen."))
        }

        let reply = try await receiver.wait()
        if let error = reply["error"] {
            throw AuthError.failed(error == "access_denied"
                ? "Die Anmeldung wurde abgebrochen (access_denied). Auf der Seite „Google hat diese App nicht "
                    + "überprüft“ bricht der blaue Knopf „Zurück“ ab – bitte noch einmal anmelden und dort auf den "
                    + "Link „Weiter“ klicken. Kommt die Meldung trotzdem, ist das Konto in der Cloud Console unter "
                    + "„Zielgruppe“ nicht als Testnutzer eingetragen (bei einem Brand-Kanal: dessen eigene Adresse)."
                : "Google meldet bei der Anmeldung: \(error)")
        }
        guard let code = reply["code"] else { throw AuthError.failed("Google hat keinen Anmeldecode geschickt.") }

        let tokens = try await tokenRequest([
            "code": code, "client_id": client.clientID, "client_secret": client.clientSecret,
            "redirect_uri": redirect, "grant_type": "authorization_code", "code_verifier": verifier,
        ])
        let granted = Set((tokens.scope ?? "").split(separator: " ").map(String.init))
        guard granted.contains(Self.scopes[0]) else {
            throw AuthError.failed("Die Berechtigung „Videos hochladen“ wurde nicht erteilt. Bitte noch einmal anmelden "
                                   + "und auf Googles Seite das Häkchen dafür setzen.")
        }
        guard let refresh = tokens.refreshToken else {
            throw AuthError.failed("Google hat keine dauerhafte Anmeldung (Refresh-Token) geschickt.")
        }
        let channel = try await YouTubeAPI.myChannel(accessToken: tokens.accessToken)
        try TokenStore.set(refresh, for: channel.id)
        accessTokens[channel.id] = (tokens.accessToken, Date().addingTimeInterval(tokens.expiresIn))
        return Account(channelID: channel.id, channelTitle: channel.title, canEdit: granted.contains(Self.manageScope))
    }

    var isSigningIn: Bool { receiver != nil }

    func cancelSignIn() {
        receiver?.cancel()
    }

    // MARK: Tokens

    /// A valid access token for the channel, refreshed when it expires within two minutes.
    func accessToken(channelID: String, client: GoogleClient, forceRefresh: Bool = false) async throws -> String {
        if !forceRefresh, let cached = accessTokens[channelID], cached.expires > Date().addingTimeInterval(120) {
            return cached.token
        }
        if let running = refreshing[channelID] { return try await running.value }
        let task = Task { () throws -> String in
            guard let refresh = try TokenStore.token(for: channelID) else {
                throw AuthError.needsLogin("Für diesen Kanal ist keine Anmeldung gespeichert.")
            }
            let tokens = try await tokenRequest([
                "refresh_token": refresh, "client_id": client.clientID, "client_secret": client.clientSecret,
                "grant_type": "refresh_token",
            ])
            accessTokens[channelID] = (tokens.accessToken, Date().addingTimeInterval(tokens.expiresIn))
            return tokens.accessToken
        }
        refreshing[channelID] = task
        defer { refreshing[channelID] = nil }
        return try await task.value
    }

    /// Revokes the channel's sign-in at Google (best effort) and forgets it.
    func signOut(channelID: String) async {
        accessTokens[channelID] = nil
        let refresh = try? TokenStore.token(for: channelID)
        // Forget it before the request: a new sign-in to the same channel during it must keep its token.
        try? TokenStore.set(nil, for: channelID)
        if let refresh {
            var request = URLRequest(url: Endpoints.revoke)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Self.form(["token": refresh])
            _ = try? await YouTubeAPI.session.data(for: request)
        }
    }

    // MARK: Helpers

    private struct TokenResponse {
        var accessToken: String
        var expiresIn: Double
        var refreshToken: String?
        var scope: String?
    }

    private func tokenRequest(_ fields: [String: String]) async throws -> TokenResponse {
        var request = URLRequest(url: Endpoints.token)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.form(fields)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await YouTubeAPI.session.data(for: request)
        } catch {
            throw AuthError.network(Upload.describe(error))
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard status == 200, let access = json["access_token"] as? String else {
            let error = json["error"] as? String ?? "HTTP \(status)"
            switch error {
            case "invalid_grant":
                throw AuthError.needsLogin("Die Anmeldung bei Google ist abgelaufen oder wurde widerrufen. "
                                           + "Im Testmodus gilt sie 7 Tage.")
            case "invalid_client", "unauthorized_client":
                throw AuthError.failed("Google lehnt den Client ab (\(error)). Passt die Client-Datei zum Projekt?")
            default:
                if status >= 500 || status == 0 { throw AuthError.network("Google-Anmeldung antwortet mit \(error)") }
                throw AuthError.failed("Google-Anmeldung meldet: \(error)")
            }
        }
        let expires = (json["expires_in"] as? NSNumber)?.doubleValue ?? 3600
        return TokenResponse(accessToken: access, expiresIn: expires, refreshToken: json["refresh_token"] as? String,
                             scope: json["scope"] as? String)
    }

    static func form(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let pairs = fields.sorted { $0.key < $1.key }.map { key, value in
            "\(key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key)="
                + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)
        }
        return Data(pairs.joined(separator: "&").utf8)
    }

    static func randomString(_ bytes: Int) -> String {
        var data = Data(count: bytes)
        _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        return base64URL(data)
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// One-time HTTP listener on 127.0.0.1 for Google's redirect after the sign-in. Answers the browser
/// with a short page and hands over the query parameters (`code`, `state`, or `error`). Requests
/// without the expected `state` (e.g. the favicon) get a 404.
final class LoopbackReceiver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "UploadHub.Anmeldung")
    private var listener: NWListener?
    private var expectedState = ""
    private var result: Result<[String: String], Error>?
    private var waiting: CheckedContinuation<[String: String], Error>?
    private var starting: CheckedContinuation<UInt16, Error>?

    /// Starts listening and returns the port.
    func start(state: String) async throws -> UInt16 {
        expectedState = state
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw AuthError.failed("Der lokale Empfänger für die Anmeldung ließ sich nicht starten: \(error.localizedDescription)")
        }
        self.listener = listener
        return try await withCheckedThrowingContinuation { continuation in
            starting = continuation
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if let port = listener.port?.rawValue { self.started(.success(port)) }
                case .failed(let error):
                    let failure = AuthError.failed("Lokaler Empfänger für die Anmeldung: \(error.localizedDescription)")
                    self.started(.failure(failure))
                    self.finish(.failure(failure))
                case .cancelled:
                    self.started(.failure(AuthError.cancelled))
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.handle(connection) }
            listener.start(queue: queue)
        }
    }

    /// On `queue` only; resumes `start` once.
    private func started(_ outcome: Result<UInt16, Error>) {
        starting?.resume(with: outcome)
        starting = nil
    }

    func wait() async throws -> [String: String] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if let result = self.result {
                    continuation.resume(with: result)
                } else {
                    self.waiting = continuation
                }
            }
        }
    }

    func cancel(_ error: AuthError = .cancelled) {
        queue.async {
            self.finish(.failure(error))
            self.listener?.cancel()
        }
    }

    /// On `queue` only.
    private func finish(_ outcome: Result<[String: String], Error>) {
        guard result == nil else { return }
        result = outcome
        waiting?.resume(with: outcome)
        waiting = nil
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, complete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if buffer.range(of: Data("\r\n\r\n".utf8)) == nil && !complete && error == nil && buffer.count < 65536 {
                self.receive(connection, buffer: buffer)
                return
            }
            self.answer(connection, request: String(decoding: buffer, as: UTF8.self))
        }
    }

    private func answer(_ connection: NWConnection, request: String) {
        let line = request.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
        let parts = line.split(separator: " ")
        var parameters: [String: String] = [:]
        if parts.count >= 2, let components = URLComponents(string: "http://127.0.0.1" + parts[1]) {
            for item in components.queryItems ?? [] { parameters[item.name] = item.value ?? "" }
        }
        guard result == nil, parameters["state"] == expectedState,
              parameters["code"] != nil || parameters["error"] != nil else {
            send(connection, status: "404 Not Found", body: "Nicht gefunden")
            return
        }
        let ok = parameters["error"] == nil
        let page = """
            <!doctype html><html lang="de"><head><meta charset="utf-8"><title>UploadHub</title></head>
            <body style="font:16px -apple-system,sans-serif;background:#2B2B2B;color:#C4C7CA;padding:48px">
            <h2 style="color:\(ok ? "#3FBF63" : "#F59E0B")">\(ok ? "Anmeldung abgeschlossen" : "Anmeldung nicht abgeschlossen")</h2>
            <p>\(ok ? "Du kannst dieses Fenster schließen und zu UploadHub zurückkehren."
                    : "Zurück zu UploadHub – dort steht, was fehlt.")</p></body></html>
            """
        send(connection, status: "200 OK", body: page, html: true) { [weak self] in self?.listener?.cancel() }
        finish(.success(parameters))
    }

    private func send(_ connection: NWConnection, status: String, body: String, html: Bool = false,
                      then: (() -> Void)? = nil) {
        let data = Data(body.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(html ? "text/html" : "text/plain"); charset=utf-8\r\n"
            + "Content-Length: \(data.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + data, completion: .contentProcessed { _ in
            connection.cancel()
            then?()
        })
    }
}
