import SwiftUI
import AppKit
import UniformTypeIdentifiers
import LxPilotCore

// Profiles, the core binary, and what is kept on disk.
extension AppState {
    // MARK: - Profiles

    func addProfile(name: String, url: String?, text: String?) async throws {
        var source = text ?? ""
        var info = SubscriptionInfo()
        let cleanURL = url?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanURL, !cleanURL.isEmpty {
            let fetched = try await ProfileImporter.fetch(cleanURL)
            source = fetched.text
            info = fetched.info
        }
        var title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let converted = try ProfileImporter.convert(source, testURL: settings.testURL, name: title.isEmpty ? nil : title)
        if title.isEmpty { title = info.title ?? "" }
        if title.isEmpty, let cleanURL, let host = URL(string: cleanURL)?.host { title = host }
        if title.isEmpty { title = tr("Профиль \(profiles.count + 1)") }

        var profile = Profile(name: title)
        profile.url = (cleanURL?.isEmpty == false) ? cleanURL : nil
        profile.nodeCount = converted.nodeCount
        profile.upload = info.upload
        profile.download = info.download
        profile.total = info.total
        profile.expire = info.expire
        try converted.config.write(to: profile.fileURL, options: .atomic)
        profiles.append(profile)
        persistProfiles()
        if settings.selectedProfileID == nil { settings.selectedProfileID = profile.id }
    }

    func updateProfile(_ profile: Profile) async {
        guard let url = profile.url, let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        do {
            let fetched = try await ProfileImporter.fetch(url)
            let converted = try ProfileImporter.convert(fetched.text, testURL: settings.testURL)
            try converted.config.write(to: profile.fileURL, options: .atomic)
            var updated = profiles[index]
            updated.updatedAt = Date()
            updated.nodeCount = converted.nodeCount
            updated.upload = fetched.info.upload
            updated.download = fetched.info.download
            updated.total = fetched.info.total
            updated.expire = fetched.info.expire
            profiles[index] = updated
            persistProfiles()
            if settings.selectedProfileID == profile.id { await reload() }
        } catch {
            showError(tr("Не удалось обновить «\(profile.name)»: \(error.localizedDescription)"))
        }
    }

    func selectProfile(_ profile: Profile) async {
        guard settings.selectedProfileID != profile.id else { return }
        settings.selectedProfileID = profile.id
        await reload()
    }

    func deleteProfile(_ profile: Profile) {
        guard !(isRunning && settings.selectedProfileID == profile.id) else {
            showError(tr("Этот профиль сейчас используется. Отключитесь или выберите другой профиль."))
            return
        }
        try? FileManager.default.removeItem(at: profile.fileURL)
        profiles.removeAll { $0.id == profile.id }
        if settings.selectedProfileID == profile.id { settings.selectedProfileID = profiles.first?.id }
        persistProfiles()
    }

    // MARK: - Core binary

    func refreshVersion() async {
        coreInstalled = core.binaryExists
        coreVersion = await core.version()
    }

    func installCore() async {
        guard coreState == .stopped else {
            showError(tr("Отключитесь перед обновлением ядра."))
            return
        }
        installing = true
        defer { installing = false }
        do {
            let tag = try await CoreInstaller.installLatest(channel: settings.coreChannel) { [weak self] text in self?.installStatus = text }
            installStatus = tr("Установлено: \(tag)")
            await refreshVersion()
        } catch {
            installStatus = ""
            showError(tr("Не удалось установить ядро: \(error.localizedDescription)"))
        }
    }

    func chooseCoreBinary() async {
        guard coreState == .stopped else {
            showError(tr("Отключитесь перед заменой ядра."))
            return
        }
        let panel = NSOpenPanel()
        panel.message = tr("Выберите исполняемый файл sing-box (сборка sing-box-lx для macOS)")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try CoreInstaller.install(from: url)
            installStatus = ""
            await refreshVersion()
            if coreVersion.isEmpty { showError(tr("Файл скопирован, но не запускается как sing-box (команда version не ответила).")) }
        } catch {
            showError(tr("Не удалось установить выбранный файл: \(error.localizedDescription)"))
        }
    }

    // MARK: - Persistence


    static func loadSettings() -> AppSettings {
        guard let data = try? Data(contentsOf: Paths.settingsFile),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            let fresh = AppSettings()
            if let data = try? JSONEncoder().encode(fresh) { try? data.write(to: Paths.settingsFile, options: .atomic) }
            return fresh
        }
        return decoded
    }

    static func loadProfiles() -> [Profile] {
        guard let data = try? Data(contentsOf: Paths.profilesIndex),
              let decoded = try? JSONDecoder().decode([Profile].self, from: data) else { return [] }
        return decoded
    }

    func persistSettings() {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        try? data.write(to: Paths.settingsFile, options: .atomic)
    }

    func persistProfiles() {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        try? data.write(to: Paths.profilesIndex, options: .atomic)
    }
}
