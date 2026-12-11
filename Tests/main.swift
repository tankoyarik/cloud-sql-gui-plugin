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

// line import
let parsed = parseConnectionLines("""
# comment
cloud-sql-proxy -g -p 5439 my-project:us-central1:dev-db

-i --port=54329 my-project:europe-west1:analytics
cloud-sql-proxy -c /k.json my-project:europe-west1:prod-db
cloud-sql-proxy -p 1 notvalid
""")
precondition(parsed.configs.count == 3, "\(parsed.configs)")
let (dev, iam, prod) = (parsed.configs[0], parsed.configs[1], parsed.configs[2])
precondition(dev.name == "dev-db" && dev.port == 5439 && dev.gcloudAuth)
precondition(iam.name == "analytics" && iam.port == 54329 && iam.iamAuth && !iam.gcloudAuth)
precondition(prod.port == 0 && prod.credentialsFile == "/k.json")
precondition(parsed.skipped == ["cloud-sql-proxy -p 1 notvalid"], "\(parsed.skipped)")

// lsof -Fpc parsing
let holders = parseLsof("p10039\nccloud-sql-proxy\nf6\np42\ncpostgres\n")
precondition(holders.count == 2 && holders[0].pid == 10039 && holders[0].name == "cloud-sql-proxy" && holders[1].name == "postgres")

// a fresh install has no config file and must start with zero connections
MainActor.assumeIsolated {
    let fresh = Store(configFile: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(UUID())/connections.json"), proxyPath: "/nonexistent")
    precondition(fresh.dbs.isEmpty && fresh.configNotice == nil)
}
print("ok")
