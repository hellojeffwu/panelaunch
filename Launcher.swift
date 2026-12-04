import AppKit
import CoreServices

struct WindowProfile: Codable, Identifiable {
    static let primaryID = "primary"
    static let legacySecondaryID = "secondary"

    let id: String
    var name: String
    var proxyAddress: String? = nil
    var usesProxy: Bool = false
    var proxyRequiresAuth: Bool? = nil
    var isRemoved: Bool? = nil

    var ownsLocalData: Bool { id == Self.legacySecondaryID || UUID(uuidString: id) != nil }

    var displayName: String {
        if id == Self.primaryID, name == "主窗口" { return localized("window.primary") }
        if id == Self.legacySecondaryID, name == "第二窗口" { return localized("window.secondary") }
        return name
    }

    var proxy: ProxyEndpoint? {
        guard usesProxy, let proxyAddress else { return nil }
        return ProxyEndpoint(proxyAddress)
    }
}

struct ProfileStore {
    var defaults: UserDefaults = .standard
    private let profilesKey = "WindowProfiles"

    func load(hasLegacySecondary: Bool) -> [WindowProfile] {
        if let data = defaults.data(forKey: profilesKey),
           let profiles = try? JSONDecoder().decode([WindowProfile].self, from: data),
           !profiles.isEmpty {
            return profiles
        }
        func migrate(_ id: String, _ name: String) -> WindowProfile {
            let address = defaults.string(forKey: "WindowProxy.\(id)").flatMap { ProxyEndpoint($0) }?.address
            return WindowProfile(id: id, name: name, proxyAddress: address, usesProxy: address != nil)
        }
        let main = migrate(WindowProfile.primaryID, "主窗口")
        let secondary = migrate(WindowProfile.legacySecondaryID, "第二窗口")
        if hasLegacySecondary || secondary.usesProxy { return [main, secondary] }
        return [main]
    }

    func save(_ profiles: [WindowProfile]) throws {
        defaults.set(try JSONEncoder().encode(profiles), forKey: profilesKey)
    }
}

struct LauncherError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
struct DesktopLauncher {
    let installedApp: URL
    let supportDirectory: URL
    var keychain = ProxyKeychain()
    var relayExecutable = Bundle.main.url(forAuxiliaryExecutable: "ProxyRelay")

    var hasLegacySecondary: Bool {
        FileManager.default.fileExists(atPath: supportDirectory.appendingPathComponent("Second Profile").path)
            || FileManager.default.fileExists(atPath: supportDirectory.appendingPathComponent("Second Window.app").path)
    }

    private func location(for profile: WindowProfile) -> (app: URL, data: URL?) {
        if profile.id == WindowProfile.primaryID { return (installedApp, nil) }
        if profile.id == WindowProfile.legacySecondaryID {
            return (
                supportDirectory.appendingPathComponent("Second Window.app"),
                supportDirectory.appendingPathComponent("Second Profile", isDirectory: true)
            )
        }
        let directory = supportDirectory.appendingPathComponent("Profiles", isDirectory: true)
            .appendingPathComponent(profile.id, isDirectory: true)
        return (
            directory.appendingPathComponent("Desktop.app"),
            directory.appendingPathComponent("Data", isDirectory: true)
        )
    }

    func running(_ profile: WindowProfile) -> NSRunningApplication? {
        let path = location(for: profile).app.standardizedFileURL.path
        return NSWorkspace.shared.runningApplications.first {
            !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == path
        }
    }

    func runningIDs(_ profiles: [WindowProfile]) -> Set<WindowProfile.ID> {
        let paths = Set(NSWorkspace.shared.runningApplications.compactMap {
            $0.isTerminated ? nil : $0.bundleURL?.standardizedFileURL.path
        })
        return Set(profiles.filter { paths.contains(location(for: $0).app.standardizedFileURL.path) }.map(\.id))
    }

    func trashProfileData(_ profile: WindowProfile) throws {
        let (app, data) = location(for: profile)
        guard profile.ownsLocalData, let data else { throw LauncherError(message: localized("remove.primaryHint")) }
        guard running(profile) == nil else { throw LauncherError(message: localized("remove.runningHint")) }

        let files = FileManager.default
        let items = profile.id == WindowProfile.legacySecondaryID ? [data, app] : [app.deletingLastPathComponent()]
        var moved: [(original: URL, trash: URL)] = []
        do {
            for item in items where files.fileExists(atPath: item.path) {
                var trashURL: NSURL?
                try files.trashItem(at: item, resultingItemURL: &trashURL)
                if let trashURL { moved.append((item, trashURL as URL)) }
            }
            if profile.proxyRequiresAuth == true { try keychain.remove(profile.id) }
        } catch {
            var rollbackFailed = false
            for item in moved.reversed() {
                do {
                    try files.moveItem(at: item.trash, to: item.original)
                } catch {
                    rollbackFailed = true
                }
            }
            if rollbackFailed { throw LauncherError(message: localized("remove.rollbackError")) }
            throw error
        }
    }

