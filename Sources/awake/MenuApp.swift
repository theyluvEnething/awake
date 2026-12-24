import AppKit
import IOKit
import IOKit.ps
import ServiceManagement
import SwiftUI

/// kIOPMMessageClamshellStateChange, a C macro Swift can't import.
private let clamshellStateChange: UInt32 = 0xE003_4100

/// The menu bar app: `awake` without arguments, as launchd starts it from Awake.app. It sits idle
/// and wakes for state changes, wake, lid, charger and thermal events, plus a loose 30-second reconcile.
@MainActor
final class MenuApp: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    static let showSettings = Notification.Name(Identity.app + ".show-settings")

    private var item: NSStatusItem!
    private let model = AwakeModel(snapshot: Snapshot.take())
    private let display = DisplaySleep()
    private let desktop = ClosedLidDesktop(hardware: MacDisplays(), recoveryFile: Store.dir.appending(path: "brightness"))
    private let updates = UpdateController()
    private var window: NSWindow?
    private var activityWindow: NSWindow?
    private let paths = SetupPaths(app: Bundle.main.bundleURL, home: FileManager.default.homeDirectoryForCurrentUser)
    private var setupModel: SetupModel?
    private var setupTimer: Timer?
    private var reconcileTask: Task<Void, Never>?
    /// When the activity history in `model.samples` was written.
    private var historyStamp: Double?
    /// Only visible windows need history and agent details.
    private var wantsHistory: Bool { window != nil || activityWindow != nil }
    private struct Shown: Equatable { var mode: Mode, warning: Bool, display: Bool }
    private var shown: Shown?
    /// Covered checks in a row per agent app; see `CoveredApps`.
    private var coveredCounts: [pid_t: Int] = [:]
    private var visibilityTimer: Timer?
    private var reconcilePending = false
    private var retryHelperPending = false
    private var uninstalling = false
    private var stateWatch: DispatchSourceFileSystemObject?
    private var refreshTimer: Timer?
    private var quickDeadline: Timer?
    private var agentTimer: Timer?
    private var refreshPending = false
    private var disagreeSince: Double?
    private var lidPort: IONotificationPortRef?
    private var lid = LidState()
    private var lidNotifier: io_object_t = 0
    private var powerSource: CFRunLoopSource?

    static func start() -> Never {
        // A newly registered menu agent must leave an existing instance alone. A hand-opened app
        // asks that instance to show setup or Settings, as Finder and Spotlight do.
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Identity.app)
            .filter { $0.processIdentifier != getpid() }
        if !others.isEmpty {
            if ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] != Identity.menu {
                DistributedNotificationCenter.default().postNotificationName(showSettings, object: nil, userInfo: nil,
                                                                             deliverImmediately: true)
            }
            exit(0)
        }
        let app = NSApplication.shared
        let delegate = MenuApp()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
        exit(0)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if paths.atRequiredLocation {
            Store.setMenuQuit(false)
            Store.removeRetiredDisplayPreference()
            Store.clearRelease()
        }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        if paths.atRequiredLocation { watchState() }
        watchSystem()
        // Also reconciles, so a hold ends on time even while launchd holds back the 30-second check.
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh()
                self?.reconcileInBackground()
                self?.hideCoveredAgents()
            }
        }
        refreshTimer?.tolerance = 10
        agentTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                if T3Monitor.server() != nil || WorkMonitor.process() != nil {
                    self?.reconcileInBackground()
                }
            }
        }
        agentTimer?.tolerance = 1
        refresh()
        reconcileInBackground()
        if paths.atRequiredLocation { updates.start() }
        // launchd starts the menu at login without a window; opening the app by hand shows its settings.
        if ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] != Identity.menu {
            openSettings()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        openSettings()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        if paths.atRequiredLocation { desktop.update(interactive: false, lidClosed: false) }
        display.end()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !uninstalling else { return .terminateNow }
        let restartingForUpdate = updates.restartRequested
        let quitting = paths.atRequiredLocation && !restartingForUpdate
        if quitting { Store.setMenuQuit(true) }
        endDisplay(restartingForUpdate ? "restarting to update" : "Awake quit")
        if quitting {
            _ = Store.withLock(timeout: 2) { Reconcile.run(locked: true) }
        }
        return .terminateNow
    }

    // MARK: Menu

    /// Every item has an icon, as in macOS's own menus: Settings and Quit use the
    /// symbols of the Apple and app menus.
    func menuNeedsUpdate(_ menu: NSMenu) {
        let s = refresh()
        menu.removeAllItems()

        let header = NSMenuItem()
        let details = NSHostingView(rootView: MenuStatus(mode: s.decision.mode, text: summary(s),
                                                        paused: s.decision.pause != nil || warning(s) != nil))
        details.setFrameSize(details.fittingSize)
        header.view = details
        menu.addItem(header)
        menu.addItem(.separator())

        guard paths.atRequiredLocation else {
            menu.addItem(menuItem("Finish Setup…", "wrench.and.screwdriver", #selector(openSetup)))
            menu.addItem(menuItem("Quit Awake", "xmark.rectangle", #selector(quit)))
            return
        }
        guard !uninstalling else { return }

        if !Setup.snapshot(paths: paths).complete {
            menu.addItem(menuItem("Finish Setup…", "wrench.and.screwdriver", #selector(openSetup)))
        }
        menuItems(s.decision).forEach(menu.addItem)
    }

    func menuItems(_ decision: Decision) -> [NSMenuItem] {
        var items = Mode.allCases.map { mode in
            let symbol = switch mode {
            case .off: "moon"
            case .auto: "terminal"
            case .on: "infinity"
            }
            let item = menuItem(Format.mode(mode), symbol, #selector(selectMode(_:)))
            item.representedObject = mode.rawValue
            item.state = decision.mode == mode ? .on : .off
            return item
        }
        let display = menuItem("Keep display on", "display", #selector(toggleKeepDisplayOn))
        display.state = decision.keepDisplayOn ? .on : .off
        display.subtitle = decision.interactive ? "Also when the Mac is idle with the lid open" : decision.displayPause.map(Format.paused)
        items += [.separator(), display]

        if let end = decision.quickTimer?.until {
            let extend = menuItem("Add 15 minutes", "plus.circle", #selector(extendTimer))
            if decision.mode == .on || decision.pause != nil { extend.subtitle = "Timer ends at " + Format.clock(end) }
            items += [extend, menuItem("End timer", "stop.circle", #selector(cancelTimer))]
        } else if decision.mode != .on {
            let timer = NSMenuItem(title: "Keep awake for", action: nil, keyEquivalent: "")
            timer.image = NSImage(systemSymbolName: "timer", accessibilityDescription: nil)
            let choices = NSMenu()
            for minutes in QuickTimer.presets {
                let choice = menuItem(Format.duration(minutes), "clock", #selector(startTimer(_:)))
                choice.tag = minutes
                choices.addItem(choice)
            }
            timer.submenu = choices
            items.append(timer)
        }

        let activity = menuItem("Activity…", "chart.xyaxis.line", #selector(openActivity))
        activity.keyEquivalent = "l"
        let settings = menuItem("Settings…", "gear", #selector(openSettings))
        settings.keyEquivalent = ","
        let quit = menuItem("Quit Awake", "xmark.rectangle", #selector(quit))
        quit.keyEquivalent = "q"
        return items + [.separator(), activity, settings, .separator(), quit]
    }

    private func menuItem(_ title: String, _ symbol: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        return item
    }

    @objc private func selectMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = Mode(rawValue: raw) else { return }
        setMode(mode)
    }

    @objc private func toggleKeepDisplayOn() { setKeepDisplayOn(!Store.keepDisplayOn()) }
    @objc private func startTimer(_ sender: NSMenuItem) { changeTimer(.start(sender.tag)) }
    @objc private func extendTimer() { changeTimer(.extend) }
    @objc private func cancelTimer() { changeTimer(.cancel) }

    private func setMode(_ mode: Mode) { change { Store.setMode(mode) } }

    private func changeTimer(_ action: QuickTimer.Action) {
        change {
            let name = QuickTimer.name
            if let timer = action.applying(to: Store.lease(name), now: Date().timeIntervalSince1970) {
                Store.setLease(name, timer)
            } else {
                Store.removeLease(name)
            }
        }
    }

    func setKeepDisplayOn(_ on: Bool) {
        guard !uninstalling && paths.atRequiredLocation else { return }
        Store.setKeepDisplayOn(on)
        refresh()
        reconcileInBackground()
    }

    @objc func openSettings() {
        guard !uninstalling else { return }
        guard Setup.snapshot(paths: paths).complete else {
            openSetup()
            return
        }
        if setupModel != nil { window?.close() }
        if window == nil {
            let view = SettingsView(model: model, updates: updates, setMode: { [weak self] in self?.setMode($0) },
                                    changeTimer: { [weak self] in self?.changeTimer($0) },
                                    setKeepDisplayOn: { [weak self] in self?.setKeepDisplayOn($0) },
                                    setHideCovered: { [weak self] in self?.setHideCovered($0) },
                                    openActivity: { [weak self] in self?.openActivity() },
                                    uninstall: { [weak self] in self?.uninstall() })
            window = makeWindow(view)
        }
        model.snapshot = refresh()
        present(window)
        reconcileInBackground() // also loads the activity history the window shows
    }

    func setHideCovered(_ on: Bool) {
        Store.setHideCoveredAgents(on)
        model.hideCovered = on
        coveredCounts = [:]
    }

    /// Hides Claude and T3 Code once they have been fully covered for two checks in a row; see `CoveredApps`.
    private func hideCoveredAgents() {
        guard model.hideCovered, !uninstalling else { return }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let agents = NSWorkspace.shared.runningApplications.filter {
            CoveredApps.bundles.contains($0.bundleIdentifier ?? "") && !$0.isHidden && $0.processIdentifier != front
        }
        let windows = agents.isEmpty ? [] : CoveredApps.windows()
        let covered = Set(agents.map(\.processIdentifier).filter { CoveredApps.covered($0, in: windows) })
        let step = CoveredApps.step(covered: covered, previous: coveredCounts)
        coveredCounts = step.counts
        // On macOS 27 hide() returns false although the app hides, so its result says nothing.
        for app in agents where step.hide.contains(app.processIdentifier) {
            _ = app.hide()
            log("hid " + (app.localizedName ?? "an agent app") + ", covered by other windows")
        }
    }

    /// Pauses window updates while no Awake window can be seen, and catches up when one can again.
    /// Runs every 2 seconds while a window is open, for about 0.1 ms.
    private func updateVisibility() {
        let open = [window, activityWindow].compactMap { $0 }.filter { $0.isVisible && !$0.isMiniaturized }
        if [window, activityWindow].allSatisfy({ $0 == nil }) {
            visibilityTimer?.invalidate()
            visibilityTimer = nil
        }
        let visible = !open.isEmpty && CoveredApps.anyVisible(Set(open.map(\.windowNumber)), in: CoveredApps.windows())
        guard visible != model.visible else { return }
        model.visible = visible
        if visible {
            model.snapshot = refresh()
            reconcileInBackground()
        }
    }

    /// The menu runs while another app is active, and macOS may turn down Awake's request to become
    /// active. The window then opened behind that app's windows, which looked as if nothing happened.
    /// Ordering it front regardless puts it on top either way; a click on it activates Awake.
    private func present(_ window: NSWindow?) {
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
        // On top now; the check below corrects this once another window covers it.
        model.visible = true
        if visibilityTimer == nil {
            visibilityTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateVisibility() }
            }
            visibilityTimer?.tolerance = 0.5
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if closing === activityWindow {
            activityWindow = nil
        } else if closing === window {
            setupTimer?.invalidate()
            setupTimer = nil
            setupModel = nil
            window = nil
        }
        updateVisibility()
        // Without a window nothing shows the history; the next window loads it again.
        if !wantsHistory {
            model.samples = []
            historyStamp = nil
        }
    }

    @objc private func openActivity() {
        guard !uninstalling, paths.atRequiredLocation else { return }
        if activityWindow == nil {
            activityWindow = makeWindow(ScrollView {
                ActivityView(model: model, expanded: true).padding(24)
            }.frame(minWidth: 660, minHeight: 600).background(Color(nsColor: Palette.canvas)),
                title: "Awake Activity", resizable: true)
            activityWindow?.setContentSize(NSSize(width: 880, height: 780))
            activityWindow?.minSize = NSSize(width: 700, height: 640)
            activityWindow?.center()
        }
        model.snapshot = refresh()
        present(activityWindow)
        reconcileInBackground()
    }

    private func makeWindow<Content: View>(_ view: Content, title: String = "Awake", resizable: Bool = false) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = title
        window.styleMask = [.titled, .closable]
        if resizable { window.styleMask.formUnion([.resizable, .miniaturizable]) }
        // The title bar shows the canvas, so the window is one surface as in AdBlock.
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Palette.canvas
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        return window
    }

    // MARK: Setup

    @objc private func openSetup() {
        guard !uninstalling else { return }
        if setupModel == nil {
            window?.close()
            let setup = SetupModel(snapshot: Setup.snapshot(paths: paths))
            setupModel = setup
            let view = SetupView(model: setup, install: { [weak self] in self?.installSetup() },
                                 openSystemSettings: { SMAppService.openSystemSettingsLoginItems() },
                                 copyHooks: { [weak self] in self?.copyClaudeHooks() },
                                 showInFinder: { [weak self] in
                                     guard let self else { return }
                                     NSWorkspace.shared.activateFileViewerSelecting([self.paths.app])
                                 }, quit: { NSApp.terminate(nil) },
                                 done: { [weak self] in self?.openSettings() })
            window = makeWindow(view)
            if paths.atRequiredLocation {
                setupTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshSetup() }
                }
            }
        }
        refreshSetup()
        present(window)
    }

    private func installSetup() {
        guard !uninstalling, paths.atRequiredLocation, let setup = setupModel, !setup.installing else { return }
        setup.installing = true
        setup.serviceErrors = [:]
        setup.codexError = nil
        Task { [weak self] in
            await Task.yield()
            guard let self else { return }
            for part in SetupService.allCases {
                do { try Setup.register(part, app: paths.app) }
                catch { setup.serviceErrors[part] = error.localizedDescription }
                refreshSetup()
            }
            do { try SetupHooks.updateCodex(at: paths.codexHooks, binary: SetupPaths.binary, install: true) }
            catch { setup.codexError = error.localizedDescription }
            setup.installing = false
            refreshSetup()
        }
    }

    private func refreshSetup() {
        guard !uninstalling, let setup = setupModel else { return }
        let wasEnabled = setup.snapshot.helper == .enabled
        setup.snapshot = Setup.snapshot(paths: paths)
        if !wasEnabled && setup.snapshot.helper == .enabled {
            reconcileInBackground(retryFailures: true)
        }
    }

    private func copyClaudeHooks() {
        guard let setup = setupModel else { return }
        do {
            let json = try SetupHooks.claudeJSON(binary: SetupPaths.binary)
            NSPasteboard.general.clearContents()
            setup.copied = NSPasteboard.general.setString(json, forType: .string)
            setup.copyError = setup.copied ? nil : "Couldn't copy the hooks. Try again."
        } catch {
            setup.copyError = error.localizedDescription
        }
    }

    // MARK: Uninstall

    @objc private func uninstall() {
        guard !uninstalling, paths.atRequiredLocation, setupModel?.installing != true else { return }
        guard !updates.updateInProgress else {
            showProblem("Finish the update before uninstalling", "Wait for the update to finish, then restart to apply it before choosing Uninstall Awake again.")
            return
        }
        updates.suspended = true
        defer { if !uninstalling { updates.suspended = false } }
        let confirm = NSAlert()
        confirm.messageText = "Uninstall Awake?"
        confirm.informativeText = Format.uninstallDescription
        confirm.alertStyle = .warning
        confirm.addButton(withTitle: "Uninstall")
        confirm.addButton(withTitle: "Cancel")
        guard runAlert(confirm) == .alertFirstButtonReturn else { return }
        guard FileManager.default.isDeletableFile(atPath: paths.app.path) else {
            showProblem("Awake can't move itself to the Trash", "Check the app's permissions in Finder, then try again.")
            return
        }
        uninstalling = true
        Store.setKeepDisplayOn(false)
        desktop.update(interactive: false, lidClosed: false)
        display.update(false)
        window?.close()
        activityWindow?.close()
        stateWatch?.cancel()
        stateWatch = nil
        Task { await performUninstall() }
    }

    private func performUninstall() async {
        await reconcileTask?.value
        let savedEnergy = Store.savedEnergy()
        let status = Store.withLock {
            Store.setMode(.off)
            Store.leases().forEach { Store.removeLease($0.name) }
            Store.queuedEvents().forEach { Store.removeEvent($0.file) }
            Store.release(until: Date().timeIntervalSince1970 + 120)
            Store.clearFailures()
            return Reconcile.run(locked: true, sleepAfterRelease: false)
        } ?? nil
        if status == nil || status?.flag == true || status?.error != nil || Store.savedEnergy() != nil || desktop.error != nil {
            let alert = NSAlert()
            alert.messageText = "Power settings could not be restored"
            alert.informativeText = [status?.error, desktop.error, Format.uninstallRecovery(savedEnergy: savedEnergy)]
                .compactMap { $0 }.joined(separator: "\n\n")
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Cancel Uninstall")
            alert.addButton(withTitle: "Uninstall Anyway")
            guard runAlert(alert) == .alertSecondButtonReturn else {
                resumeAfterUninstall()
                return
            }
        }
        do {
            try await Setup.unregisterBackground(.reconcile, app: paths.app)
            try await Setup.unregisterBackground(.helper, app: paths.app)
            try SetupHooks.updateCodex(at: paths.codexHooks, binary: SetupPaths.binary, install: false)
        } catch {
            showProblem("Uninstall stopped", error.localizedDescription + "\n\nFix this, then choose Uninstall Awake again.")
            resumeAfterUninstall()
            return
        }

        // Restore power while the helper lives, stop writers, then remove files. The menu is last:
        // unregistering our own launchd job sends SIGTERM, so ignore it for the remaining steps.
        let previous = signal(SIGTERM, SIG_IGN)
        do {
            try Setup.unregisterMenu(app: paths.app)
        } catch {
            signal(SIGTERM, previous)
            showProblem("The menu login item could not be removed", error.localizedDescription)
            resumeAfterUninstall()
            return
        }
        // Claude Code hooks call the app until it's in the Trash and would recreate its state, so
        // the state goes after the app.
        do { try Setup.trashApp(at: paths.app) }
        catch { NSWorkspace.shared.activateFileViewerSelecting([paths.app]) }
        try? Setup.removeUserFiles(paths: paths)
        NSApp.terminate(nil)
    }

    private func resumeAfterUninstall() {
        uninstalling = false
        updates.suspended = false
        watchState()
        refresh()
        openSettings()
    }

    private func showProblem(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        runAlert(alert)
    }

    /// The menu runs while another app is active, so an alert would open behind its windows; see `present`.
    @discardableResult
    private func runAlert(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate()
        alert.layout()
        alert.window.center()
        alert.window.orderFrontRegardless()
        return alert.runModal()
    }

    /// Quit ends the lid and display holds before the menu exits.
    @objc private func quit() {
        guard !uninstalling else { return }
        NSApp.terminate(nil)
    }

    private func change(_ edit: () -> Void) {
        guard !uninstalling && paths.atRequiredLocation else { return }
        _ = Store.withLock(timeout: 2) {
            edit()
            return Reconcile.run(locked: true)
        }
        refresh()
    }

    // MARK: State

    /// Updates the display hold, icon and tooltip, and the windows' model while one can be seen.
    @discardableResult
    private func refresh(lidClosed: Bool? = nil) -> Snapshot {
        let root = System.rootDomain()
        let closed = lid.resolve(registry: root.lidClosed, event: lidClosed, now: ProcessInfo.processInfo.systemUptime)
        let s = Snapshot.take(root: (root.sleepDisabled, closed))
        if model.visible { model.snapshot = s }
        updateDisplay(s)
        scheduleDeadline(s.decision.quickTimer?.until)
        let warning = warning(s)
        // Setting the image redraws the system menu bar, so only on a change.
        let glyph = Shown(mode: s.decision.mode, warning: warning != nil, display: display.active)
        if glyph != shown {
            item.button?.image = Glyph.status(mode: glyph.mode, warning: glyph.warning, display: glyph.display)
            shown = glyph
        }
        let tip = "Awake: " + (warning ?? summary(s))
        if item.button?.toolTip != tip { item.button?.toolTip = tip }
        return s
    }

    private func scheduleDeadline(_ end: Double?) {
        let date = end.map(Date.init(timeIntervalSince1970:))
        guard quickDeadline?.fireDate != date else { return }
        quickDeadline?.invalidate()
        quickDeadline = nil
        guard let date else { return }
        let timer = Timer(fire: date, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcileInBackground() }
        }
        RunLoop.main.add(timer, forMode: .common)
        quickDeadline = timer
    }

    private func updateDisplay(_ s: Snapshot) {
        let was = display.active
        display.update(paths.atRequiredLocation && !uninstalling && s.decision.displayAwake)
        if paths.atRequiredLocation && !uninstalling && !display.ended {
            let recheck = desktop.update(interactive: s.decision.interactive && s.flag, lidClosed: s.lidClosed)
            if recheck { recheckDesktop() }
        }
        let error = display.error ?? desktop.error
        // Every assignment redraws the windows, so only on a change.
        if model.displayAwake != display.active { model.displayAwake = display.active }
        if model.displayError != error {
            model.displayError = error
            if let error { log("display: " + error) }
        }
        if display.active != was { logDisplay(s) }
    }

    private func recheckDesktop() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.refresh()
        }
    }

    /// One log line when the display hold starts or ends, so a drained battery can be traced to it.
    private func logDisplay(_ s: Snapshot) {
        let d = s.decision
        let reason = d.released ? "logging out" : d.displayPause.map(Format.pause) ?? "display request ended"
        let source = d.interactive ? Format.mode(d.mode) : "Keep display on"
        log((display.active ? "display sleep off  " + source : "display sleep on   " + reason)
            + (s.inputs.battery.map { "  (" + Format.battery($0) + ")" } ?? ""))
    }

    private func log(_ line: String) {
        // Off the main thread: the lock can be busy while a reconcile waits for the helper.
        Task.detached(priority: .utility) { _ = Store.withLock { Store.log(line) } }
    }

    /// Quit and logout end the hold without a refresh; log it before the process goes.
    private func endDisplay(_ reason: String) {
        if paths.atRequiredLocation { desktop.update(interactive: false, lidClosed: false) }
        if display.active, !uninstalling { _ = Store.withLock(timeout: 0.5) { Store.log("display sleep on   " + reason) } }
        display.end()
    }

    private func summary(_ s: Snapshot) -> String {
        if let warning = warning(s) { return warning }
        let lid = Format.lidStatus(s)
        if display.active && !s.flag && s.decision.mode == .off && s.decision.pause == nil { return "Display stays on" }
        return display.active ? lid + " · Display on" : lid
    }

    /// The helper is unavailable, or the flag has differed from awake's decision for a few seconds.
    private func warning(_ s: Snapshot) -> String? {
        if let error = s.status?.error { return Format.capitalized(error) }
        if let error = display.error ?? desktop.error { return Format.capitalized(error) }
        guard let status = s.status, status.awake != s.flag else {
            disagreeSince = nil
            return nil
        }
        guard let since = disagreeSince else {
            disagreeSince = s.inputs.now
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                MainActor.assumeIsolated { _ = self?.refresh() }
            }
            return nil
        }
        guard s.inputs.now - since >= 2 else { return nil }
        return Format.capitalized(Format.changedOutside(flag: s.flag))
    }

    private func reconcileInBackground(retryFailures: Bool = false) {
        guard !uninstalling && paths.atRequiredLocation else { return }
        guard reconcileTask == nil else {
            reconcilePending = true
            retryHelperPending = retryHelperPending || retryFailures
            return
        }
        // A covered window catches up in updateVisibility once it can be seen again.
        let historyStamp = self.historyStamp, wantsHistory = self.wantsHistory && model.visible
        reconcileTask = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                let status: Status?
                if retryFailures {
                    status = Store.withLock { Store.clearFailures(); return Reconcile.run(locked: true) } ?? nil
                } else {
                    status = Reconcile.run()
                }
                return (status, wantsHistory ? ActivityHistory.loadIfChanged(since: historyStamp) : nil,
                        wantsHistory ? T3Monitor.read() : nil, wantsHistory ? WorkMonitor.read() : nil)
            }.value
            guard let self else { return }
            reconcileTask = nil
            setupModel?.powerError = result.0?.error
            if let history = result.1 {
                self.historyStamp = history.stamp
                model.samples = history.samples
            }
            if let t3 = result.2, t3 != model.t3 { model.t3 = t3 }
            if let work = result.3, work != model.work { model.work = work }
            refresh()
            if reconcilePending {
                let retry = retryHelperPending
                reconcilePending = false
                retryHelperPending = false
                reconcileInBackground(retryFailures: retry)
            }
        }
    }

    // MARK: Watching

    private func watchState() {
        try? FileManager.default.createDirectory(at: Store.dir, withIntermediateDirectories: true)
        let fd = open(Store.dir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename],
                                                               queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        stateWatch = source
    }

    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            MainActor.assumeIsolated {
                self?.refreshPending = false
                self?.refresh()
            }
        }
    }

    private func powerChanged() {
        // Release the menu's own assertions without waiting for the helper or the state lock.
        let s = refresh()
        // Time-remaining estimates change often. Only rescan agents and write state for a
        // changed guard, a flag mismatch or a check already applying an older reading.
        if s.decision.guards != s.inputs.guards || s.decision.awake != s.flag || reconcileTask != nil {
            reconcileInBackground()
        }
    }

    private func watchSystem() {
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleRefresh()
                self?.reconcileInBackground()
            }
        }
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
        workspace.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.loggingOut() }
        }
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.powerChanged() }
        }
        DistributedNotificationCenter.default().addObserver(forName: Self.showSettings, object: nil,
                                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.openSettings() }
        }

        let context = Unmanaged.passUnretained(self).toOpaque()
        // The event can arrive before the registry and WindowServer reflect the new lid state.
        if let port = IONotificationPortCreate(kIOMainPortDefault) {
            IONotificationPortSetDispatchQueue(port, .main)
            let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("IOPMrootDomain"))
            IOServiceAddInterestNotification(port, root, kIOGeneralInterest, { context, _, message, argument in
                guard message == clamshellStateChange, let context else { return }
                let app = Unmanaged<MenuApp>.fromOpaque(context).takeUnretainedValue()
                MainActor.assumeIsolated {
                    let closed = UInt(bitPattern: argument) & UInt(kClamshellStateBit) != 0
                    app.refresh(lidClosed: closed)
                    app.recheckDesktop()
                    app.reconcileInBackground()
                }
            }, context, &lidNotifier)
            IOObjectRelease(root)
            lidPort = port
        }
        // Charge can cross a limit without switching between battery and AC.
        if let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let app = Unmanaged<MenuApp>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { app.powerChanged() }
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            powerSource = source
        }
    }

    /// Logout, restart or shutdown ends the lid and display holds.
    private func loggingOut() {
        endDisplay("logging out")
        guard !uninstalling && paths.atRequiredLocation else { return }
        _ = Store.withLock(timeout: 2) {
            Store.release(until: Date().timeIntervalSince1970 + 120)
            return Reconcile.run(locked: true, sleepAfterRelease: false)
        }
    }
}

