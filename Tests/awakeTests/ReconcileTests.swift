import Foundation
import Testing

@Suite struct ReconcileTests {
    /// Execute the production reconciler with controlled external state. This avoids real power
    /// changes and keeps the app free of test-only dependency injection.
    @Test func delayedReleasePreservesSleepIntent() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Sources/awake")
        func source(_ name: String) throws -> String {
            try String(contentsOf: root.appending(path: name + ".swift"), encoding: .utf8)
        }
        let store = try source("Store")
        let start = try #require(store.range(of: "struct Status:"))
        let end = try #require(store.range(of: "/// ~/Library"))
        let production = try [source("Policy"), source("Format"), String(store[start.lowerBound..<end.lowerBound]),
                              source("Reconcile")].joined(separator: "\n")
        let fixture = #"""
        enum System {
            static var flag = true, closed = true, immediate = false
            static var reading: Battery?
            static var problem: String? = nil
            static var calls = 0, sleeps = 0
            static func rootDomain() -> (sleepDisabled: Bool, lidClosed: Bool) { (flag, closed) }
            static func setSleepDisabled(_ value: Bool) -> String? {
                calls += 1
                if immediate && problem == nil { flag = value }
                return problem
            }
            static func sleepNow() { sleeps += 1 }
            static var energy = 2, energyChanges = 0
            static func batteryEnergyMode() -> Int? { energy }
            static func setBatteryEnergyMode(_ value: Int) -> String? {
                energyChanges += 1
                energy = value
                return nil
            }
            static func bootSession() -> String { "boot" }
            static func battery() -> Battery? { reading }
            static func thermal() -> Thermal { .nominal }
        }
        enum Proc {
            struct Info { var name: String; var started: Double; var pid: Int32 = 0 }
            static func info(_ pid: Int32) -> Info? { nil }
        }
        enum T3Monitor {
            static func server() -> Proc.Info? { nil }
        }
        enum WorkMonitor {
            static let bundleIdentifier = "co.invariance.work"
            static func runningBundleIdentifier(_ pid: Int32) -> String? { nil }
        }
        enum LocalTurns {
            static func synchronize(now: Double) {}
        }
        struct ActivitySample {
            static func take(_ snapshot: Snapshot, flag: Bool) -> ActivitySample { ActivitySample() }
        }
        enum ActivityHistory {
            static func record(_ sample: ActivitySample) throws {}
        }
        enum Store {
            static var menuQuitBoot: String?
            static func quitBoot() -> String? { menuQuitBoot }
            static var saved: Status? = nil
            static var selected = ModeState(mode: .off)
            static var logs: [String] = []
            static func status() -> Status? { saved }
            static func setStatus(_ value: Status) {
                saved = try! JSONDecoder().decode(Status.self, from: JSONEncoder().encode(value))
            }
            static func mode() -> ModeState? { selected }
            static var displayOn = false
            static func keepDisplayOn() -> Bool { displayOn }
            static func setKeepDisplayOn(_ on: Bool) { displayOn = on }
            static func release() -> (until: Double, boot: String?)? { nil }
            static func leases() -> [(name: String, lease: Lease)] { [] }
            static func lease(_ name: String) -> Lease? { nil }
            static func queuedEvents() -> [(String, QueuedEvent)] { [] }
            static func setLease(_ name: String, _ lease: Lease?) {}
            static func removeEvent(_ name: String) {}
            static func removeLease(_ name: String) {}
            static func clearRelease() {}
            static var originalEnergy: Int?
            static func savedEnergy() -> Int? { originalEnergy }
            static func forgetEnergy() { originalEnergy = nil }
            static func log(_ text: String) { logs.append(text) }
            static func withLock<T>(_ action: () -> T) -> T? { action() }
        }
        var failures = 0
        func check(_ name: String, _ condition: Bool) {
            print("\(condition ? "PASS" : "FAIL"): \(name)")
            if !condition { failures += 1 }
        }
        func reset() {
            System.flag = true; System.closed = true; System.immediate = false
            System.reading = Battery(level: 80, charging: false, external: false, temperature: 30)
            System.problem = nil; System.calls = 0; System.sleeps = 0
            Store.displayOn = false
            Store.selected = ModeState(mode: .off)
            Store.saved = Status(awake: true, flag: true, loggedAt: Date().timeIntervalSince1970)
            Store.logs = []
            Store.originalEnergy = nil; System.energy = 2; System.energyChanges = 0
        }

        reset()
        Store.selected = ModeState(mode: .on)
        Reconcile.run()
        check("closed Always keeps the desktop active", Snapshot.take().decision.displayAwake)
        check("opening event wins over a stale registry value", !Snapshot.take(root: (true, false)).lidClosed)
        check("closed Always leaves High Power alone", System.energy == 2 && System.energyChanges == 0 && Store.originalEnergy == nil)
        System.energy = 1; Store.originalEnergy = 2
        Reconcile.run()
        check("an old Awake override is restored even while closed", System.energy == 2 && Store.originalEnergy == nil)
        System.energy = 0; Store.originalEnergy = 2
        Reconcile.run()
        check("a later manual energy choice wins", System.energy == 0 && Store.originalEnergy == nil)

