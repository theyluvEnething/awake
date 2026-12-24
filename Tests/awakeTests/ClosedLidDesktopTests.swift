import CoreGraphics
import Foundation
import Testing
@testable import awake

@MainActor struct ClosedLidDesktopTests {
    private final class Screens: DesktopHardware {
        var current = DesktopScreens(panel: 1, active: [1])
        var level: Float? = 0.75
        var writes: [Float] = []
        var writeFails = false
        var virtualFails = false
        var wakes = 0, created = 0, removed = 0
        var wakeActive = false

        func screens() -> DesktopScreens? { current }
        func brightness(_ panel: CGDirectDisplayID) -> Float? { panel == 1 ? level : nil }
        func setBrightness(_ value: Float, on panel: CGDirectDisplayID) -> Bool {
            #expect(panel == 1)
            guard !writeFails else { return false }
            level = value
            writes.append(value)
            return true
        }
        func wakeDisplay() -> Bool { wakes += 1; wakeActive = true; return true }
        func endWake() { wakeActive = false }
        func makeVirtualDisplay() -> CGDirectDisplayID? {
            created += 1
            guard !virtualFails else { return nil }
            current.active.insert(42)
            return 42
        }
        func removeVirtualDisplay() {
            current.active.remove(42)
            removed += 1
        }
    }

    private let file = FileManager.default.temporaryDirectory.appending(path: "awake-brightness-\(UUID())")

    @Test func dimsOnlyTheBuiltInPanelAndRestoresOnReopenOrRelease() {
        defer { try? FileManager.default.removeItem(at: file) }
        let screens = Screens()
        screens.current.active.insert(2)
        let desktop = ClosedLidDesktop(hardware: screens, recoveryFile: file)
        desktop.update(interactive: true, lidClosed: false)
        desktop.update(interactive: false, lidClosed: true)
        #expect(screens.writes.isEmpty)
        desktop.update(interactive: true, lidClosed: true)
        desktop.update(interactive: true, lidClosed: true)
        #expect(screens.writes == [0])
        #expect(FileManager.default.fileExists(atPath: file.path))
        desktop.update(interactive: true, lidClosed: false)
        #expect(screens.writes == [0, 0.75])
        desktop.update(interactive: true, lidClosed: true)
        desktop.update(interactive: false, lidClosed: true)
        #expect(screens.writes == [0, 0.75, 0, 0.75])
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(screens.created == 0 && screens.wakes == 0)
    }

