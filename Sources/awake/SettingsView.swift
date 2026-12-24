import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class AwakeModel {
    var snapshot: Snapshot
    var displayAwake = false
    var displayError: String?
    var samples: [ActivitySample] = []
    var t3 = LocalTurns.State()
    var work = LocalTurns.State()
    var hideCovered = Store.hideCoveredAgents()
    /// Whether any part of an Awake window can be seen. While none can, the windows stop refreshing:
    /// a covered Settings window cost almost 1 % CPU redrawing every two seconds.
    var visible = false

    init(snapshot: Snapshot) {
        self.snapshot = snapshot
    }
}

/// Daily controls, activity history and app maintenance each have a compact page.
struct SettingsView: View {
    let model: AwakeModel
    let updates: UpdateController
    let setMode: @MainActor @Sendable (Mode) -> Void
    let changeTimer: @MainActor @Sendable (QuickTimer.Action) -> Void
    let setKeepDisplayOn: @MainActor @Sendable (Bool) -> Void
    let setHideCovered: @MainActor @Sendable (Bool) -> Void
    let openActivity: @MainActor @Sendable () -> Void
    let uninstall: @MainActor @Sendable () -> Void
    @State private var page = Page.awake
    @State private var otherRequests: [IdleRequest] = []

    private enum Page: String, CaseIterable, Identifiable {
        case awake = "Awake", activity = "Activity", app = "App"
        var id: Self { self }
    }

    var body: some View {
        VStack(spacing: 20) {
            Picker("Settings", selection: $page) {
                ForEach(Page.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("settingsPage")

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    switch page {
                    case .awake: controls
                    case .activity:
                        ActivityView(model: model, expanded: false)
                        Button("Open in separate window", systemImage: "arrow.up.left.and.arrow.down.right", action: openActivity)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    case .app: maintenance
                    }
                }
                .padding(.bottom, 4)
            }
            .scrollIndicators(.hidden)
        }
        .padding(24)
        .frame(width: 520, height: 640)
        .background(Color(nsColor: Palette.canvas))
        .toggleStyle(TrailingSwitch())
        .task(id: page) {
            while !Task.isCancelled {
                if model.visible && page == .awake { otherRequests = DisplaySleep.otherRequests() }
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled && model.visible { model.snapshot = Snapshot.take() }
            }
        }
    }

