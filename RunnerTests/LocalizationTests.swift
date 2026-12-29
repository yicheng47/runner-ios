import CryptoKit
import Foundation
import GhosttyTerminal
import os
import SwiftUI
import Testing
import UIKit
@testable import Runner

struct LocalizationTests {
    private static let en = Locale(identifier: "en")
    private static let enUS = Locale(identifier: "en_US")
    private static let enGB = Locale(identifier: "en_GB")
    private static let zhHans = Locale(identifier: "zh-Hans")

    // MARK: - Acceptance Check 1: Bundle resources, InfoPlist, and compiled catalog integrity

    @Test func bundleAdvertisesOnlyEnglishAndSimplifiedChineseWithLocalizedPermissions() throws {
        let bundle = Bundle.main
        let languages = Set(bundle.localizations.filter { $0 != "Base" })
        #expect(languages == ["en", "zh-Hans"])
        #expect(!languages.contains("zh-Hant"))
        #expect(bundle.developmentLocalization == "en")
        #expect(bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String == "Runner")

        func infoPlistStrings(for language: String) throws -> [String: String] {
            let url = try #require(
                bundle.url(forResource: "InfoPlist", withExtension: "strings", subdirectory: "\(language).lproj"),
                "Missing \(language).lproj/InfoPlist.strings in app bundle"
            )
            let data = try Data(contentsOf: url)
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
            return try #require(plist as? [String: String])
        }

        let enPlist = try infoPlistStrings(for: "en")
        let zhPlist = try infoPlistStrings(for: "zh-Hans")

