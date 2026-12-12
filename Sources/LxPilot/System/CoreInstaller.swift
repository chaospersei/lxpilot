import Foundation
import CryptoKit
import LxPilotCore

/// Downloads the selected sing-box-lx release for this Mac and verifies it against SHA256SUMS.
enum CoreInstaller {
    static let releasesAPI = "https://api.github.com/repos/Leadaxe/sing-box-lx/releases"

    static var architecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "amd64"
        #endif
    }

    static func installLatest(channel: CoreChannel, status: @MainActor @Sendable (String) -> Void) async throws -> String {
        await status(tr("Запрос последнего релиза…"))
        let path = channel == .stable ? "/latest" : "?per_page=100"
        guard let apiURL = URL(string: releasesAPI + path) else { throw AppError(tr("Некорректный адрес релизов.")) }
        var request = URLRequest(url: apiURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("LxPilot", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw AppError(tr("GitHub не отдал список релизов (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0))."))
        }
        let release: CoreRelease
        switch channel {
        case .stable:
            release = try JSONDecoder().decode(CoreRelease.self, from: data)
        case .candidate:
            let releases = try JSONDecoder().decode([CoreRelease].self, from: data)
            guard let candidate = CoreRelease.candidate(in: releases, architecture: architecture) else {
                throw AppError(tr("Среди последних 100 релизов нет подходящей сборки RC для этого Mac."))
            }
            release = candidate
        }

        let marker = "darwin-\(architecture)"
        guard let name = CoreAssets.archive(in: release.assets.map(\.name), architecture: architecture),
              let asset = release.assets.first(where: { $0.name == name }),
              let assetURL = URL(string: asset.browser_download_url) else {
            throw AppError(tr("В релизе \(release.tag_name) нет сборки \(marker)."))
        }

        await status(tr("Загрузка \(asset.name)…"))
        let (downloaded, _) = try await URLSession.shared.download(from: assetURL)
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("lxpilot-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let archive = work.appendingPathComponent(asset.name)
        try fm.moveItem(at: downloaded, to: archive)

        await status(tr("Проверка контрольной суммы…"))
        if let sums = release.assets.first(where: { $0.name == "SHA256SUMS" }), let sumsURL = URL(string: sums.browser_download_url) {
            let (sumsData, _) = try await URLSession.shared.data(from: sumsURL)
            let sumsText = String(data: sumsData, encoding: .utf8) ?? ""
            let expected = sumsText
                .components(separatedBy: .newlines)
                .map { $0.split(separator: " ", omittingEmptySubsequences: true) }
                .first(where: { $0.count == 2 && $0[1].trimmingPrefix("*") == asset.name })?
                .first
                .map { String($0).lowercased() }
            let digest = SHA256.hash(data: try Data(contentsOf: archive))
            let actual = digest.map { String(format: "%02x", $0) }.joined()
            guard let expected else {
                throw AppError(tr("В SHA256SUMS нет записи для \(asset.name)."))
            }
            guard expected == actual else {
                throw AppError(tr("Контрольная сумма \(asset.name) не совпала с SHA256SUMS — файл не установлен."))
            }
        } else {
            throw AppError(tr("В релизе \(release.tag_name) нет файла SHA256SUMS — установка отменена."))
        }

        await status(tr("Распаковка…"))
        let unpack = work.appendingPathComponent("unpacked", isDirectory: true)
        try fm.createDirectory(at: unpack, withIntermediateDirectories: true)
        let tar = await Shell.run("/usr/bin/tar", ["-xzf", archive.path, "-C", unpack.path])
        guard tar.ok else { throw AppError(tr("Не удалось распаковать архив: \(tar.combined)")) }

        let binary = CoreInstaller.findBinary(in: unpack)
        guard let binary else { throw AppError(tr("В архиве не найден файл sing-box.")) }
        try install(from: binary)
        return release.tag_name
    }

    /// Copies a binary into the app's own bin directory and makes it executable.
    static func install(from source: URL) throws {
        let fm = FileManager.default
        let target = Paths.coreBinary
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        try fm.copyItem(at: source, to: target)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        Shell.runSync("/usr/bin/xattr", ["-d", "com.apple.quarantine", target.path])
    }

    /// The `sing-box` file inside an unpacked release. Synchronous on purpose: a directory
    /// enumerator may not be iterated from an async function.
    private static func findBinary(in directory: URL) -> URL? {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: directory, includingPropertiesForKeys: nil) else { return nil }
        for case let url as URL in walker where url.lastPathComponent == "sing-box" {
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue { return url }
        }
        return nil
    }
}