    @Test func restartAndTemporaryDisplayLossPreserveTheSavedLevel() {
        defer { try? FileManager.default.removeItem(at: file) }
        let screens = Screens()
        ClosedLidDesktop(hardware: screens, recoveryFile: file).update(interactive: true, lidClosed: true)
        #expect(screens.level == 0)
        let restarted = ClosedLidDesktop(hardware: screens, recoveryFile: file)
        screens.current.panel = nil
        restarted.update(interactive: false, lidClosed: false)
        screens.current.panel = 1
        screens.writeFails = true
        restarted.update(interactive: false, lidClosed: false)
        #expect(restarted.error != nil)
        #expect(FileManager.default.fileExists(atPath: file.path))
        screens.writeFails = false
        restarted.update(interactive: false, lidClosed: false)
        #expect(screens.level == 0.75 && restarted.error == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func preservesManualBrightnessAndNeverDimsWithoutARecoverableLevel() {
        defer { try? FileManager.default.removeItem(at: file) }
        let screens = Screens()
        let cannotSave = ClosedLidDesktop(hardware: screens, recoveryFile: file.appending(path: "missing"))
        cannotSave.update(interactive: true, lidClosed: true)
        #expect(cannotSave.error != nil && screens.writes.isEmpty)
        let desktop = ClosedLidDesktop(hardware: screens, recoveryFile: file)
        for value in [nil, 0, -Float.infinity, 1.5] as [Float?] {
            screens.level = value
            desktop.update(interactive: true, lidClosed: true)
            desktop.update(interactive: true, lidClosed: false)
        }
        #expect(screens.writes.isEmpty)
        screens.level = 0.6
        desktop.update(interactive: true, lidClosed: true)
        screens.level = 0.35
        desktop.update(interactive: false, lidClosed: false)
        #expect(screens.level == 0.35 && screens.writes == [0])
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func fallbackWaitsForWakeThenStaysUntilARealScreenReturnsOrTheHoldEnds() {
        let screens = Screens()
        screens.current = DesktopScreens(panel: nil, active: [])
        let desktop = ClosedLidDesktop(hardware: screens, recoveryFile: file)
        #expect(desktop.update(interactive: true, lidClosed: true, now: 0))
        desktop.update(interactive: true, lidClosed: true, now: 0.1)
        #expect(screens.wakes == 1 && screens.created == 0)
        desktop.update(interactive: true, lidClosed: true, now: 2)
        desktop.update(interactive: true, lidClosed: true, now: 4)
        #expect(screens.created == 1 && screens.removed == 0)
        screens.current.active.insert(2)
        desktop.update(interactive: true, lidClosed: true, now: 5)
        #expect(screens.removed == 0)
        desktop.update(interactive: true, lidClosed: true, now: 6)
        #expect(screens.removed == 1 && screens.current.active == [2])
        screens.current.active.removeAll()
        desktop.update(interactive: true, lidClosed: true, now: 36)
        desktop.update(interactive: true, lidClosed: true, now: 38)
        desktop.update(interactive: false, lidClosed: true, now: 39)
        #expect(screens.created == 2 && screens.removed == 2)
    }

    @Test func lowBatteryReleasesTheDesktopBeforeThePanelReturns() {
        defer { try? FileManager.default.removeItem(at: file) }
        let screens = Screens()
        let desktop = ClosedLidDesktop(hardware: screens, recoveryFile: file)
        var inputs = Inputs(now: 0, boot: "boot", mode: ModeState(mode: .on), leases: [],
                            battery: Battery(level: 9, charging: true, external: true, temperature: 30),
                            thermal: .nominal, guards: Guards(), releaseUntil: nil, keepDisplayOn: true, lidClosed: true)
        func refresh(_ time: Double) {
            inputs.now = time
            let decision = Policy.decide(inputs)
            inputs.guards = decision.guards
            desktop.update(interactive: decision.interactive, lidClosed: inputs.lidClosed, now: time)
        }
        refresh(0)
        screens.current = DesktopScreens(panel: nil, active: [])
        refresh(1)
        refresh(2)
        #expect(screens.level == 0 && screens.wakeActive && screens.current.active == [42])
        inputs.battery?.charging = false
        refresh(3)
        refresh(4)
        #expect(!screens.wakeActive && screens.removed == 1 && screens.current.active.isEmpty)
        #expect(FileManager.default.fileExists(atPath: file.path))
        inputs.lidClosed = false
        screens.current = DesktopScreens(panel: 1, active: [1])
        refresh(5)
        #expect(screens.writes == [0, 0.75] && screens.wakes == 1 && screens.created == 1)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aRenderingScreenNoLongerNeedsTemporaryUserActivity() {
        let screens = Screens()
        screens.current = DesktopScreens(panel: nil, active: [])
        let desktop = ClosedLidDesktop(hardware: screens, recoveryFile: file)
        desktop.update(interactive: true, lidClosed: true, now: 0)
        #expect(screens.wakeActive)
        screens.current.active = [2]
        desktop.update(interactive: true, lidClosed: true, now: 1)
        #expect(!screens.wakeActive && screens.created == 0)

        screens.current.active = []
        desktop.update(interactive: true, lidClosed: true, now: 2)
        desktop.update(interactive: true, lidClosed: true, now: 3)
        desktop.update(interactive: true, lidClosed: true, now: 4)
        #expect(!screens.wakeActive && screens.current.active == [42])
        #expect(screens.wakes == 2 && screens.removed == 0)
    }

    @Test func aNewClosureCanUseTheFallbackImmediatelyAfterThePanelReturned() {
        defer { try? FileManager.default.removeItem(at: file) }
        let screens = Screens()
        screens.current = DesktopScreens(panel: nil, active: [])
        let desktop = ClosedLidDesktop(hardware: screens, recoveryFile: file)
        desktop.update(interactive: true, lidClosed: true, now: 0)
        desktop.update(interactive: true, lidClosed: true, now: 1)
        screens.current = DesktopScreens(panel: 1, active: [1, 42])
        desktop.update(interactive: true, lidClosed: false, now: 2)
        #expect(screens.removed == 1 && screens.current.active == [1])
        screens.current = DesktopScreens(panel: nil, active: [])
        desktop.update(interactive: true, lidClosed: true, now: 3)
        desktop.update(interactive: true, lidClosed: true, now: 4)
        #expect(screens.created == 2 && screens.current.active == [42])
        #expect(desktop.error == nil)
    }

    @Test func openingKeepsTheFallbackUntilThePanelCanRender() {
        let screens = Screens()
        screens.current = DesktopScreens(panel: nil, active: [])
        let desktop = ClosedLidDesktop(hardware: screens, recoveryFile: file)
        desktop.update(interactive: true, lidClosed: true, now: 0)
        desktop.update(interactive: true, lidClosed: true, now: 1)
        desktop.update(interactive: true, lidClosed: false, now: 2)
        #expect(screens.wakes == 2 && screens.removed == 0)
        screens.current.panel = 1
        screens.current.panelMirrors = 42
        desktop.update(interactive: true, lidClosed: false, now: 3)
        #expect(screens.removed == 1)
    }

    @Test func latestLidEventWinsUntilTheRegistryCatchesUpOrTimesOut() {
        var lid = LidState()
        let observations = [
            lid.resolve(registry: false, event: true, now: 0),
            lid.resolve(registry: false, event: nil, now: 0.1),
            lid.resolve(registry: true, event: false, now: 0.2),
            lid.resolve(registry: true, event: nil, now: 0.3),
            lid.resolve(registry: true, event: nil, now: 1.5),
        ]
        #expect(observations == [true, true, false, false, true])
    }

    @Test func fallbackFailureIsReportedWithoutCreatingAScreenLoop() {
        let screens = Screens()
        screens.current = DesktopScreens(panel: nil, active: [])
        screens.virtualFails = true
        let desktop = ClosedLidDesktop(hardware: screens, recoveryFile: file)
        for now in [0.0, 2, 3, 4] { desktop.update(interactive: true, lidClosed: true, now: now) }
        #expect(desktop.error != nil && screens.created == 1)
        desktop.update(interactive: true, lidClosed: false, now: 5)
        #expect(desktop.error == nil && screens.removed == 0)
        desktop.update(interactive: false, lidClosed: true, now: 40)
        #expect(screens.created == 1)
    }
}
