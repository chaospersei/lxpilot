import Foundation
import Testing
@testable import LxPilotCore

/// These tests never set `L10n.language`: it is process-wide and the other suites, which run in
/// parallel, read Russian text through it.
@Suite struct L10nTests {
    @Test func languageFollowsTheUsersListInOrder() {
        #expect(AppLanguage.preferred(from: ["ru-RU", "en-US"]) == .ru)
        #expect(AppLanguage.preferred(from: ["fr-CA"]) == .fr)
        #expect(AppLanguage.preferred(from: ["en"]) == .en)
        #expect(AppLanguage.preferred(from: ["de-DE", "fr-FR", "ru-RU"]) == .fr)
        #expect(AppLanguage.preferred(from: ["FR_fr"]) == .fr)
    }

    @Test func unknownLanguagesFallBackToEnglish() {
        #expect(AppLanguage.preferred(from: ["de-DE", "ja-JP"]) == .en)
        #expect(AppLanguage.preferred(from: []) == .en)
        #expect(AppLanguage.preferred(from: ["", "zh-Hans-CN"]) == .en)
    }

    @Test func aKeyIsTheLiteralWithPlaceholders() {
        let name = "Дом"
        let count = 3
        let key: L10nKey = "Сеть «\(name)» уже есть в списке."
        #expect(key.key == "Сеть «%@» уже есть в списке.")
        #expect(key.arguments == ["Дом"])
        let numbers: L10nKey = "\(count) из \(count + 1)"
        #expect(numbers.key == "%@ из %@")
        #expect(numbers.arguments == ["3", "4"])
        let plain: L10nKey = "Отмена"
        #expect(plain.key == "Отмена")
        #expect(plain.arguments.isEmpty)
    }

    @Test func russianIsTheSourceAndNeedsNoTable() {
        #expect(L10n.text("Сеть «\("Дом")» уже есть в списке.", in: .ru) == "Сеть «Дом» уже есть в списке.")
        #expect(L10n.text("Такой строки в таблице нет", in: .ru) == "Такой строки в таблице нет")
    }

    @Test func translationsTakeTheSameValues() {
        #expect(L10n.text("Отмена", in: .en) == "Cancel")
        #expect(L10n.text("Отмена", in: .fr) == "Annuler")
        #expect(L10n.text("Сеть «\("Home")» уже есть в списке.", in: .en) == "The network “Home” is already in the list.")
        #expect(L10n.text("Сеть «\("Home")» уже есть в списке.", in: .fr) == "Le réseau « Home » figure déjà dans la liste.")
        #expect(L10n.text("\("1.2 MB") из \("5 GB")", in: .fr) == "1.2 MB sur 5 GB")
    }

    @Test func aStringMissingFromTheTableStaysReadable() {
        #expect(L10n.text("Такой строки в таблице нет: \(7)", in: .en) == "Такой строки в таблице нет: 7")
        #expect(L10n.text("Такой строки в таблице нет: \(7)", in: .fr) == "Такой строки в таблице нет: 7")
    }

    @Test func placeholdersMayBeNumberedReorderedOrDropped() {
        #expect(L10n.fill("%@ of %@", with: ["a", "b"]) == "a of b")
        #expect(L10n.fill("%2$@ before %1$@", with: ["a", "b"]) == "b before a")
        #expect(L10n.fill("only %2$@", with: ["a", "b"]) == "only b")
        #expect(L10n.fill("100% of %@", with: ["a"]) == "100% of a")
        #expect(L10n.fill("%@ and %@", with: ["a"]) == "a and ")
        #expect(L10n.fill("no values", with: ["a"]) == "no values")
        // A value is put in as it is: a percent sign inside it is not a placeholder.
        #expect(L10n.fill("%@ then %@", with: ["%@", "b"]) == "%@ then b")
    }

    @Test func pluralsFollowTheRulesOfEachLanguage() {
        func form(_ n: Int, _ language: AppLanguage) -> String {
            L10n.plural(n, "правило", "правила", "правил", in: language)
        }
        #expect([1, 2, 5, 11, 21, 104].map { form($0, .ru) } == ["правило", "правила", "правил", "правил", "правило", "правила"])
        #expect([0, 1, 2, 21].map { form($0, .en) } == ["rules", "rule", "rules", "rules"])
        #expect([0, 1, 2, 21].map { form($0, .fr) } == ["règle", "règle", "règles", "règles"])
    }

    @Test func titlesOfTheModelsAreInTheTable() {
        for page in Page.allCases {
            let english = L10n.template(page.title, in: .en)
            #expect(english != page.title, "\(page.rawValue) has no English title")
        }
        #expect(L10n.template(ConfigBuilder.wifiDirectMode, in: .en) == "Direct (Wi-Fi)")
    }

    @Test func theTableIsConsistent() {
        var seen = Set<String>()
        for entry in L10nTable.all {
            #expect(seen.insert(entry.ru).inserted, "twice in the table: \(entry.ru)")
            let wanted = entry.ru.components(separatedBy: "%@").count - 1
            for translation in [entry.en, entry.fr] {
                #expect(!translation.isEmpty, "empty translation of: \(entry.ru)")
                let plain = translation.components(separatedBy: "%@").count - 1
                let numbered = translation.contains("$@")
                #expect(numbered || plain == wanted, "other values than the Russian string: \(translation)")
                #expect(translation.range(of: "[А-Яа-яЁё]", options: .regularExpression) == nil, "Cyrillic in: \(translation)")
                // The key ends a sentence or opens a list the same way in every language.
                #expect(entry.ru.hasSuffix("…") == translation.hasSuffix("…"), "ellipsis differs: \(translation)")
                #expect(entry.ru.hasPrefix(" ") == translation.hasPrefix(" "), "leading space differs: \(translation)")
            }
        }
        #expect(Set(L10nTable.plurals.map(\.one)).count == L10nTable.plurals.count)
    }

    @Test func settingsWrittenBeforeLanguagesStillLoad() throws {
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"mixedPort":7891}"#.utf8))
        #expect(old.language == nil)
        #expect(old.mixedPort == 7891)
        let chosen = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"language":"fr"}"#.utf8))
        #expect(chosen.language == .fr)
        // A language added by a later build must not reset everything else.
        let unknown = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"language":"de","mixedPort":7891}"#.utf8))
        #expect(unknown.language == nil)
        #expect(unknown.mixedPort == 7891)
    }

    @Test func theCommonGroupIsNamedByTheApp() {
        let common = RouteScenario(name: "Общие правила", isCommon: true)
        #expect(common.displayName == "Общие правила")
        #expect(RouteScenario(name: "Работа").displayName == "Работа")
    }
}
