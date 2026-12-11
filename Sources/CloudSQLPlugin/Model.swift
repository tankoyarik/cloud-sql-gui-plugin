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

struct ImportRow: Identifiable {
    let id: Int
    var config: DBConfig
    var requestedPort: Int?
}

struct ImportIssue: Identifiable, Error {
    let id: Int
    let message: String
}

struct ConnectionImport: Identifiable {
    let id = UUID()   // lets the preview sheet be driven by `.sheet(item:)`
    var rows: [ImportRow] = []
    var issues: [ImportIssue] = []
}

struct ImportPlan {
    var connections: [Int: DBConfig] = [:]
    var issues: [ImportIssue]
}

/// Why nothing in a file can be imported, or nil when the preview has at least one connection to offer.
func importProblem(fileName: String, draft: ConnectionImport, plan: ImportPlan) -> String? {
    guard plan.connections.isEmpty else { return nil }
    let example = "Expected one connection per line, e.g.\ncloud-sql-proxy -g -p 5439 my-project:us-central1:my-db"
    if plan.issues.isEmpty { return "“\(fileName)” contains no connections.\n\n\(example)" }
    let shown = plan.issues.prefix(8).map { "Line \($0.id): \($0.message)" }
    let more = plan.issues.count > shown.count ? "\n…and \(plan.issues.count - shown.count) more." : ""
    return "Nothing in “\(fileName)” could be imported.\n\n" + shown.joined(separator: "\n") + more + "\n\n" + example
}

/// Reads a limited subset of proxy flags. Quoting is parsed as text and never evaluated.
func parseConnectionLines(_ text: String) -> ConnectionImport {
    var result = ConnectionImport()
    let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    for (index, raw) in lines.enumerated() {
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty, !line.hasPrefix("#") else { continue }
        let number = index + 1
        do {
            result.rows.append(try parseConnectionLine(line, number: number))
        } catch let issue as ImportIssue {
            result.issues.append(issue)
        } catch {
            result.issues.append(ImportIssue(id: number, message: "Could not read the connection."))
        }
    }
    return result
}

private func parseConnectionLine(_ line: String, number: Int) throws -> ImportRow {
    func issue(_ message: String) -> ImportIssue { ImportIssue(id: number, message: message) }

    var db = DBConfig()
    var port: Int?
    var tokens = try connectionTokens(line, issue: issue)[...]
    if tokens.first == "cloud-sql-proxy" { tokens.removeFirst() }

    while let token = tokens.popFirst() {
        let flag = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard let option = flag.first, !option.isEmpty else { throw issue("Unexpected empty argument.") }
        switch option {
        case "-p", "--port":
            let value = flag.count == 2 ? String(flag[1]) : tokens.popFirst()
            guard port == nil, let value, let parsed = Int(value), (1...65535).contains(parsed) else {
                throw issue("Specify one port between 1 and 65535.")
            }
            port = parsed
        case "-c", "--credentials-file":
            let value = flag.count == 2 ? String(flag[1]) : tokens.popFirst()
            guard db.credentialsFile.isEmpty, let value, !value.isEmpty, !value.hasPrefix("-") else {
                throw issue("Specify one service-account key file path.")
            }
            db.credentialsFile = value
        default:
            switch token {
            case "-g", "--gcloud-auth": db.gcloudAuth = true
            case "-i", "--auto-iam-authn": db.iamAuth = true
            case "--private-ip": db.privateIP = true
            case "--":
                guard db.instance.isEmpty, tokens.count == 1, let instance = tokens.popFirst() else {
                    throw issue("Specify exactly one instance.")
                }
                db.instance = instance
            default:
                guard !token.hasPrefix("-") else { throw issue("Unsupported proxy option.") }
                guard db.instance.isEmpty else { throw issue("Specify exactly one instance.") }
                db.instance = token
            }
        }
    }
    if let message = db.startupIssue { throw issue(message) }
    db.name = db.instance.split(separator: ":").last.map(String.init) ?? db.instance
    return ImportRow(id: number, config: db, requestedPort: port)
}

