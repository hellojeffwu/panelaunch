import Foundation

enum ProxyScheme: String, CaseIterable, Identifiable, Codable {
    case http, https, socks5

    var id: String { rawValue }
    var name: String { rawValue.uppercased() }
}

struct ProxyEndpoint: Equatable, Codable {
    let scheme: ProxyScheme
    let host: String
    let port: UInt16

    var authority: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
    var address: String { "\(scheme.rawValue)://\(authority)" }

    init?(_ input: String, defaultScheme: ProxyScheme = .http) {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = value.contains("://") ? value : "\(defaultScheme.rawValue)://\(value)"
        let allowedHost = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-:[]")
        guard let parts = URLComponents(string: url),
              let rawScheme = parts.scheme?.lowercased(), let scheme = ProxyScheme(rawValue: rawScheme),
              let host = parts.host, !host.isEmpty, host.unicodeScalars.allSatisfy(allowedHost.contains),
              let port = parts.port.flatMap(UInt16.init(exactly:)), port > 0,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else { return nil }
        self.scheme = scheme
        self.host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        self.port = port
    }
}

struct ProxyCredentials: Codable {
    let username: String
    let password: String

    func isValid(for scheme: ProxyScheme) -> Bool {
        guard !username.isEmpty, !password.isEmpty else { return false }
        if scheme == .socks5 { return username.utf8.count <= 255 && password.utf8.count <= 255 }
        return !username.contains(":")
    }

    var basicHeader: String {
        "Proxy-Authorization: Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
    }
}

struct ProxyRelaySettings: Codable {
    let upstream: ProxyEndpoint
    let credentials: ProxyCredentials?
}
