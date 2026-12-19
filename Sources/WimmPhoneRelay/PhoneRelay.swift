import Foundation
import Security
import WimmInfrastructure

/// Keep endpoint and credential together, so editing the URL can never
/// redirect an existing credential to another service.
struct PhoneRelay: Codable, Equatable {
    let endpoint: URL
    let secret: String
    let fixture: Bool

    static let enabledKey = "voiceRelay.enabled"
    static var enabled: Bool { SharedUserDefaults.store.bool(forKey: enabledKey) }
    /// Saving notes is a second switch, off until the owner turns it on.
    static let createKey = "voiceRelay.createEnabled"
    static var canCreate: Bool {
        get { enabled && SharedUserDefaults.store.bool(forKey: createKey) }
        set { SharedUserDefaults.store.set(newValue, forKey: createKey) }
    }
    /// Task drafts have their own switch, off until the owner turns it on.
    static let taskDraftKey = "voiceRelay.taskDraftEnabled"
    static var canDraftTasks: Bool {
        get { enabled && SharedUserDefaults.store.bool(forKey: taskDraftKey) }
        set { SharedUserDefaults.store.set(newValue, forKey: taskDraftKey) }
    }

    private static var key: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrAccessGroup as String: SharedUserDefaults.defaultSuiteName,
         kSecAttrService as String: "com.micha.wimm.phoneRelay",
         kSecAttrAccount as String: "device"]
    }

    static func disable() {
        SharedUserDefaults.store.set(false, forKey: enabledKey)
        SharedUserDefaults.store.set(false, forKey: createKey)
        SharedUserDefaults.store.set(false, forKey: taskDraftKey)
        SecItemDelete(key as CFDictionary)
    }

    func enable() throws {
        guard endpoint.scheme == "https", endpoint.host != nil,
              endpoint.user == nil, endpoint.password == nil, endpoint.query == nil,
              endpoint.fragment == nil, endpoint.path.isEmpty || endpoint.path == "/",
              secret.utf8.count >= 32, secret.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw URLError(.badURL) }
        var attrs = Self.key
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        attrs[kSecValueData as String] = try JSONEncoder().encode(self)
        Self.disable()
        guard SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess else { throw URLError(.userAuthenticationRequired) }
        SharedUserDefaults.store.set(true, forKey: Self.enabledKey)
    }

    static func current() -> PhoneRelay? {
        guard enabled else { return nil }
        var query = key
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

final class RelayNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
