/// Every translatable string of the app, Russian (the key, exactly as the code writes it) next to
/// its English and French. `%@` stands for an interpolated value; a translation may number them
/// (`%2$@`) to change the order. `Tools/check-rules.py` fails the build when a string in the code
/// is missing here or an entry here is no longer used.
package enum L10nTable {
    package static let all: [L10nEntry] = models + library + engine + chrome + pages + routing + tools

    /// Nouns that follow a number, found by their first Russian form: (one, many).
    package static let plurals: [L10nPlural] = [
        .init("правило", en: ("rule", "rules"), fr: ("règle", "règles")),
        .init("соединение", en: ("connection", "connections"), fr: ("connexion", "connexions")),
        .init("условия", en: ("condition", "conditions"), fr: ("condition", "conditions")),
        .init("части", en: ("part", "parts"), fr: ("partie", "parties")),
    ]
}
