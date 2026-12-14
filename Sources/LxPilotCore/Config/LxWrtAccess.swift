#if LXPILOT_PRIVATE
import Foundation

/// One editable copy per sheet. Only a complete submission replaces the saved connection.
package struct LxWrtAccess {
    package var gateway = "" { didSet { if gateway != oldValue { clearSavedToken() } } }
    package var port = "8443" { didSet { if port != oldValue { clearSavedToken() } } }
    package var fingerprint = "" { didSet { if fingerprint != oldValue { clearSavedToken() } } }
    package var token = ""
    private var loaded = false
    private var saved: VPNOnlyHomeAccess?
    package private(set) var error: String?

    private let file: URL

    package init(file: URL = Paths.appSupport.appendingPathComponent("lxwrt-access.json")) {
        self.file = file
    }

    package var sessionAccess: VPNOnlyHomeAccess? {
        VPNOnlyHomeAccess(gateway: gateway, port: port, fingerprint: fingerprint, token: token)
    }

    package var router: VPNOnlyHome? { sessionAccess?.router }
    package var isSaved: Bool { saved != nil && saved == sessionAccess }
    package var canForget: Bool { saved != nil || error != nil }

    package mutating func restore() {
        guard !loaded else { return }
        loaded = true
        do {
            guard let value = try VPNOnlyHomeAccess.load(from: file) else { return }
            gateway = value.gateway
            port = value.port
            fingerprint = value.fingerprint
            token = value.token
            saved = value
        } catch {
            self.error = tr("Не удалось прочитать сохранённый доступ к LxWrt.")
        }
    }

    package mutating func remember() {
        guard let value = sessionAccess, value != saved else { return }
        do {
            try value.save(to: file)
            saved = value
            error = nil
        } catch {
            self.error = tr("Не удалось сохранить доступ к LxWrt.")
        }
    }

    package mutating func forget() {
        do {
            try VPNOnlyHomeAccess.forget(at: file)
            self = LxWrtAccess(file: file)
            loaded = true
        } catch {
            self.error = tr("Не удалось удалить сохранённый доступ к LxWrt.")
        }
    }

    private mutating func clearSavedToken() {
        // Never forward the prefilled secret to an edited endpoint or certificate.
        if token == saved?.token { token = "" }
    }
}

extension VPNOnlyHomeAccess {
    func save(to file: URL) throws {
        guard router != nil else { throw CocoaError(.fileWriteUnknown) }
        try VPNOnlyStorage.write(self, to: file)
    }

    static func load(from file: URL) throws -> Self? {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        guard let data = try handle.read(upToCount: 4097), data.count <= 4096,
              let value = try? JSONDecoder().decode(Self.self, from: data),
              let valid = Self(gateway: value.gateway, port: value.port, fingerprint: value.fingerprint, token: value.token)
        else { throw CocoaError(.fileReadCorruptFile) }
        return valid
    }

    static func forget(at file: URL) throws {
        guard unlink(file.path) == 0 || errno == ENOENT else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
#endif