        #expect(enPlist["NSCameraUsageDescription"] == "Runner uses the camera to scan pairing QR codes and take photos to send to your computer.")
        #expect(enPlist["NSPhotoLibraryAddUsageDescription"] == "Runner saves photos from Mission Feed to your photo library.")
        #expect(zhPlist["NSPhotoLibraryAddUsageDescription"] == "Runner 会将任务动态中的照片保存到你的照片图库。")
        #expect(enPlist["NSLocalNetworkUsageDescription"] == "Runner connects directly to your computers on the local network.")
        #expect(zhPlist["NSCameraUsageDescription"] == "Runner 需要使用相机扫描配对二维码和拍摄要发送到电脑的照片。")
        #expect(zhPlist["NSLocalNetworkUsageDescription"] == "Runner 通过局域网直接连接你的电脑。")
    }

    @Test func compiledStringCatalogsHaveKeyPlaceholderAndPluralParity() throws {
        let bundle = Bundle.main

        func loadStrings(_ language: String) throws -> [String: String] {
            let url = try #require(
                bundle.url(forResource: "Localizable", withExtension: "strings", subdirectory: "\(language).lproj"),
                "Missing \(language).lproj/Localizable.strings"
            )
            let data = try Data(contentsOf: url)
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
            return try #require(plist as? [String: String])
        }

        func loadStringsdict(_ language: String) throws -> [String: Any] {
            let url = try #require(
                bundle.url(forResource: "Localizable", withExtension: "stringsdict", subdirectory: "\(language).lproj"),
                "Missing \(language).lproj/Localizable.stringsdict"
            )
            let data = try Data(contentsOf: url)
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
            return try #require(plist as? [String: Any])
        }

        func placeholderMultiset(in format: String) -> [String] {
            // Strip escaped percents first so `%%` is not mistaken for a specifier.
            let stripped = format.replacingOccurrences(of: "%%", with: "")
            let regex = try! NSRegularExpression(pattern: #"%(\d+\$)?[-+# 0']*(\d+|\*)?(\.(\d+|\*))?(hh|h|ll|l|q|L|z|t|j)?([@dDuUxXoOfeEgGcCsSpPaA])"#)
            let range = NSRange(stripped.startIndex..<stripped.endIndex, in: stripped)
            return regex.matches(in: stripped, range: range).map { match in
                let lengthRange = match.range(at: 5)
                let specRange = match.range(at: 6)
                let length = lengthRange.location != NSNotFound ? String(stripped[Range(lengthRange, in: stripped)!]) : ""
                let spec = String(stripped[Range(specRange, in: stripped)!])
                return length + spec
            }.sorted()
        }

        let enStrings = try loadStrings("en")
        let zhStrings = try loadStrings("zh-Hans")
        let enDict = try loadStringsdict("en")
        let zhDict = try loadStringsdict("zh-Hans")
        #expect(!enStrings.isEmpty)
        #expect(!enDict.isEmpty)

        // A key pluralized only in English (like `pane.position`) compiles into en's `.stringsdict`
        // and zh-Hans's `.strings`, so the combined catalog key sets must match exactly.
        let enAllKeys = Set(enStrings.keys).union(enDict.keys)
        let zhAllKeys = Set(zhStrings.keys).union(zhDict.keys)
        #expect(enAllKeys == zhAllKeys, "en and zh-Hans compiled catalog keys must match exactly")

        for (key, enValue) in enStrings {
            let zhValue = try #require(zhStrings[key], "Missing zh-Hans .strings translation for key: \(key)")
            #expect(!enValue.isEmpty, "Empty en value for key: \(key)")
            #expect(!zhValue.isEmpty, "Empty zh-Hans value for key: \(key)")
            #expect(
                placeholderMultiset(in: enValue) == placeholderMultiset(in: zhValue),
                "Placeholder mismatch for key '\(key)': en='\(enValue)' vs zh-Hans='\(zhValue)'"
            )
        }

        for key in enDict.keys.sorted() {
            let enEntry = try #require(enDict[key] as? [String: Any], "Invalid en stringsdict entry for \(key)")
            let enFormat = try #require(enEntry["NSStringLocalizedFormatKey"] as? String)
            #expect(!enFormat.isEmpty)

            // Every plural substitution variable in English must declare `one` and `other`.
            for (varName, rawSpec) in enEntry where varName != "NSStringLocalizedFormatKey" {
                let spec = try #require(rawSpec as? [String: Any])
                #expect(spec["NSStringFormatSpecTypeKey"] as? String == "NSStringPluralRuleType")
                #expect((spec["one"] as? String)?.isEmpty == false, "Missing en plural 'one' for \(key).\(varName)")
                #expect((spec["other"] as? String)?.isEmpty == false, "Missing en plural 'other' for \(key).\(varName)")
            }

            if let zhEntry = zhDict[key] as? [String: Any] {
                let zhFormat = try #require(zhEntry["NSStringLocalizedFormatKey"] as? String)
                #expect(!zhFormat.isEmpty)
                for (varName, rawSpec) in zhEntry where varName != "NSStringLocalizedFormatKey" {
                    let spec = try #require(rawSpec as? [String: Any])
                    #expect(spec["NSStringFormatSpecTypeKey"] as? String == "NSStringPluralRuleType")
                    #expect((spec["other"] as? String)?.isEmpty == false, "Missing zh-Hans plural 'other' for \(key).\(varName)")
                }
            } else {
                let zhFlat = try #require(zhStrings[key], "Missing zh-Hans translation for plural key: \(key)")
                #expect(!zhFlat.isEmpty)
            }
        }
    }

    // MARK: - Explicit locales, fallback, and disambiguated homographs

    @Test func explicitLocaleLookupFallsBackToEnglishForUnsupportedLocalesIncludingTraditionalChinese() {
        func settingsTitle(for identifier: String) -> String {
            AppLocale.$override.withValue(Locale(identifier: identifier)) {
                AppLocale.string("Settings")
            }
        }

        #expect(settingsTitle(for: "en") == "Settings")
        #expect(settingsTitle(for: "zh-Hans") == "设置")
        #expect(settingsTitle(for: "fr") == "Settings")
        #expect(settingsTitle(for: "ja") == "Settings")
        #expect(settingsTitle(for: "zh-Hant") == "Settings")
        #expect(settingsTitle(for: "zh-Hant-TW") == "Settings")
    }

    @Test func activeLanguageDisplayNameResolvesSupportedLocalesAndEnglishFallbacks() {
        let cases: [(String, String)] = [
            ("en", "English"),
            ("en_US", "English"),
            ("en_GB", "English"),
            ("en_CN", "English"),
            ("zh-Hans", "简体中文"),
            ("zh-Hans_CN", "简体中文"),
            ("zh-Hans_US", "简体中文"),
            ("zh_CN", "简体中文"),
            ("zh-Hant", "English"),
            ("zh-Hant_TW", "English"),
            ("zh-Hant_HK", "English"),
            ("zh_TW", "English"),
            ("fr", "English"),
            ("ja", "English"),
        ]

        for (identifier, expected) in cases {
            let locale = Locale(identifier: identifier)
            #expect(AppLocale.languageDisplayName(for: locale) == expected, "languageDisplayName for \(identifier)")
            let overridden = AppLocale.$override.withValue(locale) {
                AppLocale.activeLanguageDisplayName(
                    environmentLocale: Locale(identifier: "fr"),
                    preferredLocalizations: ["fr"]
                )
            }
            #expect(overridden == expected, "AppLocale.override activeLanguageDisplayName for \(identifier)")
        }

        // Without AppLocale.override, bundle preferred localizations drive the active UI language,
        // while an explicit non-default SwiftUI environment locale takes precedence for tests/previews.
        #expect(AppLocale.activeLanguageDisplayName(preferredLocalizations: ["en"]) == "English")
        #expect(AppLocale.activeLanguageDisplayName(preferredLocalizations: ["zh-Hans"]) == "简体中文")
        #expect(AppLocale.activeLanguageDisplayName(preferredLocalizations: ["Base", "zh-Hans"]) == "简体中文")
        #expect(AppLocale.activeLanguageDisplayName(preferredLocalizations: ["zh-Hant"]) == "English")
        #expect(AppLocale.activeLanguageDisplayName(preferredLocalizations: ["fr"]) == "English")
        #expect(AppLocale.activeLanguageDisplayName(preferredLocalizations: ["ja"]) == "English")

        #expect(
            AppLocale.activeLanguageDisplayName(
                environmentLocale: .current,
                preferredLocalizations: ["zh-Hans"]
            ) == "简体中文"
        )
        #expect(
            AppLocale.activeLanguageDisplayName(
                environmentLocale: .current,
                preferredLocalizations: ["en"]
            ) == "English"
        )
        #expect(
            AppLocale.activeLanguageDisplayName(
                environmentLocale: Locale(identifier: "zh-Hans"),
                preferredLocalizations: ["en"]
            ) == "简体中文"
        )
        #expect(
            AppLocale.activeLanguageDisplayName(
                environmentLocale: Locale(identifier: "zh-Hant"),
                preferredLocalizations: ["zh-Hans"]
            ) == "English"
        )
    }

    @Test func disambiguatedHomographsResolveDistinctTranslations() {
        AppLocale.$override.withValue(Self.en) {
            #expect(AppLocale.string(LocalizedStringResource("mission.question.dismiss", defaultValue: "Dismiss")) == "Dismiss")
            #expect(AppLocale.string(LocalizedStringResource("sidebar.action.pin", defaultValue: "Pin")) == "Pin")
            #expect(AppLocale.string("PIN") == "PIN")
            #expect(SidebarViewMode.active.title == "Active")
            #expect(AppLocale.string(LocalizedStringResource("route.status.active", defaultValue: "Active")) == "Active")
            #expect(AppLocale.string(LocalizedStringResource("route.relay.active", defaultValue: "Active")) == "Active")
            #expect(AppLocale.string(LocalizedStringResource("workspace.tab", defaultValue: "Tab")) == "Tab")
            #expect(TerminalKeyRole.tab.title == "Tab")
            #expect(AppLocale.string("Paired") == "Paired")
            #expect(AppLocale.string(LocalizedStringResource("host.detail.paired_at", defaultValue: "Paired")) == "Paired")
            #expect(AppLocale.string("New") == "New")
            #expect(AppLocale.string(LocalizedStringResource("route.update.new", defaultValue: "New")) == "New")
            #expect(AppLocale.string(LocalizedStringResource("computer.status.offline_direct", defaultValue: "Offline · Direct")) == "Offline · Direct")
        }

        AppLocale.$override.withValue(Self.zhHans) {
            #expect(AppLocale.string(LocalizedStringResource("mission.question.dismiss", defaultValue: "Dismiss")) == "忽略")
            #expect(AppLocale.string(LocalizedStringResource("sidebar.action.pin", defaultValue: "Pin")) == "置顶")
            #expect(AppLocale.string("PIN") == "PIN")
            #expect(SidebarViewMode.active.title == "活动")
            #expect(AppLocale.string(LocalizedStringResource("route.status.active", defaultValue: "Active")) == "当前")
            #expect(AppLocale.string(LocalizedStringResource("route.relay.active", defaultValue: "Active")) == "当前")
            #expect(AppLocale.string(LocalizedStringResource("workspace.tab", defaultValue: "Tab")) == "标签页")
            #expect(TerminalKeyRole.tab.title == "Tab")
            #expect(AppLocale.string("Paired") == "已配对")
            #expect(AppLocale.string(LocalizedStringResource("host.detail.paired_at", defaultValue: "Paired")) == "配对时间")
            #expect(AppLocale.string("New") == "新建")
            #expect(AppLocale.string(LocalizedStringResource("route.update.new", defaultValue: "New")) == "新增")
            #expect(AppLocale.string(LocalizedStringResource("computer.status.offline_direct", defaultValue: "Offline · Direct")) == "离线 · 直连")
        }
    }

    // MARK: - Plurals (0 / 1 / 2 counts) and spoken accessibility labels

    @MainActor
    @Test func countsAndPluralsFormatAcrossZeroOneAndTwoInBothLanguages() async throws {
        AppLocale.$override.withValue(Self.en) {
            #expect(ScopeSummary(count: 0, state: nil).text == "No sessions")
            #expect(ScopeSummary(count: 1, state: .needsYou(1)).text == "1 session · 1 needs you")
            #expect(ScopeSummary(count: 2, state: .needsYou(2)).text == "2 sessions · 2 need you")

            #expect(LinkGroupToggle.accessibilityLabel(count: 0) == "0 linked missions")
            #expect(LinkGroupToggle.accessibilityLabel(count: 1) == "1 linked mission")
            #expect(LinkGroupToggle.accessibilityLabel(count: 2) == "2 linked missions")

            #expect(AppLocale.string("\(0) agents") == "0 agents")
            #expect(AppLocale.string("\(1) agents") == "1 agent")
            #expect(AppLocale.string("\(2) agents") == "2 agents")

            #expect(AppLocale.string("\(1) pending questions") == "1 pending question")
            #expect(AppLocale.string("\(2) pending questions") == "2 pending questions")
            #expect(MissionHeader(viewName: "Feed", glyph: .needsYou, otherNeedsYou: false, stopped: false, pendingAskCount: 2).accessibilityState == "2 pending questions")

            #expect(AppLocale.string("Stop all \(1) running slots?") == "Stop the running slot?")
            #expect(AppLocale.string("Stop all \(2) running slots?") == "Stop all 2 running slots?")

            #expect(AppLocale.string("\(1) issues") == "1 issue")
            #expect(AppLocale.string("\(2) issues") == "2 issues")
            #expect(AppLocale.string("\(1) paired computers offline") == "1 paired computer offline")
            #expect(AppLocale.string("\(2) paired computers offline") == "2 paired computers offline")

            #expect(AppLocale.string(LocalizedStringResource("pane.position", defaultValue: "\(1) of \(1) panes")) == "1 of 1 pane")
            #expect(AppLocale.string(LocalizedStringResource("pane.position", defaultValue: "\(2) of \(3) panes")) == "2 of 3 panes")
        }

        AppLocale.$override.withValue(Self.zhHans) {
            #expect(ScopeSummary(count: 0, state: nil).text == "无会话")
            #expect(ScopeSummary(count: 1, state: .needsYou(1)).text == "1 个会话 · 1 项需处理")
            #expect(ScopeSummary(count: 2, state: .needsYou(2)).text == "2 个会话 · 2 项需处理")

            #expect(LinkGroupToggle.accessibilityLabel(count: 0) == "0 个关联任务")
            #expect(LinkGroupToggle.accessibilityLabel(count: 1) == "1 个关联任务")
            #expect(LinkGroupToggle.accessibilityLabel(count: 2) == "2 个关联任务")

            #expect(AppLocale.string("\(0) agents") == "0 个智能体")
            #expect(AppLocale.string("\(1) agents") == "1 个智能体")
            #expect(AppLocale.string("\(2) agents") == "2 个智能体")

            #expect(AppLocale.string("\(1) pending questions") == "1 个待处理问题")
            #expect(AppLocale.string("\(2) pending questions") == "2 个待处理问题")
            #expect(MissionHeader(viewName: "动态", glyph: .needsYou, otherNeedsYou: false, stopped: false, pendingAskCount: 2).accessibilityState == "2 个待处理问题")

            #expect(AppLocale.string("Stop all \(1) running slots?") == "停止运行中的 1 个槽位？")
            #expect(AppLocale.string("Stop all \(2) running slots?") == "停止运行中的 2 个槽位？")

            #expect(AppLocale.string("\(1) issues") == "1 项异常")
            #expect(AppLocale.string("\(2) issues") == "2 项异常")
            #expect(AppLocale.string("\(1) paired computers offline") == "1 台已配对电脑离线")
            #expect(AppLocale.string("\(2) paired computers offline") == "2 台已配对电脑离线")

            #expect(AppLocale.string(LocalizedStringResource("pane.position", defaultValue: "\(1) of \(1) panes")) == "第 1/1 个窗格")
            #expect(AppLocale.string(LocalizedStringResource("pane.position", defaultValue: "\(2) of \(3) panes")) == "第 2/3 个窗格")
        }

        // Exercise ProjectDeleteSummary with singular and plural counts plus a project name matching a catalog key.
        let single = ProjectDeleteSummary(
            projectID: "settings-proj",
            projectName: "Settings",
            computerName: "Mac Studio",
            folderPath: "~/repos/Settings",
            chats: 1,
            runningChats: 1,
            missions: 0,
            runningMissions: 0,
            terminals: 1,
            runningTerminals: 0,
            force: true
        )
        let plural = ProjectDeleteSummary(
            projectID: "archive-proj",
            projectName: "Archive",
            computerName: "Mac Studio",
            folderPath: nil,
            chats: 2,
            runningChats: 2,
            missions: 2,
            runningMissions: 2,
            terminals: 2,
            runningTerminals: 0,
            force: true
        )

        AppLocale.$override.withValue(Self.en) {
            #expect(single.title == "Delete Settings and stop 1 chat?")
            #expect(single.message.contains("1 chat is still working."))
            #expect(single.message.contains("Archives 1 chat in Settings; restore it from Archived on Mac Studio."))
            #expect(single.message.contains("1 terminal is deleted for good."))

            #expect(plural.title == "Delete Archive and stop 2 chats and 2 missions?")
            #expect(plural.message.contains("2 chats and 2 missions are still working."))
            #expect(plural.message.contains("2 terminals are deleted for good."))
        }

        AppLocale.$override.withValue(Self.zhHans) {
            // Literal project names "Settings" and "Archive" must NOT be translated into "设置" / "归档".
            #expect(single.title == "删除 Settings 并停止 1 个对话？")
            #expect(!single.title.contains("设置"))
            #expect(single.message.contains("Settings"))
            #expect(single.message.contains("Mac Studio"))

            #expect(plural.title.contains("Archive"))
            #expect(!plural.title.contains("归档"))
            #expect(plural.title.contains("2 个对话"))
            #expect(plural.title.contains("2 个任务"))
            #expect(plural.message.contains("2 个终端"))
        }

        // Verify HostStore.paneAccessibilityValue produces localized spoken labels in both languages.
        let overview = MockData.overview(for: MockData.mac)
        let connection = MockConnection(overview: overview)
        let host = HostStore(
            computer: .init(id: MockData.mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true),
            pairing: nil,
            connection: connection
        )
        host.start()
        defer { Task { await host.stop() } }
        for _ in 0..<200 where host.overview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let splitTab = try #require(overview.tabs.first { $0.panes.sessionIDs.count > 1 })
        let firstPane = try #require(splitTab.panes.sessionIDs.first)

        let enPaneA11y = AppLocale.$override.withValue(Self.en) {
            host.paneAccessibilityValue(splitTab, selected: firstPane, paneIndex: 0, paneCount: splitTab.panes.sessionIDs.count)
        }
        let zhPaneA11y = AppLocale.$override.withValue(Self.zhHans) {
            host.paneAccessibilityValue(splitTab, selected: firstPane, paneIndex: 0, paneCount: splitTab.panes.sessionIDs.count)
        }
        #expect(enPaneA11y.contains("1 of \(splitTab.panes.sessionIDs.count) panes"))
        #expect(zhPaneA11y.contains("第 1/\(splitTab.panes.sessionIDs.count) 个窗格"))
    }

    // MARK: - Handles/choices with punctuation, literal titles, sender recognition, question lifecycle, and exact answers

    @MainActor
    @Test func punctuationHandlesCatalogKeyTitlesSenderRecognitionAndQuestionLifecycleUnderChinese() async throws {
        let mac = MockData.mac
        let missionID = MissionID(host: mac, local: "562")
        let punctHandle = "lead.v2_%@"
        let punctChoice = #"Ship %s "%@" [100%]"#
        let keyChoice = "Settings"

        AppLocale.$override.withValue(Self.zhHans) {
            // Internal "you" sender stays "you" in data, maps to "human" avatar seed, and renders as "你".
            #expect(Hosts.feedSender("human") == "you")
            #expect(MissionFeedStyle.avatarSeed("you") == "human")
            #expect(MissionFeedStyle.senderName("you") == "你")
            #expect(MissionFeedStyle.senderName(punctHandle) == "@\(punctHandle)")
            #expect(MissionFeedStyle.outcomeDetail(sender: "you", reason: "Settings %@") == "你 · Settings %@")
            #expect(MissionFeedStyle.outcomeDetail(sender: punctHandle, reason: "Keep %lld") == "@\(punctHandle) · Keep %lld")
            #expect(DemoFeedAskOutcome.formatAnswerText(choice: punctChoice, note: "Archive") == #"\#(punctChoice) — Archive"#)

            // Literal title matching a catalog key in signal caption stays verbatim while caption translates.
            let started = Hosts.feedSignal(
                signal: "mission_start",
                payload: .object(["title": .string("Settings")]),
                defaultSender: nil,
                defaultTarget: nil
            )
            #expect(started.kind == "SIGNAL")
            #expect(started.text == "任务已开始：Settings")
            #expect(!started.text.contains("设置"))

            // Unknown signal name and payload remain verbatim.
            let unknownSignal = Hosts.feedSignal(
                signal: "custom_host_signal",
                payload: .object(["detail": .string("Archive %@")]),
                defaultSender: nil,
                defaultTarget: nil
            )
            #expect(unknownSignal.kind == "SIGNAL")
            #expect(unknownSignal.text.contains("custom_host_signal"))
        }

        // Full question lifecycle under zh-Hans: dismiss -> reopen -> answer with exact punctuation/catalog-key choice.
        try await AppLocale.$override.withValue(Self.zhHans) {
            try await AppLocale.$timeZoneOverride.withValue(TimeZone(identifier: "Asia/Shanghai")!) {
                let ask1 = Companion.Ask(
                    question: "q-punct",
                    from: punctHandle,
                    prompt: "Settings: ship %@ now?",
                    choices: [punctChoice, keyChoice]
                )
                var overview = MockData.overview(for: mac)
                overview.missions[0].asks = [ask1]
                overview.missions[0].title = "Archive"

                let startSig = try JSONValue.object([
                    "id": .string("e00"), "ts": .string("2026-12-23T20:05:00Z"), "from": .string("system"),
                    "to": .array([]), "kind": .string("signal"), "signal": .string("mission_start"),
                    "payload": .object(["title": .string("Archive")])
                ]).decode(Companion.FeedEntry.self)
                let humanMsg = try JSONValue.object([
                    "id": .string("e01"), "ts": .string("2026-12-23T20:06:00Z"), "from": .string("human"),
                    "to": .array([]), "kind": .string("message"), "text": .string("Settings")
                ]).decode(Companion.FeedEntry.self)
                let askEntry = try JSONValue.object([
                    "id": .string("e02"), "ts": .string("2026-12-23T20:07:00Z"), "from": .string(punctHandle),
                    "to": .array([]), "kind": .string("ask"), "question": .string("q-punct"),
                    "prompt": .string("Settings: ship %@ now?"),
                    "choices": .array([.string(punctChoice), .string(keyChoice)])
                ]).decode(Companion.FeedEntry.self)

                let account = try await MockAccount([
                    .init(
                        id: mac,
                        name: "MacBook Pro",
                        overview: overview,
                        feeds: ["562": .init(goal: "Settings", entries: [startSig, humanMsg, askEntry], before: nil)]
                    )
                ]).start()
                defer { account.finish() }

                let hosts = account.hosts
                let host = try #require(hosts.computer(mac))
                let conn = account.connection(mac)
                await host.loadFeed("562")

                let initialFeed = hosts.feed(for: missionID)
                // Internal kinds and "you" sender remain unchanged in zh-Hans.
                #expect(initialFeed.map(\.kind) == ["SIGNAL", "GOAL", nil, "ASK"])
                #expect(initialFeed[0].text == "任务已开始：Archive")
                #expect(initialFeed[1].text == "Settings")
                #expect(initialFeed[2].sender == "you")
                #expect(initialFeed[2].text == "Settings")
                #expect(initialFeed[3].sender == punctHandle)
                #expect(initialFeed[3].ask?.choices == [punctChoice, keyChoice])

                // Dismiss -> pending empties and ask folds to dismissed.
                #expect(await hosts.dismissQuestion(.init(host: mac, local: "q-punct"), in: missionID))
                #expect(hosts.pendingQuestions(for: missionID).isEmpty)
                #expect(hosts.feed(for: missionID).last?.ask?.outcome == .dismissed)

                // Reopen -> ask returns to pending.
                #expect(await hosts.reopenQuestion(.init(host: mac, local: "q-punct"), in: missionID))
                #expect(hosts.pendingQuestions(for: missionID).map(\.id.local) == ["q-punct"])

                // Answer with exact punctuation + format-specifier choice -> wire payload carries the untouched string.
                #expect(await hosts.answer(.init(host: mac, local: "q-punct"), choice: punctChoice))
                #expect(hosts.pendingQuestions(for: missionID).isEmpty)
                #expect(hosts.feed(for: missionID).last?.ask?.outcome == .answered(choice: punctChoice, note: nil))

                let sentMessages = await conn.messages
                let sentAnswers = sentMessages.compactMap { message -> Companion.AnswerRequest? in
                    if case .answer(let req) = message { return req }
                    return nil
                }
                #expect(sentAnswers.last?.question == "q-punct")
                #expect(sentAnswers.last?.text == punctChoice)
            }
        }
    }

    // MARK: - Local vs host errors and deleteProject force/refresh behavior under Chinese

    @MainActor
    @Test func localErrorsTranslateWhileHostErrorsAndForceDeleteLogicStayIntact() async throws {
        AppLocale.$override.withValue(Self.zhHans) {
            #expect(ServiceFailure(code: "resource_exhausted", message: "raw").errorDescription == "Runner Hub 繁忙，请稍后重试。")
            #expect(PairingLinkError.invalidFormat.message == "请输入有效的 runner://pair 链接。")
            #expect(RoutePolicyError.notPaired.errorDescription == "此电脑尚未配对。")
            #expect(ConnectionState.wrongPin.message == "配对凭据被拒绝。")
            #expect(DirectProbeResult.fromChannelReject(.wrongPin) == .rejected("电脑拒绝了验证探测。"))
        }

        // Exercise TerminalSession with companion host errors and notRunning under zh-Hans:
        // host prose stays verbatim (never replaced by the Hub fallback), while notRunning still marks closed.
        try await AppLocale.$override.withValue(Self.zhHans) {
            let hostProse = ServiceFailure(code: "failed", message: "Terminal PTY exited unexpectedly")
            let proseConnection = MockConnection(scripted: true, failure: hostProse)
            let terminal = TerminalSession(id: "s", connection: proseConnection)
            terminal.connectionChanged(.connected)
            terminal.attach(columns: 60, rows: 24)
            await terminal.drainCommands()
            #expect(terminal.error == "Terminal PTY exited unexpectedly")
            #expect(terminal.error != hostProse.errorDescription)

            let closedConnection = MockConnection(scripted: true, failure: ServiceFailure(code: "notRunning", message: "Session is not running"))
            let closingTerminal = TerminalSession(id: "s2", connection: closedConnection)
            closingTerminal.connectionChanged(.connected)
            closingTerminal.attach(columns: 60, rows: 24)
            await closingTerminal.drainCommands()
            #expect(closingTerminal.error == nil)
            #expect(closingTerminal.closed)

            // Exercise real HostClient request timeout -> TerminalSession error and probeActiveRoute timeout under zh-Hans.
            let hostPriv = Curve25519.KeyAgreement.PrivateKey()
            let phonePriv = Curve25519.KeyAgreement.PrivateKey()
            let pairing = PairedComputer(
                privateKey: phonePriv.rawRepresentation,
                publicKey: hostPriv.publicKey.rawRepresentation,
                name: "Silent Host",
                pairedAt: Date(timeIntervalSince1970: 1_800_000_000)
            )
            let route = ActiveRelayProbeScriptedRoute(hostPrivateKey: hostPriv.rawRepresentation, features: ["ping", "attach"])
            await route.setAnswerPings(false)
            let client = HostClient(
                route: route,
                routeKind: .relay,
                requestTimeout: 0.08,
                livenessTimeout: 30,
                pingInterval: 30,
                probeTimeout: 1
            )
            let connected = OSAllocatedUnfairLock(initialState: false)
            let runTask = Task {
                await client.run(secret: nil, pairing: pairing, name: "Silent Host", fingerprint: pairing.fingerprint) { event in
                    if case .state(.connected) = event {
                        connected.withLock { $0 = true }
                    }
                }
            }
            defer {
                Task { await client.stop() }
                runTask.cancel()
            }
            for _ in 0..<200 where !connected.withLock({ $0 }) {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(connected.withLock { $0 })

            let timedOutTerminal = TerminalSession(id: "s3", connection: client)
            timedOutTerminal.connectionChanged(.connected)
            timedOutTerminal.attach(columns: 60, rows: 24)
            await timedOutTerminal.drainCommands()
            #expect(timedOutTerminal.error == "电脑未及时响应。")

            let probeResult = await client.probeActiveRoute(.relay, timeout: 0.08)
            #expect(probeResult == .timedOut("连接 Runner 中继超时（1 秒）。"))
            #expect(probeResult?.isTimedOut == true)

            await client.stop()
            _ = await runTask.result
        }

        // Exercise HostStore.deleteProject under zh-Hans: raw "running" detection triggers .needsForce,
        // refresh failure translates only the iPhone wrapper, and plain host error stays verbatim.
        try await AppLocale.$override.withValue(Self.zhHans) {
            var initial = MockData.overview(for: MockData.mac)
            for id in ["draft-email", "web-preview"] {
                initial.sessions[id]?.status = WireValue(.stopped)
            }
            let connection = MockConnection(overview: initial)
            let host = HostStore(
                computer: .init(id: MockData.mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true),
                pairing: nil,
                connection: connection
            )
            host.start()
            defer { Task { await host.stop() } }
            for _ in 0..<200 where host.state != .connected || host.overview == nil {
                try await Task.sleep(for: .milliseconds(5))
            }

            // 1. Plain host refusal passes through verbatim.
            let missing = await host.deleteProject("nonexistent", force: false)
            #expect(missing == .failed("The project no longer exists."))

            // 2. Running refusal + failed overview refresh translates only the iPhone explanation.
            await connection.beforeNextDelete { overview in
                overview.sessions["draft-email"]?.status = WireValue(.working)
            }
            await connection.failNextOverview(.init(code: "timeout", message: "Request timed out"))
            let refreshFailure = await host.deleteProject("runner-web", force: false)
            guard case .refreshFailed(let combined) = refreshFailure else {
                Issue.record("Expected .refreshFailed, got \(refreshFailure)")
                return
            }
            #expect(combined.contains("无法刷新项目计数："))
            #expect(combined.contains("Request timed out"))
            #expect(combined.localizedCaseInsensitiveContains("running"))

            // 3. Running refusal with healthy overview refresh returns .needsForce even in zh-Hans.
            let needsForce = await host.deleteProject("runner-web", force: false)
            #expect(needsForce == .needsForce)
        }
    }

    @Test func effortLabelsPreserveCustomHostLabelsAndLocalizeFallbacksInBothLocales() {
        let catalog = Companion.Catalog(
            roles: [],
            runtimes: [
                .init(
                    name: "codex",
                    label: "Codex",
                    available: true,
                    nativeFork: true,
                    defaultModel: "gpt-5.3-codex",
                    defaultEffort: "high",
                    models: [.init(value: "gpt-5.3-codex", label: "GPT-5.3 Codex", supportedEfforts: nil)],
                    efforts: [
                        .init(value: "low", label: "Low", supportedEfforts: nil),
                        .init(value: "high", label: "   ", supportedEfforts: nil),
                        .init(value: "xhigh", label: "Extra High", supportedEfforts: nil),
                    ],
                    speeds: ["standard", "fast"]
                ),
                .init(
                    name: "claude",
                    label: "Claude Code",
                    available: true,
                    nativeFork: true,
                    defaultModel: "claude-opus-4-5",
                    defaultEffort: nil,
                    models: [.init(value: "claude-opus-4-5", label: "Opus 4.5", supportedEfforts: ["medium", "xhigh"])],
                    efforts: [],
                    speeds: []
                ),
            ],
            accounts: [],
            activeAccount: "",
            crews: [],
            projects: [],
            recentFolders: []
        )

        AppLocale.$override.withValue(Self.en) {
            // Non-empty host labels win in both role/slot details and New Chat options.
            #expect(TeamCatalog.effortDetailLabel("xhigh", runtime: "codex", in: catalog) == "Extra High")
            #expect(TeamCatalog.effortDetailLabel("low", runtime: "codex", in: catalog) == "Low")
            let codexOptions = NewSessionPickerCatalog.effortOptions(runtime: "codex", model: "", in: catalog)
            #expect(codexOptions.map(\.label) == ["Low", "High", "Extra High"])
            #expect(NewSessionPickerCatalog.selectedEffortLabel(runtime: "codex", model: "", effort: "xhigh", in: catalog) == "Extra High")

            // Blank or missing host labels fall back to localized app copy.
            #expect(TeamCatalog.effortDetailLabel("high", runtime: "codex", in: catalog) == "High")
            #expect(TeamCatalog.effortDetailLabel("xhigh", runtime: "claude", in: catalog) == "XHigh")
            let claudeOptions = NewSessionPickerCatalog.effortOptions(runtime: "claude", model: "claude-opus-4-5", in: catalog)
            #expect(claudeOptions.map(\.label) == ["Medium", "XHigh"])
        }

        AppLocale.$override.withValue(Self.zhHans) {
            // Non-empty host labels still take precedence verbatim in Simplified Chinese.
            #expect(TeamCatalog.effortDetailLabel("xhigh", runtime: "codex", in: catalog) == "Extra High")
            #expect(TeamCatalog.effortDetailLabel("low", runtime: "codex", in: catalog) == "Low")
            let codexOptions = NewSessionPickerCatalog.effortOptions(runtime: "codex", model: "", in: catalog)
            #expect(codexOptions.map(\.label) == ["Low", "高", "Extra High"])
            #expect(NewSessionPickerCatalog.selectedEffortLabel(runtime: "codex", model: "", effort: "xhigh", in: catalog) == "Extra High")

            // Blank or missing host labels localize cleanly in both role/slot details and New Chat.
            #expect(TeamCatalog.effortDetailLabel("high", runtime: "codex", in: catalog) == "高")
            #expect(TeamCatalog.effortDetailLabel("xhigh", runtime: "claude", in: catalog) == "极高")
            #expect(TeamCatalog.effortDetailLabel("medium", runtime: "claude", in: catalog) == "中")
            let claudeOptions = NewSessionPickerCatalog.effortOptions(runtime: "claude", model: "claude-opus-4-5", in: catalog)
            #expect(claudeOptions.map(\.label) == ["中", "极高"])
        }
    }

    // MARK: - Persisted preferences & locale-invariant action / accessibility identifiers

    @MainActor
    @Test func persistedPreferencesAndActionIdentifiersStayInvariantAcrossLocales() async throws {
        // Raw values and JSON encoding never depend on locale, while display titles localize.
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let appearance = AppearancePreferences(mode: .auto, lightTheme: .runnerLight, darkTheme: .runner, textSize: .extraLarge)
        let encodedAppearance = try AppLocale.$override.withValue(Self.zhHans) { try encoder.encode(appearance) }
        let jsonString = try #require(String(data: encodedAppearance, encoding: .utf8))
        #expect(jsonString.contains(#""Auto""#))
        #expect(jsonString.contains(#""XL""#))
        #expect(try decoder.decode(AppearancePreferences.self, from: encodedAppearance) == appearance)

        let terminalPrefs = TerminalPreferences(cursorStyle: .underline)
        let encodedTerminal = try AppLocale.$override.withValue(Self.zhHans) { try encoder.encode(terminalPrefs) }
        let terminalJSON = try #require(String(data: encodedTerminal, encoding: .utf8))
        #expect(!terminalJSON.contains("typing"))
        #expect(terminalJSON.contains(#""Underline""#))
        #expect(try decoder.decode(TerminalPreferences.self, from: encodedTerminal) == terminalPrefs)

        AppLocale.$override.withValue(Self.zhHans) {
            #expect(ThemeIntent.auto.rawValue == "Auto" && ThemeIntent.auto.title == "自动")
            #expect(ThemeIntent.light.rawValue == "Light" && ThemeIntent.light.title == "浅色")
            #expect(ThemeIntent.dark.rawValue == "Dark" && ThemeIntent.dark.title == "深色")
            #expect(UITextSizePreset.compact.rawValue == "Compact" && UITextSizePreset.compact.title == "紧凑")
            #expect(UITextSizePreset.default.rawValue == "Default" && UITextSizePreset.default.title == "默认")
            #expect(UITextSizePreset.large.rawValue == "Large" && UITextSizePreset.large.title == "大")
            #expect(UITextSizePreset.extraLarge.rawValue == "XL" && UITextSizePreset.extraLarge.title == "超大")
            #expect(TerminalCursorShape.block.rawValue == "Block" && TerminalCursorShape.block.title == "方块")
            #expect(TerminalCursorShape.bar.rawValue == "Bar" && TerminalCursorShape.bar.title == "竖线")
            #expect(TerminalCursorShape.underline.rawValue == "Underline" && TerminalCursorShape.underline.title == "下划线")
            #expect(SidebarViewMode.projects.rawValue == "projects" && SidebarViewMode.active.rawValue == "active")
            #expect(SidebarAction.pin.rawValue == "Pin" && SidebarAction.pin.title == "置顶")
            #expect(NewSessionKind.chat.rawValue == "New chat" && NewSessionKind.mission.rawValue == "New mission")

            // GlassMenu item identifiers stay stable while titles localize.
            let actionPage = GlassMenuPage.actions([.rename, .pin, .archive], tap: { _ in })
            let actionItems = actionPage.groups.flatMap { $0 }
            #expect(actionItems.map(\.id) == ["menu.rename", "menu.pin", "menu.archive"])
            #expect(actionItems.map(\.title) == ["重命名", "置顶", "归档"])

            let newPage = GlassMenuPage.new(nil, project: nil)
            let newIDs = newPage.groups.flatMap { $0 }.map(\.id)
            #expect(newIDs == ["menu.new.New chat", "menu.new.New mission", "menu.new.New terminal", "sessions.newProject", "sessions.scan"])

            // NewSessionSheet field accessibility identifiers stay stable.
            #expect(NewSessionSheet.ChatMenuField.agent.rowIdentifier == "new.agent")
            #expect(NewSessionSheet.ChatMenuField.agent.labelIdentifier == "new.label.agent")
            #expect(NewSessionSheet.ChatMenuField.model.optionIdentifier("") == "new.model.option.default")

            // UIKit terminal touch-selection UIAction identifiers stay stable while titles localize.
            let terminalView = DisplayTerminalView(frame: .zero)
            terminalView.canPaste = { true }
            let menuItems = terminalView.touchSelectionMenuItems(
                for: TerminalTouchSelectionMenuContext(sourcePoint: .zero, selectedText: "hello")
            )
            let actions = menuItems.compactMap { $0 as? UIAction }
            #expect(actions.map(\.identifier.rawValue) == ["terminal.copy", "terminal.selectAll", "terminal.paste"])
            #expect(actions.map(\.title) == ["复制", "全选", "粘贴"])
        }
    }

    // MARK: - Feed timestamps and offline last-seen thresholds

    @MainActor
    @Test func feedTimeConvertsUTCAcrossDayBoundaryRespectsClockPreferenceFractionalSecondsAndRejectsMalformed() throws {
        let shanghai = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        let newYork = try #require(TimeZone(identifier: "America/New_York"))

        // Spec example: 2026-12-23T20:05:00Z crosses into the next day in Shanghai (04:05 with 24-hour clock).
        #expect(Hosts.feedTime("2026-12-23T20:05:00Z", timeZone: shanghai, locale: Self.enGB) == "04:05")
        #expect(Hosts.feedTime("2026-12-23T20:05:00Z", timeZone: shanghai, locale: Self.zhHans) == "04:05")

        // 12-hour vs 24-hour formatting on the same timestamp, including explicit hour-cycle overrides.
        let usTime = Hosts.feedTime("2026-12-23T20:05:00Z", timeZone: utc, locale: Self.enUS)
        #expect(usTime.contains("8:05") && usTime.localizedCaseInsensitiveContains("PM"))
        #expect(Hosts.feedTime("2026-12-23T20:05:00Z", timeZone: utc, locale: Self.enGB) == "20:05")
        var us24Components = Locale.Components(identifier: "en_US")
        us24Components.hourCycle = .zeroToTwentyThree
        #expect(Hosts.feedTime("2026-12-23T20:05:00Z", timeZone: shanghai, locale: Locale(components: us24Components)) == "04:05")

        // Fractional seconds (milliseconds, microseconds, nanoseconds).
        #expect(Hosts.feedTime("2026-12-23T20:05:00.123Z", timeZone: shanghai, locale: Self.enGB) == "04:05")
        #expect(Hosts.feedTime("2026-12-23T20:05:00.123456Z", timeZone: shanghai, locale: Self.enGB) == "04:05")
        #expect(Hosts.feedTime("2026-12-23T20:05:00.123456789Z", timeZone: shanghai, locale: Self.enGB) == "04:05")

        // Valid leap day and explicit numeric offsets.
        #expect(Hosts.feedTime("2024-02-29T20:05:00Z", timeZone: shanghai, locale: Self.enGB) == "04:05")
        #expect(Hosts.feedTime("2026-12-24T04:05:00+08:00", timeZone: utc, locale: Self.enGB) == "20:05")
        #expect(Hosts.feedTime("2026-12-23T15:05:00-05:00", timeZone: newYork, locale: Self.enGB) == "15:05")

        // Malformed, trailing-garbage, impossible-calendar, and empty timestamps omit the time
        // and fall back cleanly in Hosts.offline and TopologyLayout.shortOfflineAge.
        let invalidTimestamps = [
            "",
            "   ",
            "not-a-timestamp",
            "2026-13-45T99:99:99Z",
            "2026-12-23T20:05:00Zgarbage",
            "2026-12-23T20:05:00.123Zbad",
            "2026-02-30T20:05:00Z",
            "2026-02-29T20:05:00Z",
            "2026-04-31T20:05:00Z",
            "2026-12-23T20:05:00.Z",
            "2026-12-23T20:05:00+25:00",
            "2026-12-23T20:05:00",
        ]
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for bad in invalidTimestamps {
            #expect(Hosts.feedTime(bad, timeZone: utc, locale: Self.enGB) == "", "Expected empty feedTime for '\(bad)'")
            #expect(Hosts.feedTime(bad, timeZone: shanghai, locale: Self.zhHans) == "", "Expected empty zh-Hans feedTime for '\(bad)'")
            AppLocale.$override.withValue(Self.en) {
                #expect(Hosts.offline(seen: bad, now: now) == "Offline", "Expected no-date Offline fallback for '\(bad)'")
                #expect(TopologyLayout.shortOfflineAge(seen: bad, now: now) == nil, "Expected nil compact age for '\(bad)'")
            }
            AppLocale.$override.withValue(Self.zhHans) {
                #expect(Hosts.offline(seen: bad, now: now) == "离线", "Expected no-date 离线 fallback for '\(bad)'")
                #expect(TopologyLayout.shortOfflineAge(seen: bad, now: now) == nil, "Expected nil zh-Hans compact age for '\(bad)'")
            }
        }
    }

    @MainActor
    @Test func offlineLastSeenThresholdsMatchSpecInEnglishAndChinese() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func ts(_ secondsAgo: TimeInterval) -> String {
            ISO8601DateFormatter().string(from: now.addingTimeInterval(-secondsAgo))
        }

        AppLocale.$override.withValue(Self.en) {
            #expect(Hosts.offline(seen: ts(0), now: now) == "Offline · seen just now")
            #expect(Hosts.offline(seen: ts(59), now: now) == "Offline · seen just now")
            #expect(Hosts.offline(seen: ts(60), now: now) == "Offline · seen 1 min ago")
            #expect(Hosts.offline(seen: ts(5 * 60), now: now) == "Offline · seen 5 min ago")
            #expect(Hosts.offline(seen: ts(59 * 60), now: now) == "Offline · seen 59 min ago")
            #expect(Hosts.offline(seen: ts(60 * 60), now: now) == "Offline · seen 1 h ago")
            #expect(Hosts.offline(seen: ts(23 * 3600), now: now) == "Offline · seen 23 h ago")
            #expect(Hosts.offline(seen: ts(24 * 3600), now: now) == "Offline · seen 1 d ago")
            #expect(Hosts.offline(seen: ts(3 * 86_400), now: now) == "Offline · seen 3 d ago")
            #expect(Hosts.offline(seen: "2027-01-15T07:59:30.789Z", now: ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z")!) == "Offline · seen just now")
            #expect(Hosts.offline(seen: nil, now: now) == "Offline")
            #expect(Hosts.offline(seen: "garbage", now: now) == "Offline")
        }

        AppLocale.$override.withValue(Self.zhHans) {
            #expect(Hosts.offline(seen: ts(0), now: now) == "离线 · 刚刚在线")
            #expect(Hosts.offline(seen: ts(59), now: now) == "离线 · 刚刚在线")
            #expect(Hosts.offline(seen: ts(60), now: now) == "离线 · 最后在线 1 分钟前")
            #expect(Hosts.offline(seen: ts(5 * 60), now: now) == "离线 · 最后在线 5 分钟前")
            #expect(Hosts.offline(seen: ts(59 * 60), now: now) == "离线 · 最后在线 59 分钟前")
            #expect(Hosts.offline(seen: ts(60 * 60), now: now) == "离线 · 最后在线 1 小时前")
            #expect(Hosts.offline(seen: ts(23 * 3600), now: now) == "离线 · 最后在线 23 小时前")
            #expect(Hosts.offline(seen: ts(24 * 3600), now: now) == "离线 · 最后在线 1 天前")
            #expect(Hosts.offline(seen: ts(3 * 86_400), now: now) == "离线 · 最后在线 3 天前")
            #expect(Hosts.offline(seen: "2027-01-15T07:59:30.789Z", now: ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z")!) == "离线 · 刚刚在线")
            #expect(Hosts.offline(seen: nil, now: now) == "离线")
            #expect(Hosts.offline(seen: "garbage", now: now) == "离线")
        }
    }

    // MARK: - Narrow 375 pt XL + Accessibility Dynamic Type layout regressions (zh-Hans)

    @MainActor
    @Test func narrowLargeTextSignInLayout() async throws {
        try await checkNarrowLayout(signIn: true)
    }

    @MainActor
    @Test func narrowLargeTextPendingBarComposerAndComposePanelLayouts() async throws {
        try await checkNarrowLayout(signIn: false)
    }

    @MainActor
    private func checkNarrowLayout(signIn: Bool) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 375, height: 667)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        func findA11y(identifier: String, in root: AnyObject) -> NSObject? {
            if let obj = root as? NSObject,
               let id = obj.value(forKey: "accessibilityIdentifier") as? String,
               id == identifier {
                return obj
            }
            if let obj = root as? NSObject {
                if let elements = obj.accessibilityElements {
                    for child in elements {
                        if let found = findA11y(identifier: identifier, in: child as AnyObject) { return found }
                    }
                } else {
                    let count = obj.accessibilityElementCount()
                    if count != NSNotFound && count > 0 {
                        for idx in 0..<count {
                            if let child = obj.accessibilityElement(at: idx),
                               let found = findA11y(identifier: identifier, in: child as AnyObject) {
                                return found
                            }
                        }
                    }
                }
            }
            if let view = root as? UIView {
                for sub in view.subviews {
                    if let found = findA11y(identifier: identifier, in: sub) { return found }
                }
            }
            return nil
        }

        func findScrollView(in view: UIView) -> UIScrollView? {
            if let sv = view as? UIScrollView { return sv }
            for sub in view.subviews {
                if let found = findScrollView(in: sub) { return found }
            }
            return nil
        }

        func findNavBar(in view: UIView) -> UINavigationBar? {
            if let bar = view as? UINavigationBar { return bar }
            for sub in view.subviews {
                if let found = findNavBar(in: sub) { return found }
            }
            return nil
        }

        func frame(of element: NSObject) -> CGRect {
            if let view = element as? UIView {
                return view.convert(view.bounds, to: window)
            }
            return element.accessibilityFrame
        }

        func waitFor(_ predicate: () -> Bool) async -> Bool {
            for _ in 0..<80 {
                window.setNeedsLayout()
                window.layoutIfNeeded()
                if predicate() { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return predicate()
        }

        func checkSignIn() async throws {
            // 1. SignInView at 375 pt + XL + AX1 scrolls cleanly and never overlaps the navigation bar.
            let signInDomain = "signin-layout-\(UUID().uuidString.lowercased())"
            let signInSuite = "SignInLayoutTests.\(UUID().uuidString)"
            let signInDefaults = UserDefaults(suiteName: signInSuite)!
            let signInKeychain = KeychainStore(service: signInSuite)
            let origin = "https://\(signInDomain).test"
            DiscoveryStubHTTP.register(domain: signInDomain) { request in
                if request.url?.path.hasSuffix("StartEnrollment") == true {
                    return (200, Data(#"{"deviceCode":"dev-1","userCode":"BCDF-GHJK","verificationUri":"\#(origin)/add","verificationUriComplete":"\#(origin)/add?code=BCDF-GHJK","expiresIn":600,"interval":60}"#.utf8))
                }
                return (200, Data(#"{"state":"ENROLLMENT_STATE_PENDING"}"#.utf8))
            }
            defer {
                DiscoveryStubHTTP.unregister(domain: signInDomain)
                signInDefaults.removePersistentDomain(forName: signInSuite)
                try? signInKeychain.deleteDeviceCredential()
                try? signInKeychain.savePendingSignOuts([])
            }
            let sessionConfig = URLSessionConfiguration.ephemeral
            sessionConfig.protocolClasses = [DiscoveryStubHTTP.self]
            let accountService = AccountService(origin: URL(string: origin)!, session: URLSession(configuration: sessionConfig))
            let accountStore = AccountStore(service: accountService, keychain: signInKeychain, presentWebSession: false, sleep: { _ in
                try await Task.sleep(for: .seconds(60))
            })
            let signInHosts = Hosts(defaults: signInDefaults, service: accountService, keychain: signInKeychain, account: accountStore)
            accountStore.signIn()
            for _ in 0..<100 where accountStore.enrollment == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(accountStore.enrollment != nil)
            defer { accountStore.cancel() }

            window.rootViewController = UIHostingController(
                rootView: SignInView()
                    .environment(signInHosts)
                    .environment(\.locale, Self.zhHans)
                    .environment(\.uiTextSize, .extraLarge)
                    .environment(\.dynamicTypeSize, .accessibility1)
            )
            #expect(await waitFor {
                findA11y(identifier: "signIn.title", in: window) != nil
                    && findA11y(identifier: "signIn.instructions", in: window) != nil
                    && findA11y(identifier: "signIn.alternateDevice", in: window) != nil
            })
            if let navBar = findNavBar(in: window) {
                _ = await waitFor {
                    guard let title = findA11y(identifier: "signIn.title", in: window) else { return false }
                    return frame(of: title).minY >= navBar.convert(navBar.bounds, to: window).maxY - 1
                }
            }
            #expect(findScrollView(in: window) != nil, "SignInView must scroll at large text sizes")
            let titleFrame = frame(of: try #require(findA11y(identifier: "signIn.title", in: window)))
            let instructionsFrame = frame(of: try #require(findA11y(identifier: "signIn.instructions", in: window)))
            let sameCodeFrame = frame(of: try #require(findA11y(identifier: "signIn.sameCode", in: window)))
            let altDeviceFrame = frame(of: try #require(findA11y(identifier: "signIn.alternateDevice", in: window)))
            if let navBar = findNavBar(in: window) {
                let navFrame = navBar.convert(navBar.bounds, to: window)
                #expect(titleFrame.minY >= navFrame.maxY - 1, "Approve title must sit below the navigation bar")
            }
            #expect(titleFrame.maxX <= 375.5 && instructionsFrame.maxX <= 375.5)
            #expect(instructionsFrame.height > 45, "Timed instructions must wrap instead of compressing to a single ellipsized line")
            #expect(sameCodeFrame.height > 30 && altDeviceFrame.height > 30)
        }

        try await AppLocale.$override.withValue(Self.zhHans) {
            if signIn { return try await checkSignIn() }

            // 2. MissionView pending bar and composer at 375 pt + XL + AX1 and AX5 keep Jump and composer controls inside bounds.
            let mac = MockData.mac
            let missionID = MissionID(host: mac, local: "562")
            let ask1 = Companion.Ask(question: "q1", from: "coder", prompt: "QA pending 1 · 等待确认", choices: ["One (A)!", "Two?"])
            let ask2 = Companion.Ask(question: "q2", from: "coder", prompt: "QA pending 2 · 等待确认", choices: ["Yes", "No"])
            var overview = MockData.overview(for: mac)
            overview.missions[0].asks = [ask1, ask2]
            var entries: [Companion.FeedEntry] = [
                try JSONValue.object([
                    "id": .string("e000"), "ts": .string("2026-12-23T01:00:00Z"), "from": .string("coder"),
                    "to": .array([]), "kind": .string("ask"), "question": .string("q1"),
                    "prompt": .string("QA pending 1 · 等待确认"), "choices": .array([.string("One (A)!"), .string("Two?")])
                ]).decode(Companion.FeedEntry.self)
            ]
            for i in 1...18 {
                entries.append(try JSONValue.object([
                    "id": .string(String(format: "m%02d", i)), "ts": .string("2026-12-23T01:01:00Z"),
                    "from": .string("coder"), "to": .array([]), "kind": .string("message"),
                    "text": .string("Filler message \(i) with enough lines to scroll past the first ask card.")
                ]).decode(Companion.FeedEntry.self))
            }
            entries.append(try JSONValue.object([
                "id": .string("e099"), "ts": .string("2026-12-23T01:02:00Z"), "from": .string("coder"),
                "to": .array([]), "kind": .string("ask"), "question": .string("q2"),
                "prompt": .string("QA pending 2 · 等待确认"), "choices": .array([.string("Yes"), .string("No")])
            ]).decode(Companion.FeedEntry.self))

            let missionAccount = try await MockAccount([
                .init(id: mac, name: "MacBook Pro", overview: overview, feeds: ["562": .init(entries: entries, before: nil)])
            ]).start()
            defer { missionAccount.finish() }
            let host = try #require(missionAccount.hosts.computer(mac))
            await host.loadFeed("562")

            for dt: DynamicTypeSize in [.accessibility1, .accessibility5] {
                window.rootViewController = UIHostingController(
                    rootView: MissionView(id: missionID)
                        .environment(missionAccount.hosts)
                        .environment(\.locale, Self.zhHans)
                        .environment(\.uiTextSize, .extraLarge)
                        .environment(\.dynamicTypeSize, dt)
                )
                #expect(await waitFor {
                    findA11y(identifier: "mission.askJump", in: window) != nil
                        && findA11y(identifier: "mission.recipient", in: window) != nil
                        && findA11y(identifier: "mission.message", in: window) != nil
                        && findA11y(identifier: "mission.send", in: window) == nil
                }, "Expected pending bar Jump button and composer at \(dt)")

                let prevFrame = frame(of: try #require(findA11y(identifier: "mission.askPrev", in: window)))
                let nextFrame = frame(of: try #require(findA11y(identifier: "mission.askNext", in: window)))
                let jumpFrame = frame(of: try #require(findA11y(identifier: "mission.askJump", in: window)))
                #expect(prevFrame.minX >= 0 && prevFrame.maxX <= 375.5)
                #expect(nextFrame.minX >= 0 && nextFrame.maxX <= 375.5)
                #expect(jumpFrame.minX >= 0 && jumpFrame.maxX <= 375.5 && jumpFrame.width > 30, "Jump control must stay inside 375 pt viewport at \(dt)")

                let recipientFrame = frame(of: try #require(findA11y(identifier: "mission.recipient", in: window)))
                let messageFrame = frame(of: try #require(findA11y(identifier: "mission.message", in: window)))
                #expect(recipientFrame.minX >= 0 && recipientFrame.maxX <= 375.5 && recipientFrame.height >= 44)
                #expect(messageFrame.minX >= recipientFrame.maxX - 1 && messageFrame.maxX <= 375.5)
                #expect(messageFrame.width >= 240, "The empty pill leaves room to type at \(dt)")
            }

            let mission = try #require(missionAccount.hosts.mission(missionID))
            let composer = MissionComposer()
            composer.address(mission.slots.first)
            composer.message = "请看这张截图。\n请比较第二张。"
            window.rootViewController = UIHostingController(rootView:
                MissionComposerBar(mission: mission, host: host, store: missionAccount.hosts, composer: composer,
                                   composing: .constant(false), onConfirmedSend: { _ in })
                    .frame(width: 359)
                    .environment(\.locale, Self.zhHans)
            )
            try #require(await waitFor { findA11y(identifier: "mission.send", in: window) != nil })
            let plus = frame(of: try #require(findA11y(identifier: "mission.recipient", in: window)))
            let send = frame(of: try #require(findA11y(identifier: "mission.send", in: window)))
            let editor = frame(of: try #require(findA11y(identifier: "mission.message", in: window)))
            #expect(plus.width >= 44 && send.width >= 44 && abs(plus.midY - send.midY) <= 1)
            #expect(abs(plus.minX - (375 - send.maxX)) <= 1)
            #expect(editor.minX >= plus.maxX && editor.maxX <= send.minX && editor.width > 90)

            // 3. TerminalComposePanel at 375 pt + XL + AX1 and AX5 stacks the Return hint full-width above Cancel and Send,
            // and expands the Send capsule to enclose its scaled text glyphs cleanly even under constrained height.
            let composeHandle = TerminalComposeHandle()
            for (dt, minSendHeight): (DynamicTypeSize, CGFloat) in [(.accessibility1, 40), (.accessibility5, 60)] {
                window.rootViewController = UIHostingController(
                    rootView: VStack(spacing: 0) {
                        Color.black
                        TerminalComposePanel(
                            draft: .constant("留"),
                            prose: false,
                            handle: composeHandle,
                            autoFocus: false,
                            canSend: true,
                            onCancel: {},
                            onSend: {}
                        )
                    }
                    .frame(width: 375, height: 340)
                    .environment(\.locale, Self.zhHans)
                    .environment(\.uiTextSize, .extraLarge)
                    .environment(\.dynamicTypeSize, dt)
                )
                #expect(await waitFor {
                    findA11y(identifier: "terminal.compose.hint", in: window) != nil
                        && findA11y(identifier: "terminal.compose.cancel", in: window) != nil
                        && findA11y(identifier: "terminal.compose.send", in: window) != nil
                })
                let hintElement = try #require(findA11y(identifier: "terminal.compose.hint", in: window))
                let hintFrame = frame(of: hintElement)
                let cancelFrame = frame(of: try #require(findA11y(identifier: "terminal.compose.cancel", in: window)))
                let composeSendFrame = frame(of: try #require(findA11y(identifier: "terminal.compose.send", in: window)))
                #expect(hintElement.accessibilityLabel == "整段粘贴后发送回车")
                #expect(hintFrame.minX >= 0 && hintFrame.maxX <= 375.5 && hintFrame.width >= 180)
                #expect(hintFrame.maxY <= cancelFrame.minY + 1, "Compose hint must stack above Cancel/Send at \(dt)")
                #expect(cancelFrame.maxX < composeSendFrame.minX && composeSendFrame.maxX <= 375.5)
                #expect(composeSendFrame.height >= minSendHeight, "Send capsule must grow to wrap its scaled glyphs at \(dt), got \(composeSendFrame.height)")
            }
        }
    }

    // MARK: - In-app language persistence, live AppLocale slot, feed projections, UIKit labels, and SwiftUI propagation

    @MainActor
    @Test func inAppLanguagePersistenceActiveLocalePrecedenceUIKitLabelsAndFeedProjections() async throws {
        #expect(AppLanguage.system.rawValue == "system")
        #expect(AppLanguage.english.rawValue == "en")
        #expect(AppLanguage.simplifiedChinese.rawValue == "zh-Hans")
        #expect(AppLanguage.allCases == [.system, .english, .simplifiedChinese])

        let suite = "InAppLanguagePersistence.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        // Unknown/corrupt persisted values cleanly default to .system without writing AppleLanguages.
        defaults.set("zh-Hant", forKey: "appLanguage.v1")
        let initial = Hosts(defaults: defaults, keychain: KeychainStore(service: suite))
        #expect(initial.language == .system)
        #expect(defaults.persistentDomain(forName: suite)?["AppleLanguages"] == nil)

        try await AppLocale.withIsolatedActiveLocale {
            let systemResolved = AppLocale.systemLanguageDisplayName()
            let systemIsChinese = systemResolved == "简体中文"
            let systemPrefix = systemIsChinese ? "跟随系统" : "System"

            let store = Hosts(defaults: defaults, keychain: KeychainStore(service: suite), syncsAppLocale: true)
            #expect(store.language == .system)
            #expect(AppLocale.activeLocale == nil)
            #expect(store.languageRowDetail(preferredLocalizations: ["en"]) == "\(systemPrefix) · English")
            #expect(store.languageRowDetail(preferredLocalizations: ["zh-Hant"]) == "\(systemPrefix) · English")
            #expect(store.languageRowDetail(preferredLocalizations: ["fr"]) == "\(systemPrefix) · English")
            #expect(store.languageRowDetail(preferredLocalizations: ["zh-Hans"]) == "\(systemPrefix) · 简体中文")
            AppLocale.$override.withValue(Locale(identifier: "zh-Hant")) {
                #expect(store.languageRowDetail() == "System · English")
            }

            // Start explicit-switch checks in .english so assertions never assume the test host runs in English.
            store.language = .english
            let terminalView = DisplayTerminalView(frame: .zero)
            let composeView = TerminalComposeTextView()
            #expect(terminalView.accessibilityLabel == "Terminal, scroll to explore output")
            #expect(composeView.accessibilityLabel == "Compose draft")

            // Switch to Simplified Chinese: persists, updates AppLocale, formats dates/lists/plurals, and updates UIKit labels.
            store.language = .simplifiedChinese
            #expect(defaults.string(forKey: "appLanguage.v1") == "zh-Hans")
            #expect(defaults.persistentDomain(forName: suite)?["AppleLanguages"] == nil)
            #expect(AppLocale.activeLocale == Locale(identifier: "zh-Hans"))
            #expect(AppLocale.string("Settings") == "设置")
            #expect(AppLocale.string("\(2) agents") == "2 个智能体")
            #expect(AppLocale.formatList(["Alpha", "Beta"]) == "Alpha和Beta")
            #expect(AppLocale.activeLanguageDisplayName(preferredLocalizations: ["en"]) == "简体中文")
            #expect(store.languageRowDetail(preferredLocalizations: ["en"]) == "简体中文")
            // System option subtitle still reflects the underlying iOS language, not the active in-app override.
            #expect(store.resolvedSystemLanguage(preferredLocalizations: ["en"]) == "English")
            #expect(AppLanguage.system.subtitle(resolvedSystemLanguage: store.resolvedSystemLanguage(preferredLocalizations: ["en"])) == "跟随 iPhone · English")
            #expect(AppLanguage.english.title == "English")
            #expect(AppLanguage.english.subtitle(resolvedSystemLanguage: "English") == "英语")
            #expect(AppLanguage.simplifiedChinese.title == "简体中文")
            #expect(AppLanguage.simplifiedChinese.subtitle(resolvedSystemLanguage: "English") == "简体中文")
            #expect(terminalView.accessibilityLabel == "终端，滚动以浏览输出")
            #expect(composeView.accessibilityLabel == "草稿输入框")

            let sampleDate = Date(timeIntervalSince1970: 1_792_962_000) // 2026-10-25 UTC
            let utc = try #require(TimeZone(secondsFromGMT: 0))
            let zhDate = AppLocale.abbreviatedDate(sampleDate, timeZone: utc)
            #expect(zhDate.contains("2026") && zhDate.contains("10") && zhDate.contains("25") && zhDate.contains("年"))

            // @TaskLocal AppLocale.override stays strictly above AppLocale.activeLocale.
            AppLocale.$override.withValue(Self.en) {
                #expect(AppLocale.current == Self.en)
                #expect(AppLocale.string("Settings") == "Settings")
                #expect(AppLocale.activeLanguageDisplayName(preferredLocalizations: ["zh-Hans"]) == "English")
            }
            #expect(AppLocale.string("Settings") == "设置")

            // Reloading from the same UserDefaults restores .simplifiedChinese and applies activeLocale on load.
            AppLocale.setActiveLocale(nil)
            let reloaded = Hosts(defaults: defaults, keychain: KeychainStore(service: suite), syncsAppLocale: true)
            #expect(reloaded.language == .simplifiedChinese)
            #expect(AppLocale.activeLocale == Locale(identifier: "zh-Hans"))
            #expect(AppLocale.string("Language") == "语言")

            // Switch to explicit English on a simulated Chinese iPhone.
            reloaded.language = .english
            #expect(defaults.string(forKey: "appLanguage.v1") == "en")
            #expect(AppLocale.activeLocale == Locale(identifier: "en"))
            #expect(AppLocale.string("Settings") == "Settings")
            #expect(AppLocale.string("\(2) agents") == "2 agents")
            #expect(AppLocale.formatList(["Alpha", "Beta"]) == "Alpha and Beta")
            let enDate = AppLocale.abbreviatedDate(sampleDate, timeZone: utc)
            #expect(enDate.contains("Oct") && enDate.contains("2026"))
            #expect(reloaded.languageRowDetail(preferredLocalizations: ["zh-Hans"]) == "English")
            #expect(reloaded.resolvedSystemLanguage(preferredLocalizations: ["zh-Hans"]) == "简体中文")
            #expect(AppLanguage.system.subtitle(resolvedSystemLanguage: reloaded.resolvedSystemLanguage(preferredLocalizations: ["zh-Hans"])) == "Follows iPhone · 简体中文")
            #expect(AppLanguage.english.subtitle(resolvedSystemLanguage: "简体中文") == "English")
            #expect(AppLanguage.simplifiedChinese.subtitle(resolvedSystemLanguage: "简体中文") == "Simplified Chinese")
            #expect(terminalView.accessibilityLabel == "Terminal, scroll to explore output")
            #expect(composeView.accessibilityLabel == "Compose draft")

            // NonEchoingPairingLinkField updates its UIKit accessibilityLabel on language switches.
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let previousKey = scene.keyWindow
            let fieldWindow = UIWindow(windowScene: scene)
            fieldWindow.frame = CGRect(x: 0, y: 0, width: 320, height: 100)
            let fieldHost = UIHostingController(
                rootView: NonEchoingPairingLinkField(
                    placeholder: "runner://pair",
                    isDisabled: false,
                    textColor: .label,
                    placeholderColor: .secondaryLabel,
                    tintColor: .systemGreen,
                    font: .preferredFont(forTextStyle: .body),
                    clearToken: 0,
                    submitToken: 0,
                    hasInput: .constant(false),
                    onTypingChanged: {},
                    onSubmit: { _ in }
                )
            )
            fieldWindow.rootViewController = fieldHost
            fieldWindow.makeKeyAndVisible()
            defer {
                fieldWindow.isHidden = true
                fieldWindow.rootViewController = nil
                previousKey?.makeKey()
            }
            @MainActor func pump(_ target: UIWindow) {
                target.setNeedsLayout()
                target.layoutIfNeeded()
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
                target.setNeedsLayout()
                target.layoutIfNeeded()
            }
            @MainActor func findLinkField(in view: UIView) -> NonEchoingLinkTextField? {
                if let f = view as? NonEchoingLinkTextField { return f }
                for sub in view.subviews {
                    if let found = findLinkField(in: sub) { return found }
                }
                return nil
            }
            pump(fieldWindow)
            let mountedLinkField = try #require(findLinkField(in: fieldWindow))
            #expect(mountedLinkField.accessibilityLabel == "Pairing link")
            reloaded.language = .simplifiedChinese
            fieldHost.rootView = NonEchoingPairingLinkField(
                placeholder: "runner://pair",
                isDisabled: false,
                textColor: .label,
                placeholderColor: .secondaryLabel,
                tintColor: .systemGreen,
                font: .preferredFont(forTextStyle: .body),
                clearToken: 0,
                submitToken: 0,
                hasInput: .constant(false),
                onTypingChanged: {},
                onSubmit: { _ in }
            )
            pump(fieldWindow)
            #expect(mountedLinkField.accessibilityLabel == "配对链接")

            // Switch back to .system: activeLocale clears and preserves system hour-cycle formatting.
            reloaded.language = .system
            #expect(defaults.string(forKey: "appLanguage.v1") == "system")
            #expect(AppLocale.activeLocale == nil)
            #expect(AppLocale.current == Locale.current)
            #expect(reloaded.effectiveLocale == Locale.autoupdatingCurrent)
            let expectedSystemTime = AppLocale.shortTime(from: Date(timeIntervalSince1970: 1_798_056_300), timeZone: utc, locale: .current)
            #expect(AppLocale.shortTime(from: Date(timeIntervalSince1970: 1_798_056_300), timeZone: utc) == expectedSystemTime)

            // Live switching refreshes cached HostStore mission feed projections across all hosts.
            let mac = MockData.mac
            let startSig = try JSONValue.object([
                "id": .string("e-start"), "ts": .string("2026-12-23T20:05:00Z"), "from": .string("system"),
                "to": .array([]), "kind": .string("signal"), "signal": .string("mission_start"),
                "payload": .object(["title": .string("Live Switch")])
            ]).decode(Companion.FeedEntry.self)
            let account = try await MockAccount([
                .init(
                    id: mac,
                    name: "MacBook Pro",
                    overview: MockData.overview(for: mac),
                    feeds: ["562": .init(entries: [startSig], before: nil)]
                )
            ], syncsAppLocale: true).start()
            defer { account.finish() }

            let liveHosts = account.hosts
            let host = try #require(liveHosts.computer(mac))
            await host.loadFeed("562")
            let projection = host.feedProjection(for: "562")
            let expectedSystemStart = systemIsChinese ? "任务已开始：Live Switch" : "Mission started: Live Switch"
            #expect(projection.events.first?.text == expectedSystemStart)

            liveHosts.language = .english
            #expect(projection.events.first?.text == "Mission started: Live Switch")

            liveHosts.language = .simplifiedChinese
            #expect(projection.events.first?.text == "任务已开始：Live Switch")

            liveHosts.language = .english
            #expect(projection.events.first?.text == "Mission started: Live Switch")

            liveHosts.language = .system
            #expect(AppLocale.activeLocale == nil)
            #expect(projection.events.first?.text == expectedSystemStart)
        }

        // Isolated test scope must never leak global AppLocale.activeLocale state.
        #expect(AppLocale.activeLocale == nil)
    }

    @MainActor
    @Test func retainedSidebarRefreshAndSignOutErrorsReLocalizeAfterLanguageSwitchWithoutRetrying() async throws {
        try await AppLocale.withIsolatedActiveLocale {
            let suite = "RetainedErrorsRelocalize.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            let baseKeychain = KeychainStore(service: suite)
            try baseKeychain.saveDeviceCredential("active-cred")
            let failingKeychain = KeychainStore.failingOnce(service: suite, account: "device")
            let accountStore = AccountStore(service: AccountService(), keychain: failingKeychain, presentWebSession: false)
            let store = Hosts(defaults: defaults, keychain: failingKeychain, account: accountStore, syncsAppLocale: true)
            defer {
                try? baseKeychain.deleteDeviceCredential()
                try? baseKeychain.savePendingSignOuts([])
                defaults.removePersistentDomain(forName: suite)
            }

            // 1. Failed sign-out note re-localizes when switching language without retrying sign-out.
            store.language = .english
            #expect(accountStore.beginSignOut() == .failed)
            #expect(accountStore.signOutMessage == "Couldn’t remove the device credential. Try signing out again.")

            store.language = .simplifiedChinese
            #expect(accountStore.signOutMessage == "无法移除设备凭据。请重试退出登录。")

            store.language = .english
            #expect(accountStore.signOutMessage == "Couldn’t remove the device credential. Try signing out again.")

            // 2. HostStore delete-project refresh failure & retry-refresh failure re-localize without retrying,
            // preserving raw server text and force/retry semantics.
            var initial = MockData.overview(for: MockData.mac)
            for id in ["draft-email", "web-preview"] {
                initial.sessions[id]?.status = WireValue(.stopped)
            }
            let connection = MockConnection(overview: initial)
            let host = HostStore(
                computer: .init(id: MockData.mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true),
                pairing: nil,
                connection: connection
            )
            host.start()
            defer { Task { await host.stop() } }
            for _ in 0..<200 where host.state != .connected || host.overview == nil {
                try await Task.sleep(for: .milliseconds(5))
            }

            await connection.beforeNextDelete { overview in
                overview.sessions["draft-email"]?.status = WireValue(.working)
            }
            await connection.failNextOverview(.init(code: "timeout", message: "Request timed out"))
            let refreshFailure = await host.deleteProject("runner-web", force: false)
            guard case .refreshFailed(let initialCombined) = refreshFailure else {
                Issue.record("Expected .refreshFailed, got \(refreshFailure)")
                return
            }
            #expect(host.sidebarError == initialCombined)
            #expect(host.sidebarError?.contains("Couldn’t refresh project counts: Request timed out") == true)
            #expect(host.sidebarError?.localizedCaseInsensitiveContains("running") == true)

            store.language = .simplifiedChinese
            #expect(host.sidebarError?.contains("无法刷新项目计数：Request timed out") == true)
            #expect(host.sidebarError?.localizedCaseInsensitiveContains("running") == true)

            store.language = .english
            #expect(host.sidebarError?.contains("Couldn’t refresh project counts: Request timed out") == true)

            // Retry refresh failure also re-localizes when switching language without retrying again.
            await connection.failNextOverview(.init(code: "timeout", message: "Gateway timeout"))
            #expect(await host.refreshOverviewAfterDeleteFailure() == false)
            #expect(host.sidebarError == "Couldn’t refresh project counts: Gateway timeout")

            store.language = .simplifiedChinese
            #expect(host.sidebarError == "无法刷新项目计数：Gateway timeout")

            store.language = .english
            #expect(host.sidebarError == "Couldn’t refresh project counts: Gateway timeout")
        }
        #expect(AppLocale.activeLocale == nil)
    }

    @MainActor
    @Test func liveLanguageSwitchPropagatesAcrossContentViewSheetsMissionFeedAndStoppedOverlay() async throws {
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(true) }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        func pumpMainRunLoop(in target: UIWindow, rounds: Int = 8) {
            for _ in 0..<rounds {
                target.setNeedsLayout()
                target.layoutIfNeeded()
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.015))
            }
            target.setNeedsLayout()
            target.layoutIfNeeded()
        }

        func collectA11yLabels(in root: AnyObject) -> [String] {
            var out: [String] = []
            func walk(_ node: AnyObject) {
                if let obj = node as? NSObject {
                    if let label = obj.accessibilityLabel, !label.isEmpty {
                        out.append(label)
                    }
                    if let elements = obj.accessibilityElements {
                        for child in elements { walk(child as AnyObject) }
                    } else {
                        let count = obj.accessibilityElementCount()
                        if count != NSNotFound && count > 0 {
                            for idx in 0..<count {
                                if let child = obj.accessibilityElement(at: idx) { walk(child as AnyObject) }
                            }
                        }
                    }
                }
                if let view = node as? UIView {
                    for sub in view.subviews { walk(sub) }
                }
            }
            walk(root)
            return out
        }

        try await AppLocale.withIsolatedActiveLocale {
            let mac = MockData.mac
            let missionID = MissionID(host: mac, local: "562")
            let startSig = try JSONValue.object([
                "id": .string("e00"), "ts": .string("2026-12-23T20:05:00Z"), "from": .string("system"),
                "to": .array([]), "kind": .string("signal"), "signal": .string("mission_start"),
                "payload": .object(["title": .string("Locale Demo")])
            ]).decode(Companion.FeedEntry.self)
            let askEntry = try JSONValue.object([
                "id": .string("e01"), "ts": .string("2026-12-23T20:06:00Z"), "from": .string("coder"),
                "to": .array([]), "kind": .string("ask"), "question": .string("q-live"),
                "prompt": .string("Proceed with live switch?"),
                "choices": .array([.string("Ship"), .string("Wait")])
            ]).decode(Companion.FeedEntry.self)
            var overview = MockData.overview(for: mac)
            overview.missions[0].asks = [.init(question: "q-live", from: "coder", prompt: "Proceed with live switch?", choices: ["Ship", "Wait"])]

            let account = try await MockAccount([
                .init(
                    id: mac,
                    name: "MacBook Pro",
                    overview: overview,
                    feeds: ["562": .init(entries: [startSig, askEntry], before: "older-cursor")]
                )
            ], syncsAppLocale: true).start()
            defer { account.finish() }

            let store = account.hosts
            let host = try #require(store.computer(mac))
            await host.loadFeed("562")
            let systemIsChinese = AppLocale.systemLanguageDisplayName() == "简体中文"

            // 1. ContentView + presented sheet (.runnerSheetAppearance) live switch.
            store.language = .english
            let rootController = UIHostingController(rootView: ContentView().environment(store))
            window.rootViewController = rootController
            pumpMainRunLoop(in: window)

            store.account.showingSignIn = true
            for _ in 0..<25 where rootController.presentedViewController == nil {
                pumpMainRunLoop(in: window, rounds: 2)
            }
            let signInVC = try #require(rootController.presentedViewController)
            pumpMainRunLoop(in: window)
            #expect(collectA11yLabels(in: signInVC.view).contains { $0.contains("Approve this iPhone") })

            store.language = .simplifiedChinese
            pumpMainRunLoop(in: window)
            #expect(collectA11yLabels(in: signInVC.view).contains { $0.contains("批准此 iPhone") })

            store.language = .english
            pumpMainRunLoop(in: window)
            #expect(collectA11yLabels(in: signInVC.view).contains { $0.contains("Approve this iPhone") })

            store.language = .system
            pumpMainRunLoop(in: window)
            let expectedSystemSignInTitle = systemIsChinese ? "批准此 iPhone" : "Approve this iPhone"
            #expect(collectA11yLabels(in: signInVC.view).contains { $0.contains(expectedSystemSignInTitle) })

            store.account.cancel()
            for _ in 0..<25 where rootController.presentedViewController != nil {
                pumpMainRunLoop(in: window, rounds: 2)
            }

            // 2. MissionView (UIHostingConfiguration cells) + StoppedChatOverlayView (StoppedOverlayCardHost) live switch.
            struct MissionAndStoppedHarness: View {
                @Environment(Hosts.self) private var store
                let missionID: MissionID

                var body: some View {
                    VStack(spacing: 0) {
                        MissionView(id: missionID)
                        StoppedChatOverlayView(state: .card(.enabled), resume: {})
                            .frame(height: 240)
                    }
                    .environment(\.locale, store.effectiveLocale)
                }
            }

            store.language = .english
            window.rootViewController = UIHostingController(
                rootView: MissionAndStoppedHarness(missionID: missionID).environment(store)
            )
            pumpMainRunLoop(in: window, rounds: 10)
            let enLabels = collectA11yLabels(in: window)
            #expect(enLabels.contains { $0.contains("Needs your input") })
            #expect(enLabels.contains { $0.contains("Mission started: Locale Demo") })
            #expect(enLabels.contains { $0.contains("Chat stopped") })

            store.language = .simplifiedChinese
            pumpMainRunLoop(in: window, rounds: 10)
            let zhLabels = collectA11yLabels(in: window)
            #expect(zhLabels.contains { $0.contains("需要你输入") })
            #expect(zhLabels.contains { $0.contains("任务已开始：Locale Demo") })
            #expect(zhLabels.contains { $0.contains("对话已停止") })

            store.language = .system
            pumpMainRunLoop(in: window, rounds: 10)
            let sysLabels = collectA11yLabels(in: window)
            #expect(sysLabels.contains { $0.contains(systemIsChinese ? "需要你输入" : "Needs your input") })
            #expect(sysLabels.contains { $0.contains(systemIsChinese ? "任务已开始：Locale Demo" : "Mission started: Locale Demo") })
            #expect(sysLabels.contains { $0.contains(systemIsChinese ? "对话已停止" : "Chat stopped") })
        }
        #expect(AppLocale.activeLocale == nil)
    }
}
