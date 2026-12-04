import Foundation
import UTMWatchModel

/// How the hub pushes the fleet's alerts to the phone. Kept in the hub's database; the hub's command line and the app
/// that hosts the hub change it.
public struct PushSettings: Codable, Equatable {
    public var on = false
    /// Bark device keys, one per phone. Every push goes to each.
    public var keys: [String] = []
    public var server = BarkPush.defaultServer
    public var issues = true
    public var risks = false
    /// A Mac that stops reporting.
    public var offline = true
    public var findings = true
    public var endings = false
    /// Issues break through Focus (Bark's "timeSensitive").
    public var urgent = true
    /// How long a Mac must be silent before it counts as having stopped reporting.
    public var offlineMinutes = 5

    public init() {}

    /// Pushes can go out: switched on, with somewhere to send them.
    public var ready: Bool { on && !keys.isEmpty }

    /// Missing keys in a saved copy take their defaults, so settings saved by an older hub still load.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = PushSettings()
        on = try c.decodeIfPresent(Bool.self, forKey: .on) ?? d.on
        keys = try c.decodeIfPresent([String].self, forKey: .keys) ?? d.keys
        server = try c.decodeIfPresent(String.self, forKey: .server) ?? d.server
        issues = try c.decodeIfPresent(Bool.self, forKey: .issues) ?? d.issues
        risks = try c.decodeIfPresent(Bool.self, forKey: .risks) ?? d.risks
        offline = try c.decodeIfPresent(Bool.self, forKey: .offline) ?? d.offline
        findings = try c.decodeIfPresent(Bool.self, forKey: .findings) ?? d.findings
        endings = try c.decodeIfPresent(Bool.self, forKey: .endings) ?? d.endings
        urgent = try c.decodeIfPresent(Bool.self, forKey: .urgent) ?? d.urgent
        offlineMinutes = min(max(try c.decodeIfPresent(Int.self, forKey: .offlineMinutes) ?? d.offlineMinutes, 2), 240)
    }
}

/// A push waiting in the hub's outbox, for one phone.
public struct OutboxItem: Equatable {
    public var id: Int64
    public var key: String
    public var message: BarkPush.Message
    public var created: Int64
    public var attempts: Int
}

/// The fleet's alerts on the hub, and what reaches the phone about them.
///
/// Every alert a Mac reports is stored whole and replaced by newer revisions. After each change `planPushes` decides,
/// once per alert and step (opening, AI finding, ending), whether the phone hears of it, and puts what it decides in the
/// outbox. The outbox is sent by whoever runs the hub and survives a restart; nothing is ever pushed twice.
public extension HubStore {
    /// Alerts that open further back than this before the hub first hears of them are history, not news, unless they
    /// are issues still open.
    static let lateAfterMs: Int64 = 30 * 60_000
    /// More openings than this within `stormWindowMs` go out as one summary push instead.
    static let stormOpenings = 5
    static let stormWindowMs: Int64 = 120_000
    /// An undelivered push is given up after this long.
    static let outboxKeepMs: Int64 = 6 * 3600_000
    /// The rule name of the hub's own alert.
    static let silentRule = "host_silent"

    internal func createV5() throws {
        try db.exec("""
        CREATE TABLE IF NOT EXISTS fleet_alert(id INTEGER PRIMARY KEY, host_id INTEGER NOT NULL, local_id INTEGER, opened INTEGER NOT NULL,
            rev INTEGER NOT NULL DEFAULT 0, rule TEXT NOT NULL, level TEXT NOT NULL, subject TEXT NOT NULL, vm_key TEXT,
            title TEXT NOT NULL, what TEXT NOT NULL, todo TEXT NOT NULL, closed INTEGER, finding TEXT, finding_ts INTEGER,
            phone INTEGER NOT NULL DEFAULT 0, pushed_local INTEGER NOT NULL DEFAULT 0, outranked INTEGER NOT NULL DEFAULT 0,
            origin TEXT NOT NULL DEFAULT 'agent', first_seen INTEGER NOT NULL, dirty INTEGER NOT NULL DEFAULT 1,
            push_state TEXT NOT NULL DEFAULT 'none', push_id TEXT, pushed_at INTEGER, finding_pushed INTEGER NOT NULL DEFAULT 0,
            UNIQUE(host_id, local_id, opened));
        CREATE INDEX IF NOT EXISTS fleet_alert_dirty ON fleet_alert(dirty);
        CREATE INDEX IF NOT EXISTS fleet_alert_opened ON fleet_alert(opened);
        CREATE TABLE IF NOT EXISTS push_outbox(id INTEGER PRIMARY KEY, device_key TEXT NOT NULL, push_id TEXT, title TEXT NOT NULL, body TEXT NOT NULL,
            level TEXT NOT NULL, grp TEXT, created INTEGER NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, next_try INTEGER NOT NULL, last_error TEXT);
        CREATE TABLE IF NOT EXISTS hub_setting(k TEXT PRIMARY KEY, v TEXT NOT NULL);
        """)
    }

