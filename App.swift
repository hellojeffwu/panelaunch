import SwiftUI

@MainActor
final class ProfileEditor: ObservableObject, Identifiable {
    enum Kind { case create, rename, advanced, remove }

    let id = UUID()
    let kind: Kind
    let profileID: WindowProfile.ID?
    @Published var name: String
    @Published var proxyAddress: String
    @Published var usesProxy: Bool
    @Published var proxyScheme: ProxyScheme
    @Published var requiresAuth: Bool
    @Published var username: String
    @Published var password: String
    @Published var error: String?

    init(kind: Kind, profile: WindowProfile? = nil, suggestedName: String = "", credentials: ProxyCredentials? = nil) {
        self.kind = kind
        profileID = profile?.id
        name = profile?.displayName ?? suggestedName
        let endpoint = profile?.proxyAddress.flatMap { ProxyEndpoint($0) }
        proxyAddress = endpoint?.authority ?? ""
        proxyScheme = endpoint?.scheme ?? .http
        usesProxy = profile?.usesProxy ?? false
        requiresAuth = profile?.proxyRequiresAuth ?? false
        username = credentials?.username ?? ""
        password = credentials?.password ?? ""
    }

    var title: String {
        switch kind {
        case .create: localized("profile.new")
        case .rename: localized("profile.rename")
        case .advanced: localized("profile.advanced")
        case .remove: localized("remove.title")
        }
    }
}

@MainActor
final class LauncherModel: NSObject, ObservableObject, NSApplicationDelegate {
    @Published private(set) var profiles: [WindowProfile] = []
    @Published private(set) var busy = false
    @Published private(set) var routing = false
    @Published private(set) var runningIDs: Set<WindowProfile.ID> = []
    @Published var pendingLink: URL?
    @Published var editor: ProfileEditor?
    @Published var error: String?

    private let launcher = DesktopLauncher(
        installedApp: URL(fileURLWithPath: "/Applications/Claude.app", isDirectory: true),
        supportDirectory: URL.applicationSupportDirectory.appendingPathComponent("Sidecar Windows", isDirectory: true)
    )
    private let handler = LinkHandler(scheme: "claude", launcherID: "net.local.sidecar-windows")
    private let store = ProfileStore()
    private let keychain = ProxyKeychain()
    private let priorHandlerKey = "PriorLinkHandler"

    var visibleProfiles: [WindowProfile] { profiles.filter { $0.isRemoved != true } }
    var removedProfiles: [WindowProfile] { profiles.filter { $0.isRemoved == true } }

