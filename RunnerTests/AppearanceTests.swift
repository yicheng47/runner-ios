import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Runner

@Suite(.serialized)
@MainActor
struct AppearanceTests {
    @Test func presetMetricsDefaultAndFormattingMatchSpec() {
        let defaults = AppearancePreferences()
        #expect(defaults.mode == .auto)
        #expect(defaults.lightTheme == .runnerLight)
        #expect(defaults.darkTheme == .runner)
        #expect(defaults.textSize == .default)
        #expect(defaults.summary(for: .light) == "Auto · Runner Light · 17 pt")
        #expect(defaults.summary(for: .dark) == "Auto · Runner · 17 pt")

        #expect(UITextSizePreset.presets == [.compact, .default, .large, .extraLarge])
        #expect((UITextSizePreset.compact.body, UITextSizePreset.compact.sender, UITextSizePreset.compact.meta, UITextSizePreset.compact.badge) == (15, 13, 12, 11))
        #expect((UITextSizePreset.default.body, UITextSizePreset.default.sender, UITextSizePreset.default.meta, UITextSizePreset.default.badge) == (17, 14, 13, 12))
        #expect((UITextSizePreset.large.body, UITextSizePreset.large.sender, UITextSizePreset.large.meta, UITextSizePreset.large.badge) == (19, 15, 14, 13))
        #expect((UITextSizePreset.extraLarge.body, UITextSizePreset.extraLarge.sender, UITextSizePreset.extraLarge.meta, UITextSizePreset.extraLarge.badge) == (21, 16, 15, 14))

        #expect(UITextSizePreset.compact.controlValueLabel == "Compact · 15 pt")
        #expect(UITextSizePreset.default.controlValueLabel == "Default · 17 pt")
        #expect(UITextSizePreset.large.controlValueLabel == "Large · 19 pt")
        #expect(UITextSizePreset.extraLarge.controlValueLabel == "XL · 21 pt")

        #expect(UITextSizePreset(index: -1) == .compact)
        #expect(UITextSizePreset(index: 0) == .compact)
        #expect(UITextSizePreset(index: 1) == .default)
        #expect(UITextSizePreset(index: 2) == .large)
        #expect(UITextSizePreset(index: 3) == .extraLarge)
        #expect(UITextSizePreset(index: 99) == .extraLarge)
    }

    @Test func chromeClampingStopsAtLargePreset() {
        #expect(UITextSizePreset.compact.clampedForChrome == .compact)
        #expect(UITextSizePreset.default.clampedForChrome == .default)
        #expect(UITextSizePreset.large.clampedForChrome == .large)
        #expect(UITextSizePreset.extraLarge.clampedForChrome == .large)

        #expect(UITextSizePreset.extraLarge.capped(at: .large) == .large)
        #expect(UITextSizePreset.default.capped(at: .large) == .default)
        #expect(UITextSizePreset.compact.capped(at: .default) == .compact)

        let xlChrome = UITextSizePreset.extraLarge.clampedForChrome
        #expect(UITextRole.body.pointSize(for: xlChrome) == UITextRole.body.pointSize(for: .large))
        #expect(UITextRole.callout.pointSize(for: xlChrome) == 18)
        #expect(UITextRole.subbody.pointSize(for: xlChrome) == 17)
        #expect(UITextRole.body.pointSize(for: xlChrome) == 19)
    }

