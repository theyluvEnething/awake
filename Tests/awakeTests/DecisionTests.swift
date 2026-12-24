import Foundation
import Testing
@testable import awake

private let now = 1_790_000_000.0

private func agent(_ session: String, project: String = "toybox", lastSeen: Double?, endedAt: Double? = nil,
                   alive: Bool = true) -> LeaseEntry {
    LeaseEntry(name: "claude-\(session)", kind: .agent,
               lease: Lease(agent: "claude", sessionId: session, pid: 4242, project: project,
                            started: lastSeen ?? endedAt ?? now, lastSeen: lastSeen, endedAt: endedAt),
               pidAlive: alive)
}

private func inputs(_ mode: Mode = .auto, leases: [LeaseEntry] = [],
                    battery: Battery? = Battery(level: 80, charging: false, external: false, temperature: 30),
                    thermal: Thermal = .nominal, guards: Guards = Guards(),
                    release: Double? = nil,
                    keepDisplayOn: Bool = false) -> Inputs {
    Inputs(now: now, boot: "boot-1", mode: ModeState(mode: mode), leases: leases,
           battery: battery, thermal: thermal, guards: guards, releaseUntil: release, keepDisplayOn: keepDisplayOn)
}

@Suite struct Sessions {
    @Test func workTurnsAreTrackedInAutomaticMode() throws {
        let kind = try #require(LeaseKind(fileName: "work-id"))
        let lease = Lease(agent: "work", started: now - 3600, lastSeen: now - 5)
        let entry = LeaseEntry(name: "work-id", kind: kind, lease: lease, pidAlive: true)
        #expect(Policy.decide(inputs(.auto, leases: [entry])).awake)
        #expect(!Policy.decide(inputs(.off, leases: [entry])).awake)
        #expect(Policy.activeAgents(inputs(.off, leases: [entry])) == ["work": 1])
    }

    @Test func oneSessionFinishingWhileAnotherStillRuns() {
        let running = agent("a", project: "toybox", lastSeen: now - 30)
        let finished = agent("b", project: "redn", lastSeen: now - 400, endedAt: now - 200)
        let d = Policy.decide(inputs(leases: [running, finished]))
        #expect(d.awake)
        #expect(d.holds.map(\.name) == ["claude-a"])
        #expect(d.holds.first?.detail == "toybox")
    }

    @Test func expiresFifteenMinutesAfterTheLastHook() {
        #expect(Policy.decide(inputs(leases: [agent("a", lastSeen: now - 899)])).awake)
        let d = Policy.decide(inputs(leases: [agent("a", lastSeen: now - 900)]))
        #expect(!d.awake)
        #expect(d.expired == ["claude-a"])
    }

    @Test func deadAgentProcessEndsItsLease() {
        let d = Policy.decide(inputs(leases: [agent("a", lastSeen: now - 5, alive: false)]))
        #expect(!d.awake)
        #expect(d.expired == ["claude-a"])
    }

    @Test func endedTurnHoldsOneMoreMinute() {
        let finishing = Policy.decide(inputs(leases: [agent("a", lastSeen: now - 100, endedAt: now - 59)]))
        #expect(finishing.awake)
        #expect(finishing.holds.first?.finishing == true)

        let done = Policy.decide(inputs(leases: [agent("a", lastSeen: now - 100, endedAt: now - 60)]))
        #expect(!done.awake)
        #expect(done.expired.isEmpty, "the tombstone stays to absorb late hooks")

        let old = Policy.decide(inputs(leases: [agent("a", lastSeen: now - 1000, endedAt: now - 600)]))
        #expect(old.expired == ["claude-a"])
    }

    @Test func closingAnIdleSessionGetsNoGrace() {
        // SessionEnd for a session whose lease was already cleaned up: nothing ran.
        #expect(!Policy.decide(inputs(leases: [agent("a", lastSeen: nil, endedAt: now - 5)])).awake)
        // A turn that went quiet past the expiry and only then ended.
        #expect(!Policy.decide(inputs(leases: [agent("a", lastSeen: now - 1000, endedAt: now - 5)])).awake)
    }

    @Test func agentLeasesCountOnlyInAuto() {
        let lease = [agent("a", lastSeen: now - 5)]
        #expect(Policy.decide(inputs(.auto, leases: lease)).awake)
        #expect(!Policy.decide(inputs(.off, leases: lease)).awake)
        #expect(Policy.decide(inputs(.on, leases: lease)).holds.map(\.kind) == [.on])
    }

