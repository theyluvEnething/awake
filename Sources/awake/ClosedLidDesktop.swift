import CoreGraphics
import Foundation

struct DesktopScreens {
    var panel: CGDirectDisplayID?
    var active: Set<CGDirectDisplayID>
    var panelMirrors: CGDirectDisplayID?
}

/// Clamshell notifications can precede the matching I/O Registry update.
struct LidState {
    private var pending: (closed: Bool, until: TimeInterval)?

    mutating func resolve(registry: Bool, event: Bool?, now: TimeInterval) -> Bool {
        if let event { pending = (event, now + 1) }
        if let pending, now < pending.until, registry != pending.closed { return pending.closed }
        pending = nil
        return registry
    }
}

@MainActor protocol DesktopHardware: AnyObject {
    func screens() -> DesktopScreens?
    func brightness(_ panel: CGDirectDisplayID) -> Float?
    func setBrightness(_ value: Float, on panel: CGDirectDisplayID) -> Bool
    func wakeDisplay() -> Bool
    func endWake()
    func makeVirtualDisplay() -> CGDirectDisplayID?
    func removeVirtualDisplay()
}

@MainActor final class ClosedLidDesktop {
    private let hardware: any DesktopHardware
    private let recoveryFile: URL
    private var original: Float?
    private var wasClosed = false
    private var replacementSince: TimeInterval?
    private var virtual: CGDirectDisplayID?
    private var wakeTime: TimeInterval?
    private var lastAttempt: TimeInterval?
    private(set) var error: String?

    init(hardware: any DesktopHardware, recoveryFile: URL) {
        self.hardware = hardware
        self.recoveryFile = recoveryFile
        if let data = try? Data(contentsOf: recoveryFile),
           let level = try? JSONDecoder().decode(Float.self, from: data), level > 0, level <= 1 {
            original = level
        }
    }

    /// True asks the menu to recheck the *current* lid and hold after WindowServer settles.
    @discardableResult
    func update(interactive: Bool, lidClosed: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        let closed = interactive && lidClosed
        let opening = wasClosed && !lidClosed
        wasClosed = closed
        error = nil
        if !interactive {
            releaseFallback()
            lastAttempt = nil
        }
        if opening { wakeTime = nil }
        guard interactive || original != nil else { return false }
        guard let screens = hardware.screens() else {
            error = "couldn’t check the available displays"
            return false
        }
        if let panel = screens.panel, closed || original != nil {
            adjustBacklight(panel, dim: closed)
        } else if original != nil && !closed {
            error = "waiting for the built-in display to restore brightness"
        }
        guard interactive else { return false }
        // A virtual screen can become the source of a mirror set on this Mac.
        let panelReady = !closed && virtual != nil && screens.panelMirrors == virtual
        if panelReady || screens.active.contains(where: { $0 != virtual }) {
            if virtual != nil && closed {
                guard let since = replacementSince else {
                    replacementSince = now
                    return true
                }
                if now - since < 0.75 { return false }
            }
            // A working open desktop ends this closure's retry window.
            if !closed { lastAttempt = nil }
            releaseFallback()
            return false
        }
        replacementSince = nil
        if closed, let virtual, screens.active.contains(virtual) {
            // The regular display assertion now keeps this desktop usable.
            hardware.endWake()
            return false
        }
        guard let wakeTime else {
            if !hardware.wakeDisplay() { error = "macOS couldn’t wake the display" }
            self.wakeTime = now
            return true
        }
        guard now - wakeTime >= 0.75 else { return false }
        if !closed {
            error = "waiting for the built-in display to wake"
            if now - wakeTime >= 5 { self.wakeTime = nil }
            return false
        }
        if let lastAttempt, now - lastAttempt < 30 {
            error = "no active desktop display. Open the lid or connect a monitor"
            return false
        }
        if virtual != nil { hardware.removeVirtualDisplay() }
        lastAttempt = now
        virtual = hardware.makeVirtualDisplay()
        if virtual == nil { error = "couldn’t start a virtual display. Open the lid or connect a monitor" }
        return virtual != nil
    }

    private func releaseFallback() {
        hardware.endWake()
        if virtual != nil { hardware.removeVirtualDisplay() }
        virtual = nil
        wakeTime = nil
        replacementSince = nil
    }

    private func adjustBacklight(_ panel: CGDirectDisplayID, dim: Bool) {
        guard let level = hardware.brightness(panel), (0...1).contains(level) else {
            error = "couldn’t read the built-in display brightness"
            return
        }
        if dim {
            guard level > 0 else { return }
            if original == nil {
                // A crash or update must not strand the next session at zero brightness.
                do {
                    try JSONEncoder().encode(level).write(to: recoveryFile, options: .atomic)
                    original = level
                } catch {
                    self.error = "couldn’t save the brightness, so the display was left unchanged"
                    return
                }
            }
            if !hardware.setBrightness(0, on: panel) { error = "couldn’t darken the built-in display" }
        } else if let original {
            // macOS or the user may have raised the brightness already.
            guard level > 0 || hardware.setBrightness(original, on: panel) else {
                error = "couldn’t restore the built-in display brightness"
                return
            }
            self.original = nil
            try? FileManager.default.removeItem(at: recoveryFile)
        }
    }
}