    @Test func safeDecodingAndLegacyThemeMigration() throws {
        func decode(_ json: String) throws -> AppearancePreferences {
            try JSONDecoder().decode(AppearancePreferences.self, from: Data(json.utf8))
        }
        #expect(try decode("{}") == AppearancePreferences())
        #expect(try decode(#"{"theme":"Custom","textSize":"Mega"}"#) == AppearancePreferences())
        #expect(try decode(#"{"theme":"Catppuccin Mocha"}"#) == AppearancePreferences(mode: .dark, darkTheme: .catppuccinMocha))
        #expect(try decode(#"{"theme":"Runner","textSize":"XL"}"#) == AppearancePreferences(mode: .dark, textSize: .extraLarge))
        #expect(try decode(#"{"theme":"Tokyo Night","textSize":"Large"}"#) == AppearancePreferences(mode: .dark, darkTheme: .tokyoNight, textSize: .large))
        #expect(try decode(#"{"mode":"Custom","lightTheme":"Tokyo Night Day","darkTheme":"Runner Light","textSize":"Large","future":true}"#)
            == AppearancePreferences(lightTheme: .tokyoNightDay, textSize: .large))
        #expect(try decode(#"{"mode":"Light","lightTheme":"Tokyo Night","darkTheme":"Unknown","textSize":19}"#)
            == AppearancePreferences(mode: .light))
        #expect(try decode(#"{"mode":"Auto","lightTheme":"Catppuccin Latte","darkTheme":"Tokyo Night","textSize":"Large"}"#)
            == AppearancePreferences(mode: .auto, lightTheme: .catppuccinLatte, darkTheme: .tokyoNight, textSize: .large))
        #expect(try decode(#"{"theme":"Runner","lightTheme":false,"darkTheme":"Solarized Dark"}"#)
            == AppearancePreferences(darkTheme: .solarizedDark))

        let suite = "AppearanceMigration.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            Palette.apply(.runner)
        }
        func load() -> Hosts { Hosts(defaults: defaults, systemScheme: .light, keychain: KeychainStore(service: suite)) }
        for data in [#"{"fontSize":16}"#, #"{"theme":"Unknown","fontSize":16}"#] {
            defaults.removeObject(forKey: "appearancePreferences.v1")
            defaults.set(Data(data.utf8), forKey: "terminalPreferences.v1")
            #expect(load().appearance == AppearancePreferences())
        }

        defaults.removeObject(forKey: "appearancePreferences.v1")
        let legacy = Data(#"{"theme":"Catppuccin Mocha","fontSize":16,"typing":"Draft","keepAwake":false}"#.utf8)
        defaults.set(legacy, forKey: "terminalPreferences.v1")
        let migrated = load()
        #expect(migrated.appearance == AppearancePreferences(mode: .dark, darkTheme: .catppuccinMocha))
        #expect(migrated.preferences == TerminalPreferences(theme: .catppuccinMocha, fontSize: 16, typing: .draft, keepAwake: false))
        #expect(Palette.activeTheme == .catppuccinMocha)
        #expect(defaults.data(forKey: "appearancePreferences.v1") != nil)
        #expect(defaults.data(forKey: "terminalPreferences.v1") == legacy)

        // 0.1.0 (11) (#124) dark-only payload migrates to Dark with saved dark theme and Runner Light.
        defaults.set(Data(#"{"theme":"Tokyo Night","textSize":"XL"}"#.utf8), forKey: "appearancePreferences.v1")
        let upgraded = load()
        #expect(upgraded.appearance.summary(for: .light) == "Dark · Tokyo Night · 21 pt")
        #expect(upgraded.appearance == AppearancePreferences(mode: .dark, lightTheme: .runnerLight, darkTheme: .tokyoNight, textSize: .extraLarge))
        #expect(upgraded.preferences.theme == .tokyoNight)
        #expect(upgraded.preferences.fontSize == 16)
        #expect(Palette.activeTheme == .tokyoNight)
        let saved = try #require(defaults.data(forKey: "appearancePreferences.v1"))
        let fields = try #require(JSONSerialization.jsonObject(with: saved) as? [String: String])
        #expect(fields == ["mode": "Dark", "lightTheme": "Runner Light", "darkTheme": "Tokyo Night", "textSize": "XL"])
        #expect(load().appearance == upgraded.appearance)

        // Earlier #102 {mode, lightTheme, darkTheme, textSize} payload decodes cleanly without overwriting picks.
        let prior102 = Data(#"{"mode":"Auto","lightTheme":"Solarized Light","darkTheme":"Gruvbox Dark","textSize":"Compact"}"#.utf8)
        defaults.set(prior102, forKey: "appearancePreferences.v1")
        let restored102 = load()
        #expect(restored102.appearance == AppearancePreferences(mode: .auto, lightTheme: .solarizedLight, darkTheme: .gruvboxDark, textSize: .compact))
        #expect(restored102.effectiveTheme == .solarizedLight)
        #expect(restored102.preferences.fontSize == 16)
    }

    @Test func modeChangesOnlyApplyTheActivePickAndPreserveTerminalSettings() throws {
        let suite = "AppearancePair.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            Palette.apply(.runner)
        }
        let hosts = Hosts(defaults: defaults, systemScheme: .dark, keychain: KeychainStore(service: suite))
        #expect(hosts.effectiveTheme == .runner)
        hosts.preferences.setFontSize(16)
        let reopened = Hosts(defaults: defaults, systemScheme: .light, keychain: KeychainStore(service: suite))
        #expect(reopened.appearance.mode == .auto)
        #expect(reopened.preferences.theme == .runnerLight)
        let terminal = reopened.preferences
        reopened.appearance.darkTheme = .tokyoNight
        #expect(reopened.preferences == terminal)
        #expect(Palette.activeTheme == .runnerLight)
        reopened.systemScheme = .dark
        #expect(reopened.effectiveTheme == .tokyoNight)
        #expect(reopened.preferences.theme == .tokyoNight)
        #expect(Palette.activeTheme == .tokyoNight)
        reopened.appearance.mode = .light
        reopened.appearance.lightTheme = .gruvboxLight
        reopened.appearance.textSize = .large
        #expect(reopened.preferences.fontSize == 16)
        #expect(reopened.appearance.summary(for: .dark) == "Light · Gruvbox Light · 19 pt")
        reopened.systemScheme = .light
        reopened.systemScheme = .dark
        #expect(reopened.preferences.theme == .gruvboxLight)

        var stale = terminal
        stale.setFontSize(18)
        stale.cursorStyle = .bar
        reopened.preferences = stale
        let restored = Hosts(defaults: defaults, systemScheme: .dark, keychain: KeychainStore(service: suite))
        #expect(restored.appearance == AppearancePreferences(mode: .light, lightTheme: .gruvboxLight, darkTheme: .tokyoNight, textSize: .large))
        #expect(restored.preferences == TerminalPreferences(theme: .gruvboxLight, fontSize: 18, cursorStyle: .bar))
        #expect(restored.preferences.terminalSummary == "JetBrains Mono · 18 pt")
        restored.appearance.mode = .dark
        restored.systemScheme = .light
        #expect(restored.preferences.theme == .tokyoNight)
        restored.appearance.mode = .auto
        #expect(restored.preferences.theme == .gruvboxLight)
        restored.systemScheme = .dark
        #expect(restored.preferences.theme == .tokyoNight)
        restored.systemScheme = .light
        #expect(restored.preferences.theme == .gruvboxLight)
        #expect(Palette.activeTheme == .gruvboxLight)
    }

    @Test func hostedAutoTracksTheWindowAndReturnsFromForcedModes() async throws {
        let suite = "HostedAppearance.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let original = GhosttyRuntime.appliedPreferences
        let store = Hosts(defaults: defaults, keychain: KeychainStore(service: suite))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = UIHostingController(rootView: ContentView().environment(store))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            GhosttyRuntime.apply(original)
            Palette.apply(original.theme)
            defaults.removePersistentDomain(forName: suite)
        }

        func verify(_ theme: TerminalThemeID) async throws {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            #expect(store.effectiveTheme == theme)
            #expect(Palette.activeTheme == theme)
            #expect(GhosttyRuntime.appliedPreferences.theme == theme)
            #expect(GhosttyRuntime.controller.theme == theme.ghosttyTheme)
        }
        try await verify(.runner)
        window.overrideUserInterfaceStyle = .light
        try await verify(.runnerLight)
        store.appearance.lightTheme = .rosePineDawn
        try await verify(.rosePineDawn)
        store.appearance.mode = .dark
        try await verify(.runner)
        store.appearance.darkTheme = .catppuccinMocha
        try await verify(.catppuccinMocha)
        store.appearance.mode = .auto
        try await verify(.rosePineDawn)
        store.appearance.mode = .light
        window.overrideUserInterfaceStyle = .dark
        try await verify(.rosePineDawn)
        store.appearance.mode = .auto
        try await verify(.catppuccinMocha)
    }

    @Test func xlWrappingAndHeightsScaleWithoutHorizontalOverflow() async throws {
        let mac = MockData.mac
        let longTitle = "Refactor appearance preferences and layout wrapping across very narrow phones cleanly"
        let longHandle = "very_long_review_coordinator_agent"
        let longPrompt = "Verify long ask prompts and multi-word choice labels wrap cleanly at XL text size without clipping or horizontal scrolling."
        let longChoice = "Approve unified palette and XL dynamic wrapping across every screen"

        var overview = MockData.overview(for: mac)
        overview.missions[0] = Companion.Mission(
            id: "562",
            project: "runner",
            title: longTitle,
            crew: "claude trio",
            state: WireValue(.running),
            pinned: false,
            members: [
                .init(handle: longHandle, session: "562-lead", lead: true),
                .init(handle: "coder", session: "562-coder", lead: false)
            ],
            asks: [
                .init(question: "xl-check", from: longHandle, prompt: longPrompt, choices: [longChoice, "Hold for another revision"])
            ],
            shells: [],
            linkedChat: nil
        )
        let askEntry = try JSONValue.object([
            "id": .string("ask-xl"),
            "ts": .string("2026-11-14T09:00:00Z"),
            "from": .string(longHandle),
            "to": .array([.string("coder")]),
            "kind": .string("ask"),
            "question": .string("xl-check"),
            "prompt": .string(longPrompt),
            "choices": .array([.string(longChoice), .string("Hold for another revision")])
        ]).decode(Companion.FeedEntry.self)

        let account = try await MockAccount([
            .init(id: mac, name: "Mac", overview: overview, feeds: ["562": .init(entries: [askEntry], before: nil)])
        ]) {
            MockConnection(overview: $0.overview, feeds: $0.feeds, features: $0.features)
        }.start()
        defer {
            Palette.apply(.runner)
            account.finish()
        }

        let store = account.hosts
        let host = try #require(store.computer(mac))
        let row = try #require(host.sidebarRows.first { $0.localID == "562" })

        func fitHeight(for textSize: UITextSizePreset, @ViewBuilder content: () -> some View) -> CGFloat {
            let root = content().environment(store).environment(\.uiTextSize, textSize)
            let hc = UIHostingController(rootView: root)
            return hc.sizeThatFits(in: CGSize(width: 393, height: CGFloat.greatestFiniteMagnitude)).height
        }

        let worktreeLocation = RowLocation(
            projectsLine: "feat/48-ui-font-size",
            activeLine: "runner_ios › feat/48-ui-font-size",
            activeMissing: nil,
            kind: .branch
        )
        let compactRowHeight = fitHeight(for: .compact) {
            SidebarSessionRow(
                row: row,
                host: host,
                grid: nil,
                location: worktreeLocation,
                active: true,
                open: {},
                started: { _ in }
            )
            .padding(.horizontal, 16)
        }
        let xlRowHeight = fitHeight(for: .extraLarge) {
            SidebarSessionRow(
                row: row,
                host: host,
                grid: nil,
                location: worktreeLocation,
                active: true,
                open: {},
                started: { _ in }
            )
            .padding(.horizontal, 16)
        }
        #expect(xlRowHeight > compactRowHeight)

        let compactAppearanceHeight = fitHeight(for: .compact) { AppearanceSettingsView() }
        let xlAppearanceHeight = fitHeight(for: .extraLarge) { AppearanceSettingsView() }
        #expect(xlAppearanceHeight > compactAppearanceHeight)

        store.appearance = AppearancePreferences(mode: .dark, darkTheme: .catppuccinMocha, textSize: .extraLarge)
        #expect(Palette.activeTheme == .catppuccinMocha)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let controller = UIHostingController(rootView: ContentView().environment(store))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            prev?.makeKey()
        }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))

        store.path.append(.mission(MissionID(host: mac, local: "562")))
        for _ in 0..<50 {
            if let nav = SwipeBackDelegate.shared.navigation,
               nav.viewControllers.count == 2,
               nav.transitionCoordinator == nil {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        window.layoutIfNeeded()

        var scrollViews: [UIScrollView] = []
        func collect(_ view: UIView) {
            #expect(view.frame.width <= 393.01, "\(type(of: view)) overflowed width: \(view.frame.width)")
            if let sv = view as? UIScrollView { scrollViews.append(sv) }
            for sub in view.subviews { collect(sub) }
        }
        collect(window)
        #expect(!scrollViews.isEmpty)
        for sv in scrollViews where sv.frame.width > 1 {
            #expect(sv.contentSize.width <= sv.bounds.width + 0.01)
        }
    }

    @Test func contentViewPropagatesPresetToMainHierarchyAndBothRootSheets() async throws {
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(true) }

        let mac = MockData.mac
        let account = try await MockAccount([
            .init(id: mac, name: "Mac", overview: MockData.overview(for: mac))
        ]) {
            MockConnection(overview: $0.overview, feeds: $0.feeds, features: $0.features)
        }.start()
        defer {
            Palette.apply(.runner)
            account.finish()
        }

        let store = account.hosts
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let controller = UIHostingController(rootView: ContentView().environment(store))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            prev?.makeKey()
        }

        func pump(_ ms: Int = 80) async throws {
            window.setNeedsLayout()
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(ms))
            window.setNeedsLayout()
            window.layoutIfNeeded()
        }

        func firstScrollViewContentHeight(in root: UIView) -> CGFloat? {
            if let sv = root as? UIScrollView { return sv.contentSize.height }
            for sub in root.subviews {
                if let h = firstScrollViewContentHeight(in: sub) { return h }
            }
            return nil
        }

        func maxLeafHeight(in root: UIView) -> CGFloat {
            var best: CGFloat = 0
            func walk(_ view: UIView) {
                if view.subviews.isEmpty, view.frame.width > 80, view.frame.width < 390, view.frame.height > 10, view.frame.height < 200 {
                    best = max(best, view.frame.height)
                }
                for sub in view.subviews { walk(sub) }
            }
            walk(root)
            return best
        }

        func verifyAppearance(_ style: UIUserInterfaceStyle, in sheet: UIViewController) async throws {
            for _ in 0..<20 where sheet.traitCollection.userInterfaceStyle != style { try await pump(30) }
            #expect(sheet.traitCollection.userInterfaceStyle == style)
            #expect(controller.traitCollection.userInterfaceStyle == style)
            #expect(store.effectiveTheme.isLight == (style == .light))
        }

        window.overrideUserInterfaceStyle = .light
        store.appearance.mode = .dark
        try await pump(120)

        // Pairing sheet presented from ContentView must reflect compact vs extraLarge preset.
        store.appearance.textSize = .compact
        store.presentPairing(target: mac)
        for _ in 0..<40 where controller.presentedViewController == nil { try await pump(30) }
        let compactPairVC = try #require(controller.presentedViewController)
        try await pump(80)
        try await verifyAppearance(.dark, in: compactPairVC)
        let compactPairHeight = try #require(firstScrollViewContentHeight(in: compactPairVC.view))
        store.appearance.mode = .auto
        try await verifyAppearance(.light, in: compactPairVC)
        window.overrideUserInterfaceStyle = .dark
        try await verifyAppearance(.dark, in: compactPairVC)
        store.dismissPairing()
        for _ in 0..<40 where controller.presentedViewController != nil { try await pump(30) }

        store.appearance.textSize = .extraLarge
        store.presentPairing(target: mac)
        for _ in 0..<40 where controller.presentedViewController == nil { try await pump(30) }
        let xlPairVC = try #require(controller.presentedViewController)
        try await pump(80)
        let xlPairHeight = try #require(firstScrollViewContentHeight(in: xlPairVC.view))
        store.dismissPairing()
        for _ in 0..<40 where controller.presentedViewController != nil { try await pump(30) }
        #expect(xlPairHeight > compactPairHeight)

        // Sign-in sheet presented from ContentView must reflect compact vs extraLarge preset.
        store.appearance.mode = .light
        try await pump()
        store.appearance.textSize = .compact
        store.account.showingSignIn = true
        for _ in 0..<40 where controller.presentedViewController == nil { try await pump(30) }
        let compactSignInVC = try #require(controller.presentedViewController)
        try await pump(80)
        try await verifyAppearance(.light, in: compactSignInVC)
        let compactSignInTextHeight = maxLeafHeight(in: compactSignInVC.view)
        store.appearance.mode = .auto
        try await verifyAppearance(.dark, in: compactSignInVC)
        window.overrideUserInterfaceStyle = .light
        try await verifyAppearance(.light, in: compactSignInVC)
        store.account.cancel()
        for _ in 0..<40 where controller.presentedViewController != nil { try await pump(30) }

        store.appearance.textSize = .extraLarge
        store.account.showingSignIn = true
        for _ in 0..<40 where controller.presentedViewController == nil { try await pump(30) }
        let xlSignInVC = try #require(controller.presentedViewController)
        try await pump(80)
        let xlSignInTextHeight = maxLeafHeight(in: xlSignInVC.view)
        store.account.cancel()
        for _ in 0..<40 where controller.presentedViewController != nil { try await pump(30) }
        #expect(xlSignInTextHeight > compactSignInTextHeight)
    }

    @Test func glassMenuLargeCapCoversPresenterAndDirectOverlayCallers() {
        var observedCaps: [String: UITextSizePreset?] = [:]
        var observedEffectiveBody: [String: CGFloat] = [:]

        struct EnvProbe: View {
            @Environment(\.uiTextSize) private var size
            @Environment(\.uiTextSizeCap) private var cap
            let label: String
            let report: (String, UITextSizePreset?, CGFloat) -> Void

            var body: some View {
                let effective = cap.map { size.capped(at: $0) } ?? size
                let _ = report(label, cap, UITextRole.body.pointSize(for: effective))
                Text("Item label that stays readable inside a glass menu")
                    .uiFont(.callout)
            }
        }

        let probeItem = GlassMenuItem(id: "item-1", leading: .symbol("sparkles"), title: "Long menu action row title to measure rendered height") {}
        let longItem2 = GlassMenuItem(id: "item-2", leading: .symbol("folder"), title: "Another multi-word menu item", detail: Text("Secondary detail text")) {}
        let page = GlassMenuPage(title: "Menu title", titleLabel: "SCOPE", groups: [[probeItem, longItem2]], width: 260)

        func presenterHeight(for preset: UITextSizePreset) -> CGFloat {
            let hc = UIHostingController(rootView:
                GlassMenuPresenter(page: page, placement: .top(.topTrailing, inset: 16), identifier: "probe.presenter", close: {})
                    .environment(\.uiTextSize, preset)
            )
            hc.view.frame = CGRect(x: 0, y: 0, width: 393, height: 600)
            hc.view.setNeedsLayout()
            hc.view.layoutIfNeeded()
            return hc.view.subviews
                .compactMap { sub -> CGFloat? in
                    let h = sub.frame.height
                    return (h > 40 && h < 550) ? h : nil
                }
                .max() ?? hc.sizeThatFits(in: CGSize(width: 393, height: 600)).height
        }

        struct MenuRowSample: View {
            let item: GlassMenuItem
            @AccessibilityFocusState private var a11yFocus: String?
            var body: some View {
                GlassMenuRow(item: item, focus: $a11yFocus) {}
            }
        }

        func overlayRowBlockHeight(for preset: UITextSizePreset) -> CGFloat {
            let view = GlassMenuOverlay(alignment: .topLeading, width: 240, identifier: "direct.measure", close: {}) {
                VStack(alignment: .leading, spacing: 4) {
                    EnvProbe(label: "overlay.\(preset.rawValue)", report: { key, cap, pts in
                        observedCaps[key] = cap
                        observedEffectiveBody[key] = pts
                    })
                    MenuRowSample(item: probeItem)
                    MenuRowSample(item: longItem2)
                }
            }
            .environment(\.uiTextSize, preset)
            .fixedSize(horizontal: false, vertical: true)
            return UIHostingController(rootView: view)
                .sizeThatFits(in: CGSize(width: 393, height: CGFloat.greatestFiniteMagnitude))
                .height
        }

        let compactOverlayH = overlayRowBlockHeight(for: .compact)
        let defaultOverlayH = overlayRowBlockHeight(for: .default)
        let largeOverlayH = overlayRowBlockHeight(for: .large)
        let xlOverlayH = overlayRowBlockHeight(for: .extraLarge)

        #expect(observedCaps["overlay.\(UITextSizePreset.extraLarge.rawValue)"] == .large)
        #expect(observedEffectiveBody["overlay.\(UITextSizePreset.compact.rawValue)"] == 15)
        #expect(observedEffectiveBody["overlay.\(UITextSizePreset.default.rawValue)"] == 17)
        #expect(observedEffectiveBody["overlay.\(UITextSizePreset.large.rawValue)"] == 19)
        #expect(observedEffectiveBody["overlay.\(UITextSizePreset.extraLarge.rawValue)"] == 19)
        #expect(compactOverlayH < largeOverlayH)
        #expect(defaultOverlayH <= largeOverlayH)
        #expect(xlOverlayH == largeOverlayH)

        let compactPresenterH = presenterHeight(for: .compact)
        let largePresenterH = presenterHeight(for: .large)
        let xlPresenterH = presenterHeight(for: .extraLarge)
        #expect(compactPresenterH <= largePresenterH)
        #expect(xlPresenterH == largePresenterH)
    }

    @Test func navigationBarAndToolbarControlsScaleAndCapAtLarge() async throws {
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(true) }

        let account = try await MockAccount([
            .init(id: MockData.mac, name: "Mac", overview: MockData.overview(for: MockData.mac))
        ]) {
            MockConnection(overview: $0.overview, feeds: $0.feeds, features: $0.features)
        }.start()
        defer {
            Palette.apply(.runner)
            account.finish()
        }

        let store = account.hosts
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)

        struct NavHarness: View {
            @Environment(Hosts.self) private var store
            var body: some View {
                NavigationStack {
                    Text("Root")
                        .navigationTitle("Settings")
                        .navigationBarTitleDisplayMode(.inline)
                        .navigationBarAppearanceSync()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Cancel") {}
                                    .uiFont(.body)
                                    .uiTextCappedAtLarge()
                            }
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Start") {}
                                    .uiFont(.body, weight: .semibold)
                                    .uiTextCappedAtLarge()
                            }
                        }
                }
                .environment(\.uiTextSize, store.appearance.textSize)
            }
        }

        let controller = UIHostingController(rootView: NavHarness().environment(store))
        controller.traitOverrides.preferredContentSizeCategory = .large
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            prev?.makeKey()
        }

        func findNavBar(in view: UIView) -> UINavigationBar? {
            if let bar = view as? UINavigationBar { return bar }
            for sub in view.subviews {
                if let bar = findNavBar(in: sub) { return bar }
            }
            return nil
        }

        func pump() async throws {
            window.setNeedsLayout()
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            window.setNeedsLayout()
            window.layoutIfNeeded()
        }

        let expected: [(UITextSizePreset, CGFloat)] = [
            (.compact, 15),
            (.default, 17),
            (.large, 19),
            (.extraLarge, 19),
        ]
        for (preset, points) in expected {
            store.appearance.textSize = preset
            try await pump()
            let navBar = try #require(findNavBar(in: window))
            let titleFont = try #require(navBar.standardAppearance.titleTextAttributes[.font] as? UIFont)
            let buttonFont = try #require(navBar.standardAppearance.buttonAppearance.normal.titleTextAttributes[.font] as? UIFont)
            let backFont = try #require(navBar.standardAppearance.backButtonAppearance.normal.titleTextAttributes[.font] as? UIFont)
            let doneFont = try #require(navBar.standardAppearance.doneButtonAppearance.normal.titleTextAttributes[.font] as? UIFont)
            let scrollTitleFont = try #require(navBar.scrollEdgeAppearance?.titleTextAttributes[.font] as? UIFont)
            let scrollBackFont = try #require(navBar.scrollEdgeAppearance?.backButtonAppearance.normal.titleTextAttributes[.font] as? UIFont)

            #expect(abs(titleFont.pointSize - points) < 0.01)
            #expect(abs(buttonFont.pointSize - points) < 0.01)
            #expect(abs(backFont.pointSize - points) < 0.01)
            #expect(abs(doneFont.pointSize - points) < 0.01)
            #expect(abs(scrollTitleFont.pointSize - points) < 0.01)
            #expect(abs(scrollBackFont.pointSize - points) < 0.01)
        }

        // Dynamic Type scaling compounds on top of the Large-capped navigation font.
        controller.traitOverrides.preferredContentSizeCategory = .accessibilityExtraLarge
        try await pump()
        let navBar = try #require(findNavBar(in: window))
        let accessibilityTitleFont = try #require(navBar.standardAppearance.titleTextAttributes[.font] as? UIFont)
        let accessibilityBackFont = try #require(navBar.standardAppearance.backButtonAppearance.normal.titleTextAttributes[.font] as? UIFont)
        #expect(accessibilityTitleFont.pointSize > 19)
        #expect(accessibilityBackFont.pointSize > 19)

        // Switching theme updates navigation bar tint to Catppuccin Mocha accent.
        store.appearance.mode = .dark
        store.appearance.darkTheme = .catppuccinMocha
        try await pump()
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        navBar.tintColor.getRed(&r, green: &g, blue: &b, alpha: &a)
        #expect(abs(r - (0xCB / 255.0)) < 0.02)
        #expect(abs(g - (0xA6 / 255.0)) < 0.02)
        #expect(abs(b - (0xF7 / 255.0)) < 0.02)

        // AppearanceSettingsView scales further with Dynamic Type alongside the selected preset.
        func dynamicHeight(_ dynamicSize: DynamicTypeSize) -> CGFloat {
            let hc = UIHostingController(rootView:
                AppearanceSettingsView()
                    .environment(store)
                    .environment(\.uiTextSize, .default)
                    .environment(\.dynamicTypeSize, dynamicSize)
            )
            return hc.sizeThatFits(in: CGSize(width: 393, height: CGFloat.greatestFiniteMagnitude)).height
        }
        #expect(dynamicHeight(.accessibility2) > dynamicHeight(.large))
    }

    @Test func bothGalleriesRevealSavedPicksOnEntry() async throws {
        let suite = "AppearanceGalleries.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let previous = Palette.activeTheme
        let store = Hosts(defaults: defaults, keychain: KeychainStore(service: suite))
        store.appearance = AppearancePreferences(lightTheme: .solarizedLight, darkTheme: .tokyoNight)
        let controller = UIHostingController(rootView: SettingsDetailView(page: .appearance).environment(store))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
            defaults.removePersistentDomain(forName: suite)
            Palette.apply(previous)
        }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        func galleries(in view: UIView) -> [UIScrollView] {
            if let scroll = view as? UIScrollView, scroll.contentSize.width > scroll.bounds.width + 1 {
                return [scroll]
            }
            return view.subviews.flatMap { galleries(in: $0) }
        }
        let rows = galleries(in: controller.view)
        try #require(rows.count == 2)
        for (row, index) in zip(rows, [5, 3]) {
            let cardStart = CGFloat(index * (152 + 12))
            #expect(row.bounds.minX <= cardStart && row.bounds.maxX >= cardStart + 152)
            #expect(row.bounds.width > 2 * (152 + 12) && row.bounds.width < 3 * (152 + 12))
        }
    }

    @Test func themeCardWrapsFullNameAtLargeAndXLWithEnlargedDynamicType() {
        let cardWidth: CGFloat = 152

        func cardHeight(_ theme: TerminalThemeID, preset: UITextSizePreset, dynamicSize: DynamicTypeSize) -> CGFloat {
            let hc = UIHostingController(rootView:
                ThemeCard(theme: theme, selected: theme == .catppuccinMocha) {}
                    .environment(\.uiTextSize, preset)
                    .environment(\.dynamicTypeSize, dynamicSize)
                    .fixedSize(horizontal: false, vertical: true)
            )
            return hc.sizeThatFits(in: CGSize(width: cardWidth, height: CGFloat.greatestFiniteMagnitude)).height
        }

        for preset in [UITextSizePreset.large, .extraLarge] {
            let runnerH = cardHeight(.runner, preset: preset, dynamicSize: .xxxLarge)
            let mochaH = cardHeight(.catppuccinMocha, preset: preset, dynamicSize: .xxxLarge)
            #expect(mochaH > runnerH, "Expected Catppuccin Mocha to wrap onto a second line at \(preset.rawValue) + .xxxLarge instead of truncating")

            let a11yRunnerH = cardHeight(.runner, preset: preset, dynamicSize: .accessibility2)
            let a11yMochaH = cardHeight(.catppuccinMocha, preset: preset, dynamicSize: .accessibility2)
            #expect(a11yMochaH > a11yRunnerH)
        }
    }

    @Test func nativePasteButtonTintContrastsWithWhiteInEveryTheme() {
        let previous = Palette.activeTheme
        defer { Palette.apply(previous) }
        for theme in TerminalThemeID.allCases {
            Palette.apply(theme)
            let tint = Palette.pasteButtonTint.resolve(in: EnvironmentValues())
            let luminance = 0.2126 * tint.linearRed + 0.7152 * tint.linearGreen + 0.0722 * tint.linearBlue
            let contrast = 1.05 / (luminance + 0.05)
            #expect(contrast >= 4.5, "\(theme.rawValue) Paste contrast was \(contrast)")
        }
    }

    @Test func archivingPillPulseCurveThemeFillsAndHeightsMatchSpec() throws {
        defer { Palette.apply(.runner) }

        // 800 ms cycle pulsing 0.4 -> 1.0 -> 0.4 matching desktop and CX56r keyframes.
        #expect(abs(ArchivingPill.pulseOpacity(elapsed: -0.2) - 0.4) < 0.001)
        #expect(abs(ArchivingPill.pulseOpacity(elapsed: 0.0) - 0.4) < 0.001)
        #expect(abs(ArchivingPill.pulseOpacity(elapsed: 0.2) - 0.7) < 0.001)
        #expect(abs(ArchivingPill.pulseOpacity(elapsed: 0.4) - 1.0) < 0.001)
        #expect(abs(ArchivingPill.pulseOpacity(elapsed: 0.6) - 0.7) < 0.001)
        #expect(abs(ArchivingPill.pulseOpacity(elapsed: 0.8) - 0.4) < 0.001)
        #expect(abs(ArchivingPill.pulseOpacity(elapsed: 1.2) - 1.0) < 0.001)

        // Dark / Catppuccin use 15% fill; Light Runner uses 12% fill per CX56r.
        #expect(ArchivingPill.fillOpacity(for: .runner) == 0.15)
        #expect(ArchivingPill.fillOpacity(for: .runnerLight) == 0.12)
        #expect(ArchivingPill.fillOpacity(for: .catppuccinMocha) == 0.15)

        func renderSize(_ style: ArchivingPill.Style, scheme: ColorScheme, theme: TerminalThemeID) throws -> CGSize {
            Palette.apply(theme)
            let renderer = ImageRenderer(
                content: ArchivingPill(style: style)
                    .environment(\.colorScheme, scheme)
                    .environment(\.uiTextSize, .default)
                    .environment(\.dynamicTypeSize, .large)
            )
            renderer.scale = 1
            let image = try #require(renderer.cgImage)
            return CGSize(width: image.width, height: image.height)
        }

        for (scheme, theme) in [(ColorScheme.dark, TerminalThemeID.runner), (.light, .runnerLight), (.dark, .catppuccinMocha)] {
            let overlay = try renderSize(.overlay, scheme: scheme, theme: theme)
            let compact = try renderSize(.compact, scheme: scheme, theme: theme)
            #expect(overlay.height == 34, "Overlay pill height should be 34 pt in \(theme.rawValue)/\(scheme), got \(overlay.height)")
            #expect(compact.height == 24, "Compact pill height should be 24 pt in \(theme.rawValue)/\(scheme), got \(compact.height)")
            #expect(overlay.width > compact.width)
        }

        // Verify ArchivingOverlayView exposes "Archiving" to VoiceOver even when the underlying content is accessibilityHidden.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 400))
        let overlayHost = UIHostingController(rootView:
            Text("Underlying content")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityHidden(true)
                .overlay { ArchivingOverlayView(identifier: "chat") }
        )
        window.rootViewController = overlayHost
        window.makeKeyAndVisible()
        overlayHost.view.frame = window.bounds
        overlayHost.view.layoutIfNeeded()
        defer { window.isHidden = true; window.rootViewController = nil }

        var labels: [String] = []
        var identifiers: [String] = []
        var visited: Set<ObjectIdentifier> = []
        let idSelector = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
        func walk(_ node: Any) {
            let obj = node as AnyObject
            guard visited.insert(ObjectIdentifier(obj)).inserted else { return }
            if let element = node as? NSObject {
                if let label = element.accessibilityLabel, !label.isEmpty { labels.append(label) }
                if element.responds(to: idSelector),
                   let id = element.value(forKey: "accessibilityIdentifier") as? String, !id.isEmpty {
                    identifiers.append(id)
                }
                if let children = element.accessibilityElements {
                    for child in children { walk(child) }
                }
            }
            if let view = node as? UIView {
                for sub in view.subviews { walk(sub) }
            }
        }
        walk(overlayHost.view as Any)
        #expect(labels.contains("Archiving"), "Expected Archiving accessibility label, got \(labels)")
        #expect(!labels.contains("Underlying content"), "Underlying content should stay hidden while archiving, got \(labels)")
        #expect(identifiers.contains("chat.archiving"), "Expected chat.archiving identifier, got \(identifiers)")
    }

    @Test func archivingSidebarRowsExposeArchivingValueOnceAndDisableRow() async throws {
        let mac = MockData.mac
        let overview = MockData.overview(for: mac)
        let connection = MockConnection(overview: overview, features: MockConnection.features, scripted: true)
        let account = try await MockAccount([
            .init(id: mac, name: "Mac", overview: overview, feeds: [:], features: MockConnection.features)
        ]) { _ in connection }.start()
        defer { account.finish() }

        let host = try #require(account.hosts.computer(mac))
        let chatRow = try #require(host.sidebarRows.first { $0.kind == .chat && $0.localID == "shortcuts" })
        let missionRow = try #require(host.sidebarRows.first { $0.kind == .mission && $0.localID == "562" })
        let chatIdentifier = "sessions.session.\(mac.rawValue).shortcuts"
        let missionIdentifier = "sessions.mission.\(mac.rawValue).562"

        var chatOpened = 0
        var missionOpened = 0
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 400))
        let controller = UIHostingController(rootView:
            VStack(spacing: 0) {
                SidebarSessionRow(row: chatRow, host: host, grid: nil, open: { chatOpened += 1 }, started: { _ in })
                SidebarSessionRow(row: missionRow, host: host, grid: nil, open: { missionOpened += 1 }, started: { _ in })
            }
            .environment(account.hosts)
        )
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.frame = window.bounds
        defer { window.isHidden = true; window.rootViewController = nil }

        let idSelector = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
        func findElement(identifier: String, in root: UIView) -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            func walk(_ node: Any) -> NSObject? {
                let obj = node as AnyObject
                guard visited.insert(ObjectIdentifier(obj)).inserted else { return nil }
                if let element = node as? NSObject {
                    if element.responds(to: idSelector),
                       let id = element.value(forKey: "accessibilityIdentifier") as? String,
                       id == identifier {
                        return element
                    }
                    if let children = element.accessibilityElements {
                        for child in children {
                            if let found = walk(child) { return found }
                        }
                    }
                }
                if let view = node as? UIView {
                    for sub in view.subviews {
                        if let found = walk(sub) { return found }
                    }
                }
                return nil
            }
            return walk(root)
        }
        func pump() async throws {
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            controller.view.layoutIfNeeded()
        }

        try await pump()
        let chatBefore = try #require(findElement(identifier: chatIdentifier, in: controller.view))
        let missionBefore = try #require(findElement(identifier: missionIdentifier, in: controller.view))
        #expect((chatBefore.accessibilityValue ?? "").isEmpty)
        #expect((missionBefore.accessibilityValue ?? "").isEmpty)
        #expect(chatBefore.accessibilityTraits.contains(.button))
        #expect(missionBefore.accessibilityTraits.contains(.button))

        _ = await host.actOnChat(.archive, session: "shortcuts")
        _ = await host.actOnMission(.archive, mission: "562")
        try await pump()

        let chatAfter = try #require(findElement(identifier: chatIdentifier, in: controller.view))
        let missionAfter = try #require(findElement(identifier: missionIdentifier, in: controller.view))

        let chatLabel = chatAfter.accessibilityLabel ?? ""
        #expect(chatLabel.contains(chatRow.title), "Expected chat row title in label, got \(chatLabel)")
        #expect(!chatLabel.contains("Archiving"), "Chat row label should not duplicate Archiving value, got \(chatLabel)")
        #expect(chatAfter.accessibilityValue == "Archiving")
        #expect(!chatAfter.accessibilityTraits.contains(.button))
        #expect((chatAfter.accessibilityCustomActions ?? []).allSatisfy { $0.name != "Actions" })
        _ = chatAfter.accessibilityActivate()
        #expect(chatOpened == 0)

        let missionLabel = missionAfter.accessibilityLabel ?? ""
        #expect(missionLabel.contains(missionRow.title), "Expected mission row title in label, got \(missionLabel)")
        #expect(!missionLabel.contains("Archiving"), "Mission row label should not duplicate Archiving value, got \(missionLabel)")
        #expect(missionAfter.accessibilityValue == "Archiving")
        #expect(!missionAfter.accessibilityTraits.contains(.button))
        #expect((missionAfter.accessibilityCustomActions ?? []).allSatisfy { $0.name != "Actions" })
        _ = missionAfter.accessibilityActivate()
        #expect(missionOpened == 0)
    }

    @Test func hostedArchivingPillsRenderDesignFidelityContrastInLightDarkAndCatppuccin() async throws {
        defer { Palette.apply(.runner) }

        func linear(_ channel: UInt8) -> Double {
            let s = Double(channel) / 255.0
            return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        }
        func luminance(_ rgb: (UInt8, UInt8, UInt8)) -> Double {
            0.2126 * linear(rgb.0) + 0.7152 * linear(rgb.1) + 0.0722 * linear(rgb.2)
        }
        func contrast(_ a: (UInt8, UInt8, UInt8), _ b: (UInt8, UInt8, UInt8)) -> Double {
            let l1 = max(luminance(a), luminance(b))
            let l2 = min(luminance(a), luminance(b))
            return (l1 + 0.05) / (l2 + 0.05)
        }
        func hex(_ rgb: (UInt8, UInt8, UInt8)) -> String {
            String(format: "#%02X%02X%02X", rgb.0, rgb.1, rgb.2)
        }

        func renderHosted<V: View>(_ view: V, size: CGSize, style: UIUserInterfaceStyle) async throws -> (width: Int, height: Int, pixels: [(UInt8, UInt8, UInt8, UInt8)]) {
            let window = UIWindow(frame: CGRect(origin: .zero, size: size))
            window.overrideUserInterfaceStyle = style
            let controller = UIHostingController(rootView:
                view
                    .environment(\.colorScheme, style == .light ? .light : .dark)
                    .environment(\.uiTextSize, .default)
                    .environment(\.dynamicTypeSize, .large)
            )
            controller.safeAreaRegions = []
            controller.overrideUserInterfaceStyle = style
            window.rootViewController = controller
            window.makeKeyAndVisible()
            controller.view.frame = window.bounds
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            controller.view.layoutIfNeeded()
            defer { window.isHidden = true; window.rootViewController = nil }

            let format = UIGraphicsImageRendererFormat()
            format.scale = 2
            format.opaque = true
            format.preferredRange = .standard
            let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
            }
            let cgImage = try #require(image.cgImage)
            let w = cgImage.width, h = cgImage.height
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            try bytes.withUnsafeMutableBytes { buffer in
                let ctx = try #require(CGContext(
                    data: buffer.baseAddress,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w * 4,
                    space: srgb,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                ))
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            var px: [(UInt8, UInt8, UInt8, UInt8)] = []
            px.reserveCapacity(w * h)
            var index = 0
            while index + 3 < bytes.count {
                px.append((bytes[index], bytes[index + 1], bytes[index + 2], bytes[index + 3]))
                index += 4
            }
            return (w, h, px)
        }

        // Crop strictly to the centered pill's label region (excluding leading dot, 1 pt capsule border, and outside content).
        func regionPixels(in image: (width: Int, height: Int, pixels: [(UInt8, UInt8, UInt8, UInt8)]), xRange: Range<Int>, yRange: Range<Int>) -> [(UInt8, UInt8, UInt8)] {
            var result: [(UInt8, UInt8, UInt8)] = []
            result.reserveCapacity(xRange.count * yRange.count)
            for y in yRange {
                let rowStart = y * image.width
                for x in xRange {
                    let p = image.pixels[rowStart + x]
                    result.append((p.0, p.1, p.2))
                }
            }
            return result
        }

        func dominantFill(in pixels: [(UInt8, UInt8, UInt8)], matching predicate: ((UInt8, UInt8, UInt8)) -> Bool) -> (UInt8, UInt8, UInt8)? {
            var buckets: [UInt32: (r: Int, g: Int, b: Int, count: Int)] = [:]
            for rgb in pixels where predicate(rgb) {
                let key = (UInt32(rgb.0 >> 2) << 12) | (UInt32(rgb.1 >> 2) << 6) | UInt32(rgb.2 >> 2)
                var entry = buckets[key] ?? (0, 0, 0, 0)
                entry.r += Int(rgb.0)
                entry.g += Int(rgb.1)
                entry.b += Int(rgb.2)
                entry.count += 1
                buckets[key] = entry
            }
            guard let best = buckets.values.max(by: { $0.count < $1.count }), best.count >= 200 else { return nil }
            return (UInt8(best.r / best.count), UInt8(best.g / best.count), UInt8(best.b / best.count))
        }

        // Runner Light (Option C) compact pill on the Sessions background (#E2E4E9).
        // At 2x scale in 180x64 pt (360x128 px), the ~200x48 px pill centers at (180, 64); dot sits left of x=116, border sits at y=40/88.
        Palette.apply(.runnerLight)
        let lightCompact = try await renderHosted(
            ZStack {
                Palette.background
                ArchivingPill(style: .compact)
            }.frame(width: 180, height: 64),
            size: CGSize(width: 180, height: 64),
            style: .light
        )
        let lightCompactSurface = lightCompact.pixels[4 * lightCompact.width + 4]
        #expect((0.75...0.80).contains(luminance((lightCompactSurface.0, lightCompactSurface.1, lightCompactSurface.2))),
                "Expected Option C Light Sessions background (#E2E4E9), got \(hex((lightCompactSurface.0, lightCompactSurface.1, lightCompactSurface.2)))")
        let lightCompactLabel = regionPixels(in: lightCompact, xRange: 136..<248, yRange: 50..<78)
        let lightCompactFill = try #require(dominantFill(in: lightCompactLabel) { rgb in
            let lum = luminance(rgb)
            return lum > 0.60 && lum < 0.78 && Int(rgb.0) - Int(rgb.2) >= 10
        })
        let lightCompactInk = try #require(lightCompactLabel.filter { rgb in
            Int(rgb.0) > Int(rgb.1) && Int(rgb.1) > Int(rgb.2)
        }.min { luminance($0) < luminance($1) })
        let lightCompactContrast = contrast(lightCompactInk, lightCompactFill)
        #expect(lightCompactContrast >= 4.5,
                "Expected Light compact label contrast >= 4.5:1 (ink=\(hex(lightCompactInk)) fill=\(hex(lightCompactFill)) ratio=\(lightCompactContrast))")

        // Runner Light (Option C) overlay over the toned Dawn terminal (#ECE7DF).
        // At 2x scale in 240x120 pt (480x240 px), the ~254x68 px pill centers at (240, 120); dot sits left of x=166, border sits at y=86/154.
        let lightOverlay = try await renderHosted(
            ZStack {
                Palette.terminal
                VStack {
                    Text("Terminal line").foregroundStyle(Palette.text)
                    Spacer()
                }.padding(8)
            }
            .frame(width: 240, height: 120)
            .overlay {
                ArchivingOverlayView(identifier: "chat", scrimColor: TerminalThemeID.runnerLight.backgroundColor)
            },
            size: CGSize(width: 240, height: 120),
            style: .light
        )
        let lightOverlaySurface = lightOverlay.pixels[4 * lightOverlay.width + 4]
        #expect((0.78...0.83).contains(luminance((lightOverlaySurface.0, lightOverlaySurface.1, lightOverlaySurface.2))),
                "Expected Option C Light terminal scrim surface (#ECE7DF), got \(hex((lightOverlaySurface.0, lightOverlaySurface.1, lightOverlaySurface.2)))")
        let lightOverlayLabel = regionPixels(in: lightOverlay, xRange: 192..<326, yRange: 100..<140)
        let lightOverlayFill = try #require(dominantFill(in: lightOverlayLabel) { rgb in
            let lum = luminance(rgb)
            return lum > 0.62 && lum < 0.82 && Int(rgb.0) - Int(rgb.2) >= 12
        })
        let lightOverlayInk = try #require(lightOverlayLabel.filter { rgb in
            Int(rgb.0) > Int(rgb.1) && Int(rgb.1) > Int(rgb.2)
        }.min { luminance($0) < luminance($1) })
        let lightOverlayContrast = contrast(lightOverlayInk, lightOverlayFill)
        #expect(lightOverlayContrast >= 4.5,
                "Expected Light overlay label contrast >= 4.5:1 (ink=\(hex(lightOverlayInk)) fill=\(hex(lightOverlayFill)) ratio=\(lightOverlayContrast))")

        for theme in TerminalThemeID.allCases {
            Palette.apply(theme)
            let image = try await renderHosted(
                ZStack {
                    Palette.background
                    ArchivingPill(style: .compact)
                }.frame(width: 180, height: 64),
                size: CGSize(width: 180, height: 64), style: theme.isLight ? .light : .dark
            )
            let label = regionPixels(in: image, xRange: 136..<248, yRange: 50..<78)
            let fill = try #require(dominantFill(in: label) { _ in true })
            let ink = try #require(theme.isLight
                ? label.min { luminance($0) < luminance($1) }
                : label.max { luminance($0) < luminance($1) })
            #expect(contrast(ink, fill) >= 4.5, "\(theme) compact pill, \(hex(ink)) on \(hex(fill))")
        }

        // Dark Runner and Catppuccin Mocha overlay label-region contrast checks (both exceed WCAG AAA 7.0:1).
        for (theme, minRatio) in [(TerminalThemeID.runner, 7.5), (.catppuccinMocha, 9.0)] {
            Palette.apply(theme)
            let darkOverlay = try await renderHosted(
                ZStack {
                    Palette.terminal
                }
                .frame(width: 240, height: 120)
                .overlay {
                    ArchivingOverlayView(identifier: "chat", scrimColor: theme.backgroundColor)
                },
                size: CGSize(width: 240, height: 120),
                style: .dark
            )
            let darkSurface = darkOverlay.pixels[4 * darkOverlay.width + 4]
            let surfaceLum = luminance((darkSurface.0, darkSurface.1, darkSurface.2))
            let surfaceWarmth = Int(darkSurface.0) - Int(darkSurface.2)
            #expect(surfaceLum < 0.04)
            let darkLabel = regionPixels(in: darkOverlay, xRange: 192..<326, yRange: 100..<140)
            let darkFill = try #require(dominantFill(in: darkLabel) { rgb in
                let lum = luminance(rgb)
                let warmth = Int(rgb.0) - Int(rgb.2)
                return lum > surfaceLum + 0.004 && lum < 0.10 && warmth > surfaceWarmth + 5
            })
            let darkInk = try #require(darkLabel.filter { rgb in
                Int(rgb.0) > Int(rgb.2)
            }.max { luminance($0) < luminance($1) })
            let ratio = contrast(darkInk, darkFill)
            #expect(ratio >= minRatio, "Expected \(theme.rawValue) overlay label contrast >= \(minRatio), got \(ratio) (ink=\(hex(darkInk)) fill=\(hex(darkFill)))")
        }
    }
}
