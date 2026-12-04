import Darwin
import Foundation
import Network

private enum RelayError: Error {
    case closed, invalidRequest, upstreamRejected
}

private final class Stream: @unchecked Sendable {
    let connection: NWConnection
    private var buffer = Data()
    private var ended = false

    init(_ connection: NWConnection) { self.connection = connection }

    func read(_ count: Int) async throws -> Data {
        while buffer.count < count {
            guard let data = try await receive() else { throw RelayError.closed }
            buffer.append(data)
        }
        let result = Data(buffer.prefix(count))
        buffer.removeFirst(count)
        return result
    }

    func chunk() async throws -> Data? {
        if buffer.isEmpty { return try await receive() }
        let data = buffer
        buffer = Data()
        return data
    }

    func head() async throws -> String {
        let separator = Data([13, 10, 13, 10])
        while true {
            if let range = buffer.range(of: separator) {
                guard buffer.distance(from: buffer.startIndex, to: range.lowerBound) <= 65536,
                      let result = String(data: buffer[..<range.lowerBound], encoding: .isoLatin1) else {
                    throw RelayError.invalidRequest
                }
                buffer.removeSubrange(buffer.startIndex..<range.upperBound)
                return result
            }
            guard buffer.count <= 65536,
                  let data = try await receive() else { throw RelayError.invalidRequest }
            buffer.append(data)
        }
    }

    private func receive() async throws -> Data? {
        guard !ended else { return nil }
        let result: (Data?, Bool) = try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { bytes, _, complete, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: (bytes, complete)) }
            }
        }
        ended = result.1
        return result.0.flatMap { $0.isEmpty ? nil : $0 }
    }

    func send(_ bytes: Data?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(
                content: bytes, contentContext: bytes == nil ? .finalMessage : .defaultMessage,
                isComplete: true, completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            )
        }
    }

    func sendHead(_ text: String) async throws {
        guard let bytes = (text + "\r\n\r\n").data(using: .isoLatin1) else { throw RelayError.invalidRequest }
        try await send(bytes)
    }
}

private struct RequestHead {
    let method: String
    let target: String
    let version: String
    let headers: [String]

    init(_ head: String) throws {
        let lines = head.components(separatedBy: "\r\n")
        let fields = lines[0].split(separator: " ")
        guard fields.count == 3, fields[2] == "HTTP/1.1" || fields[2] == "HTTP/1.0",
              lines.dropFirst().allSatisfy({ $0.first != " " && $0.first != "\t" && $0.contains(":") }) else {
            throw RelayError.invalidRequest
        }
        method = String(fields[0])
        target = String(fields[1])
        version = String(fields[2])
        headers = Array(lines.dropFirst())
    }

    var isTunnel: Bool { method == "CONNECT" }

    func destination() throws -> (host: String, port: UInt16, path: String) {
        if isTunnel {
            guard let endpoint = ProxyEndpoint("http://" + target) else { throw RelayError.invalidRequest }
            return (endpoint.host, endpoint.port, "")
        }
        guard let url = URLComponents(string: target), url.scheme == "http",
              let host = url.url?.host, !host.isEmpty, url.user == nil, url.fragment == nil,
              let port = UInt16(exactly: url.port ?? 80), port > 0 else { throw RelayError.invalidRequest }
        let path = url.percentEncodedPath.isEmpty ? "/" : url.percentEncodedPath
        let query = url.percentEncodedQuery.map { "?" + $0 } ?? ""
        return (host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), port, path + query)
    }

    func forwarded(path: String, authorization: String? = nil) -> String {
        let stripped = ["proxy-authorization", "proxy-connection", "connection"]
        let kept = headers.filter { line in
            let name = line.prefix { $0 != ":" }.lowercased()
            return !stripped.contains(name)
        }
        var lines = ["\(method) \(path) \(version)"] + kept
        if !isTunnel { lines.append("Connection: close") }
        if let authorization { lines.append(authorization) }
        return lines.joined(separator: "\r\n")
    }
}

private let networkQueue = DispatchQueue(label: "net.local.sidecar-windows.proxy.network")