    func applicationDidFinishLaunching(_ notification: Notification) {
        profiles = store.load(hasLegacySecondary: launcher.hasLegacySecondary)
        refreshWindows()
        // Restore link handling after an interrupted run only if this app still owns it.
        if pendingLink == nil, UserDefaults.standard.string(forKey: priorHandlerKey) != nil {
            do { try stopRouting() } catch { self.error = error.localizedDescription }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let link = urls.first(where: { $0.scheme == handler.scheme }) else { return }
        editor = nil
        pendingLink = link
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first(where: { $0.canBecomeKey })?.makeKeyAndOrderFront(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        do {
            try stopRouting()
            return .terminateNow
        } catch {
            self.error = error.localizedDescription
            return .terminateCancel
        }
    }

    func refreshWindows() {
        let running = launcher.runningIDs(visibleProfiles)
        if runningIDs != running { runningIDs = running }
    }

    func newProfile() {
        guard !busy, pendingLink == nil, editor == nil else { return }
        var number = profiles.count + 1
        let names = Set(profiles.map(\.displayName))
        while names.contains(localizedFormat("window.numbered", number)) { number += 1 }
        editor = ProfileEditor(kind: .create, suggestedName: localizedFormat("window.numbered", number))
    }

    func editProxy(_ profile: WindowProfile) {
        do {
            let saved = profile.proxyRequiresAuth == true ? try keychain.read(profile.id) : nil
            editor = ProfileEditor(kind: .advanced, profile: profile, credentials: saved)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func save(_ editor: ProfileEditor) {
        var next = profiles
        if editor.kind == .advanced {
            guard let index = next.firstIndex(where: { $0.id == editor.profileID }) else { return }
            let input = editor.proxyAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            if editor.usesProxy {
                guard let proxy = ProxyEndpoint(input, defaultScheme: editor.proxyScheme) else {
                    editor.error = localized("proxy.addressError")
                    return
                }
                do {
                    if editor.requiresAuth {
                        let credentials = ProxyCredentials(username: editor.username, password: editor.password)
                        guard credentials.isValid(for: proxy.scheme) else {
                            editor.error = localized("proxy.credentialsError")
                            return
                        }
                        try keychain.set(credentials, for: next[index].id)
                    } else if next[index].proxyRequiresAuth == true {
                        try keychain.remove(next[index].id)
                    }
                } catch {
                    editor.error = error.localizedDescription
                    return
                }
                next[index].proxyAddress = proxy.address
                next[index].proxyRequiresAuth = editor.requiresAuth
            }
            next[index].usesProxy = editor.usesProxy
        } else {
            let name = editor.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                editor.error = localized("profile.nameRequired")
                return
            }
            guard !next.contains(where: { $0.id != editor.profileID && $0.displayName == name }) else {
                editor.error = localized("profile.duplicate")
                return
            }
            if let index = next.firstIndex(where: { $0.id == editor.profileID }) {
                if next[index].displayName != name { next[index].name = name }
            } else {
                next.append(WindowProfile(id: UUID().uuidString, name: name))
            }
        }
        do {
            try persist(next)
            self.editor = nil
        } catch {
            editor.error = error.localizedDescription
        }
    }

    func trashUnavailableReason(for editor: ProfileEditor) -> String? {
        guard let profile = profiles.first(where: { $0.id == editor.profileID }), profile.ownsLocalData else {
            return localized("remove.primaryHint")
        }
        if runningIDs.contains(profile.id) { return localized("remove.runningHint") }
        return nil
    }

    func remove(_ editor: ProfileEditor, trashData: Bool) {
        guard let index = profiles.firstIndex(where: { $0.id == editor.profileID }) else { return }
        var next = profiles
        do {
            if trashData {
                try launcher.trashProfileData(next[index])
                next.remove(at: index)
            } else {
                next[index].isRemoved = true
            }
            try persist(next)
            self.editor = nil
        } catch {
            editor.error = error.localizedDescription
        }
    }

    func restore(_ profile: WindowProfile) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        var next = profiles
        next[index].isRemoved = nil
        do { try persist(next) } catch { self.error = error.localizedDescription }
    }

    private func persist(_ next: [WindowProfile]) throws {
        try store.save(next)
        profiles = next
        refreshWindows()
    }

    func launch(_ profile: WindowProfile) {
        perform {
            try await self.launcher.open(profile)
            self.refreshWindows()
            if self.routing { try self.handler.set(self.handler.launcherID) }
        }
    }

    func route(to profile: WindowProfile) {
        guard let url = pendingLink else { return }
        perform {
            try await self.launcher.forward(url, to: profile)
            self.refreshWindows()
            if self.pendingLink == url { self.pendingLink = nil }
        }
    }

    func toggleRouting() {
        do {
            if routing { try stopRouting(); return }
            let prior = handler.current
            guard let prior, prior != handler.launcherID else {
                throw LauncherError(message: localized("link.priorError"))
            }
            UserDefaults.standard.set(prior, forKey: priorHandlerKey)
            do {
                try handler.set(handler.launcherID)
                routing = true
            } catch {
                if (try? handler.set(prior)) != nil {
                    UserDefaults.standard.removeObject(forKey: priorHandlerKey)
                }
                throw error
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func stopRouting() throws {
        if let prior = UserDefaults.standard.string(forKey: priorHandlerKey),
           handler.current == handler.launcherID {
            try handler.set(prior)
        }
        UserDefaults.standard.removeObject(forKey: priorHandlerKey)
        routing = false
    }

    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await work() } catch { self.error = error.localizedDescription }
        }
    }
}

private struct WindowRow: View {
    @ObservedObject var model: LauncherModel
    let profile: WindowProfile

    private var running: Bool { model.runningIDs.contains(profile.id) }

    var body: some View {
        HStack(spacing: 13) {
            Image(systemName: "macwindow")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.tint)
                .frame(width: 39, height: 39)
                .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(profile.displayName).font(.body.weight(.semibold)).lineLimit(1)
                Label(running ? localized("window.running") : localized("window.stopped"), systemImage: "circle.fill")
                    .font(.caption)
                    .foregroundStyle(running ? Color.green : Color.secondary)
            }
            Spacer(minLength: 10)
            if model.pendingLink != nil {
                Button(localized("link.forward")) { model.route(to: profile) }
                    .buttonStyle(.borderedProminent)
            } else {
                Button(running ? localized("window.show") : localized("window.open")) { model.launch(profile) }
                    .accessibilityLabel(localizedFormat(running ? "window.showNamed" : "window.openNamed", profile.displayName))
                Menu {
                    Button(localized("profile.renameMenu")) { model.editor = ProfileEditor(kind: .rename, profile: profile) }
                    Button(localized("profile.advancedMenu")) { model.editProxy(profile) }
                    Divider()
                    Button(localized("remove.menu"), role: .destructive) {
                        model.editor = ProfileEditor(kind: .remove, profile: profile)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 17))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(localizedFormat("profile.optionsNamed", profile.displayName))
                .help(localized("profile.options"))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 13)
        )
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(.quaternary))
    }
}