    private var controls: some View {
        let s = model.snapshot
        let d = s.decision
        let requests = d.holds.filter { $0.kind != .on && $0.name != QuickTimer.name }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: d.pause != nil ? "pause.circle.fill" : s.flag ? "cup.and.saucer.fill" : model.displayAwake ? "display" : "moon.stars.fill")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(d.pause != nil ? Color.orange : Color.accentColor)
                    .frame(width: 42, height: 42)
                    .background((d.pause != nil ? Color.orange : Color.accentColor).opacity(0.11), in: Circle())
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.displayAwake && !s.flag && d.mode == .off && d.pause == nil ? "Display stays on" : Format.lidStatus(s))
                        .font(.system(size: 17, weight: .semibold))
                        .lineLimit(2)
                    Text(s.flag && d.interactive ? "The lid can close without locking your Mac. Lock it manually for privacy."
                         : s.flag ? "Your Mac stays awake with the lid closed." : "Your Mac can sleep when you close the lid.")
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.secondaryInk)
                }
                Spacer()
            }
            .foregroundStyle(Palette.ink)

            ForEach([s.status?.error, model.displayError].compactMap { $0 }, id: \.self) { error in
                Label(Format.capitalized(error), systemImage: "exclamationmark.triangle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.orange)
            }

            Panel("Keep Mac awake") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Keep Mac awake", selection: Binding(get: { d.mode }, set: setMode)) {
                        ForEach(Mode.allCases, id: \.self) { mode in
                            Text(Format.mode(mode)).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("wakeMode")
                    Text(Format.sentence(Format.explain(d.mode)))
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let timer = d.quickTimer, let end = timer.until, let start = timer.since {
                    VStack(spacing: 8) {
                        HStack(spacing: 10) {
                            Label("Until " + Format.clock(end), systemImage: "timer")
                                .font(.system(size: 13, weight: .medium))
                            Text(Format.remaining(end - s.inputs.now) + " left")
                                .monospacedDigit().foregroundStyle(Palette.secondaryInk)
                            Spacer()
                            Button("+15 min") { changeTimer(.extend) }.accessibilityLabel("Add 15 minutes")
                            Button("End timer") { changeTimer(.cancel) }
                        }
                        ProgressView(value: min(1, max(0, (s.inputs.now - start) / max(1, end - start))))
                            .accessibilityLabel("Timer progress")
                    }
                } else if d.mode != .on {
                    HStack(spacing: 8) {
                        Label("Keep awake for", systemImage: "timer")
                            .font(.system(size: 13, weight: .medium))
                        Spacer()
                        ForEach(QuickTimer.presets, id: \.self) { minutes in
                            Button(Format.duration(minutes)) { changeTimer(.start(minutes)) }
                        }
                    }
                }
                Toggle(isOn: Binding(get: { d.keepDisplayOn }, set: setKeepDisplayOn)) {
                    Row("Keep display on", detail: d.displayPause.map(Format.paused)
                        ?? "Prevents idle dimming with the lid open, even when no mode is active.")
                }
            }

            if !requests.isEmpty {
                Panel(d.pause == nil ? "Keeping your Mac awake" : "Paused requests") {
                    ForEach(requests, id: \.name) { hold in
                        if case .agent(let id) = hold.kind, let kind = AgentKind(rawValue: id) {
                            HStack(spacing: 8) {
                                Circle().fill(Palette.agent(kind)).frame(width: 8, height: 8)
                                Text(kind.name).fontWeight(.medium)
                                if let detail = hold.detail {
                                    Text(detail).foregroundStyle(Palette.secondaryInk).lineLimit(1).truncationMode(.middle)
                                }
                                Spacer()
                                Text(hold.finishing ? "Finishing" : Format.age(s.inputs.now - (hold.since ?? s.inputs.now)))
                                    .monospacedDigit().foregroundStyle(Palette.secondaryInk)
                            }
                            .font(.system(size: 13))
                        } else {
                            Row(Format.hold(hold, now: s.inputs.now))
                        }
                    }
                }
            }

            Panel("Power") {
                if let battery = s.inputs.battery {
                    Row("Battery", value: Format.battery(battery))
                }
                Row("Thermal state", value: Format.thermal(s.inputs.thermal))
                if let saved = s.savedEnergy { Row("Energy mode", value: "Restoring " + Format.energyMode(saved)) }
                DisclosureGroup("Battery and heat protections") {
                    Text(Format.guards)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 8)
                }
                .font(.system(size: 12))
                .foregroundStyle(Palette.secondaryInk)
            }

            if !otherRequests.isEmpty {
                Panel("Other apps preventing idle sleep", note: "These requests are independent of Awake and don’t override lid sleep.") {
                    ForEach(otherRequests) { request in
                        Row(request.app, value: request.target)
                    }
                }
            }
        }
    }

    private var maintenance: some View {
        VStack(alignment: .leading, spacing: 20) {
            Panel("Background activity") {
                Toggle(isOn: Binding(get: { model.hideCovered }, set: setHideCovered)) {
                    Row("Hide covered agent apps", detail: "Hide Claude and T3 Code after a minute behind other windows to reduce CPU use. Switching back shows them again.")
                }
            }
            Panel("Updates") {
                Toggle(isOn: Binding(get: { updates.automatic }, set: updates.setAutomatic)) {
                    Row("Automatic updates", detail: "Download quietly and install when you quit Awake.")
                }
                VStack(alignment: .leading, spacing: 8) {
                    Row("Version", value: UpdateController.installedVersion)
                    Text(updateDetail)
                        .font(.system(size: 12))
                        .foregroundStyle(updates.state == .error ? .orange : Palette.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("updateStatus")
                    HStack {
                        if [.checking, .downloading, .extracting, .installing].contains(updates.state) {
                            if let progress = updates.progress, updates.state == .downloading {
                                ProgressView(value: progress)
                            } else {
                                ProgressView().controlSize(.small)
                            }
                        }
                        Spacer()
                        Button(updateAction) {
                            if updates.state == .ready { updates.installNow() }
                            else if updates.needsDownloads { updates.openDownloads() }
                            else { updates.checkNow() }
                        }
                        .disabled(updates.state != .ready && !updates.needsDownloads && !updates.canCheck)
                    }
                }
            }
            HStack {
                Text("Remove Awake and restore normal sleep.")
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.secondaryInk)
                Spacer()
                Button("Uninstall Awake…", role: .destructive, action: uninstall)
                    .disabled(updates.updateInProgress)
            }
        }
    }

    private var updateAction: String {
        if updates.state == .ready { return "Restart to update" }
        if updates.needsDownloads { return "Open downloads" }
        return updates.state == .error ? "Retry" : "Check for updates"
    }

    private var updateDetail: String {
        switch updates.state {
        case .idle: return updates.automatic ? "Updates are checked after launch and every six hours." : "Automatic updates are off. You can check for updates manually."
        case .checking: return "Checking for newer versions…"
        case .current: return "Awake is up to date."
        case .downloading: return "Downloading Awake \(updates.version ?? "update")…"
        case .extracting: return "Preparing the update…"
        case .ready: return "Awake \(updates.version ?? "update") is ready. It will install when you quit."
        case .installing: return "Installing the update…"
        case .error: return updates.message ?? "The update could not be checked. Try again later."
        }
    }
}

