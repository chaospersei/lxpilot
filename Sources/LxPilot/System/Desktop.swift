import AppKit
import UniformTypeIdentifiers

/// The few things views ask of the desktop, in one place: a view says what it wants and does not
/// build panels or reach for the pasteboard itself.
@MainActor
enum Desktop {
    static func open(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    static func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Files picked in the system panel; empty when the user cancelled.
    static func pickFiles(message: String, multiple: Bool = true, types: [UTType] = [], startingAt directory: URL? = nil) -> [URL] {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = multiple
        panel.message = message
        if !types.isEmpty { panel.allowedContentTypes = types }
        if let directory { panel.directoryURL = directory }
        return panel.runModal() == .OK ? panel.urls : []
    }

    enum Clipboard {
        case files([URL])
        case text(String)
        case image(NSImage)
        case nothing
    }

    /// What is on the pasteboard, in the order an import prefers it: files, then text, then a picture.
    static var clipboard: Clipboard {
        let board = NSPasteboard.general
        let files = (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !files.isEmpty { return .files(files) }
        if let text = board.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .text(text) }
        if let image = NSImage(pasteboard: board) { return .image(image) }
        return .nothing
    }
}

/// Name and icon of the app behind a path. Looked up once per path: the icon comes from Launch
/// Services, far too slow to ask for on every one-second redraw of the connections table.
@MainActor
enum ProcessApps {
    struct Entry {
        let name: String
        let icon: NSImage?
    }

    private static var cache: [String: Entry] = [:]

    /// For a process path as the core reports it. A helper deep inside a bundle is shown as the
    /// app the user knows it by; a bare executable has a name and no icon.
    static func entry(for path: String?) -> Entry? {
        guard let path, !path.isEmpty else { return nil }
        if let hit = cache[path] { return hit }
        let entry: Entry
        if let range = path.range(of: ".app/") {
            let bundle = String(path[..<range.lowerBound]) + ".app"
            var name = FileManager.default.displayName(atPath: bundle)
            if name.hasSuffix(".app") { name.removeLast(4) }
            entry = Entry(name: name, icon: NSWorkspace.shared.icon(forFile: bundle))
        } else {
            entry = Entry(name: (path as NSString).lastPathComponent, icon: nil)
        }
        cache[path] = entry
        return entry
    }

    /// The Finder icon of a file or bundle at a size.
    static func icon(forPath path: String, side: CGFloat) -> NSImage {
        let image = NSWorkspace.shared.icon(forFile: path)
        image.size = NSSize(width: side, height: side)
        return image
    }
}