    @Test func missingModeFileMeansOff() {
        var i = inputs(leases: [agent("a", lastSeen: now - 5)])
        i.mode = nil
        let d = Policy.decide(i)
        #expect(d.mode == .off)
        #expect(!d.awake)
    }
}

@Suite struct CommandsAndTimers {
    let run = LeaseEntry(name: "run-321", kind: .run, lease: Lease(pid: 321, command: "make", started: now - 40),
                         pidAlive: true)
    let timer = LeaseEntry(name: "for-x", kind: .timer, lease: Lease(started: now - 10, until: now + 60),
                           pidAlive: true)

    @Test func countInOff() {
        #expect(Policy.decide(inputs(.off, leases: [run])).awake)
        #expect(Policy.decide(inputs(.off, leases: [timer])).awake)
        let d = Policy.decide(inputs(.off, leases: [run, timer]))
        #expect(d.holds.map(\.kind) == [.command, .timer])
        #expect(d.holds.first?.detail == "make")
    }

    @Test func endWithTheirProcessOrDeadline() {
        var deadRun = run
        deadRun.pidAlive = false
        var overTimer = timer
        overTimer.lease.until = now
        let d = Policy.decide(inputs(.off, leases: [deadRun, overTimer]))
        #expect(!d.awake)
        #expect(d.expired.sorted() == ["for-x", "run-321"])
    }

    @Test(arguments: [nil, 0, -1] as [Int32?])
    func aCommandWithoutAnOwnerCannotHoldTheMacIndefinitely(_ pid: Int32?) {
        var orphan = run
        orphan.lease.pid = pid
        orphan.pidAlive = Snapshot.alive(.run, orphan.lease)
        let d = Policy.decide(inputs(.off, leases: [orphan]))
        #expect(!d.awake && d.expired == [orphan.name])
        #expect(Snapshot.alive(.timer, timer.lease))
        #expect(Snapshot.alive(.agent, Lease(agent: "codex", started: now)))
    }

    @Test func menuQuitEndsOnlyTheQuickTimer() {
        var quick = timer
        quick.name = "for-quick-timer"
        var i = inputs(.auto, leases: [quick, timer, run])
        #expect(Policy.decide(i).holds.count == 3)
        i.quitBoot = i.boot
        let d = Policy.decide(i)
        #expect(d.expired == ["for-quick-timer"])
        #expect(Set(d.holds.map(\.name)) == ["for-x", "run-321"])
    }

    @Test func quickTimerExtendsItsExistingDeadlineAndCannotReviveAfterExpiry() throws {
        let timer = try #require(QuickTimer.Action.start(30).applying(to: nil, now: now))
        #expect(timer.until == now + 1800)
        let longer = try #require(QuickTimer.Action.extend.applying(to: timer, now: now + 40))
        #expect(longer.started == now && longer.until == now + 2700)
        #expect(QuickTimer.Action.extend.applying(to: timer, now: now + 1800) == nil)
        #expect(QuickTimer.Action.cancel.applying(to: longer, now: now + 50) == nil)
    }
}

@Suite struct Guarding {
    let working = [agent("a", lastSeen: now - 5)]

    @Test(arguments: Mode.allCases, [false, true])
    func belowTenReleasesEveryHoldWithoutCancellingRequests(_ mode: Mode, external: Bool) {
        let jobs = CommandsAndTimers()
        var quick = jobs.timer
        quick.name = QuickTimer.name
        var i = inputs(mode, leases: working + [jobs.run, jobs.timer, quick], keepDisplayOn: true)
        let requested = Policy.decide(i).holds
        i.battery = Battery(level: 9, charging: false, external: external, temperature: nil)
        for closed in [false, true] {
            i.lidClosed = closed
            let d = Policy.decide(i)
            #expect(!d.awake && !d.interactive && !d.displayAwake)
            #expect(d.pause == .battery(9))
            #expect(d.holds == requested && d.expired.isEmpty)
            #expect(d.mode == mode && d.keepDisplayOn)
        }
    }

    @Test func batteryGuardTreatsAnAttachedChargerThatIsNotChargingAsBattery() {
        let plugged = Battery(level: 20, charging: false, external: true, temperature: 30)
        let d = Policy.decide(inputs(leases: working, battery: plugged))
        #expect(!d.awake)
        #expect(d.guards.battery)
        #expect(d.pause != nil)
    }

