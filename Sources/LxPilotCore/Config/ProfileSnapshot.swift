import Foundation

/// What the Routes page needs to know about the selected profile, worked out once when the
/// profile or the running config changes — not by every row on every redraw, and not by views
/// reading the config themselves.
package struct ProfileSnapshot: Equatable {
    /// Outbounds a rule of the editor may point at. From the running config when there is one
    /// (it has the selector the overlay adds), from the profile file otherwise.
    package let routableTags: [String]
    /// Rule-sets the profile defines; same source as `routableTags`.
    package let ruleSetTags: [String]
    /// The profile's own route rules as written in its file, without our insertions.
    package let rules: [ProfileRule]
    /// Where in those rules the editor's block goes.
    package let insertionIndex: Int
    package let finalTag: String?

    package static let empty = ProfileSnapshot(stored: nil, effective: nil)

    /// `stored` — the profile file; `effective` — what the core runs, nil when it is stopped.
    package init(stored: JSON?, effective: JSON?) {
        let pickers = effective ?? stored
        routableTags = pickers.map(ConfigBuilder.routableOutboundTags) ?? []
        ruleSetTags = pickers.map(ConfigBuilder.profileRuleSetTags) ?? []
        let route = stored?["route"] as? JSON ?? [:]
        rules = stored.map(ConfigBuilder.profileRules) ?? []
        insertionIndex = ConfigBuilder.insertionIndex(route["rules"] as? [JSON] ?? [])
        finalTag = route["final"] as? String
    }
}