private struct MenuStatus: View {
    let mode: Mode
    let text: String
    let paused: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: Glyph.menu(mode: mode))
                .foregroundStyle(paused ? Color.orange : Color.accentColor)
                .frame(width: 32, height: 32)
                .background((paused ? Color.orange : Color.accentColor).opacity(0.14), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text("Keep Mac awake").font(.system(size: 13, weight: .semibold))
                Text(text).font(.system(size: 12)).foregroundStyle(.secondary)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(width: 234, alignment: .leading)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }
}

/// The selected mode: outline for Off, filled for While agents work, steaming for Always.
/// Actual sleep state remains in the tooltip; helper and power-setting problems add a warning badge,
/// and a dot at the top left shows that Keep display on holds the display, in any mode.
@MainActor
enum Glyph {
    static func status(mode: Mode, warning: Bool, display: Bool = false) -> NSImage {
        let base = cup(mode: mode, size: 15)
        guard warning || display else { return base }
        let badge = symbol("exclamationmark.circle.fill", size: 8)
        let image = NSImage(size: base.size, flipped: false) { rect in
            base.draw(in: rect)
            if display {
                let dot = NSRect(x: rect.minX + 0.5, y: rect.maxY - 5, width: 4.5, height: 4.5)
                NSGraphicsContext.current?.compositingOperation = .destinationOut
                NSBezierPath(ovalIn: dot.insetBy(dx: -1.5, dy: -1.5)).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                NSColor.black.setFill()
                NSBezierPath(ovalIn: dot).fill()
            }
            if warning {
                let b = NSRect(x: rect.maxX - badge.size.width, y: rect.maxY - badge.size.height,
                               width: badge.size.width, height: badge.size.height)
                NSGraphicsContext.current?.compositingOperation = .destinationOut
                NSBezierPath(ovalIn: b.insetBy(dx: -1.5, dy: -1.5)).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                badge.draw(in: b)
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    static func menu(mode: Mode) -> NSImage {
        cup(mode: mode, size: 13)
    }

    private static func cup(mode: Mode, size: CGFloat) -> NSImage {
        let base = symbol(mode == .off ? "cup.and.saucer" : "cup.and.saucer.fill", size: size)
        let scale = size / 15
        // Reserve the same space in every mode so the cup does not move when steam appears.
        let image = NSImage(size: NSSize(width: base.size.width, height: base.size.height + 4 * scale), flipped: false) { _ in
            base.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
            if mode == .on {
                NSColor.black.setStroke()
                for position in [0.30, 0.46, 0.62] {
                    let x = base.size.width * position
                    let y = base.size.height - 0.5 * scale
                    let steam = NSBezierPath()
                    steam.lineWidth = scale
                    steam.lineCapStyle = .round
                    steam.move(to: NSPoint(x: x, y: y))
                    steam.curve(to: NSPoint(x: x, y: y + 3.5 * scale),
                                controlPoint1: NSPoint(x: x - scale, y: y + scale),
                                controlPoint2: NSPoint(x: x + scale, y: y + 2.5 * scale))
                    steam.stroke()
                }
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func symbol(_ name: String, size: CGFloat) -> NSImage {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Awake")?
            .withSymbolConfiguration(.init(pointSize: size, weight: .regular)) ?? NSImage()
        image.isTemplate = true
        return image
    }
}