    // MARK: Settings

    func pushSettings() -> PushSettings {
        queue.sync { pushSettingsLocked() }
    }

    func setPushSettings(_ s: PushSettings) {
        queue.sync {
            var clean = s
            clean.keys = s.keys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            let json = String(decoding: (try? JSONEncoder().encode(clean)) ?? Data("{}".utf8), as: UTF8.self)
            _ = try? db.prepare("INSERT OR REPLACE INTO hub_setting VALUES('push', ?)").bind(1, json).run()
        }
    }

    private func pushSettingsLocked() -> PushSettings {
        guard let q = try? db.prepare("SELECT v FROM hub_setting WHERE k = 'push'"), q.step(),
              let s = try? JSONDecoder().decode(PushSettings.self, from: Data(q.text(0).utf8)) else { return PushSettings() }
        return s
    }

    private func settingLocked(_ key: String) -> String? {
        guard let q = try? db.prepare("SELECT v FROM hub_setting WHERE k = ?").bind(1, key), q.step() else { return nil }
        return q.text(0)
    }

    private func setSettingLocked(_ key: String, _ value: String?) {
        if let value { _ = try? db.prepare("INSERT OR REPLACE INTO hub_setting VALUES(?, ?)").bind(1, key).bind(2, value).run() }
        else { _ = try? db.prepare("DELETE FROM hub_setting WHERE k = ?").bind(1, key).run() }
    }

    // MARK: Storing what Macs report

    /// Inside `ingest`'s transaction: keeps the newest revision of each alert. An older revision arriving late changes nothing.
    internal func storeAlertsLocked(_ records: [AlertRecord], hostID: Int64, now: Int64) throws {
        guard !records.isEmpty else { return }
        let up = try db.prepare("""
            INSERT INTO fleet_alert(host_id, local_id, opened, rev, rule, level, subject, vm_key, title, what, todo, closed, finding, finding_ts,
                                    phone, pushed_local, outranked, first_seen)
            VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18)
            ON CONFLICT(host_id, local_id, opened) DO UPDATE SET rev = excluded.rev, level = excluded.level, title = excluded.title,
                what = excluded.what, todo = excluded.todo, closed = excluded.closed, finding = excluded.finding, finding_ts = excluded.finding_ts,
                phone = excluded.phone, pushed_local = max(fleet_alert.pushed_local, excluded.pushed_local), outranked = excluded.outranked, dirty = 1
            WHERE excluded.rev > fleet_alert.rev
            """)
        for r in records where r.title.count <= 500 && r.what.count <= 4000 && r.todo.count <= 4000 && (r.finding?.count ?? 0) <= 8000 {
            up.bind(1, hostID).bind(2, r.localID).bind(3, r.opened).bind(4, r.rev).bind(5, r.rule).bind(6, r.level == "issue" ? "issue" : "risk")
                .bind(7, r.subject).bind(8, r.vmKey).bind(9, r.title).bind(10, r.what).bind(11, r.todo).bind(12, r.closed).bind(13, r.finding)
                .bind(14, r.findingAt).bind(15, Int64(r.phone ? 1 : 0)).bind(16, Int64(r.pushedLocally ? 1 : 0)).bind(17, Int64(r.outranked ? 1 : 0))
                .bind(18, now).run()
        }
    }

    // MARK: The hub's own alert

