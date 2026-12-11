import AppKit
import Foundation
import Security

enum Engine: String, Codable, CaseIterable, Identifiable {
    case postgres, mysql, sqlserver
    var id: String { rawValue }
    var defaultPort: Int { switch self { case .postgres: 5432; case .mysql: 3306; case .sqlserver: 1433 } }
}

enum CredentialSource: String, CaseIterable, Identifiable {
    case applicationDefault = "Application Default Credentials"
    case gcloud = "gcloud CLI login"
    case keyFile = "Service-account key file"

    var id: Self { self }
}

struct DBConfig: Codable, Identifiable, Hashable {
    var id = UUID()
    var name = "New database"
    var instance = ""          // project:region:instance
    var engine = Engine.postgres
    var port = 5432
    var user = ""
    var database = ""
    var credentialsFile = ""   // optional service-account JSON; empty = gcloud application-default credentials
    var gcloudAuth = false     // -g: use the gcloud CLI user login instead of application-default credentials
    var iamAuth = false        // --auto-iam-authn: log in to the DB as your Google identity, no password
    var privateIP = false
    var autoConnect = false

    var hasValidPort: Bool { (1...65535).contains(port) }

    static let instancePattern = #"\A(?:[a-zA-Z0-9][a-zA-Z0-9.-]*:)?[a-zA-Z0-9][a-zA-Z0-9-]*:[a-zA-Z0-9][a-zA-Z0-9-]*:[a-zA-Z0-9][a-zA-Z0-9-]*\z"#

    var credentialSource: CredentialSource {
        if gcloudAuth { return .gcloud }
        return credentialsFile.isEmpty ? .applicationDefault : .keyFile
    }

    var startupIssue: String? {
        if !hasValidPort { return "Enter a local port between 1 and 65535." }
        if instance.range(of: Self.instancePattern, options: .regularExpression) == nil {
            return "Enter the instance connection name in project:region:instance format."
        }
        if gcloudAuth && !credentialsFile.isEmpty {
            return "Choose one Google credential source."
        }
        if gcloudAuth && iamAuth {
            return "Use Application Default Credentials or a key file for IAM database login."
        }
        if engine == .sqlserver && iamAuth {
            return "SQL Server does not support IAM database login."
        }
        return nil
    }

    func hasPendingChanges(from active: DBConfig) -> Bool {
        var edited = self
        edited.name = active.name
        edited.autoConnect = active.autoConnect
        return edited != active
    }
}

/// Connection URL for the local end of the proxy. User and password are percent-encoded.
func connectionURL(_ db: DBConfig, password: String?) -> String? {
    guard db.hasValidPort else { return nil }
    var c = URLComponents()
    c.scheme = db.engine == .postgres ? "postgresql" : db.engine.rawValue
    c.host = "127.0.0.1"
    c.port = db.port
    if !db.user.isEmpty { c.user = db.user }
    if let password, !password.isEmpty, !db.user.isEmpty {
        // urlPasswordAllowed still lets through chars that break parsers (e.g. '@', ':', '/'): encode them too.
        c.percentEncodedPassword = password.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._~")))!
    }
    if !db.database.isEmpty {
        if db.engine == .sqlserver { c.queryItems = [URLQueryItem(name: "database", value: db.database)] }
        else { c.path = "/" + db.database }
    }
    return c.string
}

/// Turns a cloud-sql-proxy error line into advice. Unknown errors pass through unchanged.
func friendlyError(_ raw: String, port: Int) -> String {
    let s = raw.lowercased()
    let login = "Google login expired. Run: gcloud auth login (or gcloud auth application-default login if “-g” is off)."
    let hints: [(String, String)] = [
        ("address already in use", "Port \(port) is already in use. Stop the other proxy/app or pick another port."),
        ("instancedoesnotexist", "Instance not found. Check project:region:instance."),
        ("errorinvalidproject", "Project not found. Check the project part of project:region:instance."),
        ("error 403", "Access denied. Your account needs the Cloud SQL Client role on this project."),
        ("notauthorized", "Access denied. Your account needs the Cloud SQL Client role on this project."),
        ("could not find default credentials", "No Google login found. Run: gcloud auth application-default login, or select gcloud CLI login."),
        ("invalid_grant", login),
        ("reauth", login),
        ("token has been expired", login),
        ("gcloud", "gcloud login problem. Run: gcloud auth login"),
        ("no such file or directory", "Service-account key file not found. Check its path."),
        ("no such host", "Can't reach Google. Check your internet connection or VPN."),
        ("network is unreachable", "Can't reach Google. Check your internet connection or VPN."),
        ("i/o timeout", "Connection timed out. Check your network/VPN; for private IP you must be inside the VPC."),
    ]
    return hints.first { s.contains($0.0) }?.1 ?? raw
}

