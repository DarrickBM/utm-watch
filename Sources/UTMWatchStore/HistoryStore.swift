import Foundation
import UTMWatchModel

/// Recorded history in one SQLite file. All access is serialized on an internal queue;
/// every public method is synchronous, so call the slow ones off the main thread.
public final class HistoryStore {
    public let path: String
    let db: Database
    let queue = DispatchQueue(label: "utmwatch.store")
    private var vmIDs: [String: Int64] = [:]
    private var vmNames: [String: String] = [:]
    private var lastConfig: [String: VMConfig] = [:]

    /// Frames longer than this read the 1-minute rollups instead of raw samples.
    public static let rollupThresholdMs: Int64 = HistoryReader.rollupThresholdMs

    public static var defaultPath: String {
        // `UTMWATCH_DATA_DIR` moves the app's files, so a trial copy never touches the real history.
        if let override = ProcessInfo.processInfo.environment["UTMWATCH_DATA_DIR"], !override.isEmpty {
            try? FileManager.default.createDirectory(atPath: override, withIntermediateDirectories: true)
            return (override as NSString).appendingPathComponent("history.sqlite")
        }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("UTM Watch", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("history.sqlite").path
    }

    public static let schemaVersion: Int64 = 2

    /// `readOnly` is for other processes (the MCP helper): it never creates, migrates or writes.
    public init(path: String = HistoryStore.defaultPath, readOnly: Bool = false) throws {
        self.path = path
        db = try Database(path: path, readOnly: readOnly)
        // Read and finish this statement before anything else: an unfinished read keeps a transaction open.
        let found: Int64 = try {
            let version = try db.prepare("PRAGMA user_version")
            let v = version.step() ? version.int(0) : 0
            version.reset()
            return v
        }()
        if readOnly {
            guard found == HistoryStore.schemaVersion else {
                throw SQLiteError(message: "history database has schema \(found), expected \(HistoryStore.schemaVersion); open UTM Watch once to update it")
            }
        } else {
            try db.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;")
            if found != HistoryStore.schemaVersion {
                // History from an older layout is dropped rather than migrated: it is a few days of samples at most.
                for t in ["meta", "vm", "vm_config", "sample", "host_sample", "sample_1m", "host_1m", "event", "probe", "probe_1m", "link_sample", "host_disk", "host_disk_1m"] {
                    try db.exec("DROP TABLE IF EXISTS \(t)")
                }
                if found != 0 { FileLog.shared.log("history schema changed (\(found) -> \(HistoryStore.schemaVersion)); old history dropped") }
            }
            try createSchema()
            // Columns added after schema 2 shipped. They are appended in place and the version stays the same on purpose:
            // a version change makes an older copy of the app drop the whole history, and this keeps it.
            try addColumnIfMissing(table: "sample", column: "res", type: "REAL")
            try addColumnIfMissing(table: "sample_1m", column: "res_avg", type: "REAL")
            for table in ["sample", "sample_1m"] {
                try addColumnIfMissing(table: table, column: "disk_used", type: "REAL")
                try addColumnIfMissing(table: table, column: "disk_size", type: "REAL")
            }
            // The Mac's own disk space has tables of its own, so a copy of the app from before it was measured can
            // still write the tables it knows.
            try db.exec("""
            CREATE TABLE IF NOT EXISTS host_disk(ts INTEGER PRIMARY KEY, free REAL, total REAL) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS host_disk_1m(minute INTEGER PRIMARY KEY, free REAL, total REAL) WITHOUT ROWID;
            """)
            try createAlertTable()
            try db.exec("PRAGMA user_version = \(HistoryStore.schemaVersion)")
        }
        try loadCaches()
    }

    func hasColumn(table: String, column: String) throws -> Bool {
        let q = try db.prepare("SELECT count(*) FROM pragma_table_info('\(table)') WHERE name = '\(column)'")
        let present = q.step() && q.int(0) > 0
        q.reset()
        return present
    }

    func addColumnIfMissing(table: String, column: String, type: String) throws {
        if try !hasColumn(table: table, column: column) { try db.exec("ALTER TABLE \(table) ADD COLUMN \(column) \(type)") }
    }

    private func createSchema() throws {
        try db.exec("""
        CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v INTEGER);
        CREATE TABLE IF NOT EXISTS vm(id INTEGER PRIMARY KEY, key TEXT UNIQUE NOT NULL, name TEXT NOT NULL, backend TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS vm_config(vm_id INTEGER NOT NULL, ts INTEGER NOT NULL, cores INTEGER, mem REAL, PRIMARY KEY(vm_id, ts)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS sample(vm_id INTEGER NOT NULL, ts INTEGER NOT NULL, cpu REAL, mem REAL, down REAL, up REAL,
            down_total REAL, up_total REAL, disk_read REAL, disk_write REAL, PRIMARY KEY(vm_id, ts)) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS sample_ts ON sample(ts);
        CREATE TABLE IF NOT EXISTS host_sample(ts INTEGER PRIMARY KEY, used REAL, other REAL, allocatable REAL, pressure INTEGER,
            swap_used REAL, swap_total REAL, cores INTEGER, cpu REAL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS sample_1m(vm_id INTEGER NOT NULL, minute INTEGER NOT NULL, cpu_avg REAL, cpu_max REAL, mem_avg REAL,
            down_avg REAL, down_max REAL, up_avg REAL, up_max REAL, down_total REAL, up_total REAL, disk_read REAL, disk_write REAL,
            PRIMARY KEY(vm_id, minute)) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS sample_1m_minute ON sample_1m(minute);
        CREATE TABLE IF NOT EXISTS host_1m(minute INTEGER PRIMARY KEY, used REAL, other REAL, allocatable REAL, pressure INTEGER,
            swap_used REAL, swap_total REAL, cores INTEGER, cpu REAL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS event(id INTEGER PRIMARY KEY, ts INTEGER NOT NULL, kind TEXT NOT NULL, vm_key TEXT, label TEXT NOT NULL, detail TEXT);
        CREATE TABLE IF NOT EXISTS probe(target TEXT NOT NULL, ts INTEGER NOT NULL, rtt REAL, ok INTEGER NOT NULL, PRIMARY KEY(target, ts)) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS probe_ts ON probe(ts);
        CREATE TABLE IF NOT EXISTS probe_1m(target TEXT NOT NULL, minute INTEGER NOT NULL, rtt_avg REAL, rtt_max REAL, sent INTEGER, lost INTEGER,
            PRIMARY KEY(target, minute)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS link_sample(ts INTEGER PRIMARY KEY, kind TEXT NOT NULL, iface TEXT, rssi REAL, noise REAL, tx_rate REAL,
            channel INTEGER, speed REAL) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS event_ts ON event(ts);
        """)
    }

    private func loadCaches() throws {
        vmIDs = [:]; vmNames = [:]; lastConfig = [:]
        let vms = try db.prepare("SELECT id, key, name FROM vm")
        var keyByID: [Int64: String] = [:]
        while vms.step() { vmIDs[vms.text(1)] = vms.int(0); vmNames[vms.text(1)] = vms.text(2); keyByID[vms.int(0)] = vms.text(1) }
        let cfg = try db.prepare("SELECT vm_id, ts, cores, mem FROM vm_config ORDER BY vm_id, ts")
        while cfg.step() {
            guard let key = keyByID[cfg.int(0)] else { continue }
            lastConfig[key] = VMConfig(ts: cfg.int(1), cores: cfg.intOrNil(2).map(Int.init), memBytes: cfg.doubleOrNil(3))
        }
    }

    // MARK: Writing

    /// Appends a batch of snapshots and events in one transaction, then rolls up any completed minutes.
    public func write(snapshots: [Snapshot], events: [HistoryEvent] = [], probes: [ProbeResult] = []) {
        guard !snapshots.isEmpty || !events.isEmpty || !probes.isEmpty else { return }
        queue.sync {
            do {
                try db.exec("BEGIN")
                let insSample = try db.prepare("INSERT OR REPLACE INTO sample VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)")
                let insHost = try db.prepare("INSERT OR REPLACE INTO host_sample VALUES(?,?,?,?,?,?,?,?,?)")
                let insDisk = try db.prepare("INSERT OR REPLACE INTO host_disk VALUES(?,?,?)")
                let insProbe = try db.prepare("INSERT OR REPLACE INTO probe VALUES(?,?,?,?)")
                let insLink = try db.prepare("INSERT OR REPLACE INTO link_sample VALUES(?,?,?,?,?,?,?,?)")
                let insConfig = try db.prepare("INSERT OR REPLACE INTO vm_config VALUES(?,?,?,?)")
                let insEvent = try db.prepare("INSERT INTO event(ts, kind, vm_key, label, detail) VALUES(?,?,?,?,?)")
                for snap in snapshots {
                    let ts = snap.timestamp.msSince1970
                    for row in snap.rows where row.pid != nil {
                        let id = try vmID(for: row)
                        let cfg = VMConfig(ts: ts, cores: row.cpuAllocated, memBytes: row.memoryAllocatedBytes.map { Double($0) })
                        let last = lastConfig[row.id]
                        if (cfg.cores != nil || cfg.memBytes != nil), last?.cores != cfg.cores || last?.memBytes != cfg.memBytes {
                            insConfig.bind(1, id).bind(2, ts).bind(3, cfg.cores.map(Int64.init)).bind(4, cfg.memBytes).run()
                            lastConfig[row.id] = cfg
                        }
                        let p = VMPoint(row: row, ts: ts)
                        insSample.bind(1, id).bind(2, ts).bind(3, p.cpu).bind(4, p.mem).bind(5, p.down).bind(6, p.up)
                            .bind(7, p.downTotal).bind(8, p.upTotal).bind(9, p.diskRead).bind(10, p.diskWrite).bind(11, p.res)
                            .bind(12, p.diskUsed).bind(13, p.diskSize).run()
                    }
                    let h = HostPoint(snapshot: snap)
                    insHost.bind(1, h.t).bind(2, h.used).bind(3, h.other).bind(4, h.allocatable).bind(5, Int64(h.pressure))
                        .bind(6, h.swapUsed).bind(7, h.swapTotal).bind(8, Int64(h.cores)).bind(9, h.cpu).run()
                    if let free = h.diskFree { insDisk.bind(1, h.t).bind(2, free).bind(3, h.diskTotal).run() }
                }
                for e in events { insEvent.bind(1, e.ts).bind(2, e.kind).bind(3, e.vmKey).bind(4, e.label).bind(5, e.detail).run() }
                for p in probes {
                    let ts = p.timestamp.msSince1970
                    for (key, rtt) in p.vmPing {
                        insProbe.bind(1, ProbeTarget.vm(key)).bind(2, ts).bind(3, rtt).bind(4, Int64(rtt == nil ? 0 : 1)).run()
                    }
                    for (key, r) in p.vmRoute {
                        insProbe.bind(1, ProbeTarget.route(key)).bind(2, ts).bind(3, nil as Double?).bind(4, Int64(r.ok ? 1 : 0)).run()
                    }
                    if p.gatewayTried { insProbe.bind(1, ProbeTarget.gateway).bind(2, ts).bind(3, p.gatewayMs).bind(4, Int64(p.gatewayMs == nil ? 0 : 1)).run() }
                    if p.internetTried { insProbe.bind(1, ProbeTarget.internet).bind(2, ts).bind(3, p.internetMs).bind(4, Int64(p.internetMs == nil ? 0 : 1)).run() }
                    for (address, rtt) in p.anchorMs {
                        insProbe.bind(1, ProbeTarget.anchor(address)).bind(2, ts).bind(3, rtt).bind(4, Int64(rtt == nil ? 0 : 1)).run()
                    }
                    let l = LinkPoint(p.link, ts: ts)
                    insLink.bind(1, ts).bind(2, l.kind).bind(3, l.interface).bind(4, l.rssi).bind(5, l.noise).bind(6, l.txRate)
                        .bind(7, l.channel.map { Int64($0) }).bind(8, l.speed).run()
                }
                let lastTs = max(snapshots.last?.timestamp.msSince1970 ?? 0, probes.last?.timestamp.msSince1970 ?? 0)
                if lastTs > 0 { try rollUp(before: lastTs / 60000) }
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                FileLog.shared.log("history write failed: \(error)")
            }
        }
    }

    private func vmID(for row: VMRow) throws -> Int64 {
        if let id = vmIDs[row.id] {
            if vmNames[row.id] != row.name {
                try db.prepare("UPDATE vm SET name = ? WHERE id = ?").bind(1, row.name).bind(2, id).run()
                vmNames[row.id] = row.name
            }
            return id
        }
        try db.prepare("INSERT INTO vm(key, name, backend) VALUES(?,?,?)").bind(1, row.id).bind(2, row.name).bind(3, row.backend.rawValue).run()
        let id = db.lastInsertRowID
        vmIDs[row.id] = id; vmNames[row.id] = row.name
        return id
    }

    /// Writes 1-minute rollups for every completed minute that has not been rolled up yet.
    private func rollUp(before currentMinute: Int64) throws {
        let get = try db.prepare("SELECT v FROM meta WHERE k = 'rolled_until'")
        var from: Int64
        if get.step() { from = get.int(0) } else {
            let first = try db.prepare("SELECT min(ts) FROM (SELECT min(ts) AS ts FROM host_sample UNION ALL SELECT min(ts) FROM probe)")
            guard first.step(), let ts = first.intOrNil(0) else { return }
            from = ts / 60000
        }
        guard currentMinute > from else { return }
        try HistoryReader.rollSamples(db, scope: .local, fromMinute: from, toMinute: currentMinute)
        try HistoryReader.rollProbes(db, scope: .local, fromMinute: from, toMinute: currentMinute)
        try db.prepare("INSERT OR REPLACE INTO meta VALUES('rolled_until', ?)").bind(1, currentMinute).run()
    }

    // MARK: Reading

    /// Loads a time frame reduced to at most `maxPoints` points per series.
    /// Pass `maxPoints: nil` for every raw sample (only sensible for short frames).
    public func load(from: Int64, to: Int64, maxPoints: Int?) -> History {
        queue.sync {
            var h = History(from: from, to: to)
            do {
                try HistoryReader.fill(&h, db: db, scope: .local, maxPoints: maxPoints)
            } catch {
                FileLog.shared.log("history load failed: \(error)")
            }
            return h
        }
    }

    /// Changes the name a recorded VM is shown under, including one that is not running now.
    public func rename(key: String, to name: String) {
        queue.sync {
            guard let id = vmIDs[key], vmNames[key] != name else { return }
            do {
                try db.prepare("UPDATE vm SET name = ? WHERE id = ?").bind(1, name).bind(2, id).run()
                vmNames[key] = name
            } catch { FileLog.shared.log("vm rename failed: \(error)") }
        }
    }

    /// Every VM ever recorded, in the order first seen.
    public func knownVMs() -> [VMInfo] {
        queue.sync {
            var out: [VMInfo] = []
            if let q = try? db.prepare("SELECT key, name, backend FROM vm ORDER BY id") {
                while q.step() { out.append(VMInfo(key: q.text(0), name: q.text(1), backend: q.text(2))) }
            }
            return out
        }
    }

    // MARK: Maintenance

    /// Deletes everything older than `cutoff` (milliseconds since 1970).
    public func prune(olderThan cutoff: Int64) {
        queue.sync {
            do {
                try db.exec("BEGIN")
                for table in ["sample", "host_sample", "event", "probe", "link_sample", "host_disk"] {
                    try db.prepare("DELETE FROM \(table) WHERE ts < ?").bind(1, cutoff).run()
                }
                for table in ["sample_1m", "host_1m", "probe_1m", "host_disk_1m"] {
                    try db.prepare("DELETE FROM \(table) WHERE minute < ?").bind(1, cutoff / 60000).run()
                }
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                FileLog.shared.log("history prune failed: \(error)")
            }
        }
    }

    /// Removes all recorded history and returns the disk space.
    public func clear() {
        queue.sync {
            do {
                try db.exec("DELETE FROM sample; DELETE FROM host_sample; DELETE FROM sample_1m; DELETE FROM host_1m; DELETE FROM event; DELETE FROM vm_config; DELETE FROM vm; DELETE FROM meta; DELETE FROM probe; DELETE FROM probe_1m; DELETE FROM link_sample; DELETE FROM host_disk; DELETE FROM host_disk_1m;")
                try db.exec("VACUUM; PRAGMA wal_checkpoint(TRUNCATE);")
                try loadCaches()
            } catch {
                FileLog.shared.log("history clear failed: \(error)")
            }
        }
    }

    public struct Stats: Equatable {
        public var oldest: Int64?
        public var sampleCount: Int64
        public var bytes: Int64
    }

    public func stats() -> Stats {
        queue.sync {
            var oldest: Int64?
            var count: Int64 = 0
            if let q = try? db.prepare("SELECT min(ts), count(*) FROM host_sample"), q.step() { oldest = q.intOrNil(0); count = q.int(1) }
            var bytes: Int64 = 0
            for suffix in ["", "-wal"] {
                let attrs = try? FileManager.default.attributesOfItem(atPath: path + suffix)
                bytes += (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            }
            return Stats(oldest: oldest, sampleCount: count, bytes: bytes)
        }
    }
}