    @Test(arguments: [
        (level: 21, charging: false, wasPaused: false, paused: false),
        (level: 20, charging: false, wasPaused: false, paused: true),
        (level: 25, charging: false, wasPaused: true, paused: true),
        (level: 26, charging: false, wasPaused: true, paused: false),
        (level: 10, charging: true, wasPaused: true, paused: false),
    ])
    func batteryGuardResumesAbove25PercentOrOnceCharging(level: Int, charging: Bool, wasPaused: Bool, paused: Bool) {
        let b = Battery(level: level, charging: charging, external: charging, temperature: 30)
        let d = Policy.decide(inputs(leases: working, battery: b, guards: Guards(battery: wasPaused)))
        #expect(d.guards.battery == paused)
        #expect(d.awake == !paused)
    }

    @Test(arguments: [
        (temperature: 39.9, wasPaused: false, paused: false),
        (temperature: 40.0, wasPaused: false, paused: true),
        (temperature: 36.0, wasPaused: true, paused: true),
        (temperature: 35.9, wasPaused: true, paused: false),
    ])
    func heatGuardPausesAt40AndResumesBelow36(temperature: Double, wasPaused: Bool, paused: Bool) {
        let b = Battery(level: 80, charging: false, external: false, temperature: temperature)
        let d = Policy.decide(inputs(leases: working, battery: b, guards: Guards(heat: wasPaused)))
        #expect(d.guards.heat == paused)
        #expect(d.awake == !paused)
    }

    @Test func seriousThermalStatePauses() {
        #expect(Policy.decide(inputs(leases: working, thermal: .fair)).awake)
        #expect(!Policy.decide(inputs(leases: working, thermal: .serious)).awake)
        #expect(!Policy.decide(inputs(leases: working, thermal: .critical)).awake)
    }

    @Test func guardsPauseOnToo() {
        let low = Battery(level: 15, charging: false, external: false, temperature: 30)
        let d = Policy.decide(inputs(.on, battery: low))
        #expect(d.mode == .on)
        #expect(!d.awake)
    }

    @Test func noBatteryMeansNoBatteryGuards() {
        #expect(Policy.decide(inputs(leases: working, battery: nil)).awake)
    }

    @Test func missingSensorReadingDoesNotEndAnExistingSafetyPause() {
        var i = inputs(.on, battery: Battery(level: 4, charging: false, external: false, temperature: 43),
                       keepDisplayOn: true)
        i.guards = Policy.decide(i).guards
        i.battery = nil
        let missing = Policy.decide(i)
        #expect(!missing.awake && !missing.displayAwake)
        i.guards = missing.guards
        i.battery = Battery(level: 12, charging: true, external: true, temperature: nil)
        let charging = Policy.decide(i)
        #expect(!charging.awake && !charging.displayAwake)
        i.guards = charging.guards
        i.battery?.temperature = 35
        #expect(Policy.decide(i).awake && Policy.decide(i).displayAwake)
    }

    @Test func logoutReleasesEvenWhileHeld() {
        let d = Policy.decide(inputs(.on, release: now + 30))
        #expect(d.released)
        #expect(!d.awake)
        #expect(Policy.decide(inputs(.on, release: now - 1)).awake)
    }
}

@Suite struct ActiveAgents {
    @Test func countsTurnsRunningOrEndedWithinTheLastMinuteInEveryMode() {
        var codex = agent("c", lastSeen: now - 10)
        codex.name = "codex-c"
        codex.lease.agent = "codex"
        let leases = [
            agent("running", lastSeen: now - 30),
            agent("finishing", lastSeen: now - 90, endedAt: now - 20),
            agent("done", lastSeen: now - 400, endedAt: now - 200),
            agent("crashed", lastSeen: now - 30, alive: false),
            agent("stale", lastSeen: now - 16 * 60),
            codex,
        ]
        for mode in [Mode.off, .auto, .on] {
            #expect(Policy.activeAgents(inputs(mode, leases: leases)) == ["claude": 2, "codex": 1])
        }
        let auto = Policy.decide(inputs(.auto, leases: leases))
        #expect(auto.holds.filter { if case .agent = $0.kind { true } else { false } }.count == 3)
        #expect(Policy.activeAgents(inputs(.off)) == [:])
    }
}

@Suite struct DisplayPolicyTests {
    @Test(arguments: [Mode.off, .auto])
    func theOpenDisplayPreferenceStillWorksWithoutAnActiveMode(_ mode: Mode) {
        let withoutDisplay = Policy.decide(inputs(mode))
        let withDisplay = Policy.decide(inputs(mode, keepDisplayOn: true))
        #expect(!withoutDisplay.displayAwake)
        #expect(withDisplay.displayAwake)
        #expect(withDisplay.awake == withoutDisplay.awake)
        #expect(withDisplay.holds == withoutDisplay.holds)
    }

