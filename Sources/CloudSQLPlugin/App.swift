import AppKit
import ServiceManagement
import SwiftUI

@main
struct CloudSQLPluginApp: App {
    @StateObject private var store = Store()

    private static let menuBarIcon: NSImage? = {
        guard let url = Bundle.main.url(forResource: "MenuBarIcon", withExtension: "png"),
              let icon = NSImage(contentsOf: url) else { return nil }
        icon.isTemplate = true
        icon.size = NSSize(width: 18, height: 18)
        return icon
    }()

    var body: some Scene {
        MenuBarExtra {
            MenuView().environmentObject(store)
        } label: {
            let n = store.connectedCount
            if let icon = Self.menuBarIcon {
                Image(nsImage: icon).accessibilityLabel("Cloud SQL Plugin")
            } else {
                Image(systemName: n > 0 ? "cylinder.split.1x2.fill" : "cylinder.split.1x2")
            }
            if n > 0 { Text("\(n)") }
        }
        .menuBarExtraStyle(.window)

        Window("Cloud SQL Connections", id: "manage") {
            ManageView().environmentObject(store)
        }
        .defaultSize(width: 720, height: 460)
    }
}

extension Status {
    var color: Color {
        switch self { case .ready: .green; case .starting, .stopping: .yellow; case .failed: .red; case .stopped: .gray }
    }
}

func copyToClipboard(_ s: String?) {
    guard let s else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}

// MARK: - Menu bar popover

struct MenuView: View {
    @EnvironmentObject var store: Store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if store.dbs.isEmpty {
                Text("No databases yet. Add one in Manage…").foregroundStyle(.secondary)
            } else if store.dbs.count > 6 {
                ScrollView { rows }.frame(height: 320)
            } else {
                rows
            }
            Divider()
            HStack {
                Button("Manage…") {
                    openWindow(id: "manage")
                    NSApp.activate(ignoringOtherApps: true)
                }
                Button("Disconnect all") { store.disconnectAll() }
                    .disabled(!store.status.values.contains { $0 == .ready || $0 == .starting })
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(12)
        .frame(width: 340)
        .onAppear { store.refreshExternal() }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(store.dbs) { db in DBRow(db: db) }
        }
    }
}

struct DBRow: View {
    @EnvironmentObject var store: Store
    let db: DBConfig

    var body: some View {
        if let outside = store.external[db.id] { externalRow(outside) } else { ownRow }
    }