        reset()
        System.closed = false
        Store.displayOn = true
        check("display requested with lid open", Snapshot.take().decision.displayAwake)
        System.closed = true
        check("the display switch alone releases on close", !Snapshot.take().decision.displayAwake)
        Reconcile.run()
        check("closed lid remembers display preference", Store.displayOn)
        System.closed = false
        Reconcile.run()
        check("reopening restores the display", Snapshot.take().decision.displayAwake && Store.displayOn)
        Store.displayOn = false

        reset()
        System.closed = false
        System.immediate = true
        Store.selected = ModeState(mode: .on)
        Store.displayOn = true
        Store.menuQuitBoot = "boot"
        Reconcile.run(); Reconcile.run()
        check("background checks honor quit independently of the selected mode", !System.flag && !Snapshot.take().decision.displayAwake)
        Store.menuQuitBoot = nil
        Reconcile.run()
        check("opening the menu restores both selections", System.flag && Snapshot.take().decision.displayAwake)
        Store.displayOn = false

        reset()
        System.immediate = true
        Reconcile.run(); Reconcile.run()
        check("immediate release sleeps once", System.sleeps == 1 && System.calls == 1)

        reset()
        Store.selected = ModeState(mode: .on)
        Store.displayOn = true
        System.closed = false; System.immediate = true
        System.reading = Battery(level: 9, charging: false, external: true, temperature: nil)
        Reconcile.run(); Reconcile.run()
        check("a connected charger alone cannot keep either hold at 9%",
              !System.flag && !Snapshot.take().decision.displayAwake && System.calls == 1)
        check("an open lid never requests sleep", System.sleeps == 0)
        System.reading = nil
        Reconcile.run()
        System.reading = Battery(level: 10, charging: false, external: true, temperature: nil)
        Reconcile.run()
        check("the persisted display pause survives a missing sample and a bounce to 10%",
              !Snapshot.take().decision.displayAwake && Store.displayOn)
        System.reading?.level = 11
        Reconcile.run()
        check("only the display resumes at 11%", !System.flag && Snapshot.take().decision.displayAwake)
        System.reading?.charging = true
        Reconcile.run()
        check("charging restores Always without changing the selections", System.flag && Store.selected.mode == .on && Store.displayOn)
        System.closed = true; System.reading?.charging = false; System.immediate = false
        Reconcile.run()
        check("a pending low battery release cannot request sleep early", System.sleeps == 0 && System.flag)
        System.flag = false
        Reconcile.run(); Reconcile.run()
        check("an observed closed lid release at low battery requests sleep once", System.sleeps == 1)

        reset()
        Store.selected = ModeState(mode: .on)
        System.flag = false; System.problem = "reply lost"
        Reconcile.run(); Reconcile.run()
        check("repeated failed enables back off", System.calls == 1)
        // The helper actually enabled the flag after the caller timed out. Power has since dropped.
        System.flag = true; System.problem = nil; System.immediate = true
        System.reading?.level = 9
        Reconcile.run(); Reconcile.run()
        check("a failed enable never delays a safety release", !System.flag && System.calls == 2 && System.sleeps == 1)

        reset()
        Reconcile.run()
        check("successful reply alone cannot request sleep", System.sleeps == 0)
        System.flag = false
        Reconcile.run(); Reconcile.run()
        check("delayed release sleeps once", System.sleeps == 1 && System.calls == 1)
        check("delayed release is logged", Store.logs.contains { $0.hasPrefix("lid sleep on") })

        reset()
        System.problem = "helper failed"
        Reconcile.run(); Reconcile.run()
        check("unchanged flag after failure cannot sleep", System.sleeps == 0 && System.calls == 1)
        System.flag = false
        Reconcile.run(); Reconcile.run()
        check("lost reply followed by observed release sleeps once", System.sleeps == 1 && System.calls == 1)

        reset()
        Reconcile.run()
        Store.selected = ModeState(mode: .on)
        System.flag = false; System.immediate = true
        Reconcile.run()
        check("renewed awake decision cancels sleep", System.sleeps == 0 && System.flag)

        reset()
        Reconcile.run(sleepAfterRelease: false)
        Reconcile.run()
        System.flag = false
        Reconcile.run(); Reconcile.run()
        check("suppressed release stays suppressed across retries", System.sleeps == 0)
        System.flag = true; System.immediate = true
        Reconcile.run()
        check("suppression ends after that release", System.sleeps == 1)

        reset()
        Reconcile.run()
        Reconcile.run(sleepAfterRelease: false)
        System.flag = false
        Reconcile.run()
        check("explicit suppression cancels pending sleep", System.sleeps == 0)

        reset()
        Reconcile.run()
        System.flag = false; System.closed = false
        Reconcile.run()
        System.closed = true
        Reconcile.run()
        check("opening the lid clears pending sleep", System.sleeps == 0)
        exit(failures == 0 ? 0 : 1)
        """#
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["swift", "-"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: Data((production + "\n" + fixture).utf8))
        try input.fileHandleForWriting.close()
        let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationReason == .exit && process.terminationStatus == 0, "\(result)")
    }
}
