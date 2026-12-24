import Foundation
import SQLite3
import Testing
@testable import awake

struct WorkMonitorTests {
    @Test(arguments: ["invariance-work", "work"])
    func onlyCurrentPrimaryWorkTurnsHoldThenEnterGrace(executable: String) throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "awake-work-\(UUID())")
        let account = base.appending(path: "account")
        try FileManager.default.createDirectory(at: account, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        var db: OpaquePointer?
        try #require(sqlite3_open(account.appending(path: "work.db").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let schema = """
            PRAGMA journal_mode = WAL;
            CREATE TABLE segments(thread_id TEXT PRIMARY KEY, parent_thread_id TEXT);
            INSERT INTO segments VALUES('main',NULL),('child','main');
            CREATE TABLE turns(work_id TEXT PRIMARY KEY, thread_id TEXT, started_at TEXT, finished_at TEXT, outcome TEXT);
            INSERT INTO turns VALUES
                ('current','main','2026-01-01T00:01:00.123456+00:00',NULL,'inProgress'),
                ('old','main','2025-12-31T23:59:59Z',NULL,'inProgress'),
                ('done','main','2026-01-01T00:02:00Z','2026-01-01T00:02:15Z','completed'),
                ('bad','main','2026-01-01T00:02:00Z',NULL,'failed'),
                ('child','child','2026-01-01T00:02:00Z',NULL,'inProgress');
            """
        try #require(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)
        let process = Proc.Info(pid: 123, ppid: 1, name: executable, started: 1_767_225_600)
        let now = process.started + 3600
        #expect(WorkMonitor.read(base: base, process: nil).sessions.isEmpty)
        let state = WorkMonitor.read(base: base, process: process)
        #expect(state.problem == nil)
        #expect(state.sessions.map(\.id) == ["current"])
        let edits = LocalTurns.changes(agent: "work", sessions: state.sessions, existing: [], now: now)
        let active = try #require(edits.first)
        #expect(active.name == "work-current")
        #expect(active.lease.lastSeen == now && active.lease.started < now - 3500)
        let kind = try #require(LeaseKind(fileName: active.name))
        let alive = Snapshot.alive(kind, active.lease,
                                   processInfo: { $0 == process.pid ? process : nil },
                                   workBundleIdentifier: { $0 == process.pid ? "co.invariance.work" : nil })
        let inputs = Inputs(now: now, boot: "boot", mode: ModeState(mode: .auto),
                            leases: [LeaseEntry(name: active.name, kind: kind, lease: active.lease, pidAlive: alive)],
                            battery: nil, thermal: .nominal, guards: Guards(), releaseUntil: nil, lidClosed: true)
        let decision = Policy.decide(inputs)
        #expect(decision.holds.map(\.name) == ["work-current"])
        #expect(decision.displayAwake)
        #expect(decision.expired.isEmpty)
        try #require(sqlite3_exec(db, "UPDATE turns SET finished_at='2026-01-01T01:00:01Z'", nil, nil, nil) == SQLITE_OK)
        let done = WorkMonitor.read(base: base, process: process)
        #expect(done.sessions.isEmpty)
        let changes = LocalTurns.changes(agent: "work", sessions: done.sessions,
                                          existing: [active, ("t3-other", active.lease)], now: now + 5)
        #expect(changes.map(\.name) == ["work-current"])
        #expect(changes.first?.lease.endedAt == now + 5)
        try #require(sqlite3_exec(db, "DROP TABLE segments", nil, nil, nil) == SQLITE_OK)
        #expect(WorkMonitor.read(base: base, process: process).problem != nil)
    }

    @Test(arguments: ["work", "t3"])
    func quietTurnsRenewOnceAMinuteButChangesAreImmediate(agent: String) throws {
        let session = LocalTurns.Session(id: "quiet", project: nil, started: 100, pid: 123)
        let first = try #require(LocalTurns.changes(agent: agent, sessions: [session], existing: [], now: 100).first)
        let polls = stride(from: 105, through: 160, by: 5).flatMap { time in
            LocalTurns.changes(agent: agent, sessions: [session], existing: [first], now: Double(time))
        }
        #expect(polls.compactMap(\.lease.lastSeen) == [160])
        let ended = try #require(LocalTurns.changes(agent: agent, sessions: [], existing: [first], now: 105).first)
        #expect(ended.lease.endedAt == 105)
        let resumed = LocalTurns.changes(agent: agent, sessions: [session], existing: [ended], now: 110)
        #expect(resumed.first?.lease.isRunning == true)
        var replacement = session
        replacement.pid = 456
        replacement.started = 110
        let changed = LocalTurns.changes(agent: agent, sessions: [replacement], existing: [first], now: 115)
        #expect(changed.first?.lease.pid == 456 && changed.first?.lease.started == 110)
    }

    @Test func workLeaseRejectsUnrelatedAndReusedPids() {
        let lease = Lease(agent: "work", pid: 123, started: 200)
        let process = Proc.Info(pid: 123, ppid: 1, name: "work", started: 100)
        let replacement = Proc.Info(pid: 123, ppid: 1, name: "work", started: 300)

        #expect(!Snapshot.alive(.agent, lease, processInfo: { _ in process },
                                workBundleIdentifier: { _ in "other.bundle" }))
        #expect(!Snapshot.alive(.agent, lease, processInfo: { _ in process },
                                workBundleIdentifier: { _ in nil }))
        #expect(!Snapshot.alive(.agent, lease, processInfo: { _ in replacement },
                                workBundleIdentifier: { _ in "co.invariance.work" }))
        #expect(!Snapshot.alive(.agent, lease, processInfo: { _ in nil },
                                workBundleIdentifier: { _ in "co.invariance.work" }))
        #expect(!Snapshot.alive(.agent, Lease(agent: "work", started: 200)))
    }
}
