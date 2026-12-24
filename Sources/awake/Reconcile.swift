import Foundation

/// Everything awake reads before deciding, gathered without changing anything.
struct Snapshot: Sendable {
    var inputs: Inputs
    var decision: Decision
    /// The kernel's SleepDisabled flag right now: on means lid sleep is off.
    var flag: Bool
    var lidClosed: Bool
    var status: Status?
    /// An outstanding Low Power override from an older version of Awake.
    var savedEnergy: Int?

    static func take(root: (sleepDisabled: Bool, lidClosed: Bool) = System.rootDomain()) -> Snapshot {
        let status = Store.status()
        let release = Store.release()
        let inputs = Inputs(now: Date().timeIntervalSince1970, boot: System.bootSession(), mode: Store.mode(),
                            leases: leaseEntries(), battery: System.battery(), thermal: System.thermal(),
                            guards: status?.guards ?? Guards(), releaseUntil: release?.until,
                            releaseBoot: release?.boot, quitBoot: Store.quitBoot(),
                            keepDisplayOn: Store.keepDisplayOn(), lidClosed: root.lidClosed)
        return Snapshot(inputs: inputs, decision: Policy.decide(inputs), flag: root.sleepDisabled,
                        lidClosed: inputs.lidClosed, status: status, savedEnergy: Store.savedEnergy())
    }

    private static func leaseEntries() -> [LeaseEntry] {
        Store.leases().compactMap { name, lease in
            guard let kind = LeaseKind(fileName: name) else { return nil }
            return LeaseEntry(name: name, kind: kind, lease: lease, pidAlive: alive(kind, lease))
        }
    }

    /// A pid can be reused, so check the process identity expected by the lease.
    static func alive(_ kind: LeaseKind, _ lease: Lease,
                      processInfo: (Int32) -> Proc.Info? = Proc.info,
                      workBundleIdentifier: (Int32) -> String? = WorkMonitor.runningBundleIdentifier) -> Bool {
        // Commands have no time limit. Without their owner they could keep the Mac awake forever.
        guard let pid = lease.pid, pid > 0 else { return kind != .run && lease.agent != "work" }
        guard let process = processInfo(pid) else { return false }
        switch kind {
        case .agent:
            if lease.agent == "t3" { return T3Monitor.server()?.pid == pid }
            if lease.agent == "work" {
                return process.started <= lease.started && workBundleIdentifier(pid) == WorkMonitor.bundleIdentifier
            }
            return process.name == lease.agent
        case .run: return abs(process.started - lease.started) < 2
        case .timer: return true
        }
    }
}

/// `awake reconcile`: decides from the current state and applies it. Idempotent, so hooks, the
/// menu, the command line and launchd's 30-second run can all call it.
enum Reconcile {
    @discardableResult
    static func run(locked: Bool = false, sleepAfterRelease: Bool = true) -> Status? {
        guard locked else {
            return Store.withLock { apply(sleepAfterRelease: sleepAfterRelease) }
        }
        return apply(sleepAfterRelease: sleepAfterRelease)
    }

