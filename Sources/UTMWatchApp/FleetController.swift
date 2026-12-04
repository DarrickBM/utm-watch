import AppKit
import Combine
import Foundation
import UserNotifications
import UTMWatchCore
import UTMWatchFleet
import UTMWatchStore

/// The private network helper's state, as the Settings window shows it.
enum NetState: Equatable {
    case off
    case starting
    /// Joined. `proxy` is the helper's loopback proxy; `address` is this Mac's address on the fleet's network.
    case ready(proxy: String, address: String)
    /// The key was missing, wrong or has expired.
    case needsKey
    case failed(String)
}

/// Everything about this Mac's place in a fleet: joining and leaving, hosting the hub, the private network helper,
/// and what the fleet window shows. Only ever touched on the main thread; slow work goes to its own queue.
/// With no fleet configured it does nothing, and the app is the single-Mac app it always was.
final class FleetController: ObservableObject {
    // This Mac
    @Published private(set) var identity: HostIdentity?
    @Published private(set) var upload: Uploader.Status?
    @Published private(set) var joining = false
    @Published var joinError: String?
    /// What a join in progress is waiting for, when it is more than a moment.
    @Published private(set) var joinProgress: String?
    // Hosting the hub
    @Published private(set) var hubRunning = false
    @Published private(set) var hubError: String?
    @Published private(set) var enrolled: [HostStatus] = []
    @Published var pairingCode: String?
    /// The hosted hub's phone pushes, as saved in its database; nil while no hub runs here.
    @Published private(set) var push: PushSettings?
    @Published private(set) var pushLast: PushOutcome?
    @Published private(set) var net: NetState = .off
    // The fleet view
    @Published private(set) var hosts: [HostStatus] = []
    /// Open alerts per Mac (by UUID), as the hub holds them. Empty with a hub that predates fleet alerts.
    @Published private(set) var openAlerts: [String: AlertCount] = [:]
    struct AlertCount: Equatable { var issues = 0, risks = 0 }

    /// Which list the fleet window shows when no Mac is open.
    enum Tab: Hashable { case macs, alerts }
    @Published var tab: Tab = .macs { didSet { if tab == .alerts, oldValue != .alerts { searchAlerts() } } }
    /// What the Alerts list asks the hub for. Changing it asks again, shortly after the last change.
    struct AlertSearch: Equatable {
        var text = ""
        /// nil for both levels, else "issue" or "risk".
        var level: String?
        /// A Mac's UUID, or nil for every Mac.
        var host: String?
        var days = 7
    }
    @Published var alertSearch = AlertSearch() { didSet { if alertSearch != oldValue { scheduleAlertSearch() } } }
    @Published private(set) var alertList: [FleetAlert] = []
    @Published private(set) var alertsLoaded = false
    @Published private(set) var alertsError: String?
    @Published var selectedAlert: Int64?
    private var alertSearchWork: DispatchWorkItem?
    private var alertSearchGeneration = 0
    /// The most alerts one search shows.
    static let alertListLimit = 500
    @Published private(set) var hostsError: String?
    @Published private(set) var loadedOnce = false
    @Published private(set) var updatedAt: Date?
    /// The Mac the fleet window has drilled into, by UUID; nil shows the overview.
    @Published private(set) var selected: String?

    /// True while the fleet window is open, so nothing is asked of the hub for an invisible view.
    var viewActive = false { didSet { if viewActive { pollHosts() } } }

    let settings: AppSettings
    /// A stand-in model for the Mac being looked at in the drill-in, so the detail window's views work unchanged.
    let mirror: AppModel
    let remoteDetail: DetailModel
    private weak var model: AppModel?
    private let work = DispatchQueue(label: "utmwatch.fleet", qos: .utility)
    private var hubProcess: Process?
    private var hubStore: HubStore?
    private var netProcess: Process?
    /// The write end of the helper's stdin. The helper stops when it closes, which the system does when this app ends
    /// in any way, so a crash or a forced quit cannot leave it running.
    private var netInput: Pipe?
    private var netBuffer = Data()
    private var timer: Timer?
    private var tick = 0
    private var lastEventID: Int64 = 0
    private let startedAt = Date().msSince1970
    private var cancellables: Set<AnyCancellable> = []
    private var askedForNotifications = false

