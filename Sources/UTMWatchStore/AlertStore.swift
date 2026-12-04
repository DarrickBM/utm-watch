import Foundation
import UTMWatchModel

/// Alerts live in the history database, in a table of their own that the MCP helper can read.
public extension HistoryStore {
    internal func createAlertTable() throws {
        try db.exec("""
        CREATE TABLE IF NOT EXISTS alert(id INTEGER PRIMARY KEY, rule TEXT NOT NULL, level TEXT NOT NULL, subject TEXT NOT NULL, vm_key TEXT,
            title TEXT NOT NULL, what TEXT NOT NULL, todo TEXT NOT NULL, opened INTEGER NOT NULL, closed INTEGER, finding TEXT, finding_ts INTEGER);
        CREATE INDEX IF NOT EXISTS alert_opened ON alert(opened);
        """)
        // For the fleet: every change gets a number, so the uploader can send what changed since it last looked, and the
        // hub learns whether the phone may hear of it. Added in place, like the store's other late columns.
        let hadRev = try hasColumn(table: "alert", column: "rev")
        try addColumnIfMissing(table: "alert", column: "rev", type: "INTEGER")
        try addColumnIfMissing(table: "alert", column: "phone", type: "INTEGER NOT NULL DEFAULT 0")
        try addColumnIfMissing(table: "alert", column: "outranked", type: "INTEGER NOT NULL DEFAULT 0")
        try addColumnIfMissing(table: "alert", column: "pushed_local", type: "INTEGER NOT NULL DEFAULT 0")
        try db.exec("CREATE INDEX IF NOT EXISTS alert_rev ON alert(rev)")
        // Alerts already open when the column arrives still reach the hub; the ones that ended are only history.
        if !hadRev { try db.exec("UPDATE alert SET rev = id WHERE closed IS NULL") }
    }

    /// The next change number: past both the saved counter and every row, so clearing `meta` never makes it go back.
    private func nextAlertRev() -> Int64 {
        var next: Int64 = 1
        if let q = try? db.prepare("SELECT max(coalesce((SELECT v FROM meta WHERE k = 'alert_rev'), 0), coalesce((SELECT max(rev) FROM alert), 0)) + 1"), q.step() {
            next = q.int(0)
        }
        _ = try? db.prepare("INSERT OR REPLACE INTO meta VALUES('alert_rev', ?)").bind(1, next).run()
        return next
    }

    /// Stores a newly opened alert and returns its id (0 if it could not be stored).
    /// `phone`: the alert's rule says it may go to the phone. `outranked`: a stronger issue about the same thing is open.
    func insertAlert(_ a: Alert, phone: Bool = false, outranked: Bool = false) -> Int64 {
        queue.sync {
            do {
                try db.prepare("""
                    INSERT INTO alert(rule, level, subject, vm_key, title, what, todo, opened, closed, finding, finding_ts, rev, phone, outranked)
                    VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                    """)
                    .bind(1, a.rule).bind(2, a.level.rawValue).bind(3, a.subject).bind(4, a.vmKey).bind(5, a.title).bind(6, a.what).bind(7, a.todo)
                    .bind(8, a.opened).bind(9, a.closed).bind(10, a.finding).bind(11, a.findingAt).bind(12, nextAlertRev())
                    .bind(13, Int64(phone ? 1 : 0)).bind(14, Int64(outranked ? 1 : 0)).run()
                return db.lastInsertRowID
            } catch { FileLog.shared.log("alert insert failed: \(error)"); return 0 }
        }
    }

    func updateAlert(_ a: Alert) {
        guard a.id > 0 else { return }
        queue.sync {
            do {
                try db.prepare("UPDATE alert SET level = ?, title = ?, what = ?, todo = ?, closed = ?, finding = ?, finding_ts = ?, rev = ? WHERE id = ?")
                    .bind(1, a.level.rawValue).bind(2, a.title).bind(3, a.what).bind(4, a.todo).bind(5, a.closed).bind(6, a.finding).bind(7, a.findingAt)
                    .bind(8, nextAlertRev()).bind(9, a.id).run()
            } catch { FileLog.shared.log("alert update failed: \(error)") }
        }
    }