    @discardableResult
    func open(_ profile: WindowProfile) async throws -> NSRunningApplication {
        if let application = running(profile) {
            application.activate()
            return application
        }
        guard FileManager.default.fileExists(atPath: installedApp.path) else {
            throw LauncherError(message: localized("launch.install"))
        }

        let (app, data) = location(for: profile)
        if let data { try prepareCopy(at: app, data: data) }
        let proxy = profile.proxy
        if profile.usesProxy && proxy == nil { throw LauncherError(message: localized("proxy.addressError")) }
        let relay = try await startRelayIfNeeded(profile, proxy: proxy)
        do {
            let configuration = launchConfiguration(data: data, proxy: relay?.address ?? proxy?.address)
            configuration.createsNewApplicationInstance = data != nil
            let application = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
            try relay?.watch(application.processIdentifier)
            return application
        } catch {
            relay?.stop()
            throw error
        }
    }

    func forward(_ url: URL, to profile: WindowProfile) async throws {
        let application = try await open(profile)
        guard !application.isTerminated else { throw LauncherError(message: localized("launch.closed")) }
        let (app, data) = location(for: profile)
        let configuration = launchConfiguration(data: data, proxy: nil)
        _ = try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: configuration)
    }

    private func startRelayIfNeeded(_ profile: WindowProfile, proxy: ProxyEndpoint?) async throws -> RunningProxyRelay? {
        guard let proxy, proxy.scheme == .socks5 || profile.proxyRequiresAuth == true else { return nil }
        var credentials: ProxyCredentials?
        if profile.proxyRequiresAuth == true {
            guard let saved = try keychain.read(profile.id), saved.isValid(for: proxy.scheme) else {
                throw LauncherError(message: localized("proxy.missingCredentials"))
            }
            credentials = saved
        }
        guard let relayExecutable else { throw LauncherError(message: localized("proxy.relayError")) }
        return try await RunningProxyRelay.start(
            executable: relayExecutable, settings: ProxyRelaySettings(upstream: proxy, credentials: credentials)
        )
    }

    private func launchConfiguration(data: URL?, proxy: String?) -> NSWorkspace.OpenConfiguration {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.allowsRunningApplicationSubstitution = false
        if let data { configuration.arguments = ["--user-data-dir=\(data.path)"] }
        if let proxy {
            configuration.arguments.append("--proxy-server=\(proxy)")
            configuration.environment = [
                "http_proxy": proxy, "https_proxy": proxy,
                "HTTP_PROXY": proxy, "HTTPS_PROXY": proxy
            ]
        }
        return configuration
    }

    private func prepareCopy(at app: URL, data: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: data, withIntermediateDirectories: true)

        let versionKey = "CFBundleVersion"
        func version(of application: URL) -> String? {
            let plist = application.appendingPathComponent("Contents/Info.plist")
            return NSDictionary(contentsOf: plist)?[versionKey] as? String
        }
        let exists = files.fileExists(atPath: app.path)
        if exists, let installedVersion = version(of: installedApp),
           installedVersion == version(of: app) { return }

        let staging = app.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".app")
        defer { try? files.removeItem(at: staging) }
        let copy = Process()
        copy.executableURL = URL(fileURLWithPath: "/bin/cp")
        copy.arguments = ["-Rc", installedApp.path, staging.path]
        try copy.run()
        copy.waitUntilExit()
        guard copy.terminationStatus == 0 else {
            throw LauncherError(message: localized("launch.copyError"))
        }
        if exists {
            _ = try files.replaceItemAt(app, withItemAt: staging)
        } else {
            try files.moveItem(at: staging, to: app)
        }
    }
}

@MainActor
struct LinkHandler {
    let scheme: String
    let launcherID: String

    var current: String? {
        guard let probe = URL(string: "\(scheme)://launcher-probe"),
              let application = NSWorkspace.shared.urlForApplication(toOpen: probe) else { return nil }
        return Bundle(url: application)?.bundleIdentifier
    }

    func set(_ identifier: String) throws {
        guard LSSetDefaultHandlerForURLScheme(scheme as CFString, identifier as CFString) == 0,
              current == identifier else {
            throw LauncherError(message: localized("link.updateError"))
        }
    }
}