/// The window's colours: the system's light look, and in dark mode a charcoal canvas with flat
/// panels and hairlines.
@MainActor
enum Palette {
    /// Also the window's background, so the title bar shows it.
    static let canvas = dynamic(light: .white, dark: hex(0x141416))
    static let card = Color(nsColor: dynamic(light: gray(0.973), dark: rgb(0.110, 0.110, 0.118)))
    static let line = Color(nsColor: dynamic(light: gray(0.937), dark: rgb(0.173, 0.173, 0.184)))
    static let ink = Color(nsColor: dynamic(light: .labelColor, dark: rgb(0.929, 0.933, 0.941)))
    static let secondaryInk = Color(nsColor: dynamic(light: .secondaryLabelColor, dark: rgb(0.604, 0.616, 0.643)))

    /// The agents graph and legend use the same colors in each appearance.
    static func agent(_ kind: AgentKind) -> Color {
        switch kind {
        case .claude: claude
        case .codex: codex
        case .t3: t3
        case .work: work
        }
    }
    private static let claude = Color(nsColor: dynamic(light: hex(0xEB6834), dark: hex(0xD95926)))
    private static let codex = Color(nsColor: dynamic(light: hex(0x2A78D6), dark: hex(0x3987E5)))
    private static let t3 = Color(nsColor: dynamic(light: hex(0x1BAF7A), dark: hex(0x199E70)))
    private static let work = Color(nsColor: dynamic(light: hex(0x9851BC), dark: hex(0xC68CEA)))

    private static func hex(_ value: Int) -> NSColor {
        rgb(Double(value >> 16 & 0xFF) / 255, Double(value >> 8 & 0xFF) / 255, Double(value & 0xFF) / 255)
    }

    private static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light }
    }

    private static func rgb(_ r: Double, _ g: Double, _ b: Double) -> NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }

    private static func gray(_ w: Double) -> NSColor { rgb(w, w, w) }
}

/// Rows on a flat surface with a hairline border and hairlines between them, with an optional label
/// above and note below.
struct Panel<Content: View>: View {
    let label: String?
    let note: String?
    @ViewBuilder let content: Content

    init(_ label: String? = nil, note: String? = nil, @ViewBuilder content: () -> Content) {
        self.label = label
        self.note = note
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            if let label {
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Palette.secondaryInk)
                    .padding(.horizontal, 2)
            }
            VStack(alignment: .leading, spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        if row.id != rows.first?.id {
                            Palette.line.frame(height: 1)
                        }
                        row.padding(.horizontal, 14).padding(.vertical, 10)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.card, in: shape)
            .overlay { shape.strokeBorder(Palette.line, lineWidth: 1) }
            if let note {
                Text(note)
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }
        }
    }
}

/// A title with an optional detail under it and an optional value at the trailing edge.
struct Row: View {
    let title: String
    var detail: String? = nil
    var value: String? = nil

    init(_ title: String, detail: String? = nil, value: String? = nil) {
        self.title = title
        self.detail = detail
        self.value = value
    }

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.ink)
                if let detail {
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let value {
                Text(value).font(.system(size: 13)).foregroundStyle(Palette.secondaryInk).fixedSize()
            }
        }
    }
}

/// Mac switches hug their labels; these sit at the row's trailing edge, as in AdBlock.
private struct TrailingSwitch: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 16) {
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(isEnabled ? 1 : 0.45)
                .accessibilityHidden(true)
            Toggle(configuration)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .accessibilityRepresentation {
            Toggle(configuration).toggleStyle(.switch)
        }
    }
}