    /// Opens "stopped reporting" for a Mac silent for the configured minutes (not one that said it was going to sleep),
    /// and closes it when the Mac reports again. Call it every few seconds; times are the hub's own.
    @discardableResult func noteSilentHosts(now: Int64) -> Int {
        queue.sync {
            let after = Int64(pushSettingsLocked().offlineMinutes) * 60_000
            var changed = 0
            guard let q = try? db.prepare("""
                SELECT id, last_seen, snapshot,
                       (SELECT kind FROM event WHERE host_id = host.id AND kind IN ('sleep', 'wake') ORDER BY ts DESC, id DESC LIMIT 1),
                       (SELECT id FROM fleet_alert WHERE host_id = host.id AND rule = ?1 AND closed IS NULL ORDER BY id DESC LIMIT 1)
                FROM host WHERE revoked = 0 AND last_seen IS NOT NULL
                """).bind(1, HubStore.silentRule) else { return 0 }
            var rows: [(host: Int64, seen: Int64, snapshot: String?, asleep: Bool, open: Int64?)] = []
            while q.step() { rows.append((q.int(0), q.int(1), q.textOrNil(2), q.textOrNil(3) == "sleep", q.intOrNil(4))) }
            for r in rows {
                let silent = now - r.seen
                if let open = r.open, silent < HubStore.offlineAfterMs {
                    _ = try? db.prepare("UPDATE fleet_alert SET closed = ?, dirty = 1 WHERE id = ?").bind(1, now).bind(2, open).run()
                    changed += 1
                } else if r.open == nil, silent >= after, !r.asleep {
                    let running = r.snapshot.flatMap { FleetAPI.decode(Snapshot.self, from: Data($0.utf8)) }?
                        .rows.filter { $0.pid != nil && !$0.isWholeMac }.count ?? 0
                    let minutes = Int(silent / 60_000)
                    let then = running == 0 ? "No VM was running then." : running == 1 ? "1 VM was running then." : "\(running) VMs were running then."
                    _ = try? db.prepare("""
                        INSERT INTO fleet_alert(host_id, opened, rule, level, subject, title, what, todo, origin, first_seen, phone)
                        VALUES(?, ?, ?, 'issue', 'host', 'Stopped reporting', ?, ?, 'hub', ?, 1)
                        """).bind(1, r.host).bind(2, r.seen).bind(3, HubStore.silentRule)
                        .bind(4, "Nothing has arrived from it for \(minutes) min. \(then)")
                        .bind(5, "Check that the Mac is on, awake and on the network, and that UTM Watch is running.").bind(6, now).run()
                    changed += 1
                }
            }
            return changed
        }
    }

    // MARK: Deciding what the phone hears