    @Test(arguments: [Mode.auto, .on], [false, true])
    func activeModesKeepTheDesktopOnWithEitherLidPosition(_ mode: Mode, _ external: Bool) {
        var i = inputs(mode, leases: [agent("a", lastSeen: now - 1)],
                       battery: Battery(level: 78, charging: false, external: external, temperature: 30))
        for preference in [false, true] {
            i.keepDisplayOn = preference
            for closed in [false, true, false] {
                i.lidClosed = closed
                let d = Policy.decide(i)
                #expect(d.awake && d.displayAwake)
                #expect(d.displayPause == nil)
                #expect(d.keepDisplayOn == preference)
            }
        }
    }

    @Test func closedDesktopFollowsTheLastAgentThroughGraceButNotAnUnrelatedTimer() {
        var i = inputs(.auto, leases: [agent("a", lastSeen: now - 90, endedAt: now - 59),
                                      CommandsAndTimers().timer], keepDisplayOn: true)
        i.lidClosed = true
        #expect(Policy.decide(i).displayAwake)
        i.now += 1
        #expect(Policy.decide(i).awake)
        #expect(!Policy.decide(i).displayAwake)
        i.mode = ModeState(mode: .off)
        #expect(!Policy.decide(i).displayAwake)
    }

    @Test func closedDesktopFollowsSystemGuardsEvenWithTheSeparateDisplaySwitchOn() {
        var i = inputs(.on, keepDisplayOn: true)
        i.lidClosed = true
        i.battery?.level = 20
        #expect(!Policy.decide(i).displayAwake)
        i.battery?.charging = true
        #expect(Policy.decide(i).displayAwake)
        i.battery?.temperature = 40
        #expect(!Policy.decide(i).displayAwake)
        i.battery?.temperature = 30
        i.thermal = .serious
        #expect(!Policy.decide(i).displayAwake)
        i.thermal = .nominal
        i.releaseUntil = now + 30
        #expect(!Policy.decide(i).displayAwake)
        i.releaseUntil = nil
        i.quitBoot = i.boot
        #expect(!Policy.decide(i).displayAwake)
    }

    @Test(arguments: [
        (20, false, 30.0, Thermal.nominal, Guards(), true),
        (10, false, 30.0, .nominal, Guards(), true),
        (25, false, 30.0, .nominal, Guards(battery: true), true),
        (26, false, 30.0, .nominal, Guards(battery: true), false),
        (10, true, 30.0, .nominal, Guards(battery: true), false),
        (80, false, 40.0, .nominal, Guards(), true),
        (80, false, 45.0, .nominal, Guards(), true),
        (80, false, 36.0, .nominal, Guards(heat: true), true),
        (80, false, 35.0, .nominal, Guards(heat: true), false),
        (80, false, 30.0, .serious, Guards(), true),
        (80, false, 30.0, .critical, Guards(), true),
    ] as [(Int, Bool, Double, Thermal, Guards, Bool)])
    func displaySharesHeatButHasItsOwnBatteryLimit(level: Int, charging: Bool, temperature: Double,
                                          thermal: Thermal, guards: Guards, paused: Bool) {
        let battery = Battery(level: level, charging: charging, external: charging, temperature: temperature)
        let d = Policy.decide(inputs(.off, battery: battery, thermal: thermal, guards: guards, keepDisplayOn: true))
        let safe = temperature < (guards.heat ? 36 : 40) && thermal < .serious
        #expect(d.displayAwake == safe)
        #expect(d.pause == nil)
        #expect(!d.awake, "the display option must not disable lid sleep")
        let lidHold = Policy.decide(inputs(.on, battery: battery, thermal: thermal, guards: guards, keepDisplayOn: true))
        #expect(lidHold.displayAwake == safe)
        #expect((lidHold.pause != nil) == paused)
        #expect(lidHold.awake == !paused)
    }

    @Test func displayResumesAboveTenOrWhenActuallyCharging() {
        var i = inputs(.on, keepDisplayOn: true)
        for (level, charging, held) in [(11, false, true), (10, false, true), (9, false, false),
                                        (10, false, false), (9, false, false), (11, false, true),
                                        (6, false, false), (4, true, true), (9, false, false)] {
            i.battery = Battery(level: level, charging: charging, external: true, temperature: 30)
            let d = Policy.decide(i)
            #expect(d.keepDisplayOn)
            #expect(d.displayAwake == held, "\(level)%, charging \(charging)")
            #expect(d.awake == charging)
            i.guards = d.guards
        }
    }