    /// Row for a proxy on this port that was started outside the app (e.g. in a terminal).
    /// Only a verified match (same instance) shows as running and can be stopped, after confirmation.
    private func externalRow(_ proxy: ExternalProxy) -> some View {
        let verified = isVerifiedExternal(proxy, for: db)
        let detail = verified
            ? "Proxy running outside the app · PID \(proxy.pid) · 127.0.0.1:\(db.port)"
            : "Port \(db.port) in use by another proxy (\(proxy.instance ?? "unknown instance")) · PID \(proxy.pid)"
        return HStack(spacing: 8) {
            Circle().fill(verified ? Color.green : Color.orange).frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 1) {
                Text(db.name).fontWeight(.medium)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            .help(verified ? detail + "\nSwitch off to stop it." : detail + "\nIt isn't this connection's proxy, so the app won't stop it.")
            Spacer()
            if verified {
                Toggle("", isOn: Binding(get: { true }, set: { if !$0 { confirmStop(proxy) } }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small)
            }
        }
    }

    private func confirmStop(_ proxy: ExternalProxy) {
        let alert = NSAlert()
        alert.messageText = "Stop external proxy?"
        alert.informativeText = """
            Instance: \(proxy.instance ?? "")
            Port: \(db.port)
            PID: \(proxy.pid)

            It was started outside Cloud SQL Plugin, for example in Terminal. Anything connected through it will be disconnected.
            """
        alert.addButton(withTitle: "Stop Proxy")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { store.stopExternal(db, confirmed: proxy) }
    }

    @ViewBuilder private var ownRow: some View {
        let st = store.state(db.id)
        let copyConfig = store.connectionForCopy(db)
        let detail = detail(st, active: store.activeConnection(db.id))
        HStack(spacing: 8) {
            Circle().fill(st.color).frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 1) {
                Text(db.name).fontWeight(.medium)
                // failed messages are "advice\n\nDetails: raw": show the advice, full text in the tooltip
                Text(detail.components(separatedBy: "\n\n")[0]).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                if let owner = store.takeoverCandidate(for: db) {
                    Button("Stop “\(owner.name)” and connect") { store.takeOverPort(db) }
                        .buttonStyle(.link).font(.caption)
                }
            }
            .help(detail)
            Spacer()
            Menu {
                Button("Copy connection URL") { copyToClipboard(connectionURL(copyConfig, password: Keychain.get(db.id.uuidString))) }
                    .disabled(!copyConfig.hasValidPort)
                Button("Copy URL without password") { copyToClipboard(connectionURL(copyConfig, password: nil)) }
                    .disabled(!copyConfig.hasValidPort)
                Button("Copy password") { copyToClipboard(Keychain.get(db.id.uuidString)) }
                    .disabled(Keychain.get(db.id.uuidString) == nil)
            } label: { Image(systemName: "doc.on.doc") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            Toggle("", isOn: Binding(
                get: { st == .ready || st == .starting },
                set: { $0 ? store.start(db) : store.stop(db.id) }
            ))
            .toggleStyle(.switch).labelsHidden().controlSize(.small)
            .disabled(st == .stopping)
        }
    }

    private func detail(_ st: Status, active: DBConfig?) -> String {
        let pending = active.map { db.hasPendingChanges(from: $0) } == true
        switch st {
        case .ready:
            let endpoint = "Connected · 127.0.0.1:\(active?.port ?? db.port)"
            return pending ? endpoint + "\nReconnect to apply changes" : endpoint
        case .starting: return pending ? "Connecting… · Changes pending" : "Connecting…"
        case .stopping: return "Disconnecting…"
        case .stopped: return "Off · port \(db.port)"
        case .failed(let msg): return msg
        }
    }
}

// MARK: - Manage window

struct ManageView: View {
    @EnvironmentObject var store: Store
    @State private var selection: UUID?
    @State private var importResult: String?
    @State private var importDraft: ConnectionImport?

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(store.dbs) { db in
                    HStack {
                        Circle().fill(store.state(db.id).color).frame(width: 8, height: 8)
                        Text(db.name)
                    }.tag(db.id)
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200)
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Button { add() } label: { Image(systemName: "plus").frame(width: 28, height: 24).contentShape(Rectangle()) }.help("Add connection")
                    Button { if let id = selection { store.remove(id); selection = nil } } label: { Image(systemName: "minus").frame(width: 28, height: 24).contentShape(Rectangle()) }.help("Remove selected connection")
                        .disabled(selection == nil)
                    Spacer()
                    Button("Import…") { importFile() }
                        .help("Import a text file with one connection per line, e.g.\ncloud-sql-proxy -g -p 5439 project:region:instance")
                }
                .disabled(!store.canEditConfig)
                .buttonStyle(.borderless).padding(8)
            }
        } detail: {
            if let i = store.dbs.firstIndex(where: { $0.id == selection }) {
                EditorView(db: $store.dbs[i]).id(store.dbs[i].id)
            } else {
                GeneralSettings()
            }
        }
        // item-driven, so the sheet only exists once there's a draft to show
        // (isPresented + `if let` could render an empty, undismissable sheet)
        .sheet(item: $importDraft) { draft in
            ImportPreview(draft: draft).environmentObject(store)
        }
        .alert("Can't import", isPresented: Binding(get: { importResult != nil }, set: { if !$0 { importResult = nil } }),
               presenting: importResult) { _ in
            Button("OK") {}
        } message: { Text($0) }
        .safeAreaInset(edge: .top, spacing: 0) {
            if store.configNotice != nil || store.saveError != nil {
                VStack(alignment: .leading, spacing: 5) {
                    if let notice = store.configNotice { Text(notice) }
                    if let error = store.saveError { Text(error).foregroundStyle(.red) }
                }
                .font(.callout)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(.regularMaterial)
            }
        }
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.message = "Choose a text file with one cloud-sql-proxy connection per line"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            importResult = "“\(url.lastPathComponent)” couldn't be read as a text file.\n\n\(error.localizedDescription)"
            return
        }
        let draft = parseConnectionLines(text)
        // Only open the preview when there is something to import; otherwise say why.
        if let problem = importProblem(fileName: url.lastPathComponent, draft: draft, plan: store.planImport(draft)) {
            importResult = problem
        } else {
            importDraft = draft
        }
    }

    private func add() {
        var db = DBConfig()
        // pick the next free port for the default engine
        while store.dbs.contains(where: { $0.port == db.port }) { db.port += 1 }
        store.dbs.append(db)
        selection = db.id
    }
}

