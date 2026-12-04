// utmwatch-hub: the fleet's data pool.
//   utmwatch-hub serve [--db PATH] [--host 127.0.0.1] [--port 8787] [--raw-hours 48] [--keep-days 90]
//   utmwatch-hub token create --enroll [--view] [--hub URL] | --reader [LABEL]   [--db PATH]
//   utmwatch-hub hosts [--db PATH]
//   utmwatch-hub revoke HOST-UUID [--db PATH]
//   utmwatch-hub push show | test | set [options]   [--db PATH]
import Foundation
import Hummingbird
import UTMWatchFleet
import UTMWatchModel
import UTMWatchStore

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

var args = Array(CommandLine.arguments.dropFirst())
/// Removes `--name value` from the arguments and returns the value.
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let value = args[i + 1]
    args.removeSubrange(i...i + 1)
    return value
}
func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
}

let dbPath = option("--db") ?? ProcessInfo.processInfo.environment["UTMWATCH_HUB_DB"] ?? "hub.sqlite"
let store: HubStore
do { store = try HubStore(path: dbPath) } catch { fail("cannot open the hub database at \(dbPath): \(error)") }
func nowMs() -> Int64 { Date().msSince1970 }

/// Keys and server from the environment, which win over the saved ones (a Docker hub is set up this way).
func applyEnvironment(_ saved: PushSettings) -> PushSettings {
    var s = saved
    let env = ProcessInfo.processInfo.environment
    if let keys = env["UTMWATCH_BARK_KEY"], !keys.isEmpty {
        s.keys = keys.split(whereSeparator: { $0 == "," || $0 == "\n" }).map { BarkPush.parse(String($0)).key }.filter { !$0.isEmpty }
        s.on = true
    }
    if let server = env["UTMWATCH_BARK_SERVER"], !server.isEmpty { s.server = server }
    return s
}

final class PushLoop: @unchecked Sendable {
    let store: HubStore
    init(store: HubStore) { self.store = store }
    func start() {
        let pusher = HubPusher(store: store)
        pusher.onResult = { m, failure in print("utmwatch-hub: push \(failure.map { "refused (\($0))" } ?? "delivered"): \(m.title)") }
        Thread.detachNewThread { [store] in
            while true {
                let saved = store.pushSettings(), wanted = applyEnvironment(saved)
                if wanted != saved { store.setPushSettings(wanted) }
                store.noteSilentHosts(now: nowMs())
                pusher.runOnce()
                Thread.sleep(forTimeInterval: 10)
            }
        }
    }
}

let usage = """
usage:
  utmwatch-hub serve [--db PATH] [--host 127.0.0.1] [--port 8787] [--raw-hours 48] [--keep-days 90]
  utmwatch-hub token create --enroll [--view] [--hub URL] | --reader [LABEL] [--db PATH]
    --hub URL  print a pairing code for the app's Settings › Fleet › Join instead of a bare token
               (the address Macs reach this hub at, e.g. http://hub-address:8787)
  utmwatch-hub hosts [--db PATH]
  utmwatch-hub revoke HOST-UUID [--db PATH]
  utmwatch-hub push show [--db PATH]          what is pushed to the phone, and how the last push went
  utmwatch-hub push test [--db PATH]          sends a test push to every phone
  utmwatch-hub push set [--on|--off] [--key KEY]... [--server URL]
        [--issues on|off] [--risks on|off] [--offline on|off] [--findings on|off] [--endings on|off] [--urgent on|off]
        [--offline-minutes N] [--db PATH]
    --key replaces the device keys; give it once per phone. --key "" removes them all.
    UTMWATCH_BARK_KEY (keys separated by commas) and UTMWATCH_BARK_SERVER, when set, win over the saved keys and server.
"""

