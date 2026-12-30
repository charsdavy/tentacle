import Foundation
import Testing
import TentacleKit
import ConnectAPI
@testable import MultiPlatformKit

@Suite(.serialized)
struct LocalizationTests {
    private static func loadStringsTable(for language: AppLanguage) throws -> [String: String] {
        let bundle = L10n.bundle(for: language)
        let url = try #require(bundle.url(forResource: "Localizable", withExtension: "strings"))
        let data = try Data(contentsOf: url)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try #require(plist as? [String: String])
    }

    private static func formatSpecifiers(in template: String) -> [String] {
        let pattern = #"%(?:[0-9]+\$)?(?:[+\-#0]*)?(?:[0-9]+)?(?:\.[0-9]+)?(?:ll|l|hh|h|z|t|j)?[@dDuUxXoOfeEgGaAcCsSp]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(template.startIndex..., in: template)
        return regex.matches(in: template, range: range).compactMap { match in
            Range(match.range, in: template).map { String(template[$0]) }
        }
    }

    /// Normalizes sequential and positional specifiers (`%1$@`, `%2$lld`, `%@`) into an ordered list of type tokens
    /// so translations may reorder positional arguments while still verifying exact argument count and types.
    private static func normalizedArgumentTypes(in template: String) -> [String] {
        let specs = formatSpecifiers(in: template)
        var positional: [Int: String] = [:]
        var sequential: [String] = []
        for spec in specs {
            let body = String(spec.dropFirst()) // strip leading %
            if let dollarIndex = body.firstIndex(of: "$"),
               let position = Int(body[..<dollarIndex]) {
                let typeToken = String(body[body.index(after: dollarIndex)...])
                positional[position] = typeToken
            } else {
                sequential.append(body)
            }
        }
        if !positional.isEmpty {
            return (1...positional.count).compactMap { positional[$0] }
        }
        return sequential
    }

    @Test func allKeysExistAndHaveMatchingFormatSpecifiersAcrossAllLanguages() throws {
        let tables: [AppLanguage: [String: String]] = Dictionary(
            uniqueKeysWithValues: try AppLanguage.allCases.map { ($0, try Self.loadStringsTable(for: $0)) }
        )

        let expectedKeys = Set(L10nKey.allCases.map(\.rawValue))
        for language in AppLanguage.allCases {
            let table = try #require(tables[language])
            #expect(Set(table.keys) == expectedKeys, "Key mismatch for \(language.rawValue)")
        }

        let enTable = try #require(tables[.english])
        for key in L10nKey.allCases {
            let en = try #require(enTable[key.rawValue])
            let enTypes = Self.normalizedArgumentTypes(in: en)
            #expect(!en.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty en for \(key.rawValue)")
            #expect(en != key.rawValue, "Untranslated en for \(key.rawValue)")

            let cjkLanguages: Set<AppLanguage> = [.simplifiedChinese, .traditionalChinese, .japanese, .korean]
            for language in AppLanguage.allCases where language != .english {
                let value = try #require(tables[language]?[key.rawValue])
                #expect(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty \(language.rawValue) for \(key.rawValue)")
                #expect(value != key.rawValue, "Untranslated \(language.rawValue) for \(key.rawValue)")
                if cjkLanguages.contains(language) {
                    #expect(!value.contains("Connect"), "Untranslated Connect in \(language.rawValue) for \(key.rawValue): \(value)")
                } else {
                    #expect(value != "Connect", "Untranslated Connect in \(language.rawValue) for \(key.rawValue)")
                }

                let langTypes = Self.normalizedArgumentTypes(in: value)
                #expect(
                    langTypes == enTypes,
                    "Format specifier mismatch for \(key.rawValue) in \(language.rawValue): \(langTypes) vs en=\(enTypes)"
                )
            }
        }