struct ImportPreview: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State var draft: ConnectionImport

    var body: some View {
        let plan = store.planImport(draft)
        VStack(alignment: .leading, spacing: 12) {
            Text("Review connections").font(.headline)
            if draft.rows.isEmpty && plan.issues.isEmpty {
                Text("The file contains no connections.").foregroundStyle(.secondary)
            }
            List {
                ForEach($draft.rows) { $row in
                    VStack(alignment: .leading, spacing: 4) {
                        Picker(row.config.instance, selection: $row.config.engine) {
                            ForEach(Engine.allCases) { Text($0.rawValue).tag($0) }
                        }
                        if let connection = plan.connections[row.id] {
                            Text("Port \(connection.port) · \(connection.credentialSource.rawValue)")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if !plan.issues.isEmpty {
                    Section("Skipped lines") {
                        ForEach(plan.issues) { issue in
                            Text("Line \(issue.id) · \(issue.message)")
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Import \(plan.connections.count)") {
                    store.importConnections(draft)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(plan.connections.isEmpty)
            }
        }
        .padding()
        .frame(minWidth: 520, minHeight: 320)
    }
}

struct EditorView: View {
    @EnvironmentObject var store: Store
    @Binding var db: DBConfig
    @State private var password = ""
    @State private var keychainError = false

    var body: some View {
        let copyConfig = store.connectionForCopy(db)
        let pending = store.activeConnection(db.id).map { db.hasPendingChanges(from: $0) } == true
        Form {
            Section("Connection") {
                TextField("Name", text: $db.name)
                TextField("Instance", text: $db.instance, prompt: Text("project:region:instance"))
                Picker("Engine", selection: $db.engine) {
                    ForEach(Engine.allCases) { Text($0.rawValue).tag($0) }
                }
                .onChange(of: db.engine) { previous, selected in
                    if db.port == previous.defaultPort { db.port = selected.defaultPort }
                    if selected == .sqlserver { db.iamAuth = false }
                }
                TextField("Local port", value: $db.port, format: .number.grouping(.never))
                if let clash = store.dbs.first(where: { $0.id != db.id && $0.port == db.port }) {
                    Text("Port \(db.port) is also used by “\(clash.name)”").foregroundStyle(.red).font(.caption)
                }
                Toggle("Use private IP", isOn: $db.privateIP)
                Toggle("Connect when the app starts", isOn: $db.autoConnect)
                if let issue = db.startupIssue, !db.instance.isEmpty || !db.hasValidPort {
                    Text(issue).foregroundStyle(.red).font(.caption)
                }
            }
            Section("Database login (stored for copy-paste; the proxy itself doesn't need it)") {
                TextField("User", text: $db.user)
                SecureField("Password (saved in Keychain)", text: $password)
                    .onChange(of: password) { _, v in keychainError = !Keychain.set(db.id.uuidString, v) }
                if keychainError { Text("Keychain refused to save the password").foregroundStyle(.red).font(.caption) }
                TextField("Database", text: $db.database)
            }
            Section("Google credentials") {
                Picker("Credential source", selection: Binding(
                    get: { db.credentialSource },
                    set: selectCredentialSource
                )) {
                    ForEach(CredentialSource.allCases) { source in
                        Text(source.rawValue).tag(source)
                    }
                }
                if !db.credentialsFile.isEmpty {
                    HStack {
                        Text(db.credentialsFile)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Spacer()
                        Button("Choose…") { selectCredentialSource(.keyFile) }
                    }
                }
                Toggle("IAM database login", isOn: $db.iamAuth)
                    .disabled(db.engine == .sqlserver || db.gcloudAuth)
            }
            Section {
                HStack {
                    if pending {
                        Text("Reconnect to apply changes. Copy uses the active connection.")
                            .foregroundStyle(.secondary).font(.caption)
                    }
                    Spacer()
                    Button("Copy connection URL") { copyToClipboard(connectionURL(copyConfig, password: password)) }
                        .disabled(!copyConfig.hasValidPort)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { password = Keychain.get(db.id.uuidString) ?? "" }
    }

    private func selectCredentialSource(_ source: CredentialSource) {
        var updated = db
        switch source {
        case .applicationDefault:
            updated.gcloudAuth = false
            updated.credentialsFile = ""
        case .gcloud:
            updated.gcloudAuth = true
            updated.credentialsFile = ""
            updated.iamAuth = false
        case .keyFile:
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.json]
            guard panel.runModal() == .OK, let url = panel.url else { return }
            updated.gcloudAuth = false
            updated.credentialsFile = url.path
        }
        db = updated
    }
}

struct GeneralSettings: View {
    @EnvironmentObject var store: Store
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        Form {
            Section("cloud-sql-proxy binary") {
                TextField("Path", text: $store.proxyPath)
                if !FileManager.default.isExecutableFile(atPath: store.proxyPath) {
                    Text("Not found. Install with: gcloud components install cloud-sql-proxy  (or brew install cloud-sql-proxy)")
                        .foregroundStyle(.red).font(.caption)
                }
            }
            Section("App") {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        try? on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
                        launchAtLogin = SMAppService.mainApp.status == .enabled
                    }
                Text("Config: \(Store.file.path)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Text("Select a database on the left to edit it, or press + to add one.").foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}
