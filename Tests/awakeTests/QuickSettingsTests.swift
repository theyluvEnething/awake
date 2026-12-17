import AppKit
import Testing
@testable import awake

@MainActor struct QuickSettingsTests {
    @Test func cupIconsDistinguishAllThreeModesWithoutChangingTheirSize() throws {
        for render in [
            { Glyph.status(mode: $0, warning: false) },
            { Glyph.status(mode: $0, warning: true) },
            { Glyph.menu(mode: $0) },
        ] as [(Mode) -> NSImage] {
            let icons = [Mode.off, .auto, .on].map(render)
            let pixels = try icons.map { try #require($0.tiffRepresentation) }
            #expect(Set(pixels).count == 3)
            for icon in icons {
                #expect(icon.isTemplate)
                #expect(icon.size == icons[0].size)
            }
        }
        for mode in [Mode.off, .auto, .on] {
            #expect(Glyph.status(mode: mode, warning: false).tiffRepresentation
                != Glyph.status(mode: mode, warning: true).tiffRepresentation)
        }
    }

    @Test func theMenuBarIconShowsWhenTheDisplayIsHeldInEveryMode() throws {
        for mode in [Mode.off, .auto, .on] {
            let variants = [(false, false), (false, true), (true, false), (true, true)].map {
                Glyph.status(mode: mode, warning: $0.0, display: $0.1)
            }
            let pixels = try variants.map { try #require($0.tiffRepresentation) }
            #expect(Set(pixels).count == 4)
            for icon in variants {
                #expect(icon.isTemplate)
                #expect(icon.size == variants[0].size)
            }
        }
    }

    @Test func oneModeIsSelectedAndDisplayPreferenceSurvivesClosure() throws {
        let app = MenuApp()
        for mode in Mode.allCases {
            for displayOn in [true, false] {
                let items = app.menuItems(Decision(mode: mode, keepDisplayOn: displayOn,
                                                   displayPause: displayOn ? .lidClosed : nil))
                let choices = items.filter { ["Off", "While agents work", "Always"].contains($0.title) }
                #expect(choices.map(\.title) == ["Off", "While agents work", "Always"])
                #expect(choices.filter { $0.state == .on }.map(\.title) == [Format.mode(mode)])
                for item in choices {
                    #expect(item.isEnabled && item.indentationLevel == 0)
                    #expect(item.target === app && app.responds(to: item.action))
                }
                let display = try #require(items.first { $0.title == "Keep display on" })
                #expect(display.state == (displayOn ? .on : .off))
                #expect(display.isEnabled)
                #expect(display.target === app && app.responds(to: display.action))
                if displayOn { #expect(display.subtitle?.contains("lid closed") == true) }
            }
        }
    }

    @Test func timerAndActivityAreReachableWithoutOpeningSettings() throws {
        let app = MenuApp()
        let items = app.menuItems(Decision(mode: .auto))
        let timer = try #require(items.first { $0.submenu != nil })
        let durations = try #require(timer.submenu?.items)
        #expect(durations.map(\.tag) == [30, 60, 120])
        for item in durations {
            #expect(item.target === app && app.responds(to: item.action))
        }
        #expect(items.contains { $0.title == "Activity…" && $0.target === app })
        #expect(items.contains { $0.title == "Settings…" && $0.keyEquivalent == "," })
        #expect(items.contains { $0.title == "Quit Awake" && $0.keyEquivalent == "q" })
        #expect(!items.contains { $0.title.contains("Uninstall") })
    }
}