    @Test func missingBatteryPreservesBothLimitsAndEachRecoversIndependently() {
        var i = inputs(.on, keepDisplayOn: true)
        i.battery?.level = 9
        i.guards = Policy.decide(i).guards
        i.battery = nil
        let missing = Policy.decide(i)
        #expect(missing.pause == .sensorUnavailable && missing.displayPause == .sensorUnavailable)
        #expect(!missing.awake && !missing.displayAwake)
        i.guards = missing.guards
        for (level, awake, display) in [(10, false, false), (11, false, true), (20, false, true),
                                        (25, false, true), (26, true, true)] {
            i.battery = Battery(level: level, charging: false, external: true, temperature: 30)
            let d = Policy.decide(i)
            #expect(d.awake == awake && d.displayAwake == display, "\(level)%")
            i.guards = d.guards
        }
    }

    @Test func logoutAlsoReleasesTheDisplay() {
        #expect(!Policy.decide(inputs(.off, release: now + 30, keepDisplayOn: true)).displayAwake)
        #expect(Policy.decide(inputs(.off, release: now - 1, keepDisplayOn: true)).displayAwake)
    }

    @Test func chargerChangesNeverInterruptTheDisplayHold() {
        for external in [false, true, false, true, false] {
            let battery = Battery(level: 80, charging: false, external: external, temperature: 30)
            #expect(Policy.decide(inputs(.off, battery: battery, keepDisplayOn: true)).displayAwake)
            #expect(!Policy.decide(inputs(.off, battery: battery)).displayAwake)
        }
    }

    @Test func onBatteryBothDisplayAndAgentHoldsRemainActive() {
        let battery = Battery(level: 80, charging: false, external: false, temperature: 30)
        let d = Policy.decide(inputs(.auto, leases: [agent("a", lastSeen: now - 30)], battery: battery, keepDisplayOn: true))
        #expect(d.awake)
        #expect(d.displayAwake)
    }

    @Test func desktopsCanKeepTheDisplayOnWithoutABattery() {
        #expect(Policy.decide(inputs(.off, battery: nil, keepDisplayOn: true)).displayAwake)
    }
}

@Suite struct Reboot {
    @Test func alwaysSurvivesReboot() throws {
        var i = inputs(.off)
        let legacy = Data(#"{"mode":"on","base":"auto","boot":"boot-0"}"#.utf8)
        i.mode = try JSONDecoder().decode(ModeState.self, from: legacy)
        #expect(Policy.decide(i).awake)
        i.quitBoot = "boot-0"
        #expect(Policy.decide(i).awake)
    }

    @Test func onHoldsWithinItsBoot() {
        let d = Policy.decide(inputs(.on))
        #expect(d.awake)
        #expect(d.holds.map(\.kind) == [.on])
    }
}

@Suite struct ModeSetting {
    @Test func quitSuspendsSelectionsButExplicitCommandsStillWork() throws {
        var i = inputs(.on, keepDisplayOn: true)
        i.quitBoot = i.boot
        let d = Policy.decide(i)
        #expect(d.mode == .on && d.keepDisplayOn)
        #expect(!d.awake && !d.displayAwake)
        i.leases = [CommandsAndTimers().run]
        #expect(Policy.decide(i).holds.map(\.kind) == [.command])
        i.leases = []
        i.quitBoot = nil
        #expect(Policy.decide(i).awake && Policy.decide(i).displayAwake)
    }

    @Test func previousStatusKeepsItsGuardsAfterUpgrade() throws {
        let data = Data(#"{"awake":false,"flag":false,"guards":{"heat":true,"battery":true}}"#.utf8)
        let status = try JSONDecoder().decode(Status.self, from: data)
        #expect(status.guards.heat && status.guards.battery)
    }
}

@Suite struct ReleaseWindow {
    @Test func endsWhenTheMacRestarts() {
        var i = Inputs(now: 1_790_000_000, boot: "boot-1", mode: ModeState(mode: .on),
                       leases: [], battery: nil, thermal: .nominal, guards: Guards(),
                       releaseUntil: 1_790_000_060, releaseBoot: "boot-0")
        #expect(Policy.decide(i).awake)
        i.releaseBoot = "boot-1"
        #expect(!Policy.decide(i).awake)
    }
}