private func connectionTokens(_ line: String, issue: (String) -> ImportIssue) throws -> [String] {
    var tokens: [String] = []
    var token = ""
    var quote: Character?
    var escaping = false
    var started = false
    for character in line {
        if escaping {
            token.append(character)
            escaping = false
        } else if character == "\\" && quote != "'" {
            escaping = true
            started = true
        } else if let delimiter = quote {
            if character == delimiter { quote = nil }
            else { token.append(character) }
        } else if character == "'" || character == "\"" {
            quote = character
            started = true
        } else if character.isWhitespace {
            if started { tokens.append(token) }
            token = ""
            started = false
        } else {
            token.append(character)
            started = true
        }
    }
    guard quote == nil, !escaping else { throw issue("Close the quote or complete the escape.") }
    if started { tokens.append(token) }
    return tokens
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

/// A cloud-sql-proxy listening on a port that this app didn't start (e.g. run from a terminal).
struct ExternalProxy: Equatable, Sendable {
    let pid: Int32
    let instance: String?   // nil if its command line couldn't be read
}

/// Maps listening port -> cloud-sql-proxy, from `lsof -Fpcn` output and `ps -o pid=,command=` output.
func parseListeningProxies(lsof: String, ps: String) -> [Int: ExternalProxy] {
    var ports: [Int32: [Int]] = [:]
    var pid: Int32?, isProxy = false
    for line in lsof.split(separator: "\n") {
        switch line.first {
        case "p": pid = Int32(line.dropFirst()); isProxy = false
        case "c": isProxy = line.dropFirst().hasPrefix("cloud-sql-proxy") || line.dropFirst().hasPrefix("cloud_sql_proxy")
        case "n":
            if isProxy, let pid, let colon = line.lastIndex(of: ":"), let port = Int(line[line.index(after: colon)...]) {
                ports[pid, default: []].append(port)
            }
        default: break
        }
    }
    var instances: [Int32: String] = [:]
    for line in ps.split(separator: "\n") {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard let first = parts.first, let pid = Int32(first) else { continue }
        instances[pid] = parts.dropFirst().map(String.init).last { $0.range(of: DBConfig.instancePattern, options: .regularExpression) != nil }
    }
    var result: [Int: ExternalProxy] = [:]
    for (pid, list) in ports { for port in list { result[port] = ExternalProxy(pid: pid, instance: instances[pid]) } }
    return result
}

/// Only a proxy serving the connection's own instance counts as "running outside the app".
/// One whose instance can't be read, or that serves another database, is just "port in use".
func isVerifiedExternal(_ proxy: ExternalProxy?, for db: DBConfig) -> Bool {
    proxy != nil && proxy?.instance == db.instance
}

/// A stop goes ahead only if the listener on the port is still exactly the verified proxy the user confirmed
/// (same PID, same instance). Guards against PID reuse and the port changing hands after confirmation.
func mayStopExternal(confirmed: ExternalProxy, current: [Int: ExternalProxy], db: DBConfig) -> Bool {
    isVerifiedExternal(confirmed, for: db) && current[db.port] == confirmed
}

/// Whether anything (any process, any user) is listening on a local TCP port: try to bind 127.0.0.1:port.
func portIsListening(_ port: Int) -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(UInt16(port).bigEndian)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    return bound != 0
}