    private var dataDir: URL { HostIdentity.dataDirectory }
    private var hubDatabase: String { dataDir.appendingPathComponent("hub.sqlite").path }
    private var netDirectory: String { dataDir.appendingPathComponent("net", isDirectory: true).path }
    private var hubConfigPath: String { dataDir.appendingPathComponent("fleet-hub.json").path }
    private var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev" }

    /// What the hub Mac keeps for itself: the key that lets other Macs onto the fleet's private network.
    private struct HubConfig: Codable { var authKey: String? }
    private var hubConfig: HubConfig {
        get { FileManager.default.contents(atPath: hubConfigPath).flatMap { try? JSONDecoder().decode(HubConfig.self, from: $0) } ?? HubConfig() }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            _ = FileManager.default.createFile(atPath: hubConfigPath, contents: data, attributes: [.posixPermissions: 0o600])
        }
    }

    static var defaultName: String { Host.current().localizedName ?? ProcessInfo.processInfo.hostName }

    init(settings: AppSettings, model: AppModel) {
        self.settings = settings
        self.model = model
        mirror = AppModel(settings: settings)
        remoteDetail = DetailModel(model: mirror, settings: settings)
    }

    // MARK: Lifecycle

    func start() {
        // `UTMWATCH_NO_FLEET=1` keeps a trial copy out of the fleet: no hub, no network helper, nothing sent.
        if ProcessInfo.processInfo.environment["UTMWATCH_NO_FLEET"] == "1" { return }
        identity = HostIdentity.load()
        // The helper's own state is enough to rejoin; the key is only needed the first time.
        // Only a Mac that is in a fleet over that network, or hosts one, has a use for it.
        if FileManager.default.fileExists(atPath: netDirectory), identity?.viaPrivateNetwork == true || hubConfig.authKey != nil { startNet(key: nil) }
        if settings.hostHub { startHub() }
        syncUploader()
        pollHosts() // also how a Mac learns that it may no longer see the fleet
        settings.$fleetReportingPaused.dropFirst().removeDuplicates().receive(on: RunLoop.main).sink { [weak self] _ in self?.syncUploader() }.store(in: &cancellables)
        let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.everyFiveSeconds() }
        t.tolerance = 1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Stops the helper programs; called when the app quits so none is left running without it.
    func shutdown() {
        let hub = hubProcess, net = netProcess
        hubProcess = nil; netProcess = nil
        hub?.terminate(); net?.terminate()
        try? netInput?.fileHandleForWriting.close(); netInput = nil
    }

    private func everyFiveSeconds() {
        tick += 1
        if viewActive { pollHosts() }
        if viewActive, tab == .alerts, selected == nil, tick % 2 == 0 { searchAlerts() }
        if tick % 3 == 0 {
            pollEvents()
            if hubRunning { refreshEnrolled(); loadPush() }
        }
    }

    /// A helper program shipped beside the app's own executable.
    private func helper(_ name: String) -> URL? {
        var places: [URL] = []
        if let dir = ProcessInfo.processInfo.environment["UTMWATCH_HELPERS"] { places.append(URL(fileURLWithPath: dir).appendingPathComponent(name)) }
        if let url = Bundle.main.url(forAuxiliaryExecutable: name) { places.append(url) }
        return places.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    // MARK: Reporting

    private func client(for id: HostIdentity) -> HubClient? {
        guard id.viaPrivateNetwork == true else { return HubClient(baseURL: id.hubURL) }
        guard case .ready(let proxy, _) = net else { return nil }
        // Short timeout: the first request after the helper starts can stall, and the caller retries.
        return HubClient(baseURL: id.hubURL, transport: URLSessionTransport(timeout: 8, proxy: proxy))
    }

    /// Starts, restarts or stops the uploader to match the identity, the pause switch and the network helper.
    private func syncUploader() {
        model?.detachFleet(leaving: false)
        upload = nil
        guard let id = identity, !id.hostToken.isEmpty, !settings.fleetReportingPaused else {
            // Not reporting: the hub has none of this Mac's alerts, so the phone hears of them from here.
            model?.alerts.fleetStatus(nil)
            return
        }
        // The private network is still starting: this is only a pause, and the hub's push choice still stands.
        guard let client = client(for: id) else { return }
        model?.attachFleet(identity: id, client: client) { [weak self] status in self?.upload = status }
    }

    /// Joins the fleet a pairing code belongs to. The code carries the hub's address, so it is all a Mac needs.
    func join(code text: String, name: String) {
        guard !joining else { return }
        guard let code = PairingCode(text: text) else {
            joinError = "That is not a pairing code. Copy the whole code from the hub Mac's Settings, starting with “utmw1.”."
            return
        }
        guard !settings.hostHub else { joinError = "This Mac hosts a hub. Switch that off before joining another fleet."; return }
        joining = true; joinError = nil
        let shownName = name.trimmingCharacters(in: .whitespaces).isEmpty ? FleetController.defaultName : name.trimmingCharacters(in: .whitespaces)
        // Joining again keeps this Mac's UUID, so the hub keeps its history.
        let uuid = identity.flatMap { $0.hostUUID.isEmpty ? nil : $0.hostUUID } ?? UUID().uuidString.lowercased()
        let overNet = code.authKey != nil
        if let key = code.authKey { startNet(key: key) }
        let request = EnrollRequest(hostUUID: uuid, name: shownName, appVersion: version)
        work.async { [weak self] in
            var proxy: String?
            if overNet {
                // Wait for the helper to join the fleet's network: about two seconds the first time.
                for _ in 0..<120 {
                    let state = DispatchQueue.main.sync { self?.net ?? .off }
                    if case .ready(let p, _) = state { proxy = p; break }
                    if case .needsKey = state { self?.finishJoin(error: "The fleet's network did not accept the key in this pairing code. Ask for a new code."); return }
                    if case .failed(let why) = state { self?.finishJoin(error: why); return }
                    Thread.sleep(forTimeInterval: 0.5)
                }
                guard proxy != nil else { self?.finishJoin(error: "Could not reach the fleet's network. Check this Mac's internet connection and try again."); return }
            }
            // Over the private network the first connection between two Macs on different networks is set up through a
            // relay and can take a while, so keep trying for a minute and a half before giving up.
            let client = HubClient(baseURL: code.hub, transport: URLSessionTransport(timeout: overNet ? 15 : 8, proxy: proxy))
            var result = client.enroll(code: code.token, request: request)
            let deadline = Date().addingTimeInterval(overNet ? 90 : 16)
            while result == .failure(.unreachable), Date() < deadline {
                if overNet { DispatchQueue.main.async { self?.joinProgress = "Connecting to the hub over the fleet's network. This can take a minute…" } }
                Thread.sleep(forTimeInterval: 2)
                result = client.enroll(code: code.token, request: request)
            }
            switch result {
            case .success(let reply):
                let id = HostIdentity(hostUUID: uuid, name: shownName, hubURL: code.hub, hostToken: reply.hostToken, readerToken: reply.readerToken, viaPrivateNetwork: overNet ? true : nil)
                do { try id.save() } catch { self?.finishJoin(error: "Joined, but could not save this Mac's fleet identity: \(error.localizedDescription)"); return }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.identity = id; self.joining = false; self.joinProgress = nil
                    self.settings.fleetReportingPaused = false
                    self.syncUploader()
                    self.pollHosts()
                    FileLog.shared.log("fleet: joined \(code.hub) as \(shownName)")
                }
            case .failure(.unreachable):
                if let proxy, let why = FleetController.diagnose(hub: code.hub, proxy: proxy) { self?.finishJoin(error: why); return }
                self?.finishJoin(error: "No answer from the hub at \(code.hub). Check that the hub Mac is on and that this Mac can reach it.")
            case .failure(.rejected(let status, let message)):
                self?.finishJoin(error: status == 401 ? "This pairing code was already used or has expired. Ask for a new one." : message)
            }
        }
    }

    private func finishJoin(error: String) {
        DispatchQueue.main.async {
            self.joining = false; self.joinError = error; self.joinProgress = nil
            FileLog.shared.log("fleet: join failed: \(error) [last network error: \(URLSessionTransport.lastError ?? "none")]")
            // A helper started only for this attempt has nothing to do now. Its state is kept, so that trying again
            // is quick and does not add another device to the fleet's network.
            if self.identity?.viaPrivateNetwork != true, !self.settings.hostHub { self.stopNet(forget: false) }
        }
    }

    /// Asks the network helper why the hub does not answer, so the message can say which side to look at.
    private static func diagnose(hub: String, proxy: String) -> String? {
        guard let host = URLComponents(string: hub)?.host else { return nil }
        let transport = URLSessionTransport(timeout: 20, proxy: proxy)
        guard let reply = transport.send(HubRequest(method: "GET", path: "/check", query: ["ip": host]), to: "http://utmwatch.diag"),
              let d = (try? JSONSerialization.jsonObject(with: reply.body)) as? [String: Any] else { return nil }
        let relay = d["relay"] as? String ?? "", pingError = d["pingError"] as? String ?? "", via = d["pingVia"] as? String ?? ""
        FileLog.shared.log("fleet: network check: relay \(relay.isEmpty ? "none" : relay), hub known \(d["peerKnown"] as? Bool ?? false), hub online \(d["peerOnline"] as? Bool ?? false), ping \(via.isEmpty ? "failed: \(pingError)" : via)")
        if relay.isEmpty {
            return "This Mac joined the fleet's network but cannot reach its relay servers, so it cannot find the hub. The network this Mac is on may block them: try another network, such as a phone hotspot, then join again."
        }
        if d["peerKnown"] as? Bool != true {
            return "The hub in this pairing code is not on the fleet's network any more. Ask for a new pairing code."
        }
        if d["peerOnline"] as? Bool != true {
            return "The hub Mac is not connected to the fleet's network. Check that it is on, awake and running UTM Watch, then join again."
        }
        if via.isEmpty {
            return "This Mac and the hub Mac are both on the fleet's network but could not connect to each other. Wait a minute and join again; if it keeps failing, one of the two networks is blocking the connection."
        }
        return "This Mac can reach the hub Mac, but the hub did not answer. On the hub Mac, switch “Host the hub on this Mac” off and on, then join again."
    }

    /// Stops reporting and forgets the hub. History already on the hub stays there until it ages out.
    func leave() {
        model?.detachFleet()
        HostIdentity.remove()
        identity = nil; upload = nil; hosts = []; loadedOnce = false; selected = nil; hostsError = nil
        if !settings.hostHub { stopNet(forget: true) }
        FileLog.shared.log("fleet: left the fleet")
    }

    // MARK: Hosting the hub

    var isLocalHub: Bool { identity?.hubURL.hasPrefix("http://127.0.0.1:") ?? false }

    /// The address other Macs use to reach this Mac's hub: its private-network address when there is one, else its name on the LAN.
    var shareAddress: String {
        if case .ready(_, let address) = net { return "http://\(address):\(settings.hubPort)" }
        var name = ProcessInfo.processInfo.hostName
        if name.hasSuffix(".local") { name.removeLast(6) }
        return "http://\(name).local:\(settings.hubPort)"
    }

    func setHosting(_ on: Bool) {
        if on, let id = identity, !isLocalHub, !id.hostToken.isEmpty {
            hubError = "This Mac reports to another hub. Leave that fleet first."
            return
        }
        settings.hostHub = on
        if on { startHub() } else { stopHub() }
    }

    private func startHub() {
        guard hubProcess == nil, !hubRunning else { return }
        let port = settings.hubPort
        let local = HubClient(baseURL: "http://127.0.0.1:\(port)", transport: URLSessionTransport(timeout: 2))
        guard let binary = helper("utmwatch-hub") else {
            hubError = "The hub program is missing from this copy of UTM Watch."
            return
        }
        hubError = nil
        let database = hubDatabase
        work.async { [weak self] in
            // A hub left running by an earlier copy of the app is adopted rather than fought over the port.
            var process: Process?
            if case .failure = local.health() {
                let p = Process()
                p.executableURL = binary
                // All interfaces: the other Macs must be able to reach it. Only enrolled Macs get anything from it.
                p.arguments = ["serve", "--db", database, "--host", "0.0.0.0", "--port", "\(port)"]
                p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
                p.terminationHandler = { ended in DispatchQueue.main.async { self?.hubEnded(ended) } }
                do { try p.run() } catch {
                    DispatchQueue.main.async { self?.hubError = "The hub could not start: \(error.localizedDescription)" }
                    return
                }
                process = p
                DispatchQueue.main.sync { self?.hubProcess = p }
                var up = false
                for _ in 0..<40 where !up {
                    Thread.sleep(forTimeInterval: 0.25)
                    if case .success = local.health() { up = true }
                }
                guard up else {
                    p.terminate()
                    DispatchQueue.main.async { self?.hubError = "The hub did not start. Another program may be using port \(port)." }
                    return
                }
            }
            guard let store = try? HubStore(path: database) else {
                process?.terminate()
                DispatchQueue.main.async { self?.hubError = "The hub's database could not be opened." }
                return
            }
            // The hub Mac is part of its own fleet: it enrols itself the first time.
            var id = DispatchQueue.main.sync { self?.identity }
            if id == nil || id?.hostToken.isEmpty == true || id?.hubURL != local.baseURL {
                let uuid = id.flatMap { $0.hostUUID.isEmpty ? nil : $0.hostUUID } ?? UUID().uuidString.lowercased()
                let name = id.flatMap { $0.name.isEmpty ? nil : $0.name } ?? FleetController.defaultName
                let version = DispatchQueue.main.sync { self?.version ?? "dev" }
                let code = store.createEnrollToken(now: Date().msSince1970, ttlMs: 60_000, view: true)
                if case .success(let reply) = local.enroll(code: code, request: EnrollRequest(hostUUID: uuid, name: name, appVersion: version)) {
                    let new = HostIdentity(hostUUID: uuid, name: name, hubURL: local.baseURL, hostToken: reply.hostToken, readerToken: reply.readerToken)
                    try? new.save()
                    id = new
                }
            }
            // The hub Mac is where the fleet is watched from. Its view is renewed here if the hub no longer knows it,
            // as after an update that withdrew the view from every Mac.
            if var known = id, !known.hostUUID.isEmpty, !(known.readerToken.map(store.isReader) ?? false),
               let token = store.grantView(hostUUID: known.hostUUID, now: Date().msSince1970) {
                known.readerToken = token
                try? known.save()
                id = known
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.hubStore = store
                self.hubRunning = true
                self.identity = id
                self.syncUploader()
                self.refreshEnrolled()
                self.loadPush()
                self.pollHosts()
                // The private network helper has to forward the hub's port; restart it now that the hub is up.
                if self.hubConfig.authKey != nil || FileManager.default.fileExists(atPath: self.netDirectory) { self.startNet(key: nil) }
                FileLog.shared.log("fleet: hosting the hub on port \(port)")
            }
        }
    }

    private func hubEnded(_ process: Process) {
        guard hubProcess === process else { return }
        hubProcess = nil; hubRunning = false; hubStore = nil
        guard settings.hostHub else { return }
        hubError = "The hub stopped unexpectedly. Starting it again."
        FileLog.shared.log("fleet: hub exited with status \(process.terminationStatus); restarting")
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.settings.hostHub else { return }
            self.startHub()
        }
    }

    private func stopHub() {
        let p = hubProcess
        hubProcess = nil; hubRunning = false; hubStore = nil; enrolled = []; pairingCode = nil; push = nil; pushLast = nil
        p?.terminate()
        FileLog.shared.log("fleet: hub stopped")
    }

    /// A code that adds one Mac: it works once and for fifteen minutes.
    func newPairingCode() {
        guard let store = hubStore else { return }
        let token = store.createEnrollToken(now: Date().msSince1970, ttlMs: 15 * 60_000)
        var key: String?
        if case .ready = net { key = hubConfig.authKey }
        pairingCode = PairingCode(hub: shareAddress, token: token, authKey: key).text
    }

    func refreshEnrolled() {
        guard let store = hubStore else { return }
        work.async { [weak self] in
            let list = store.hosts(now: Date().msSince1970)
            DispatchQueue.main.async { self?.enrolled = list }
        }
    }

    // MARK: Phone pushes from the hub

    func loadPush() {
        guard let store = hubStore else { return }
        work.async { [weak self] in
            let s = store.pushSettings(), last = store.lastPushOutcome()
            DispatchQueue.main.async {
                guard let self, self.hubStore === store else { return }
                if self.push != s { self.push = s }
                if self.pushLast != last { self.pushLast = last }
            }
        }
    }

    /// Saved straight into the hub's database; the hub reads it before every round.
    func setPush(_ s: PushSettings) {
        guard let store = hubStore else { return }
        push = s
        work.async { store.setPushSettings(s) }
    }

    /// Sends a test push to every phone now. Calls back on the main thread with nil, or why it failed.
    func testPush(_ s: PushSettings, completion: @escaping (String?) -> Void) {
        guard let store = hubStore else { return completion("The hub is not running.") }
        DispatchQueue.global(qos: .userInitiated).async {
            let failure = HubPusher(store: store).test(settings: s, hubName: FleetController.defaultName)
            DispatchQueue.main.async { completion(failure) }
        }
    }

    func revoke(_ uuid: String) {
        guard let store = hubStore, uuid != identity?.hostUUID else { return }
        work.async { [weak self] in
            store.revoke(hostUUID: uuid)
            DispatchQueue.main.async { self?.refreshEnrolled(); self?.pollHosts() }
        }
    }

    // MARK: Private network

    var hasAuthKey: Bool { hubConfig.authKey != nil }

    /// Lets Macs on other networks reach this hub: the hub Mac joins the owner's Tailscale network with this key,
    /// and pairing codes made afterwards carry it so the other Macs join silently.
    func connectOtherNetworks(authKey: String) {
        let key = authKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        hubConfig = HubConfig(authKey: key)
        pairingCode = nil
        startNet(key: key)
    }

    func disconnectOtherNetworks() {
        hubConfig = HubConfig(authKey: nil)
        pairingCode = nil
        stopNet(forget: true)
    }

    private func startNet(key: String?) {
        guard let binary = helper("utmwatch-net") else {
            net = .failed("The network helper is missing from this copy of UTM Watch.")
            return
        }
        stopNet(forget: false)
        endLeftoverNetHelpers()
        // State left by an earlier attempt belongs to the key it was made with; a different key means a different fleet.
        if let key {
            let mark = (netDirectory as NSString).appendingPathComponent("key-id"), id = FleetToken.hash(key)
            if let made = try? String(contentsOfFile: mark, encoding: .utf8), made != id {
                try? FileManager.default.removeItem(atPath: netDirectory)
            }
            try? FileManager.default.createDirectory(atPath: netDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? id.write(toFile: mark, atomically: true, encoding: .utf8)
        }
        net = .starting
        let p = Process()
        p.executableURL = binary
        var args = ["-dir", netDirectory, "-proxy", "127.0.0.1:0", "-exit-with-parent"]
        if settings.hostHub { args += ["-forward", "\(settings.hubPort)=127.0.0.1:\(settings.hubPort)"] }
        p.arguments = args
        // The key goes in through the environment, never the command line, where any process could read it.
        // Tailscale settings in this process's environment belong to the user's own Tailscale, not the fleet's node.
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("TS_") && !$0.key.hasPrefix("TAILSCALE_") }
        env["TS_AUTHKEY"] = key ?? hubConfig.authKey
        p.environment = env
        let out = Pipe()
        let input = Pipe()
        p.standardOutput = out; p.standardError = FileHandle.nullDevice; p.standardInput = input
        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async { self?.netOutput(data, from: p) }
        }
        p.terminationHandler = { [weak self] ended in
            DispatchQueue.main.async {
                guard let self, self.netProcess === ended else { return }
                self.netProcess = nil
                if case .ready = self.net { self.net = .failed("The connection to the fleet's network stopped.") }
                else if self.net == .starting { self.net = .failed("The connection to the fleet's network could not start.") }
                self.syncUploader()
            }
        }
        do { try p.run() } catch {
            net = .failed("The network helper could not start: \(error.localizedDescription)")
            return
        }
        netProcess = p
        netInput = input
        netBuffer = Data()
    }

    /// Helpers that an earlier copy of the app left behind when it crashed or was killed: they run on forever, and
    /// several at once share this Mac's node on the fleet's network. Only ones using this app's state folder are ended.
    private func endLeftoverNetHelpers() {
        let pids = LeftoverHelpers.find(name: "utmwatch-net", arguments: ["-dir", netDirectory])
        guard !pids.isEmpty else { return }
        pids.forEach { kill($0, SIGTERM) }
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline, pids.contains(where: { kill($0, 0) == 0 }) { Thread.sleep(forTimeInterval: 0.05) }
        pids.filter { kill($0, 0) == 0 }.forEach { kill($0, SIGKILL) }
        FileLog.shared.log("fleet: ended \(pids.count) network helper(s) left running by an earlier copy of the app")
    }

    /// The helper reports one JSON object per line.
    private func netOutput(_ data: Data, from process: Process) {
        guard netProcess === process else { return }
        netBuffer.append(data)
        while let newline = netBuffer.firstIndex(of: 0x0A) {
            let line = netBuffer.subdata(in: netBuffer.startIndex..<newline)
            netBuffer.removeSubrange(netBuffer.startIndex...newline)
            guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let event = obj["event"] as? String else { continue }
            switch event {
            case "ready":
                let ips = obj["ips"] as? [String] ?? []
                guard let proxy = obj["proxy"] as? String, let address = ips.first(where: { $0.contains(".") }) ?? ips.first else { continue }
                net = .ready(proxy: proxy, address: address)
                try? proxy.write(toFile: HostIdentity.proxyNotePath, atomically: true, encoding: .utf8)
                FileLog.shared.log("fleet: joined the private network as \(address)")
                syncUploader()
                pollHosts()
            case "needs-login":
                net = .needsKey
                process.terminate()
            case "error":
                net = .failed(obj["error"] as? String ?? "The connection to the fleet's network failed.")
            default: break
            }
        }
    }

    private func stopNet(forget: Bool) {
        let p = netProcess
        netProcess = nil
        p?.terminate()
        try? netInput?.fileHandleForWriting.close()
        netInput = nil
        net = .off
        try? FileManager.default.removeItem(atPath: HostIdentity.proxyNotePath)
        if forget { try? FileManager.default.removeItem(atPath: netDirectory) }
    }

    // MARK: The fleet view

    var canView: Bool { identity?.readerToken?.isEmpty == false }
    /// Whether to offer the fleet window at all: not on a Mac that only reports to a fleet.
    var offersFleetWindow: Bool { identity == nil || identity?.hostToken.isEmpty == true || canView }

    func select(_ uuid: String?) {
        selected = uuid
        remoteDetail.isActive = false
        remoteDetail.reset()
        guard let uuid, let host = hosts.first(where: { $0.uuid == uuid }) else { remoteDetail.remoteLoad = nil; return }
        mirror.macUsageVisible = { [weak self] hasVMs in self?.settings.showsMacUsage(host: uuid, hasVMs: hasVMs) ?? false }
        mirror.showRemote(host.snapshot); mirror.link = host.link
        remoteDetail.remoteLoad = { [weak self] from, to, maxPoints, done in
            guard let self, let id = self.identity, let token = id.readerToken, let client = self.client(for: id) else { done(nil); return }
            self.work.async {
                var result = client.history(hostUUID: uuid, from: from, to: to, maxPoints: maxPoints, token: token)
                if result == .failure(.unreachable) { result = client.history(hostUUID: uuid, from: from, to: to, maxPoints: maxPoints, token: token) }
                DispatchQueue.main.async { if case .success(let h) = result { done(h) } else { done(nil) } }
            }
        }
        remoteDetail.isActive = true
    }

    func pollHosts() {
        guard let id = identity, let token = id.readerToken, !token.isEmpty else { return }
        guard let client = client(for: id) else {
            hostsError = "Connecting to the fleet's network…"
            return
        }
        work.async { [weak self] in
            let result = client.hosts(token: token)
            var counts: [String: AlertCount] = [:]
            if case .success = result, case .success(let open) = client.alerts(since: Date().msSince1970, token: token) {
                // A risk is not counted while an issue about the same thing is open, as on each Mac.
                let issues = Set(open.filter { $0.closed == nil && $0.level == "issue" }.map { "\($0.hostUUID)|\($0.subject)" })
                for a in open where a.closed == nil {
                    if a.level == "issue" { counts[a.hostUUID, default: AlertCount()].issues += 1 }
                    else if !issues.contains("\(a.hostUUID)|\(a.subject)") { counts[a.hostUUID, default: AlertCount()].risks += 1 }
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let list):
                    self.hosts = list; self.hostsError = nil; self.loadedOnce = true; self.updatedAt = Date()
                    if self.openAlerts != counts { self.openAlerts = counts }
                    if let uuid = self.selected {
                        if let host = list.first(where: { $0.uuid == uuid }) {
                            self.mirror.showRemote(host.snapshot); self.mirror.link = host.link
                            self.remoteDetail.refresh(force: false)
                        } else { self.select(nil) }
                    }
                case .failure(.unreachable):
                    self.hostsError = "The hub did not answer. Showing what it last said."
                case .failure(.rejected(let status, let message)):
                    // The hub has withdrawn this Mac's view of the fleet. It still reports; it just no longer looks.
                    if status == 401, !self.settings.hostHub, var id = self.identity, id.readerToken == token {
                        id.readerToken = nil
                        try? id.save()
                        self.identity = id
                        self.hosts = []; self.loadedOnce = false; self.select(nil)
                        FileLog.shared.log("fleet: the hub no longer lets this Mac see the fleet")
                        return
                    }
                    self.hostsError = status == 401 ? "The hub no longer accepts this Mac. Enter a new pairing code in Settings." : message
                }
            }
        }
    }

    // MARK: The alerts history

    var openAlertCount: Int { openAlerts.values.reduce(0) { $0 + $1.issues + $1.risks } }

    private func scheduleAlertSearch() {
        alertSearchWork?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.searchAlerts() }
        alertSearchWork = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
    }

    /// Asks the hub for the alerts that match the search. An answer to an older search is dropped.
    func searchAlerts() {
        guard let id = identity, let token = id.readerToken, !token.isEmpty, let client = client(for: id) else { return }
        alertSearchGeneration += 1
        let generation = alertSearchGeneration, s = alertSearch
        let since = Date().msSince1970 - Int64(s.days) * 86_400_000
        work.async { [weak self] in
            let result = client.alerts(since: since, hostUUID: s.host, search: s.text, level: s.level, limit: FleetController.alertListLimit, token: token)
            DispatchQueue.main.async {
                guard let self, generation == self.alertSearchGeneration else { return }
                switch result {
                case .success(let list):
                    if self.alertList != list { self.alertList = list }
                    self.alertsError = nil; self.alertsLoaded = true
                    if self.selectedAlert.map({ id in !list.contains { $0.id == id } }) ?? true { self.selectedAlert = list.first?.id }
                case .failure(.rejected(404, _)):
                    self.alertsError = "The hub is older than this copy of UTM Watch and keeps no alerts. Update UTM Watch, or the hub's image, where the hub runs."
                    self.alertsLoaded = true
                case .failure(.unreachable):
                    self.alertsError = "The hub did not answer. Showing what it last said."
                case .failure(.rejected(_, let message)):
                    self.alertsError = message
                }
            }
        }
    }

    /// Opens a Mac at the moment one of its alerts began. "‹ Fleet" comes back to the Alerts list.
    func showMoment(of alert: FleetAlert) {
        guard hosts.contains(where: { $0.uuid == alert.hostUUID }) else { return }
        select(alert.hostUUID)
        remoteDetail.show(moment: alert.opened)
    }

    // MARK: Alerts

    /// Trouble on another Mac worth interrupting for. This Mac's own trouble shows in its menu bar item as before.
    private static let alertKinds: Set<String> = HistoryEvent.warningKinds.subtracting(["sleep"]).union(["host_offline", HistoryEvent.alertIssue])

    private func pollEvents() {
        guard settings.fleetAlerts, let id = identity, let token = id.readerToken, !token.isEmpty, let client = client(for: id) else { return }
        let after = lastEventID
        let since = startedAt
        work.async { [weak self] in
            // Until the first event is seen there is no id to continue from, so ask by time: nothing older than this launch.
            guard case .success(let events) = client.events(after: after > 0 ? after : nil, from: after > 0 ? nil : since, token: token) else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                for e in events where e.id > self.lastEventID {
                    self.lastEventID = e.id
                    if e.hostUUID != self.identity?.hostUUID, FleetController.alertKinds.contains(e.kind) { self.notify(title: e.hostName, body: e.label) }
                }
            }
        }
    }

    private func notify(title: String, body: String) {
        // Notifications need a bundle; a bare development binary has none.
        guard Bundle.main.bundleIdentifier != nil else { FileLog.shared.log("fleet alert: \(title): \(body)"); return }
        let center = UNUserNotificationCenter.current()
        let post = {
            let content = UNMutableNotificationContent()
            content.title = title; content.body = body
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
        if askedForNotifications { post(); return }
        askedForNotifications = true
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in if granted { post() } }
    }
}