    private static func apply(sleepAfterRelease: Bool) -> Status {
        LocalTurns.synchronize(now: Date().timeIntervalSince1970)
        // Hooks only queue their events, so every lease changes here, under the lock.
        for (file, event) in Store.queuedEvents() {
            let old = Store.lease(event.lease)
            let lease = Lease.applying(event, to: old)
            if lease != old { Store.setLease(event.lease, lease) }
            Store.removeEvent(file)
        }

        let s = Snapshot.take()
        let d = s.decision, now = s.inputs.now, previous = s.status
        var flag = s.flag
        var error: String? = nil
        var flagFailedAt: Double? = nil, energyFailedAt: Double? = nil
        var loggedAt = previous?.loggedAt
        var released = false
        var pendingSleep = previous?.pendingSleep
        if d.awake {
            pendingSleep = nil
        } else if !sleepAfterRelease && pendingSleep != nil {
            pendingSleep = false
        }
        // pmset can finish before powerd updates the kernel flag. Complete that release on a
        // later read, keeping uninstall/logout's suppression across retries too.
        if !flag, !d.awake, let intent = pendingSleep {
            if previous?.flag == true {
                Store.log("lid sleep on   \(reason(d, s, elsewhere: false))  (\(conditions(s)))")
            }
            released = intent
            pendingSleep = nil
        }
        // A helper that isn't set up fails the same way every time: retry once a minute, not on every hook.
        func waiting(_ failedAt: Double?) -> Bool { failedAt.map { now - $0 < 60 } ?? false }

        if d.awake != flag {
            if !d.awake && pendingSleep == nil { pendingSleep = sleepAfterRelease }
            // A lost reply can be followed by a late flag change. Never delay the opposite request.
            if previous?.awake == d.awake && waiting(previous?.flagFailedAt) {
                error = previous?.error
                flagFailedAt = previous?.flagFailedAt
            } else {
                if let problem = System.setSleepDisabled(d.awake) {
                    error = problem
                    flagFailedAt = now
                }
                let after = System.rootDomain().sleepDisabled
                if after != flag {
                    let elsewhere = previous.map { $0.flag != flag } ?? false
                    let state = Format.lidSleep(after).lowercased().padding(toLength: 3, withPad: " ", startingAt: 0)
                    Store.log("lid sleep \(state)  \(reason(d, s, elsewhere: elsewhere))  (\(conditions(s)))")
                    released = flag && !after && pendingSleep == true
                    if !after { pendingSleep = nil }
                    if after { loggedAt = now }
                    flag = after
                }
            }
        }

        // Only undo an older version's override if the user hasn't changed the mode since.
        if let saved = s.savedEnergy {
            if waiting(previous?.energyFailedAt) {
                error = error ?? previous?.error
                energyFailedAt = previous?.energyFailedAt
            } else if let current = System.batteryEnergyMode() {
                if current != Policy.lowPower {
                    Store.forgetEnergy()
                    Store.log("Kept \(Format.energyMode(current)), changed outside Awake")
                } else if let problem = System.setBatteryEnergyMode(saved) {
                    error = problem
                    energyFailedAt = now
                } else {
                    Store.forgetEnergy()
                    Store.log("Restored \(Format.energyMode(saved)) after updating Awake")
                }
            }
        }
        if let error, error != previous?.error { Store.log("error: \(error)") }

        // macOS decides about sleep when the lid closes, so releasing the flag with the lid already
        // closed leaves the Mac running. Put it to sleep instead.
        if released && !d.awake && !flag && s.lidClosed && sleepAfterRelease {
            // The lid may have opened or work resumed while the privileged helper was replying.
            let current = Snapshot.take()
            let incoming = current.decision.mode == .auto && !current.decision.menuQuit
                && current.decision.pause == nil && Store.queuedEvents().contains { $0.1.event == .activity }
            if current.lidClosed && !current.flag && !current.decision.awake && !incoming {
                Store.log("going to sleep  (lid closed)")
                System.sleepNow()
            }
        }

        for name in d.expired { Store.removeLease(name) }
        if s.inputs.releaseUntil != nil && !d.released { Store.clearRelease() }

        if flag && s.lidClosed {
            if now - (loggedAt ?? 0) >= 120 {
                Store.log("still running  (\(conditions(s)))")
                loggedAt = now
            }
        } else {
            loggedAt = nil
        }

        let status = Status(awake: d.awake, flag: flag, error: error, guards: d.guards, pendingSleep: pendingSleep, flagFailedAt: flagFailedAt,
                            energyFailedAt: energyFailedAt, loggedAt: loggedAt)
        if status != previous { Store.setStatus(status) }
        try? ActivityHistory.record(.take(s, flag: flag))
        return status
    }

    private static func reason(_ d: Decision, _ s: Snapshot, elsewhere: Bool) -> String {
        let text: String
        if d.awake {
            text = d.holds.map { Format.hold($0, now: s.inputs.now) }.joined(separator: ", ")
        } else if d.released {
            text = "sleep requested"
        } else if let pause = d.pause {
            text = Format.paused(pause)
        } else {
            text = d.mode == .off ? "Awake is off" : "nothing running"
        }
        return elsewhere ? "\(text), after \(Format.changedOutside(flag: s.flag))" : text
    }

    /// "lid closed, 80 %, on battery, 29.8 °C, raw 4612/6008 mAh, -9.8 W", plus the thermal state when
    /// it isn't normal.
    private static func conditions(_ s: Snapshot) -> String {
        var parts = [s.lidClosed ? "lid closed" : "lid open"]
        if let b = s.inputs.battery {
            parts.append(Format.battery(b))
            if let raw = Format.batteryRaw(b) { parts.append(raw) }
        }
        if s.inputs.thermal != .nominal { parts.append(Format.thermalState(s.inputs.thermal)) }
        return parts.joined(separator: ", ")
    }
}