    /// Decides what to push about every alert that changed, and puts it in the outbox. Returns what was queued, one
    /// message per push (not per phone). Safe to call any time; each step of each alert is decided once.
    @discardableResult func planPushes(now: Int64) -> [BarkPush.Message] {
        queue.sync {
            let s = pushSettingsLocked()
            var queued: [BarkPush.Message] = []
            guard let q = try? db.prepare("""
                SELECT a.id, h.uuid, h.name, h.revoked, a.rule, a.level, a.subject, a.title, a.what, a.todo, a.opened, a.closed, a.finding,
                       a.phone, a.pushed_local, a.outranked, a.origin, a.first_seen, a.push_state, a.push_id, a.finding_pushed
                FROM fleet_alert a JOIN host h ON h.id = a.host_id WHERE a.dirty = 1 ORDER BY a.opened, a.id
                """) else { return [] }
            struct Row {
                var id: Int64, uuid: String, host: String, revoked: Bool, rule: String, level: String, subject: String, title: String
                var what: String, todo: String, opened: Int64, closed: Int64?, finding: String?, phone: Bool, pushedLocal: Bool
                var outranked: Bool, origin: String, firstSeen: Int64, state: String, pushID: String?, findingPushed: Bool
            }
            var rows: [Row] = []
            while q.step() {
                rows.append(Row(id: q.int(0), uuid: q.text(1), host: q.text(2), revoked: q.int(3) != 0, rule: q.text(4), level: q.text(5),
                                subject: q.text(6), title: q.text(7), what: q.text(8), todo: q.text(9), opened: q.int(10), closed: q.intOrNil(11),
                                finding: q.textOrNil(12), phone: q.int(13) != 0, pushedLocal: q.int(14) != 0, outranked: q.int(15) != 0,
                                origin: q.text(16), firstSeen: q.int(17), state: q.text(18), pushID: q.textOrNil(19), findingPushed: q.int(20) != 0))
            }
            q.reset()
            guard !rows.isEmpty else { return [] }

            do {
                try db.exec("BEGIN")
                for r in rows {
                    let isIssue = r.level == "issue"
                    let levelWord = isIssue ? "Issue" : "Risk"
                    let id = r.pushID ?? HubStore.pushID(r.origin == "hub" ? "hub|\(r.uuid)|\(r.rule)" : "\(r.rule)|\(r.subject)", opened: r.opened)
                    var state = r.state, pushedAt: Int64?, findingPushed = r.findingPushed
                    func body(_ finding: String?) -> String { finding.map { "\(r.what) \($0)" } ?? "\(r.what) \(r.todo)" }

                    if state == "none" {
                        let wanted: Bool = {
                            guard s.ready, !r.revoked, r.closed == nil, !r.outranked else { return false }
                            if r.origin == "hub" { return s.offline }
                            guard r.phone, isIssue ? s.issues : s.risks else { return false }
                            // A backlog from a Mac catching up: only an issue still open is still news.
                            return isIssue || r.firstSeen - r.opened <= HubStore.lateAfterMs
                        }()
                        if r.pushedLocal {
                            state = "local"
                        } else if !wanted {
                            state = "skipped"
                        } else if let storm = stormLocked(now: now) {
                            state = "summary"
                            setSettingLocked("storm_last", String(now))
                            try db.prepare("UPDATE fleet_alert SET push_state = 'summary', push_id = ?, pushed_at = ?, dirty = 0 WHERE id = ?")
                                .bind(1, storm).bind(2, now).bind(3, r.id).run()
                            queued.append(summaryLocked(stormID: storm, settings: s, now: now))
                            continue
                        } else {
                            state = "sent"; pushedAt = now
                            findingPushed = r.finding != nil
                            queued.append(enqueueLocked(BarkPush.Message(title: "\(levelWord) · \(r.host): \(r.title)", body: body(r.finding),
                                                                         level: isIssue && s.urgent ? .timeSensitive : .active, id: id),
                                                        group: r.host, settings: s, now: now))
                        }
                    }
                    if state == "sent", r.finding != nil, !findingPushed {
                        findingPushed = true
                        if s.ready, s.findings, r.closed == nil {
                            queued.append(enqueueLocked(BarkPush.Message(title: "\(levelWord) · \(r.host): \(r.title)", body: body(r.finding),
                                                                         level: .passive, id: id), group: r.host, settings: s, now: now))
                        }
                    }
                    if state == "sent", let closed = r.closed {
                        state = "ended"
                        // A Mac coming back is always worth saying: it answers "is it still down?".
                        if s.ready, s.endings || r.origin == "hub" {
                            let lasted = HubStore.length(max(60_000, closed - r.opened))
                            queued.append(enqueueLocked(BarkPush.Message(title: "Ended · \(r.host): \(r.title)",
                                                                         body: r.origin == "hub" ? "It is reporting again after \(lasted) of silence." : "It lasted \(lasted).",
                                                                         level: .active, id: id + "-end"), group: r.host, settings: s, now: now))
                        }
                    }
                    try db.prepare("""
                        UPDATE fleet_alert SET push_state = ?, push_id = ?, pushed_at = coalesce(?, pushed_at), finding_pushed = ?, dirty = 0 WHERE id = ?
                        """).bind(1, state).bind(2, id).bind(3, pushedAt).bind(4, Int64(findingPushed ? 1 : 0)).bind(5, r.id).run()
                }
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                FileLog.shared.log("hub: deciding pushes failed: \(error)")
                return []
            }
            return queued
        }
    }