/// Decodes connections.json; keys missing in a row (older file, hand-written by a colleague) get DBConfig defaults.
func decodeConfigs(_ data: Data) throws -> [DBConfig] {
    let defaults = try JSONSerialization.jsonObject(with: JSONEncoder().encode(DBConfig())) as! [String: Any]
    guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw CocoaError(.coderReadCorrupt) }
    return try rows.map { row in
        var merged = defaults.merging(row) { $1 }
        if row["id"] == nil { merged["id"] = UUID().uuidString }
        return try JSONDecoder().decode(DBConfig.self, from: JSONSerialization.data(withJSONObject: merged))
    }
}

/// Parses one connection per line, written as a cloud-sql-proxy command (the leading `cloud-sql-proxy` is optional):
///   cloud-sql-proxy -g -p 5439 project:region:instance
///   -i --port 54329 project:region:analytics
/// Understands -g/--gcloud-auth, -i/--auto-iam-authn, -p/--port, -c/--credentials-file, --private-ip.
/// The name is the instance part of the connection name. Blank lines and `#` comments are ignored;
/// lines without a valid project:region:instance come back in `skipped`. A missing port comes back as 0.
// ponytail: splits on whitespace, so a credentials-file path containing spaces won't parse.
func parseConnectionLines(_ text: String) -> (configs: [DBConfig], skipped: [String]) {
    var configs: [DBConfig] = [], skipped: [String] = []
    for raw in text.split(whereSeparator: \.isNewline) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("#") { continue }
        var db = DBConfig()
        db.port = 0
        let tokens = line.split(whereSeparator: \.isWhitespace).map(String.init)
        var i = 0
        while i < tokens.count {
            let t = tokens[i], next = i + 1 < tokens.count ? tokens[i + 1] : ""
            switch t {
            case "-g", "--gcloud-auth": db.gcloudAuth = true
            case "-i", "--auto-iam-authn": db.iamAuth = true
            case "--private-ip": db.privateIP = true
            case "-p", "--port": db.port = Int(next) ?? 0; i += 1
            case "-c", "--credentials-file": db.credentialsFile = next; i += 1
            default:
                if t.hasPrefix("--port=") { db.port = Int(t.dropFirst(7)) ?? 0 }
                else if t.hasPrefix("--credentials-file=") { db.credentialsFile = String(t.dropFirst(19)) }
                else if t.range(of: DBConfig.instancePattern, options: .regularExpression) != nil { db.instance = t }
            }
            i += 1
        }
        if db.instance.isEmpty { skipped.append(line); continue }
        db.name = String(db.instance.split(separator: ":").last!)
        configs.append(db)
    }
    return (configs, skipped)
}

/// Passwords live only in the login Keychain, one generic-password item per connection id.
enum Keychain {
    static let service = "CloudSQLPlugin"
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }
    static func get(_ account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    /// Empty value deletes. Returns false if the Keychain refused the write.
    @discardableResult
    static func set(_ account: String, _ value: String) -> Bool {
        if value.isEmpty { SecItemDelete(query(account) as CFDictionary); return true }
        let data = Data(value.utf8)
        let status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query(account)
            q[kSecValueData as String] = data
            return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }
}

/// Parses `lsof -Fpc` output ("p<pid>" then "c<command>" lines) into (pid, command) pairs.
func parseLsof(_ out: String) -> [(pid: Int32, name: String)] {
    var result: [(pid: Int32, name: String)] = [], pid: Int32?
    for line in out.split(separator: "\n") {
        if line.hasPrefix("p") { pid = Int32(line.dropFirst()) }
        else if line.hasPrefix("c"), let pid { result.append((pid, String(line.dropFirst()))) }
    }
    return result
}