        for language in AppLanguage.allCases {
            let prefix = L10n.string(.hostLocalPrefix, language: language, "")
            #expect(L10n.localHostPrefixes.contains(prefix), "Missing localHostPrefix for \(language.rawValue): \(prefix)")

            let defaultTabName = L10n.string(.workspaceDefaultTabName, language: language)
            #expect(TerminalTabTitle.defaultTitles.contains(defaultTabName), "Missing defaultTabName for \(language.rawValue): \(defaultTabName)")
        }
    }

    @Test func resolvesAllSupportedLanguageIdentifiersAndFallbacks() {
        #expect(AppLanguage.allCases == [
            .english,
            .simplifiedChinese,
            .traditionalChinese,
            .japanese,
            .korean,
            .german,
            .french,
            .spanish,
            .brazilianPortuguese,
        ])
        #expect(AppLanguage.english.nativeDisplayName == "English")
        #expect(AppLanguage.simplifiedChinese.nativeDisplayName == "简体中文")
        #expect(AppLanguage.traditionalChinese.nativeDisplayName == "繁體中文")
        #expect(AppLanguage.japanese.nativeDisplayName == "日本語")
        #expect(AppLanguage.korean.nativeDisplayName == "한국어")
        #expect(AppLanguage.german.nativeDisplayName == "Deutsch")
        #expect(AppLanguage.french.nativeDisplayName == "Français")
        #expect(AppLanguage.spanish.nativeDisplayName == "Español")
        #expect(AppLanguage.brazilianPortuguese.nativeDisplayName == "Português (Brasil)")

        #expect(AppLanguage.defaultLanguage == .english)
        #expect(AppLanguage.resolve(nil) == .english)
        #expect(AppLanguage.resolve("") == .english)
        #expect(AppLanguage.matched(nil) == nil)
        #expect(AppLanguage.matched("") == nil)
        #expect(AppLanguage.matched("ru-RU") == nil)
        #expect(AppLanguage.resolve("ru-RU") == .english)

        for id in ["en", "en-US", "en_GB", "EN"] {
            #expect(AppLanguage.resolve(id) == .english)
        }
        for id in ["zh", "zh-Hans", "zh-Hans-CN", "zh-CN", "zh-SG", "zh_CN"] {
            #expect(AppLanguage.resolve(id) == .simplifiedChinese)
        }
        for id in ["zh-Hant", "zh-Hant-TW", "zh-Hant-HK", "zh-Hant-MO", "zh-TW", "zh-HK", "zh-MO", "zh_TW"] {
            #expect(AppLanguage.resolve(id) == .traditionalChinese)
        }
        for id in ["ja", "ja-JP", "ja_JP", "JA"] {
            #expect(AppLanguage.resolve(id) == .japanese)
        }
        for id in ["ko", "ko-KR", "ko_KR", "KO"] {
            #expect(AppLanguage.resolve(id) == .korean)
        }
        for id in ["de", "de-DE", "de-AT", "de-CH", "de_DE"] {
            #expect(AppLanguage.resolve(id) == .german)
        }
        for id in ["fr", "fr-FR", "fr-CA", "fr-CH", "fr_FR"] {
            #expect(AppLanguage.resolve(id) == .french)
        }
        for id in ["es", "es-ES", "es-419", "es-MX", "es_ES"] {
            #expect(AppLanguage.resolve(id) == .spanish)
        }
        for id in ["pt", "pt-BR", "pt_BR", "pt-PT", "PT-BR"] {
            #expect(AppLanguage.resolve(id) == .brazilianPortuguese)
        }
    }

    // Serialize process-wide language changes with the other @MainActor UI fixtures.
    @MainActor
    @Test func dynamicLanguageSwitchingUpdatesLookupsAndModels() throws {
        let previous = L10n.currentLanguage
        defer { L10n.setLanguage(previous.rawValue) }

        L10n.setLanguage("zh-Hans")
        #expect(L10n.string(.settingsTabGeneral) == "通用")
        #expect(L10n.string(.settingsTabConnect) == "连接")
        #expect(L10n.string(.connectNavTitle) == "连接")
        #expect(L10n.localHostLabel(hostName: "Studio") == "本机 · Studio")
        #expect(L10n.sessionStateLabel("running") == "运行中")
        #expect(L10n.sessionStateLabel("dormant") == "待恢复")
        #expect(TerminalStatus.connected.localizedDescription == "已连接")
        #expect(L10n.localizedBackendError(code: "SESSION_LOST", message: "raw") == "终端会话已停止运行。")
        #expect(L10n.string(.terminalMobileRestoreWidth) == "恢复宽度")

        L10n.setLanguage("zh-Hant")
        #expect(L10n.string(.settingsTabGeneral) == "一般")
        #expect(L10n.string(.settingsTabConnect) == "連線")
        #expect(L10n.string(.connectNavTitle) == "連線")
        #expect(L10n.localHostLabel(hostName: "Studio") == "本機 · Studio")
        #expect(L10n.sessionStateLabel("running") == "執行中")
        #expect(L10n.sessionStateLabel("dormant") == "待還原")
        #expect(TerminalStatus.connected.localizedDescription == "已連線")
        #expect(L10n.localizedBackendError(code: "SESSION_LOST", message: "raw") == "終端機工作階段已停止執行。")
        #expect(L10n.string(.terminalMobileRestoreWidth) == "還原寬度")

        L10n.setLanguage("ja")
        #expect(L10n.string(.settingsTabGeneral) == "一般")
        #expect(L10n.string(.settingsTabConnect) == "接続")
        #expect(L10n.string(.connectNavTitle) == "接続")
        #expect(L10n.localHostLabel(hostName: "Studio") == "ローカル · Studio")
        #expect(L10n.sessionStateLabel("running") == "実行中")
        #expect(L10n.sessionStateLabel("dormant") == "復元可能")
        #expect(TerminalStatus.connected.localizedDescription == "接続済み")
        #expect(L10n.localizedBackendError(code: "SESSION_LOST", message: "raw") == "ターミナルセッションは既に停止しています。")
        #expect(L10n.string(.terminalMobileRestoreWidth) == "幅を戻す")

        L10n.setLanguage("en")
        #expect(L10n.string(.settingsTabGeneral) == "General")
        #expect(L10n.string(.settingsTabConnect) == "Connect")
        #expect(L10n.string(.connectNavTitle) == "Connect")
        #expect(L10n.localHostLabel(hostName: "Studio") == "Local · Studio")
        #expect(L10n.sessionStateLabel("running") == "Running")
        #expect(L10n.sessionStateLabel("dormant") == "Restorable")
        #expect(TerminalStatus.connected.localizedDescription == "Connected")
        #expect(L10n.localizedBackendError(code: "SESSION_LOST", message: "raw") == "Terminal session is no longer running.")
        #expect(L10n.string(.terminalMobileRestoreWidth) == "Restore")

        #expect(LocalSessionQuitPolicy.resolve(nil) == .keepAlive)
        #expect(LocalSessionQuitPolicy.resolve("unknown") == .keepAlive)
        #expect(LocalSessionQuitPolicy.resolve("preserveHistory") == .preserveHistory)
        #expect(LocalSessionQuitPolicy.resolve("closeAll") == .closeAll)

        let localConn = HostConnection(
            hostId: "local-1",
            baseURL: URL(string: "https://127.0.0.1:8443")!,
            token: "tok",
            displayName: "本机 · MacBook"
        )
        #expect(localConn.localizedDisplayLabel == "Local · MacBook")
        L10n.setLanguage("zh-Hans")
        #expect(localConn.localizedDisplayLabel == "本机 · MacBook")
        L10n.setLanguage("zh-Hant")
        #expect(localConn.localizedDisplayLabel == "本機 · MacBook")
        L10n.setLanguage("ja")
        #expect(localConn.localizedDisplayLabel == "ローカル · MacBook")
        L10n.setLanguage("ko")
        #expect(localConn.localizedDisplayLabel == "로컬 · MacBook")
        L10n.setLanguage("de")
        #expect(localConn.localizedDisplayLabel == "Lokal · MacBook")
        L10n.setLanguage("fr")
        #expect(localConn.localizedDisplayLabel == "Local · MacBook")
        L10n.setLanguage("es")
        #expect(localConn.localizedDisplayLabel == "Local · MacBook")
        L10n.setLanguage("pt-BR")
        #expect(localConn.localizedDisplayLabel == "Local · MacBook")

        let deLocalConn = HostConnection(
            hostId: "local-de",
            baseURL: URL(string: "https://127.0.0.1:8443")!,
            token: "tok",
            displayName: "Lokal · Studio"
        )
        let koLocalConn = HostConnection(
            hostId: "local-ko",
            baseURL: URL(string: "https://127.0.0.1:8443")!,
            token: "tok",
            displayName: "로컬 · Studio"
        )
        let jaLocalConn = HostConnection(
            hostId: "local-ja",
            baseURL: URL(string: "https://127.0.0.1:8443")!,
            token: "tok",
            displayName: "ローカル · Studio"
        )
        L10n.setLanguage("en")
        #expect(deLocalConn.localizedDisplayLabel == "Local · Studio")
        #expect(koLocalConn.localizedDisplayLabel == "Local · Studio")
        #expect(jaLocalConn.localizedDisplayLabel == "Local · Studio")

        L10n.setLanguage("zh-Hans")
        #expect(
            L10n.localizedHostPowerError("closed-display helper is unavailable; approve it in System Settings")
                == "合盖运行辅助服务当前未响应，请点击下方按钮重新注册。"
        )
        #expect(
            L10n.localizedHostPowerError("closed-display helper is not responding")
                == "合盖运行辅助服务当前未响应，请点击下方按钮重新注册。"
        )
        #expect(L10n.localizedHostPowerError("custom error") == "custom error")

        L10n.setLanguage("en")
        #expect(
            L10n.localizedHostPowerError("closed-display helper is unavailable; approve it in System Settings")
                == "Closed-display helper is not responding. Re-register it below to restore closed-display protection."
        )
        #expect(
            L10n.localizedHostPowerError("closed-display helper is not responding")
                == "Closed-display helper is not responding. Re-register it below to restore closed-display protection."
        )

        let suiteName = "tentacle.l10n.test.\(UUID().uuidString)"
        let isolatedDefaults = try #require(UserDefaults(suiteName: suiteName))
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        var notificationCount = 0
        let token = NotificationCenter.default.addObserver(
            forName: LocalizationStore.didChangeNotification,
            object: LocalizationStore.shared,
            queue: nil
        ) { _ in
            notificationCount += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        L10n.selectLanguage(.brazilianPortuguese, defaults: isolatedDefaults)
        #expect(L10n.currentLanguage == .brazilianPortuguese)
        #expect(isolatedDefaults.string(forKey: LocalizationStore.storageKey) == "pt-BR")
        #expect(isolatedDefaults.stringArray(forKey: "AppleLanguages") == ["pt-BR"])
        #expect(notificationCount == 1)
    }
}