/// cloud-sql-proxy processes of the current user listening on TCP ports, keyed by port.
func listeningProxies() -> [Int: ExternalProxy] {
    func run(_ path: String, _ args: [String]) -> String {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return out
    }
    let lsof = run("/usr/sbin/lsof", ["-nP", "-a", "-u", String(getuid()), "-iTCP", "-sTCP:LISTEN", "+c", "0", "-Fpcn"])
    let pids = parseListeningProxies(lsof: lsof, ps: "").values.map { String($0.pid) }
    guard !pids.isEmpty else { return [:] }
    return parseListeningProxies(lsof: lsof, ps: run("/bin/ps", ["-o", "pid=,command=", "-p", pids.joined(separator: ",")]))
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
    /// Proxies started outside the app that listen on a configured connection's port.
    @Published private(set) var external: [UUID: ExternalProxy] = [:]
    private var externalTimer: Timer?
    @Published var proxyPath: String { didSet { UserDefaults.standard.set(proxyPath, forKey: "proxyPath") } }

    private struct RunningProxy {
        let process: Process
        let config: DBConfig
        var output = ProxyOutput()
    }

    // A normal quit stops the children. A crash can leave them running.
    private var running: [UUID: RunningProxy] = [:]
    private var failedBindPorts: [UUID: Int] = [:]
    private var pendingTakeovers: [UUID: Task<Void, Never>] = [:]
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
        refreshExternal()
        // ponytail: polls lsof every 10 s off the main thread; an event source (kqueue on ports) isn't worth it here.
        externalTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshExternal() }
        }
    }

    /// Re-scans for proxies started outside the app, in the background.
    func refreshExternal() {
        Task {
            let found = await Task.detached { listeningProxies() }.value
            let ours = Set(running.values.map { $0.process.processIdentifier })
            var matched: [UUID: ExternalProxy] = [:]
            for db in dbs where running[db.id] == nil {
                if let proxy = found[db.port], !ours.contains(proxy.pid) { matched[db.id] = proxy }
            }
            if matched != external { external = matched }
            // A busy-port error is stale once the outside proxy is shown, or once nothing listens on the port any more.
            for db in dbs where failedBindPorts[db.id] != nil && running[db.id] == nil {
                if matched[db.id] != nil || found[db.port] == nil && !portIsListening(db.port) {
                    failedBindPorts[db.id] = nil
                    status[db.id] = .stopped
                }
            }
        }
    }

    /// Stops a verified outside proxy the user confirmed. Re-checks PID, port and instance right before signalling.
    func stopExternal(_ db: DBConfig, confirmed proxy: ExternalProxy) {
        Task {
            let current = await Task.detached { listeningProxies() }.value
            guard mayStopExternal(confirmed: proxy, current: current, db: db) else {
                status[db.id] = .failed("The proxy on port \(db.port) changed since you confirmed, so nothing was stopped.")
                refreshExternal()
                return
            }
            if kill(proxy.pid, SIGTERM) != 0 {
                status[db.id] = .failed("Couldn't stop the outside proxy (PID \(proxy.pid)): \(String(cString: strerror(errno)))")
            }
            for _ in 0..<30 {   // up to 3 s for it to exit
                try? await Task.sleep(for: .milliseconds(100))
                if kill(proxy.pid, 0) != 0 { break }
            }
            refreshExternal()
        }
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
    var connectedCount: Int {
        status.values.filter { $0 == .ready }.count
            + dbs.filter { isVerifiedExternal(external[$0.id], for: $0) }.count
    }

    func activeConnection(_ id: UUID) -> DBConfig? { running[id]?.config }

    func connectionForCopy(_ saved: DBConfig) -> DBConfig {
        activeConnection(saved.id) ?? saved
    }

    func start(_ db: DBConfig) {
        let id = db.id
        guard running[id] == nil, pendingTakeovers[id] == nil else { return }
        failedBindPorts[id] = nil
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
        pendingTakeovers.removeValue(forKey: id)?.cancel()
        failedBindPorts[id] = nil
        guard let proxy = running[id] else { status[id] = .stopped; return }
        guard state(id) != .stopping else { return }
        status[id] = .stopping
        proxy.process.terminate()
    }

    func stopAll() {
        for id in Array(pendingTakeovers.keys) { stop(id) }
        let processes = running.values.map(\.process)
        for process in processes { process.terminate() }
        for process in processes { process.waitUntilExit() }
    }

    func planImport(_ draft: ConnectionImport) -> ImportPlan {
        var plan = ImportPlan(issues: draft.issues)
        var occupied = Set(dbs.map(\.port))
        occupied.formUnion(running.values.map { $0.config.port })
        let requested = Set(draft.rows.compactMap(\.requestedPort))
        var instances = Set(dbs.map(\.instance))

        for row in draft.rows {
            var db = row.config
            if let port = row.requestedPort {
                guard !occupied.contains(port) else {
                    plan.issues.append(ImportIssue(id: row.id, message: "Port \(port) is already assigned."))
                    continue
                }
                db.port = port
            } else {
                guard !instances.contains(db.instance) else {
                    plan.issues.append(ImportIssue(id: row.id, message: "Instance is already listed. Specify a distinct port to add it again."))
                    continue
                }
                db.port = db.engine.defaultPort
                while occupied.contains(db.port) || requested.contains(db.port) { db.port += 1 }
            }
            if let issue = db.startupIssue {
                plan.issues.append(ImportIssue(id: row.id, message: issue))
                continue
            }
            occupied.insert(db.port)
            instances.insert(db.instance)
            plan.connections[row.id] = db
        }
        plan.issues.sort { $0.id < $1.id }
        return plan
    }

    func importConnections(_ draft: ConnectionImport) {
        guard canEditConfig else { return }
        let plan = planImport(draft)
        let accepted = plan.connections.keys.sorted().compactMap { plan.connections[$0] }
        if !accepted.isEmpty { dbs.append(contentsOf: accepted) }
    }

    func takeoverCandidate(for db: DBConfig) -> DBConfig? {
        guard failedBindPorts[db.id] == db.port, db.startupIssue == nil,
              let owner = running.values.first(where: { $0.config.port == db.port && state($0.config.id) == .ready })
        else { return nil }
        return owner.config
    }

    func takeOverPort(_ db: DBConfig) {
        guard let owner = takeoverCandidate(for: db) else { return }
        let id = db.id
        failedBindPorts[id] = nil
        stop(owner.id)
        status[id] = .starting
        pendingTakeovers[id] = Task { [weak self] in
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(5)
            while !Task.isCancelled {
                guard let self else { return }
                if self.running[owner.id] == nil {
                    self.pendingTakeovers[id] = nil
                    guard let saved = self.dbs.first(where: { $0.id == id }) else { return }
                    guard !saved.hasPendingChanges(from: db) else {
                        self.status[id] = .failed("Connection settings changed. Connect again to use the new settings.")
                        return
                    }
                    self.start(saved)
                    return
                }
                if clock.now >= deadline {
                    self.pendingTakeovers[id] = nil
                    self.status[id] = .failed("The other proxy is still stopping. Try again after it disconnects.")
                    return
                }
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { return }
            }
        }
    }

    func disconnectAll() {
        for id in Set(running.keys).union(pendingTakeovers.keys) { stop(id) }
    }

    func remove(_ id: UUID) {
        guard canEditConfig else { return }
        stop(id)
        status.removeValue(forKey: id)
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
            if raw.localizedCaseInsensitiveContains("bind: address already in use") {
                failedBindPorts[id] = proxy.config.port
                refreshExternal()   // the port may be held by a proxy started outside the app
            }
            let nice = friendlyError(raw, port: proxy.config.port)
            status[id] = .failed(nice == raw ? raw : "\(nice)\n\nDetails: \(raw)")
        }
    }
}
