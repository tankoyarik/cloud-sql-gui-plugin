import Foundation

// Run with `make test`. Compiled together with Model.swift; plain asserts because Command Line Tools ship no XCTest.
var db = DBConfig(engine: .postgres, port: 5433, user: "app", database: "main")
func check(_ got: String?, _ want: String) { precondition(got == want, "\n got: \(got ?? "nil")\nwant: \(want)") }

check(connectionURL(db, password: "p@ss:w/rd"), "postgresql://app:p%40ss%3Aw%2Frd@127.0.0.1:5433/main")
check(connectionURL(db, password: nil), "postgresql://app@127.0.0.1:5433/main")
db.engine = .mysql
check(connectionURL(db, password: ""), "mysql://app@127.0.0.1:5433/main")
db.engine = .sqlserver
check(connectionURL(db, password: "x"), "sqlserver://app:x@127.0.0.1:5433?database=main")
db.user = ""
check(connectionURL(db, password: "ignored"), "sqlserver://127.0.0.1:5433?database=main")

let rows = try! decodeConfigs(#"[{"name":"a","instance":"p:r:i","port":6000}]"#.data(using: .utf8)!)
precondition(rows.count == 1 && rows[0].port == 6000 && rows[0].engine == .postgres && !rows[0].iamAuth)

// friendly errors, using lines captured from cloud-sql-proxy 2.18
precondition(friendlyError("Error starting proxy: [p:r:i] Unable to mount socket: listen tcp 127.0.0.1:5440: bind: address already in use", port: 5440).hasPrefix("Port 5440 is already in use"))
precondition(friendlyError(#"failed to get instance metadata (connection name = "p:r:x"): googleapi: Error 404: The Cloud SQL instance does not exist., instanceDoesNotExist"#, port: 1).hasPrefix("Instance not found"))
precondition(friendlyError("googleapi: Error 400: Project specified in the request is invalid., errorInvalidProject", port: 1).hasPrefix("Project not found"))
precondition(friendlyError("config error: open /nope.json: no such file or directory", port: 1).hasPrefix("Service-account key file"))
precondition(friendlyError("something new", port: 1) == "something new")

var output = ProxyOutput()
output.append(Data("2026/12/11 10:00:00 proxy is ready for new con".utf8))
precondition(!output.isReady)
output.append(Data("nections!\nError: caf".utf8) + Data([0xC3]))
precondition(output.isReady)
output.append(Data([0xA9]) + Data(" failed".utf8))
output.finish()
precondition(output.failure == "Error: café failed")

@MainActor
func waitFor(_ description: String, timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while !condition() {
        precondition(clock.now < deadline, "Timed out waiting for \(description)")
        try await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor
func checkProxy() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let fakeProxy = directory.appendingPathComponent("fake-proxy")
    let firstRead = directory.appendingPathComponent("partial")
    let continueReading = directory.appendingPathComponent("continue")
    let finish = directory.appendingPathComponent("finish")
    let script = #"""
    #!/bin/sh
    set -eu
    cd "$(dirname "$0")"
    printf '2026/12/11 10:00:00 The proxy is ready for new con'
    touch partial
    wait_for_file() {
        attempts=0
        until [ -f "$1" ]; do
            attempts=$((attempts + 1))
            [ "$attempts" -lt 500 ] || exit 2
            sleep 0.02
        done
    }
    wait_for_file continue
    printf 'nections!\r\n'
    wait_for_file finish
    printf '2026/12/11 10:00:01 Error: caf\303'
    sleep 0.1
    printf '\251: address already in use'
    exit 1
    """#
    try Data(script.utf8).write(to: fakeProxy)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeProxy.path)

    let original = DBConfig(name: "Development", instance: "p:r:i", port: 5433, user: "app", database: "dev")
    let configFile = directory.appendingPathComponent("connections.json")
    let store = Store(configFile: configFile, proxyPath: fakeProxy.path)
    store.dbs = [original]
    let saved = try decodeConfigs(Data(contentsOf: configFile))
    precondition(saved == [original])
    defer { store.stopAll() }

    for port in [Int.min, -1, 0, 65536, Int.max] {
        let data = Data(#"[{"instance":"p:r:i","port":\#(port)}]"#.utf8)
        let invalid = try decodeConfigs(data)[0]
        precondition(connectionURL(invalid, password: nil) == nil)
        store.start(invalid)
        precondition(store.activeConnection(invalid.id) == nil)
        precondition(store.state(invalid.id) == .failed("Enter a local port between 1 and 65535."))
    }
    for port in [1, 65535] {
        var valid = original
        valid.port = port
        precondition(valid.startupIssue == nil)
        check(connectionURL(valid, password: nil), "postgresql://app@127.0.0.1:\(port)/dev")
    }

    store.start(original)
    try await waitFor("first partial line") { FileManager.default.fileExists(atPath: firstRead.path) }
    precondition(store.state(original.id) == .starting)
    try Data().write(to: continueReading)
    try await waitFor("split readiness message") { store.state(original.id) == .ready }

    store.dbs[0].port = 6432
    store.dbs[0].instance = "p:r:other"
    store.dbs[0].database = "other"
    let edited = store.dbs[0]
    precondition(store.activeConnection(original.id) == original)
    precondition(edited.hasPendingChanges(from: original))
    check(connectionURL(store.connectionForCopy(edited), password: "example"),
          "postgresql://app:example@127.0.0.1:5433/dev")

    try Data().write(to: finish)
    try await waitFor("split error and exit") {
        if case .failed = store.state(original.id) { return true }
        return false
    }
    if case .failed(let message) = store.state(original.id) {
        precondition(message.hasPrefix("Port 5433 is already in use."))
        precondition(message.contains("café: address already in use"))
    }
    precondition(store.activeConnection(original.id) == nil)
    check(connectionURL(store.connectionForCopy(edited), password: nil),
          "postgresql://app@127.0.0.1:6432/other")
}

try await checkProxy()

func checkImport() throws {
    let parsed = parseConnectionLines("""
    # comment
    cloud-sql-proxy -g -p 5439 my-project:us-central1:dev-db

    -i --port=54329 my-project:europe-west1:analytics
    cloud-sql-proxy -c "/Keys/Team Cloud SQL.json" my-project:europe-west1:prod-db
    cloud-sql-proxy -p typo p:r:i
    cloud-sql-proxy --port=0 p:r:i
    cloud-sql-proxy --port=65536 p:r:i
    cloud-sql-proxy --unsupported p:r:i
    cloud-sql-proxy p:r:i p:r:two
    cloud-sql-proxy -c "unclosed key p:r:i
    cloud-sql-proxy -g -i p:r:i
    cloud-sql-proxy -c -g p:r:i
    """)
    precondition(parsed.rows.map(\.id) == [2, 4, 5])
    precondition(parsed.issues.map(\.id) == Array(6...13))
    let (dev, iam, prod) = (parsed.rows[0], parsed.rows[1], parsed.rows[2])
    precondition(dev.config.name == "dev-db" && dev.requestedPort == 5439 && dev.config.gcloudAuth)
    precondition(iam.requestedPort == 54329 && iam.config.iamAuth)
    precondition(prod.requestedPort == nil && prod.config.credentialsFile == "/Keys/Team Cloud SQL.json")
}

@MainActor
func checkTakeoverCancellation() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fakeProxy = directory.appendingPathComponent("fake-proxy")
    let releaseOwner = directory.appendingPathComponent("release-owner")
    let targetStarted = directory.appendingPathComponent("target-started")
    let script = #"""
    #!/bin/sh
    set -eu
    cd "$(dirname "$0")"
    for arg do instance="$arg"; done
    if [ "$instance" = p:r:owner ]; then
        trap '' TERM
        printf 'The proxy is ready for new connections!\n'
        attempts=0
        until [ -f release-owner ]; do
            attempts=$((attempts + 1))
            [ "$attempts" -lt 150 ] || exit 2
            /bin/sleep 0.02
        done
    elif [ -f release-owner ]; then
        touch target-started
    else
        printf 'Error: bind: address already in use\n'
        exit 1
    fi
    """#
    try Data(script.utf8).write(to: fakeProxy)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeProxy.path)
    let store = Store(configFile: directory.appendingPathComponent("connections.json"), proxyPath: fakeProxy.path)
    let owner = DBConfig(name: "Owner", instance: "p:r:owner", port: 5433)
    let target = DBConfig(name: "Target", instance: "p:r:target", port: owner.port)
    store.dbs = [owner, target]
    defer {
        try? Data().write(to: releaseOwner)
        store.stopAll()
    }
    store.start(owner)
    try await waitFor("managed proxy") { store.state(owner.id) == .ready }
    store.start(target)
    try await waitFor("managed port conflict") { store.takeoverCandidate(for: target) == owner }
    var edited = target
    edited.port += 1
    precondition(store.takeoverCandidate(for: edited) == nil)

    store.takeOverPort(target)
    precondition(store.state(target.id) == .starting)
    precondition(store.activeConnection(target.id) == nil)
    store.disconnectAll()
    precondition(store.state(target.id) == .stopped)
    try Data().write(to: releaseOwner)
    try await waitFor("managed proxy to stop") { store.state(owner.id) == .stopped }
    try await Task.sleep(for: .milliseconds(250))
    precondition(store.state(target.id) == .stopped)
    precondition(!FileManager.default.fileExists(atPath: targetStarted.path))

    try FileManager.default.removeItem(at: releaseOwner)
    store.start(owner)
    try await waitFor("restarted managed proxy") { store.state(owner.id) == .ready }
    store.start(target)
    try await waitFor("second managed conflict") { store.takeoverCandidate(for: target) == owner }
    store.takeOverPort(target)
    try Data().write(to: releaseOwner)
    try await waitFor("successful takeover") { FileManager.default.fileExists(atPath: targetStarted.path) }
}

@MainActor
func checkFreshInstallAndImportPlan() {
    let fresh = Store(configFile: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(UUID())/connections.json"), proxyPath: "/nonexistent")
    precondition(fresh.dbs.isEmpty && fresh.configNotice == nil)
    var draft = parseConnectionLines("p:r:one\n--port=3306 p:r:two\n--port=3306 p:r:three")
    draft.rows[0].config.engine = .mysql
    let plan = fresh.planImport(draft)
    precondition(plan.connections[1]?.port == 3307 && plan.connections[2]?.port == 3306)
    precondition(plan.issues.map(\.id) == [3])
}

try checkImport()
try await checkTakeoverCancellation()
checkFreshInstallAndImportPlan()

// import feedback: empty file, all-invalid file, and a usable file
MainActor.assumeIsolated {
    let store = Store(configFile: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(UUID())/c.json"), proxyPath: "/nonexistent")
    @MainActor func problem(_ text: String) -> String? {
        let d = parseConnectionLines(text); return importProblem(fileName: "f.txt", draft: d, plan: store.planImport(d))
    }
    precondition(problem("")?.contains("contains no connections") == true)
    precondition(problem("# only a comment\n\n")?.contains("contains no connections") == true)
    let bad = problem("cloud-sql-proxy -p 1 notvalid\nhello world")
    precondition(bad?.contains("Nothing in “f.txt” could be imported") == true && bad?.contains("Line 1:") == true && bad?.contains("Line 2:") == true, bad ?? "nil")
    precondition(problem("cloud-sql-proxy -p 5439 my-project:us-central1:dev-db") == nil)
}

// outside proxies: lsof -Fpcn + ps parsing; only cloud-sql-proxy processes count
let listening = parseListeningProxies(
    lsof: "p1966\nccloud-sql-proxy\nf6\nn127.0.0.1:54329\np42\ncpostgres\nf5\nn*:5432\np77\ncloud-sql-proxy\n",
    ps: " 1966 cloud-sql-proxy --auto-iam-authn -p 54329 my-project:europe-west1:analytics\n")
precondition(listening.count == 1 && listening[54329] == ExternalProxy(pid: 1966, instance: "my-project:europe-west1:analytics"), "\(listening)")
precondition(parseListeningProxies(lsof: "p5\nccloud-sql-proxy\nn127.0.0.1:5440\n", ps: "")[5440] == ExternalProxy(pid: 5, instance: nil))

// outside proxies: only a verified match may be stopped, and only if nothing changed since confirmation
do {
    var target = DBConfig(); target.instance = "my-project:europe-west1:analytics"; target.port = 54329
    let verified = ExternalProxy(pid: 1966, instance: "my-project:europe-west1:analytics")
    let other = ExternalProxy(pid: 1966, instance: "my-project:europe-west1:prod-db")
    let unknown = ExternalProxy(pid: 1966, instance: nil)
    precondition(isVerifiedExternal(verified, for: target))
    precondition(!isVerifiedExternal(other, for: target) && !isVerifiedExternal(unknown, for: target) && !isVerifiedExternal(nil, for: target))
    precondition(mayStopExternal(confirmed: verified, current: [54329: verified], db: target))
    precondition(!mayStopExternal(confirmed: other, current: [54329: other], db: target), "mismatched instance")
    precondition(!mayStopExternal(confirmed: unknown, current: [54329: unknown], db: target), "unverified instance")
    precondition(!mayStopExternal(confirmed: verified, current: [:], db: target), "listener gone")
    precondition(!mayStopExternal(confirmed: verified, current: [54329: ExternalProxy(pid: 4242, instance: verified.instance)], db: target), "PID changed")
    precondition(!mayStopExternal(confirmed: verified, current: [54329: other], db: target), "instance changed")
}
print("ok")