private func serve(_ connection: NWConnection, settings: ProxyRelaySettings) async {
    let client = Stream(connection)
    let upstream = Stream(NWConnection(
        host: NWEndpoint.Host(settings.upstream.host), port: NWEndpoint.Port(rawValue: settings.upstream.port)!,
        using: settings.upstream.scheme == .https ? .tls : .tcp
    ))
    defer {
        connection.cancel()
        upstream.connection.cancel()
    }
    let timeout = DispatchWorkItem {
        connection.cancel()
        upstream.connection.cancel()
    }
    networkQueue.asyncAfter(deadline: .now() + 15, execute: timeout)
    defer { timeout.cancel() }
    connection.start(queue: networkQueue)

    do {
        let request = try await RequestHead(client.head())
        let target = try request.destination()
        upstream.connection.start(queue: networkQueue)
        if settings.upstream.scheme == .socks5 {
            try await negotiateSOCKS(upstream, host: target.host, port: target.port, credentials: settings.credentials)
            if !request.isTunnel { try await upstream.sendHead(request.forwarded(path: target.path)) }
        } else {
            try await upstream.sendHead(request.forwarded(path: request.target, authorization: settings.credentials?.basicHeader))
            if request.isTunnel {
                let status = try await upstream.head().split(separator: " ")
                guard status.count >= 2, let code = Int(status[1]), (200...299).contains(code) else {
                    throw RelayError.upstreamRejected
                }
            }
        }
        if request.isTunnel { try await client.sendHead("HTTP/1.1 200 Connection Established") }
        timeout.cancel()
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await pipe(client, to: upstream) }
            group.addTask { await pipe(upstream, to: client) }
        }
    } catch {
        try? await client.sendHead("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\nContent-Length: 0")
    }
}

private func pipe(_ source: Stream, to destination: Stream) async {
    do {
        while let bytes = try await source.chunk() { try await destination.send(bytes) }
        try await destination.send(nil)
    } catch {
        source.connection.cancel()
        destination.connection.cancel()
    }
}

private func negotiateSOCKS(_ upstream: Stream, host: String, port: UInt16, credentials: ProxyCredentials?) async throws {
    let method: UInt8 = credentials == nil ? 0 : 2
    try await upstream.send(Data([5, 1, method]))
    guard try await upstream.read(2) == Data([5, method]) else { throw RelayError.upstreamRejected }
    if let credentials {
        let user = Data(credentials.username.utf8), password = Data(credentials.password.utf8)
        try await upstream.send(Data([1, UInt8(user.count)]) + user + Data([UInt8(password.count)]) + password)
        guard try await upstream.read(2) == Data([1, 0]) else { throw RelayError.upstreamRejected }
    }

    var ipv4 = in_addr(), ipv6 = in6_addr()
    let address: Data
    if inet_pton(AF_INET, host, &ipv4) == 1 {
        address = Data([1]) + withUnsafeBytes(of: &ipv4) { Data($0) }
    } else if inet_pton(AF_INET6, host, &ipv6) == 1 {
        address = Data([4]) + withUnsafeBytes(of: &ipv6) { Data($0) }
    } else {
        let name = Data(host.utf8)
        guard (1...255).contains(name.count) else { throw RelayError.invalidRequest }
        address = Data([3, UInt8(name.count)]) + name
    }
    try await upstream.send(Data([5, 1, 0]) + address + Data([UInt8(port >> 8), UInt8(port & 255)]))
    let reply = try await upstream.read(4)
    guard reply[0] == 5, reply[1] == 0, reply[2] == 0 else { throw RelayError.upstreamRejected }
    switch reply[3] {
    case 1: _ = try await upstream.read(6)
    case 4: _ = try await upstream.read(18)
    case 3: _ = try await upstream.read(Int(try await upstream.read(1)[0]) + 2)
    default: throw RelayError.upstreamRejected
    }
}

@main
enum ProxyRelay {
    private static var windowWatcher: DispatchSourceProcess?

    static func main() throws {
        // Authorization details arrive through an anonymous pipe, never in arguments or environment.
        guard let line = readLine(),
              let settings = try? JSONDecoder().decode(ProxyRelaySettings.self, from: Data(line.utf8)),
              settings.upstream.port > 0,
              settings.credentials?.isValid(for: settings.upstream.scheme) != false else { exit(1) }

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in Task { await serve(connection, settings: settings) } }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                guard let port = listener.port?.rawValue else { exit(1) }
                FileHandle.standardOutput.write(Data("\(port)\n".utf8))
                listenForWindow()
            case .failed, .cancelled: exit(1)
            default: break
            }
        }
        listener.start(queue: networkQueue)
        dispatchMain()
    }

    private static func listenForWindow() {
        DispatchQueue.global().async {
            guard let line = readLine(), let pid = Int32(line), pid > 0 else { exit(1) }
            networkQueue.async { windowWatcher = watch(pid) }
        }
    }

    private static func watch(_ pid: Int32) -> DispatchSourceProcess {
        let watcher = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: networkQueue)
        watcher.setEventHandler { exit(0) }
        watcher.resume()
        if kill(pid, 0) != 0 { exit(0) }
        return watcher
    }
}
