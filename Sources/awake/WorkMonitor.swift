import AppKit

/// Work's optional idle-sleep assertion is off by default. Its turn ledger also covers quiet
/// generations. Limit it to primary turns started by this app instance, never a crashed predecessor.
enum WorkMonitor {
    static let bundleIdentifier = "co.invariance.work"
    static let accounts = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Application Support/Invariance/Work/accounts")

    static func process() -> Proc.Info? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .first(where: { !$0.isTerminated }) else { return nil }
        return Proc.info(app.processIdentifier)
    }

    static func runningBundleIdentifier(_ pid: Int32) -> String? {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return nil }
        return app.bundleIdentifier
    }

    static func read(base: URL = accounts, process: Proc.Info? = process()) -> LocalTurns.State {
        guard let process else { return .init() }
        var state = LocalTurns.State(serverRunning: true)
        let query = """
            SELECT t.work_id, NULL, t.started_at FROM turns t
            JOIN segments s ON s.thread_id = t.thread_id
            WHERE t.finished_at IS NULL AND t.outcome = 'inProgress' AND s.parent_thread_id IS NULL
            """
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: [.isSymbolicLinkKey],
                                                        options: .skipsHiddenFiles) else {
            state.problem = "Invariance Work accounts unavailable."
            return state
        }
        for folder in folders {
            let file = folder.appending(path: "work.db")
            guard (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let result = LocalTurns.read(file: file, query: query, name: "Invariance Work", process: process,
                                         since: process.started)
            state.sessions += result.sessions
            if let problem = result.problem { state.problem = problem }
        }
        return state
    }
}
