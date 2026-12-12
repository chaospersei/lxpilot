import Foundation

/// A version of the lx core as `sing-box version` and `/admin/info` report it: `1.14.8-lx.52`,
/// `1.14.7-lx.44-rc.2`. Ordered by the upstream base first: `lx.N` restarts on a new upstream line
/// (`1.15.0-lx.1` is newer than `1.14.8-lx.52`).
package struct CoreVersion: Comparable, Equatable, Sendable {
    package let base: [Int]
    package let lx: Int
    /// `nil` for a release: a release is newer than any of its release candidates.
    package let candidate: Int?

    package init?(_ text: String) {
        let pattern = #"(\d+(?:\.\d+)+)-lx\.(\d+)(?:-rc\.(\d+))?"#
        guard let match = text.range(of: pattern, options: .regularExpression) else { return nil }
        let parts = text[match].components(separatedBy: "-")
        base = parts[0].split(separator: ".").compactMap { Int($0) }
        guard parts.count >= 2, let number = Int(parts[1].dropFirst(3)) else { return nil }
        lx = number
        candidate = parts.count >= 3 ? Int(parts[2].dropFirst(3)) : nil
    }

    package static func < (a: CoreVersion, b: CoreVersion) -> Bool {
        if a.base != b.base { return a.base.lexicographicallyPrecedes(b.base) }
        if a.lx != b.lx { return a.lx < b.lx }
        return (a.candidate ?? Int.max) < (b.candidate ?? Int.max)
    }
}

package enum CoreAssets {
    /// The release archive for this Mac among the names of a release's assets. The name has to
    /// end right after the architecture: since 1.14.7-lx.46 a release also carries
    /// `…-darwin-amd64-legacy-macos-10.13.tar.gz`, a build for old systems without NaïveProxy,
    /// and it is listed first.
    package static func archive(in names: [String], architecture: String) -> String? {
        names.first { $0.hasPrefix("sing-box-") && $0.hasSuffix("-darwin-\(architecture).tar.gz") }
    }
}

extension CoreVersion {
    package var usesNativeTun: Bool { !base.lexicographicallyPrecedes([1, 15]) }

    package var usesDaemonSections: Bool {
        if base == [1, 14, 8] { return lx >= 53 }
        return !base.lexicographicallyPrecedes([1, 14, 9])
    }
}

package enum CoreChannel: String, Codable, Sendable {
    case stable, candidate
}

package struct CoreRelease: Decodable, Sendable {
    package struct Asset: Decodable, Sendable {
        package let name: String
        package let browser_download_url: String
    }

    package let tag_name: String
    package let assets: [Asset]
    let prerelease: Bool
    let draft: Bool

    package static func candidate(in releases: [Self], architecture: String) -> Self? {
        releases.compactMap { release -> (CoreVersion, Self)? in
            let names = release.assets.map(\.name)
            guard !release.draft, release.prerelease,
                  release.tag_name.wholeMatch(of: /^v[0-9]+\.[0-9]+\.[0-9]+-lx\.[0-9]+-rc\.[0-9]+$/) != nil,
                  let version = CoreVersion(release.tag_name),
                  names.contains("SHA256SUMS"),
                  CoreAssets.archive(in: names, architecture: architecture) != nil else { return nil }
            return (version, release)
        }.max { $0.0 < $1.0 }?.1
    }
}