    func closeAlert(id: Int64, at t: Int64) {
        guard id > 0 else { return }
        queue.sync {
            do { try db.prepare("UPDATE alert SET closed = ?, rev = ? WHERE id = ? AND closed IS NULL").bind(1, t).bind(2, nextAlertRev()).bind(3, id).run() }
            catch { FileLog.shared.log("alert close failed: \(error)") }
        }
    }

    /// This Mac pushed the alert to the phone itself, so the hub must not push it again.
    func markAlertPushedLocally(id: Int64) {
        guard id > 0 else { return }
        queue.sync {
            do { try db.prepare("UPDATE alert SET pushed_local = 1, rev = ? WHERE id = ? AND pushed_local = 0").bind(1, nextAlertRev()).bind(2, id).run() }
            catch { FileLog.shared.log("alert mark failed: \(error)") }
        }
    }

    /// Alerts that changed after `rev`, oldest change first, as the hub is sent them.
    func alertRecords(after rev: Int64, limit: Int = 200) -> [AlertRecord] {
        queue.sync { alertRecordsLocked(after: rev, limit: limit) }
    }

    internal func alertRecordsLocked(after rev: Int64, limit: Int) -> [AlertRecord] {
        var out: [AlertRecord] = []
        guard let q = try? db.prepare("""
            SELECT id, rev, rule, level, subject, vm_key, title, what, todo, opened, closed, finding, finding_ts, phone, pushed_local, outranked
            FROM alert WHERE rev > ? ORDER BY rev LIMIT ?
            """).bind(1, rev).bind(2, Int64(limit)) else { return out }
        while q.step() {
            out.append(AlertRecord(localID: q.int(0), rev: q.int(1), rule: q.text(2), level: q.text(3), subject: q.text(4), vmKey: q.textOrNil(5),
                                   title: q.text(6), what: q.text(7), todo: q.text(8), opened: q.int(9), closed: q.intOrNil(10),
                                   finding: q.textOrNil(11), findingAt: q.intOrNil(12), phone: q.int(13) != 0, pushedLocally: q.int(14) != 0,
                                   outranked: q.int(15) != 0))
        }
        return out
    }

    /// Open alerts first (newest first), then those that ended at or after `since`, newest first.
    func alerts(since: Int64, limit: Int = 200) -> [Alert] {
        queue.sync {
            var out: [Alert] = []
            // An older database, read by the helper before the app has added the table, simply has no alerts yet.
            guard let q = try? db.prepare("""
                SELECT id, rule, level, subject, vm_key, title, what, todo, opened, closed, finding, finding_ts FROM alert
                WHERE closed IS NULL OR closed >= ? ORDER BY closed IS NOT NULL, opened DESC LIMIT ?
                """).bind(1, since).bind(2, Int64(limit)) else { return out }
            while q.step() {
                var a = Alert(rule: q.text(1), level: AlertLevel(rawValue: q.text(2)) ?? .risk, subject: q.text(3), vmKey: q.textOrNil(4),
                              title: q.text(5), what: q.text(6), todo: q.text(7), opened: q.int(8))
                a.id = q.int(0); a.closed = q.intOrNil(9); a.finding = q.textOrNil(10); a.findingAt = q.intOrNil(11)
                out.append(a)
            }
            return out
        }
    }

    func pruneAlerts(olderThan cutoff: Int64) {
        queue.sync {
            do { try db.prepare("DELETE FROM alert WHERE closed IS NOT NULL AND closed < ?").bind(1, cutoff).run() }
            catch { FileLog.shared.log("alert prune failed: \(error)") }
        }
    }

    func clearAlerts() {
        queue.sync { try? db.exec("DELETE FROM alert") }
    }
}