    /// The summary push's id when openings are coming too fast to push one by one, else nil.
    private func stormLocked(now: Int64) -> String? {
        if let last = settingLocked("storm_last").flatMap(Int64.init), now - last < HubStore.stormWindowMs, let id = settingLocked("storm_id") {
            return id
        }
        guard let q = try? db.prepare("SELECT count(*) FROM fleet_alert WHERE pushed_at > ? AND push_state IN ('sent', 'ended')")
            .bind(1, now - HubStore.stormWindowMs), q.step(), q.int(0) >= Int64(HubStore.stormOpenings) else { return nil }
        let id = "utmwatch-summary-\(now)"
        setSettingLocked("storm_id", id)
        return id
    }

    /// The summary push as it stands: every alert gathered under it so far. Later versions replace it on the phone.
    private func summaryLocked(stormID: String, settings s: PushSettings, now: Int64) -> BarkPush.Message {
        var lines: [String] = [], hosts = Set<String>(), issues = 0
        if let q = try? db.prepare("""
            SELECT h.name, a.title, a.level FROM fleet_alert a JOIN host h ON h.id = a.host_id WHERE a.push_id = ? ORDER BY a.opened, a.id
            """).bind(1, stormID) {
            while q.step() { lines.append("\(q.text(0)): \(q.text(1))"); hosts.insert(q.text(0)); if q.text(2) == "issue" { issues += 1 } }
        }
        let shown = lines.prefix(12).joined(separator: "\n") + (lines.count > 12 ? "\n…and \(lines.count - 12) more" : "")
        let title = "\(lines.count) more alert\(lines.count == 1 ? "" : "s") on \(hosts.count) Mac\(hosts.count == 1 ? "" : "s")"
        // Only the first version may ring; the ones after update it quietly.
        let level: BarkPush.Level = lines.count > 1 ? .passive : (issues > 0 && s.urgent ? .timeSensitive : .active)
        return enqueueLocked(BarkPush.Message(title: title, body: shown, level: level, id: stormID), group: "Fleet", settings: s, now: now)
    }

    /// Puts one message in the outbox for each phone. A newer message with the same id takes the place of one still waiting.
    private func enqueueLocked(_ m: BarkPush.Message, group: String, settings s: PushSettings, now: Int64) -> BarkPush.Message {
        var m = m
        m.group = group
        if let id = m.id { _ = try? db.prepare("DELETE FROM push_outbox WHERE push_id = ?").bind(1, id).run() }
        for key in s.keys {
            _ = try? db.prepare("INSERT INTO push_outbox(device_key, push_id, title, body, level, grp, created, next_try) VALUES(?,?,?,?,?,?,?,?)")
                .bind(1, key).bind(2, m.id).bind(3, m.title).bind(4, m.body).bind(5, m.level.rawValue).bind(6, group).bind(7, now).bind(8, now).run()
        }
        return m
    }

    /// The same id a Mac gives its own push for this alert, so a push the Mac sent itself is replaced, not repeated.
    static func pushID(_ key: String, opened: Int64) -> String {
        "utmwatch-" + SHA256.hex(Array("\(key)|\(opened)".utf8)).prefix(16)
    }

