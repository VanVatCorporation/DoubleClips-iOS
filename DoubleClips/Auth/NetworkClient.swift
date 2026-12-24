import Foundation
import Security

class NetworkClient {
    static let shared = NetworkClient()
    private let baseURL = "https://account.vanvatcorp.com"
    
    // Cookie storage; the login cookies are persisted in the Keychain (see Cookie Persistence).
    private let cookieStorage = HTTPCookieStorage.shared
    
    private init() {
        // Configure URLSession to accept and store cookies
        let config = URLSessionConfiguration.default
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        config.httpCookieStorage = cookieStorage
        
        session = URLSession(configuration: config)
        
        // Load persisted cookies
        loadCookies()
    }
    
    private var session: URLSession
    
    // MARK: - Cookie Persistence
    
    private let cookiesKey = "auth_cookies"
    
    private func saveCookies() {
        guard let cookies = cookieStorage.cookies else { return }
        
        let cookieData = cookies.compactMap { cookie -> [String: Any]? in
            var dict: [String: Any] = [:]
            dict["name"] = cookie.name
            dict["value"] = cookie.value
            dict["domain"] = cookie.domain
            dict["path"] = cookie.path
            dict["expiresDate"] = cookie.expiresDate?.timeIntervalSince1970
            dict["isSecure"] = cookie.isSecure
            dict["isHTTPOnly"] = cookie.isHTTPOnly
            return dict
        }
        
        // Session cookies are credentials: they go to the Keychain (encrypted, this device only), never
        // to UserDefaults, which is a plain-text plist that also ends up in backups.
        guard let data = try? PropertyListSerialization.data(fromPropertyList: cookieData, format: .binary, options: 0) else { return }
        CookieKeychain.write(data, account: cookiesKey)
    }
    
    private func loadCookies() {
        var stored: [[String: Any]]?
        if let data = CookieKeychain.read(account: cookiesKey) {
            stored = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [[String: Any]]
        } else if let legacy = UserDefaults.standard.array(forKey: cookiesKey) as? [[String: Any]] {
            // Builds before the Keychain move kept them in UserDefaults: carry them over once, then wipe the plain copy.
            stored = legacy
            if let data = try? PropertyListSerialization.data(fromPropertyList: legacy, format: .binary, options: 0) {
                CookieKeychain.write(data, account: cookiesKey)
            }
            UserDefaults.standard.removeObject(forKey: cookiesKey)
        }
        guard let cookieData = stored else { return }
        
        for dict in cookieData {
            guard let name = dict["name"] as? String,
                  let value = dict["value"] as? String,
                  let domain = dict["domain"] as? String,
                  let path = dict["path"] as? String else {
                continue
            }
            
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: domain,
                .path: path
            ]
            
            if let expiresTimestamp = dict["expiresDate"] as? TimeInterval {
                properties[.expires] = Date(timeIntervalSince1970: expiresTimestamp)
            }
            
            if let isSecure = dict["isSecure"] as? Bool, isSecure {
                properties[.secure] = "TRUE"
            }
            
            if let isHTTPOnly = dict["isHTTPOnly"] as? Bool, isHTTPOnly {
                properties[.init("HttpOnly")] = "TRUE"
            }
            
            if let cookie = HTTPCookie(properties: properties) {
                cookieStorage.setCookie(cookie)
            }
        }
    }
    
    /// The old backend set authToken for this host and the new one sets it for the whole domain: two cookies to the store, which would
    /// leave it open which account is signed in. The one just received wins.
    private func dropReplacedCookies(_ response: URLResponse?) {
        guard let http = response as? HTTPURLResponse, let url = http.url,
              let headers = http.allHeaderFields as? [String: String] else { return }
        for new in HTTPCookie.cookies(withResponseHeaderFields: headers, for: url) {
            if let expires = new.expiresDate, expires <= Date() { continue }   // a deletion, done by the store itself
            for old in cookieStorage.cookies(for: url) ?? [] where old.name == new.name && old.domain != new.domain {
                cookieStorage.deleteCookie(old)
            }
        }
    }
    
    func hasCookie(_ name: String) -> Bool {
        guard let url = URL(string: baseURL) else { return false }
        return cookieStorage.cookies(for: url)?.contains { $0.name == name } ?? false
    }
    
    func clearCookies() {
        if let cookies = cookieStorage.cookies {
            for cookie in cookies {
                cookieStorage.deleteCookie(cookie)
            }
        }
        CookieKeychain.delete(account: cookiesKey)
        UserDefaults.standard.removeObject(forKey: cookiesKey)   // any copy left by an older build
    }
    
    // MARK: - Network Requests
    
    func request<T: Codable, R: Codable>(
        endpoint: String,
        method: String = "GET",
        body: T? = nil,
        completion: @escaping (Result<ApiResponse<R>, Error>) -> Void
    ) {
        guard let url = URL(string: baseURL + endpoint) else {
            completion(.failure(NSError(domain: "Invalid URL", code: -1)))
            return
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        
        // Encode body if provided
        if let body = body {
            do {
                request.httpBody = try JSONEncoder().encode(body)
            } catch {
                completion(.failure(error))
                return
            }
        }
        
        let task = session.dataTask(with: request) { [weak self] data, response, error in
            if let error = error {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
                return
            }
            
            guard let data = data else {
                DispatchQueue.main.async {
                    completion(.failure(NSError(domain: "No data", code: -1)))
                }
                return
            }
            
            // Save cookies after response
            self?.dropReplacedCookies(response)
            self?.saveCookies()
            
            do {
                let decoder = JSONDecoder()
                let response = try decoder.decode(ApiResponse<R>.self, from: data)
                DispatchQueue.main.async {
                    completion(.success(response))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
        
        task.resume()
    }
    
    
    struct EmptyBody: Codable {}
    // Convenience method for requests without body
    func get<R: Codable>(
        endpoint: String,
        completion: @escaping (Result<ApiResponse<R>, Error>) -> Void
    ) {
        request(endpoint: endpoint, method: "GET", body: nil as EmptyBody?, completion: completion)
    }
}

// MARK: - Keychain

/// Minimal generic-password wrapper for the persisted login cookies.
private enum CookieKeychain {
    private static let service = "com.vanvatcorporation.doubleclips.auth"

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func read(account: String) -> Data? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    static func write(_ data: Data, account: String) {
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(query(account) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(account)
            add.merge(attributes) { _, new in new }
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    static func delete(account: String) {
        SecItemDelete(query(account) as CFDictionary)
    }
}
