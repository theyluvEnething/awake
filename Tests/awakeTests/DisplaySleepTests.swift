import IOKit.pwr_mgt
import Testing
@testable import awake

@Suite(.serialized) @MainActor struct DisplaySleepTests {
    @Test func activeModesKeepOneDisplayAssertionAcrossLidChangesAndReleaseItOnPause() throws {
        let display = DisplaySleep()
        defer { display.end() }
        var inputs = Inputs(now: 100, boot: "boot", mode: ModeState(mode: .on), leases: [],
                            battery: nil, thermal: .nominal, guards: Guards(), releaseUntil: nil)
        display.update(Policy.decide(inputs).displayAwake)
        let id = try #require(display.assertion)
        inputs.lidClosed = true
        inputs.mode = ModeState(mode: .auto)
        inputs.leases = [.init(name: "work-test", kind: .agent, lease: Lease(agent: "work", started: 80, lastSeen: 95),
                               pidAlive: true)]
        display.update(Policy.decide(inputs).displayAwake)
        #expect(display.assertion == id && DisplaySleep.held(by: getpid()))
        inputs.thermal = .serious
        display.update(Policy.decide(inputs).displayAwake)
        #expect(!DisplaySleep.held(by: getpid()))
    }

    @Test func inspectorExcludesAwakeAndFollowsLiveSystemAndDisplayRequests() throws {
        let display = DisplaySleep()
        display.update(true)
        defer { display.end() }
        func own() -> IdleRequest? { DisplaySleep.otherRequests().first { $0.id == getpid() } }
        #expect(own() == nil)
        var system = IOPMAssertionID(0)
        try #require(IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString,
                                                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                "Awake test system" as CFString, &system) == kIOReturnSuccess)
        defer { IOPMAssertionRelease(system) }
        #expect(own()?.target == "Mac")
        var screen = IOPMAssertionID(0)
        try #require(IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleDisplaySleep as CFString,
                                                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                "Awake test screen" as CFString, &screen) == kIOReturnSuccess)
        #expect(own()?.target == "Mac and display")
        IOPMAssertionRelease(screen)
        #expect(own()?.target == "Mac")
        #expect(DisplaySleep.held(by: getpid()))
    }

    @Test func guardTransitionsReleaseAndRestoreTheRealAssertion() throws {
        let display = DisplaySleep()
        defer { display.end() }
        var inputs = Inputs(now: 100, boot: "boot", mode: ModeState(mode: .off), leases: [],
                            battery: nil, thermal: .nominal, guards: Guards(), releaseUntil: nil,
                            keepDisplayOn: true)
        display.update(Policy.decide(inputs).displayAwake)
        #expect(DisplaySleep.held(by: getpid()))
        for (level, thermal, held) in [(5, Thermal.nominal, false), (10, .nominal, false),
                                       (11, .nominal, true), (11, .critical, false), (11, .fair, true)] {
            inputs.battery = Battery(level: level, charging: false, external: false, temperature: 30)
            inputs.thermal = thermal
            let decision = Policy.decide(inputs)
            inputs.guards = decision.guards
            display.update(decision.displayAwake)
            #expect(DisplaySleep.held(by: getpid()) == held)
        }
        let id = try #require(display.assertion)
        inputs.keepDisplayOn = false
        display.update(Policy.decide(inputs).displayAwake)
        #expect(!display.active)
        #expect(IOPMAssertionCopyProperties(id) == nil)
    }

    @Test func enablingTwiceKeepsOneUntimedDisplayAssertionAndDisablingReleasesIt() throws {
        let display = DisplaySleep()
        #expect(!display.active)
        display.update(true)
        let id = try #require(display.assertion)
        let properties = try #require(IOPMAssertionCopyProperties(id)?.takeRetainedValue() as? [String: Any])
        #expect(properties[kIOPMAssertionTypeKey] as? String == kIOPMAssertPreventUserIdleDisplaySleep)
        #expect(properties[kIOPMAssertionLevelKey] as? Int == kIOPMAssertionLevelOn)
        #expect((properties[kIOPMAssertionTimeoutKey] as? Double ?? 0) == 0)
        #expect(display.active)
        #expect(display.error == nil)

        display.update(true)
        #expect(display.assertion == id)
        display.update(false)
        #expect(!display.active)
        #expect(display.error == nil)
        #expect(IOPMAssertionCopyProperties(id) == nil)
        display.update(false)
        #expect(!display.active)
    }

    @Test func statusSeesTheAssertionThisProcessHolds() {
        let display = DisplaySleep()
        #expect(!DisplaySleep.held(by: getpid()))
        display.update(true)
        #expect(DisplaySleep.held(by: getpid()))
        #expect(DisplaySleep.held())
        display.update(false)
        #expect(!DisplaySleep.held(by: getpid()))
    }

    @Test func destroyingTheOwnerReleasesItsAssertion() throws {
        var display: DisplaySleep? = DisplaySleep()
        display?.update(true)
        let id = try #require(display?.assertion)
        #expect(IOPMAssertionCopyProperties(id) != nil)
        display = nil
        #expect(IOPMAssertionCopyProperties(id) == nil)
    }

    @Test func endingTheSessionPreventsAPendingRefreshFromRecreatingTheAssertion() throws {
        let display = DisplaySleep()
        display.update(true)
        let id = try #require(display.assertion)
        display.end()
        #expect(!display.active)
        #expect(IOPMAssertionCopyProperties(id) == nil)
        display.update(true)
        #expect(!display.active)
        #expect(display.assertion == nil)
    }
}