/// Processes listening on a TCP port.
func portHolders(_ port: Int) -> [(pid: Int32, name: String)] {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
    p.arguments = ["-nP", "+c", "0", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fpc"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return [] }
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    return parseLsof(out)
}

enum Status: Equatable {
    case stopped, starting, ready, stopping, failed(String)
}

struct ProxyOutput {
    private var partialLine = Data()
    private(set) var isReady = false
    private var lastLine: String?
    private var lastError: String?

    var failure: String { lastError ?? lastLine ?? "Proxy exited" }

    mutating func append(_ chunk: Data) {
        partialLine.append(chunk)
        var lineStart = partialLine.startIndex
        for newline in partialLine.indices where partialLine[newline] == 0x0A {
            record(String(decoding: partialLine[lineStart..<newline], as: UTF8.self))
            lineStart = newline + 1
        }
        partialLine.removeSubrange(partialLine.startIndex..<lineStart)
    }

    mutating func finish() {
        record(String(decoding: partialLine, as: UTF8.self))
        partialLine.removeAll()
    }

    private mutating func record(_ raw: String) {
        let line = raw.trimmingCharacters(in: .newlines)
        guard !line.isEmpty else { return }
        let message = line.count > 20 && line.first?.isNumber == true ? String(line.dropFirst(20)) : line
        lastLine = message
        if message.localizedCaseInsensitiveContains("error") || message.contains("failed") {
            lastError = message
        }
        if message.contains("ready for new connections") { isReady = true }
    }
}

@MainActor
final class Store: ObservableObject {
    @Published var dbs: [DBConfig] = [] { didSet { save() } }
    @Published private(set) var status: [UUID: Status] = [:]
    @Published private(set) var saveError: String?
    @Published var proxyPath: String { didSet { UserDefaults.standard.set(proxyPath, forKey: "proxyPath") } }

    private struct RunningProxy {
        let process: Process
        let config: DBConfig
        var output = ProxyOutput()
    }

    // A normal quit stops the children. A crash can leave them running.
    private var running: [UUID: RunningProxy] = [:]
    private var sigterm: DispatchSourceSignal?
    private let configFile: URL
    private(set) var configNotice: String?
    private(set) var canEditConfig = true

    static let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CloudSQLPlugin/connections.json")
    private static let searchDirs = ["/opt/homebrew/bin", "/usr/local/bin",
                                     NSHomeDirectory() + "/google-cloud-sdk/bin"]

    convenience init() {
        self.init(configFile: Self.file, proxyPath: UserDefaults.standard.string(forKey: "proxyPath")
            ?? Self.searchDirs.map { $0 + "/cloud-sql-proxy" }.first { FileManager.default.isExecutableFile(atPath: $0) }
            ?? "/usr/local/bin/cloud-sql-proxy")

        // Route SIGTERM through a normal quit so willTerminate can stop the children.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        sigterm = source
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopAll() }
        }
        for db in dbs where db.autoConnect { start(db) }
    }

    init(configFile: URL, proxyPath: String) {
        self.configFile = configFile
        self.proxyPath = proxyPath
        load()
    }

    private func load() {
        let data: Data
        do {
            data = try Data(contentsOf: configFile)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return
        } catch {
            canEditConfig = false
            configNotice = "Could not read connections. Restore access to the file and reopen the app. \(error.localizedDescription)"
            return
        }

        do {
            _dbs = Published(initialValue: try decodeConfigs(data))
        } catch {
            let backup = configFile.appendingPathExtension("bak-\(UUID().uuidString)")
            do {
                try FileManager.default.moveItem(at: configFile, to: backup)
                configNotice = "Could not load connections. A copy of the original is at \(backup.path)."
            } catch {
                canEditConfig = false
                configNotice = "Could not load or back up connections. Repair or move the original file and reopen the app. \(error.localizedDescription)"
            }
        }
    }

    private func save() {
        guard canEditConfig else { return }
        do {
            try FileManager.default.createDirectory(at: configFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(dbs).write(to: configFile, options: .atomic)
            saveError = nil
        } catch {
            saveError = "Could not save connections. \(error.localizedDescription)"
        }
    }

    func state(_ id: UUID) -> Status { status[id] ?? .stopped }
    var connectedCount: Int { status.values.filter { $0 == .ready }.count }

    func activeConnection(_ id: UUID) -> DBConfig? { running[id]?.config }

    func connectionForCopy(_ saved: DBConfig) -> DBConfig {
        activeConnection(saved.id) ?? saved
    }

    func start(_ db: DBConfig) {
        let id = db.id
        guard running[id] == nil else { return }
        if let issue = db.startupIssue {
            status[id] = .failed(issue)
            return
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: proxyPath)
        var args = ["--address", "127.0.0.1", "--port", String(db.port), "--run-connection-test"]
        if db.privateIP { args.append("--private-ip") }
        if db.gcloudAuth { args.append("--gcloud-auth") }
        if db.iamAuth { args.append("--auto-iam-authn") }
        if !db.credentialsFile.isEmpty { args += ["--credentials-file", db.credentialsFile] }
        p.arguments = args + ["--", db.instance]
        var env = ProcessInfo.processInfo.environment   // GUI apps get a bare PATH
        env["PATH"] = (Self.searchDirs + [env["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
        p.environment = env

        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
        } catch {
            status[id] = .failed("Can't run \(proxyPath): \(error.localizedDescription)")
            return
        }

        running[id] = RunningProxy(process: p, config: db)
        status[id] = .starting
        let output = AsyncStream<Data> { stream in
            DispatchQueue.global(qos: .utility).async {
                let handle = pipe.fileHandleForReading
                // A single reader preserves output order and drains the final bytes.
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    stream.yield(chunk)
                }
                p.waitUntilExit()
                stream.finish()
            }
        }
        Task { [weak self] in
            for await chunk in output { self?.receive(chunk, for: id) }
            self?.ended(id)
        }
    }

    func stop(_ id: UUID) {
        guard let proxy = running[id] else { status[id] = .stopped; return }
        guard state(id) != .stopping else { return }
        status[id] = .stopping
        proxy.process.terminate()
    }

    func stopAll() {
        let processes = running.values.map(\.process)
        for process in processes { process.terminate() }
        for process in processes { process.waitUntilExit() }
    }

    /// Adds the connections found in `text` (see parseConnectionLines) and returns a summary for the user.
    /// Skips ones already present (same instance and port); gives port-less ones the next free port from 5432.
    func importConnections(_ text: String) -> String {
        guard canEditConfig else { return "Connections can't be edited right now." }
        let (found, skipped) = parseConnectionLines(text)
        var all = dbs, added = 0, existing = 0
        for var db in found {
            if all.contains(where: { $0.instance == db.instance && (db.port == 0 || $0.port == db.port) }) { existing += 1; continue }
            if db.port == 0 {
                db.port = db.engine.defaultPort
                while all.contains(where: { $0.port == db.port }) { db.port += 1 }
            }
            all.append(db)
            added += 1
        }
        if added > 0 { dbs = all }   // one save
        var msg = "Imported \(added) connection\(added == 1 ? "" : "s")."
        if existing > 0 { msg += " \(existing) already existed." }
        if !skipped.isEmpty { msg += "\n\nSkipped (no valid project:region:instance):\n" + skipped.joined(separator: "\n") }
        if found.isEmpty && skipped.isEmpty { msg = "No connections found. Put one per line, e.g.\ncloud-sql-proxy -g -p 5439 project:region:instance" }
        return msg
    }

    /// Stops the cloud-sql-proxy holding db.port (one of ours or one started in a terminal), then connects.
    /// Never stops anything that isn't a cloud-sql-proxy, e.g. a local Postgres.
    func takeOverPort(_ db: DBConfig) {
        let holders = portHolders(db.port)
        if let other = holders.first(where: { !$0.name.hasPrefix("cloud-sql-proxy") && !$0.name.hasPrefix("cloud_sql_proxy") }) {
            status[db.id] = .failed("Port \(db.port) is used by \(other.name) (pid \(other.pid)), which isn't a Cloud SQL proxy, so it was left alone. Pick another port.")
            return
        }
        for holder in holders {
            if let ours = running.first(where: { $0.value.process.processIdentifier == holder.pid })?.key { stop(ours) }
            else { kill(holder.pid, SIGTERM) }
        }
        status[db.id] = .starting
        Task {
            // ponytail: lsof runs on the main actor (~tens of ms per call); fine for a 5 s wait.
            for _ in 0..<50 {
                if portHolders(db.port).isEmpty { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard state(db.id) == .starting, running[db.id] == nil else { return }   // user switched it off meanwhile
            start(db)
        }
    }

    func disconnectAll() {
        for id in running.keys { stop(id) }
    }

    func remove(_ id: UUID) {
        guard canEditConfig else { return }
        if running[id] != nil { stop(id) }
        else { status.removeValue(forKey: id) }
        dbs.removeAll { $0.id == id }
        if saveError == nil { Keychain.set(id.uuidString, "") }
    }

    private func receive(_ chunk: Data, for id: UUID) {
        running[id]?.output.append(chunk)
        if state(id) == .starting, running[id]?.output.isReady == true {
            status[id] = .ready
        }
    }

    private func ended(_ id: UUID) {
        guard var proxy = running.removeValue(forKey: id) else { return }
        if !dbs.contains(where: { $0.id == id }) {
            status.removeValue(forKey: id)
        } else if state(id) == .stopping {
            status[id] = .stopped
        } else {
            proxy.output.finish()
            let raw = proxy.output.failure
            let nice = friendlyError(raw, port: proxy.config.port)
            status[id] = .failed(nice == raw ? raw : "\(nice)\n\nDetails: \(raw)")
        }
    }
}
