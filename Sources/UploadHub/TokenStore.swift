import Foundation
import Security

/// Refresh tokens of all signed-in channels (channel ID → token) in a single keychain item
/// (service "UploadHub"), created via the Security framework so other programs cannot read it
/// without a prompt. A rebuild changes the ad hoc signature and macOS asks again; one item for all
/// channels keeps it at one prompt. Read once per launch, then kept in memory. Tokens never go into
/// files, arguments, the environment or the log.
///
/// Tests (`UPLOADHUB_HOME`) use a file in their own folder instead and never touch the keychain.
enum TokenStore {
    private static let lock = NSLock()
    private static var cache: [String: String]?

    private static let service = "UploadHub"
    private static let account = "Google-Kanäle"

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static var testFile: URL { AppPaths.support.appendingPathComponent("tokens-test.json") }

    static func token(for channelID: String) throws -> String? {
        try all()[channelID]
    }

    static func set(_ token: String?, for channelID: String) throws {
        var tokens = try all()
        tokens[channelID] = token
        try store(tokens)
    }

    static func all() throws -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        if let cache { return cache }
        let loaded = try read()
        cache = loaded
        return loaded
    }

    private static func read() throws -> [String: String] {
        if AppPaths.isTest {
            guard let data = try? Data(contentsOf: testFile) else { return [:] }
            return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
        }
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [:] }
        guard status == errSecSuccess, let data = result as? Data else { throw failure(status) }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    /// Writes all tokens; the cache only takes them over once they are stored.
    private static func store(_ tokens: [String: String]) throws {
        try write(tokens)
        lock.withLock { cache = tokens }
    }

    private static func write(_ tokens: [String: String]) throws {
        let data = try JSONEncoder().encode(tokens)
        if AppPaths.isTest {
            try FileManager.default.createDirectory(at: AppPaths.support, withIntermediateDirectories: true)
            try data.write(to: testFile, options: .atomic)
            return
        }
        if tokens.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw failure(status) }
            return
        }
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update != errSecSuccess {
            guard update == errSecItemNotFound else { throw failure(update) }
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = service
            item[kSecAttrDescription as String] = "Anmeldungen der UploadHub-Kanäle bei Google"
            let status = SecItemAdd(item as CFDictionary, nil)
            guard status == errSecSuccess else { throw failure(status) }
        }
    }

    private static func failure(_ status: OSStatus) -> AuthError {
        switch status {
        case errSecUserCanceled, errSecAuthFailed:
            return .keychain("Zugriff auf den Schlüsselbund wurde abgelehnt.")
        case errSecInteractionNotAllowed:
            return .keychain("Der Schlüsselbund ist gesperrt.")
        default:
            let text = SecCopyErrorMessageString(status, nil) as String? ?? "Fehler \(status)"
            return .keychain("Schlüsselbund: \(text)")
        }
    }
}