private struct EditorSheet: View {
    @ObservedObject var editor: ProfileEditor
    @ObservedObject var model: LauncherModel

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            Text(editor.title).font(.title2.bold())
            if editor.kind == .remove {
                Text(editor.name).font(.subheadline.weight(.semibold))
                Text(localized("remove.description"))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let reason = model.trashUnavailableReason(for: editor) {
                    Text(reason).font(.callout).foregroundStyle(.secondary)
                }
            } else if editor.kind == .advanced {
                Text(editor.name).foregroundStyle(.secondary)
                Toggle(localized("proxy.enabled"), isOn: $editor.usesProxy)
                    .toggleStyle(.switch)
                if editor.usesProxy {
                    VStack(alignment: .leading, spacing: 6) {
                        Picker(localized("proxy.type"), selection: $editor.proxyScheme) {
                            ForEach(ProxyScheme.allCases) { scheme in Text(scheme.name).tag(scheme) }
                        }
                        Text(localized("proxy.address")).font(.subheadline.weight(.semibold))
                        TextField(localized("proxy.example"), text: $editor.proxyAddress)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                            .accessibilityLabel(localized("proxy.address"))
                        Toggle(localized("proxy.authenticate"), isOn: $editor.requiresAuth)
                        if editor.requiresAuth {
                            TextField(localized("proxy.username"), text: $editor.username)
                                .textFieldStyle(.roundedBorder)
                            SecureField(localized("proxy.password"), text: $editor.password)
                                .textFieldStyle(.roundedBorder)
                        }
                        Text(localized("proxy.applyHint"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                TextField(localized("profile.name"), text: $editor.name)
                    .textFieldStyle(.roundedBorder)
            }
            if let error = editor.error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(localized("action.cancel")) { model.editor = nil }.keyboardShortcut(.cancelAction)
                if editor.kind == .remove {
                    Button(localized("remove.trash"), role: .destructive) { model.remove(editor, trashData: true) }
                        .disabled(model.trashUnavailableReason(for: editor) != nil)
                    Button(localized("remove.keep")) { model.remove(editor, trashData: false) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button(editor.kind == .create ? localized("profile.create") : localized("action.save")) { model.save(editor) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: editor.kind == .remove ? 480 : 430, alignment: .leading)
    }
}

@main
struct SidecarWindows: App {
    @NSApplicationDelegateAdaptor(LauncherModel.self) private var model

    var body: some Scene {
        Window(localized("app.name"), id: "main") { LauncherWindow(model: model) }
            .windowStyle(.hiddenTitleBar)
            .windowResizability(.contentMinSize)
            .defaultSize(width: 605, height: 467)
            .commands {
                CommandGroup(replacing: .newItem) {
                    Button(localized("profile.new")) { model.newProfile() }
                        .keyboardShortcut("n")
                }
            }
    }
}

private struct LauncherWindow: View {
    @ObservedObject var model: LauncherModel

    private var choosingTarget: Bool { model.pendingLink != nil }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().padding(.horizontal, 24)
            ScrollView {
                LazyVStack(spacing: 8) {
                    if model.visibleProfiles.isEmpty {
                        Text(localized(choosingTarget ? "window.noTargets" : "window.empty"))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 14)
                    }
                    ForEach(model.visibleProfiles) { profile in
                        WindowRow(model: model, profile: profile)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 13)
            }
            if !choosingTarget {
                Divider().padding(.horizontal, 24)
                footer
            }
        }
        .frame(minWidth: 510, minHeight: 400)
        .background(Color(nsColor: .windowBackgroundColor))
        .disabled(model.busy)
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification))) { _ in
            model.refreshWindows()
        }
        .sheet(item: Binding(get: { model.editor }, set: { model.editor = $0 })) { editor in
            EditorSheet(editor: editor, model: model)
        }
        .alert(localized("action.error"), isPresented: Binding(
            get: { model.error != nil },
            set: { if !$0 { model.error = nil } }
        )) {
            Button(localized("action.ok")) { model.error = nil }
        } message: {
            Text(model.error ?? "")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 21) {
            HStack(spacing: 11) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 54, height: 54)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(choosingTarget ? localized("link.choose") : localized("app.name"))
                        .font(.system(size: 28, weight: .bold))
                    Text(choosingTarget ? localized("link.chooseHint") : localized("app.subtitle"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                if choosingTarget {
                    Button(localized("action.cancel")) { model.pendingLink = nil }
                } else {
                    Button { model.newProfile() } label: {
                        Label(localized("profile.new"), systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
            }
            if !choosingTarget {
                HStack {
                    Text(localized("window.list")).font(.headline)
                    Spacer()
                    Text(localizedFormat("window.count", model.visibleProfiles.count))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 29)
        .padding(.bottom, 13)
    }

    private var footer: some View {
        HStack(spacing: 9) {
            Image(systemName: "link").foregroundStyle(.secondary).accessibilityHidden(true)
            Text(localized("link.enabled")).font(.subheadline)
            Spacer()
            Toggle(localized("link.enabled"), isOn: Binding(get: { model.routing }, set: { _ in
                model.toggleRouting()
            }))
            .labelsHidden()
            .toggleStyle(.switch)
            if !model.removedProfiles.isEmpty {
                Divider().frame(height: 19).padding(.horizontal, 3)
                Menu(localizedFormat("remove.archived", model.removedProfiles.count)) {
                    ForEach(model.removedProfiles) { profile in
                        Button(localizedFormat("remove.restoreNamed", profile.displayName)) { model.restore(profile) }
                    }
                }
                .fixedSize()
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }
}
