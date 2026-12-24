import CoreGraphics
import Foundation
import IOKit.pwr_mgt
#if SWIFT_PACKAGE
import DisplaySupport
#endif

@MainActor final class MacDisplays: DesktopHardware {
    private var virtual: AWVirtualDisplay?
    private var size = (width: UInt32(1440), height: UInt32(900))
    private var activity = IOPMAssertionID(kIOPMNullAssertionID)

    func screens() -> DesktopScreens? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return nil }
        let online = ids.prefix(Int(count))
        let panel = online.first { CGDisplayIsBuiltin($0) == 1 }
        if let panel, let mode = CGDisplayCopyDisplayMode(panel),
           (1...4096).contains(mode.width), (1...2560).contains(mode.height) {
            size = (UInt32(mode.width), UInt32(mode.height))
        }
        let active = online.filter {
            CGDisplayIsActive($0) != 0 && CGDisplayIsAsleep($0) == 0 && CGDisplayPixelsWide($0) > 0
        }
        let mirror = panel.flatMap { CGDisplayIsAsleep($0) == 0 ? CGDisplayMirrorsDisplay($0) : nil }
        return DesktopScreens(panel: panel, active: Set(active), panelMirrors: mirror)
    }

    private static let services = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
                                         RTLD_LAZY | RTLD_LOCAL)
    private typealias Read = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias Write = @convention(c) (CGDirectDisplayID, Float) -> Int32

    func brightness(_ panel: CGDirectDisplayID) -> Float? {
        guard CGDisplayIsBuiltin(panel) == 1, let services = Self.services,
              let read = dlsym(services, "DisplayServicesGetBrightness") else { return nil }
        var level: Float = 0
        guard unsafeBitCast(read, to: Read.self)(panel, &level) == 0 else { return nil }
        return level
    }

    func setBrightness(_ value: Float, on panel: CGDirectDisplayID) -> Bool {
        guard CGDisplayIsBuiltin(panel) == 1, let services = Self.services,
              let write = dlsym(services, "DisplayServicesSetBrightness") else { return false }
        return unsafeBitCast(write, to: Write.self)(panel, value) == 0
    }

    func wakeDisplay() -> Bool {
        IOPMAssertionDeclareUserActivity("Awake: restore desktop" as CFString, kIOPMUserActiveLocal, &activity) == kIOReturnSuccess
    }

    func endWake() {
        guard activity != kIOPMNullAssertionID else { return }
        IOPMAssertionRelease(activity)
        activity = IOPMAssertionID(kIOPMNullAssertionID)
    }

    func makeVirtualDisplay() -> CGDirectDisplayID? {
        virtual = AWVirtualDisplay(width: size.width, height: size.height)
        return virtual?.displayID
    }

    func removeVirtualDisplay() {
        virtual = nil
    }
}