    static func length(_ ms: Int64) -> String {
        let minutes = max(1, Int((Double(ms) / 60_000).rounded()))
        if minutes < 60 { return "\(minutes) min" }
        if minutes < 1440 { return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min" }
        return "\(minutes / 1440) d"
    }

    // MARK: The outbox

    /// Pushes due for an attempt now, oldest first. Ones older than `outboxKeepMs` are given up.
    func duePushes(now: Int64, limit: Int = 50) -> [OutboxItem] {
        queue.sync {
            _ = try? db.prepare("DELETE FROM push_outbox WHERE created < ?").bind(1, now - HubStore.outboxKeepMs).run()
            var out: [OutboxItem] = []
            guard let q = try? db.prepare("""
                SELECT id, device_key, push_id, title, body, level, created, attempts, grp FROM push_outbox WHERE next_try <= ? ORDER BY id LIMIT ?
                """).bind(1, now).bind(2, Int64(limit)) else { return out }
            while q.step() {
                out.append(OutboxItem(id: q.int(0), key: q.text(1),
                                      message: BarkPush.Message(title: q.text(3), body: q.text(4), level: BarkPush.Level(rawValue: q.text(5)) ?? .active,
                                                                id: q.textOrNil(2), group: q.textOrNil(8)),
                                      created: q.int(6), attempts: Int(q.int(7))))
            }
            return out
        }
    }

    /// The push was delivered, or refused for good: either way it leaves the outbox.
    func pushDone(id: Int64, now: Int64, failure: String? = nil) {
        queue.sync {
            _ = try? db.prepare("DELETE FROM push_outbox WHERE id = ?").bind(1, id).run()
            setSettingLocked("push_last", String(decoding: (try? JSONEncoder().encode(PushOutcome(at: now, failure: failure))) ?? Data(), as: UTF8.self))
        }
    }

    /// Nothing answered: try again in a minute (it is dropped once it is older than `outboxKeepMs`).
    func pushRetry(id: Int64, now: Int64, failure: String) {
        queue.sync {
            _ = try? db.prepare("UPDATE push_outbox SET attempts = attempts + 1, next_try = ?, last_error = ? WHERE id = ?")
                .bind(1, now + 60_000).bind(2, failure).bind(3, id).run()
            setSettingLocked("push_last", String(decoding: (try? JSONEncoder().encode(PushOutcome(at: now, failure: failure, willRetry: true))) ?? Data(), as: UTF8.self))
        }
    }

    /// How the latest attempt went, for Settings.
    func lastPushOutcome() -> PushOutcome? {
        queue.sync { settingLocked("push_last").flatMap { try? JSONDecoder().decode(PushOutcome.self, from: Data($0.utf8)) } }
    }

    // MARK: Reading

    /// Open alerts first (newest first), then those that ended at or after `since`, newest first. Revoked Macs are left out.
    /// `query` keeps alerts whose title, text, AI finding, Mac or VM contains it, ignoring case; every word must match.
    /// `level` is "issue" or "risk" to keep only those.
    func fleetAlerts(since: Int64, hostUUID: String? = nil, query: String? = nil, level: String? = nil, limit: Int = 500) -> [FleetAlert] {
        queue.sync {
            var out: [FleetAlert] = []
            let words = (query ?? "").lowercased().split(whereSeparator: \.isWhitespace).prefix(8).map(String.init)
            // One condition per word, each over every field. LIKE's own wildcards in the words are matched literally.
            let match = words.indices.map { i in
                "instr(lower(a.title || ' ' || a.what || ' ' || a.todo || ' ' || coalesce(a.finding, '') || ' ' || h.name || ' ' || coalesce(v.name, '') || ' ' || coalesce(a.vm_key, '')), ?\(i + 5)) > 0"
            }
            guard let q = try? db.prepare("""
                SELECT a.id, h.uuid, h.name, a.rule, a.level, a.subject, a.vm_key, v.name, a.title, a.what, a.todo, a.opened, a.closed, a.finding,
                       a.origin, a.push_state
                FROM fleet_alert a JOIN host h ON h.id = a.host_id LEFT JOIN vm v ON v.host_id = a.host_id AND v.key = a.vm_key
                WHERE h.revoked = 0 AND (a.closed IS NULL OR a.closed >= ?1) AND (?2 IS NULL OR h.uuid = ?2) AND (?4 IS NULL OR a.level = ?4)
                \(match.map { " AND " + $0 }.joined())
                ORDER BY a.closed IS NOT NULL, a.opened DESC LIMIT ?3
                """).bind(1, since).bind(2, hostUUID).bind(3, Int64(limit)).bind(4, level == "issue" || level == "risk" ? level : nil) else { return out }
            for (i, w) in words.enumerated() { q.bind(Int32(i + 5), w) }
            while q.step() {
                out.append(FleetAlert(id: q.int(0), hostUUID: q.text(1), hostName: q.text(2), rule: q.text(3), level: q.text(4), subject: q.text(5),
                                      vmKey: q.textOrNil(6), vmName: q.textOrNil(7), title: q.text(8), what: q.text(9), todo: q.text(10),
                                      opened: q.int(11), closed: q.intOrNil(12), finding: q.textOrNil(13), origin: q.text(14), pushState: q.text(15)))
            }
            return out
        }
    }
}

public struct PushOutcome: Codable, Equatable {
    public var at: Int64
    /// nil when it was delivered.
    public var failure: String?
    public var willRetry = false
}
