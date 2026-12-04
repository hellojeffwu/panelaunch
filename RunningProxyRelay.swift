import Foundation

@MainActor
struct RunningProxyRelay {
    let address: String
    let process: Process
    let commands: FileHandle

    static func start(executable: URL, settings: ProxyRelaySettings) async throws -> Self {
        let input = Pipe()
        let output = Pipe()
        let process = Process()
        process.executableURL = executable
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()

        let commands = input.fileHandleForWriting
        let response = output.fileHandleForReading
        do {
            try commands.write(contentsOf: JSONEncoder().encode(settings) + Data([10]))
            let reply = await Task.detached { response.availableData }.value
            guard let line = String(data: reply, encoding: .utf8),
                  let port = UInt16(line.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0 else {
                throw LauncherError(message: localized("proxy.relayError"))
            }
            try? response.close()
            return Self(address: "http://127.0.0.1:\(port)", process: process, commands: commands)
        } catch {
            try? commands.close()
            if process.isRunning { process.terminate() }
            throw error
        }
    }

    func watch(_ pid: Int32) throws {
        try commands.write(contentsOf: Data("\(pid)\n".utf8))
        try commands.close()
    }

    func stop() {
        try? commands.close()
        if process.isRunning { process.terminate() }
    }
}