switch args.first {
case "token":
    guard args.dropFirst().first == "create" else { fail(usage) }
    if flag("--enroll") {
        let hub = option("--hub")
        let token = store.createEnrollToken(now: nowMs(), view: flag("--view"))
        print(hub.map { PairingCode(hub: $0, token: token).text } ?? token)
    } else if flag("--reader") {
        print(store.createReaderToken(label: args.dropFirst(2).first ?? "reader", now: nowMs()))
    } else { fail(usage) }

case "hosts":
    let hosts = store.hosts(now: nowMs())
    if hosts.isEmpty { print("No Macs enrolled.") }
    for h in hosts {
        let seen = h.lastSeen.map { "\((nowMs() - $0) / 1000) s ago" } ?? "never"
        print("\(h.uuid)  \(h.state.padding(toLength: 7, withPad: " ", startingAt: 0))  \(h.name)  (last seen \(seen), app \(h.appVersion ?? "?"))")
    }

case "revoke":
    guard args.count == 2 else { fail(usage) }
    guard store.revoke(hostUUID: args[1]) else { fail("no Mac with UUID \(args[1])") }
    print("Revoked \(args[1]).")

case "push":
    var s = store.pushSettings()
    switch args.dropFirst().first {
    case "show":
        s = applyEnvironment(s)
        func mask(_ k: String) -> String { k.count <= 8 ? String(repeating: "•", count: k.count) : k.prefix(4) + String(repeating: "•", count: k.count - 8) + k.suffix(4) }
        func onOff(_ b: Bool) -> String { b ? "on" : "off" }
        print("Pushes: \(onOff(s.on))\(s.on && s.keys.isEmpty ? " (no device key, so nothing is sent)" : "")")
        print("Keys: \(s.keys.isEmpty ? "none" : s.keys.map(mask).joined(separator: ", "))")
        print("Server: \(s.server)")
        print("Issues \(onOff(s.issues)), risks \(onOff(s.risks)), Macs that stop reporting \(onOff(s.offline)) (after \(s.offlineMinutes) min), AI findings \(onOff(s.findings)), endings \(onOff(s.endings)), urgent issues \(onOff(s.urgent))")
        if let last = store.lastPushOutcome() {
            let ago = (nowMs() - last.at) / 1000
            print("Last push: \(ago) s ago, " + (last.failure.map { "failed: \($0)" + (last.willRetry ? " (will try again)" : "") } ?? "delivered"))
        }
    case "test":
        s = applyEnvironment(s)
        if let failure = HubPusher(store: store).test(settings: s, hubName: ProcessInfo.processInfo.hostName) { fail("The test push failed: \(failure)") }
        print("Delivered to \(s.keys.filter { !$0.isEmpty }.count) phone(s).")
    case "set":
        func toggle(_ name: String, _ current: Bool) -> Bool {
            guard let v = option(name) else { return current }
            switch v.lowercased() { case "on", "yes", "true", "1": return true; case "off", "no", "false", "0": return false
            default: fail("\(name) takes on or off") }
        }
        if flag("--on") { s.on = true }
        if flag("--off") { s.on = false }
        var keys: [String] = []
        while let k = option("--key") { keys.append(contentsOf: k.split(whereSeparator: { $0 == "," || $0 == "\n" }).map(String.init)) }
        if args.contains("--key") || !keys.isEmpty || CommandLine.arguments.contains("--key") { s.keys = keys.map { BarkPush.parse($0).key }.filter { !$0.isEmpty } }
        if let server = option("--server") { s.server = server.isEmpty ? BarkPush.defaultServer : server }
        s.issues = toggle("--issues", s.issues); s.risks = toggle("--risks", s.risks); s.offline = toggle("--offline", s.offline)
        s.findings = toggle("--findings", s.findings); s.endings = toggle("--endings", s.endings); s.urgent = toggle("--urgent", s.urgent)
        if let m = option("--offline-minutes") { guard let n = Int(m), (2...240).contains(n) else { fail("--offline-minutes takes 2 to 240") }; s.offlineMinutes = n }
        guard args.count == 2 else { fail(usage) }
        store.setPushSettings(s)
        print("Saved. Pushes are \(s.on ? "on" : "off")\(s.on && s.keys.isEmpty ? ", but there is no device key yet" : "").")
    default:
        fail(usage)
    }

case "serve":
    let host = option("--host") ?? "127.0.0.1"
    let port = option("--port").flatMap(Int.init) ?? 8787
    let rawHours = option("--raw-hours").flatMap(Int64.init) ?? 48
    let keepDays = option("--keep-days").flatMap(Int64.init) ?? 90
    let service = HubService(store: store)

    @Sendable func handle(_ request: Request, _ context: BasicRequestContext) async throws -> Response {
        // Uploads are a few kilobytes; a catch-up slice of five minutes stays far under this.
        let body = try await request.body.collect(upTo: 16 * 1024 * 1024)
        var query: [String: String] = [:]
        for (key, value) in request.uri.queryParameters { query[String(key)] = String(value) }
        var bearer: String?
        if let auth = request.headers[.authorization], auth.lowercased().hasPrefix("bearer ") { bearer = String(auth.dropFirst(7)) }
        let reply = service.handle(HubRequest(method: request.method.rawValue, path: request.uri.path, query: query, bearer: bearer,
                                              body: Data(body.readableBytesView)))
        return Response(status: .init(code: reply.status), headers: [.contentType: "application/json"],
                        body: .init(byteBuffer: ByteBuffer(bytes: [UInt8](reply.body))))
    }

    let router = Router()
    router.get("v1/health", use: handle)
    router.post("v1/enroll", use: handle)
    router.post("v1/ingest", use: handle)
    router.get("v1/hosts", use: handle)
    router.get("v1/hosts/{uuid}/history", use: handle)
    router.get("v1/hosts/{uuid}/commands", use: handle)
    router.get("v1/events", use: handle)
    router.get("v1/alerts", use: handle)

    // Retention: at start, then hourly.
    let pruner = Task {
        while !Task.isCancelled {
            let now = nowMs()
            store.prune(rawOlderThan: now - rawHours * 3600_000, rollupsOlderThan: now - keepDays * 86_400_000)
            try? await Task.sleep(for: .seconds(3600))
        }
    }
    defer { pruner.cancel() }
    // Macs going silent and coming back go on the timeline; only the hub can see that.
    let watcher = Task {
        while !Task.isCancelled {
            for event in store.noteOfflineChanges(now: nowMs()) { print("utmwatch-hub: \(event.label)") }
            try? await Task.sleep(for: .seconds(15))
        }
    }
    defer { watcher.cancel() }

    // Alerts to the phone: the hub's own "stopped reporting", then whatever is waiting in the outbox.
    // Sending blocks while a Bark server answers, so it runs on a thread of its own.
    let pushes = PushLoop(store: store)
    pushes.start()

    print("utmwatch-hub: serving \(dbPath) on http://\(host):\(port) (raw \(rawHours) h, rollups \(keepDays) days)")
    let app = Application(router: router, configuration: .init(address: .hostname(host, port: port)))
    do { try await app.runService() } catch { fail("the hub stopped: \(error)") }

default:
    fail(usage)
}
