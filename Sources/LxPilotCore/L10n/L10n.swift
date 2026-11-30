import Foundation
import Synchronization

/// Languages the interface is written in. Russian is the source: it is what the code says, and
/// the other two are looked up in `L10nTable`.
package enum AppLanguage: String, Codable, CaseIterable, Identifiable, Sendable {
    case ru, en, fr

    package var id: String { rawValue }

    /// The name a speaker of the language looks for, so it is never translated.
    package var nativeName: String {
        switch self {
        case .ru: return "Русский"
        case .en: return "English"
        case .fr: return "Français"
        }
    }

    /// The first language of the user's list that the app speaks, English when there is none:
    /// someone who reads neither Russian nor French is far more likely to read English.
    /// Identifiers are what `Locale.preferredLanguages` gives: "fr-CA", "ru-RU", "en".
    package static func preferred(from identifiers: [String]) -> AppLanguage {
        for identifier in identifiers {
            let code = identifier.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map { $0.lowercased() } ?? ""
            if let language = AppLanguage(rawValue: code) { return language }
        }
        return .en
    }
}

/// A translatable string as it is written in the code: `tr("«\(name)» уже есть в списке.")` gives
/// the key "«%@» уже есть в списке." and one argument. Taking only a literal is the point: the
/// keys can be collected from the sources and checked against the table.
package struct L10nKey: ExpressibleByStringInterpolation, Sendable {
    package let key: String
    package let arguments: [String]

    package init(key: String, arguments: [String] = []) {
        self.key = key
        self.arguments = arguments
    }

    package init(stringLiteral value: String) {
        key = value
        arguments = []
    }

    package init(stringInterpolation: Interpolation) {
        key = stringInterpolation.key
        arguments = stringInterpolation.arguments
    }

    package struct Interpolation: StringInterpolationProtocol {
        fileprivate var key = ""
        fileprivate var arguments: [String] = []

        package init(literalCapacity: Int, interpolationCount: Int) {
            key.reserveCapacity(literalCapacity + interpolationCount * 2)
        }

        package mutating func appendLiteral(_ literal: String) { key += literal }

        package mutating func appendInterpolation<T>(_ value: T) {
            key += L10n.placeholder
            arguments.append(String(describing: value))
        }
    }
}

package enum L10n {
    static let placeholder = "%@"

    /// Process-wide and read from any thread: errors are worded where they are thrown, which is
    /// often not the main actor. The source language until the app says otherwise.
    private static let current = Mutex(AppLanguage.ru)

    package static var language: AppLanguage {
        get { current.withLock { $0 } }
        set { current.withLock { $0 = newValue } }
    }

    /// For dates: the language of the interface with the region settings of the system, so that
    /// a French interface on a Mac set up for Russia still shows the 24-hour clock.
    package static var locale: Locale {
        let code = language.rawValue
        return Locale(identifier: Locale.current.region.map { "\(code)_\($0.identifier)" } ?? code)
    }

    private static let index: [String: L10nEntry] = Dictionary(L10nTable.all.map { ($0.ru, $0) }, uniquingKeysWith: { first, _ in first })
    private static let pluralIndex: [String: L10nPlural] = Dictionary(L10nTable.plurals.map { ($0.one, $0) }, uniquingKeysWith: { first, _ in first })

    /// A key missing from the table reads in Russian rather than disappearing; the rule check
    /// keeps that from happening in a build.
    package static func text(_ key: L10nKey, in language: AppLanguage) -> String {
        fill(template(key.key, in: language), with: key.arguments)
    }

    static func template(_ key: String, in language: AppLanguage) -> String {
        switch language {
        case .ru: return key
        case .en: return index[key]?.en ?? key
        case .fr: return index[key]?.fr ?? index[key]?.en ?? key
        }
    }

    /// `%@` takes the next argument, `%2$@` the second one: a translation may reorder them or
    /// leave one out.
    static func fill(_ template: String, with arguments: [String]) -> String {
        guard !arguments.isEmpty, template.contains("%") else { return template }
        var result = ""
        var next = 0
        var rest = Substring(template)
        while let percent = rest.firstIndex(of: "%") {
            result += rest[..<percent]
            let after = rest[rest.index(after: percent)...]
            if after.hasPrefix("@") {
                if next < arguments.count { result += arguments[next] }
                next += 1
                rest = after.dropFirst()
            } else if let digit = after.first, let position = digit.wholeNumberValue, position > 0, after.dropFirst().hasPrefix("$@") {
                if position <= arguments.count { result += arguments[position - 1] }
                rest = after.dropFirst(3)
            } else {
                result += "%"
                rest = after
            }
        }
        return result + rest
    }

    /// The noun in the form the number asks for. Russian has three forms and they come from the
    /// call; English and French have two and come from the table, found by the first form.
    package static func plural(_ n: Int, _ one: String, _ few: String, _ many: String, in language: AppLanguage) -> String {
        switch language {
        case .ru:
            let m10 = n % 10, m100 = n % 100
            if m10 == 1 && m100 != 11 { return one }
            if (2...4).contains(m10) && !(12...14).contains(m100) { return few }
            return many
        case .en:
            guard let forms = pluralIndex[one]?.en else { return one }
            return n == 1 ? forms.one : forms.other
        case .fr:
            guard let forms = pluralIndex[one]?.fr else { return one }
            return n < 2 ? forms.one : forms.other   // French counts zero as singular
        }
    }
}

/// The string in the language of the interface.
package func tr(_ text: L10nKey) -> String {
    L10n.text(text, in: L10n.language)
}

/// The noun in the form the number asks for: `plural(3, "правило", "правила", "правил")`.
package func plural(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
    L10n.plural(n, one, few, many, in: L10n.language)
}

package struct L10nEntry: Sendable {
    package let ru: String
    package let en: String
    package let fr: String

    package init(_ ru: String, en: String, fr: String) {
        self.ru = ru
        self.en = en
        self.fr = fr
    }
}

package struct L10nPlural: Sendable {
    package struct Forms: Sendable {
        package let one: String
        package let other: String
    }

    package let one: String
    package let en: Forms
    package let fr: Forms

    package init(_ one: String, en: (String, String), fr: (String, String)) {
        self.one = one
        self.en = Forms(one: en.0, other: en.1)
        self.fr = Forms(one: fr.0, other: fr.1)
    }
}

extension Date {
    /// `formatted(date:time:)` in the language of the interface rather than of the system: month
    /// names next to translated labels must be in the same language.
    package func shown(date: Date.FormatStyle.DateStyle, time: Date.FormatStyle.TimeStyle) -> String {
        formatted(Date.FormatStyle(date: date, time: time).locale(L10n.locale))
    }
}
