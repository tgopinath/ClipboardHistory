import Foundation

/// The recent clips the desktop widget shows. The app writes this file into a shared App Group folder;
/// the widget (a separate, sandboxed extension) only reads it. Private clips are never written.
struct WidgetClips: Codable, Equatable {
    struct Clip: Codable, Equatable, Identifiable {
        var id: UUID
        var text: String
        var isImage: Bool
        var pinned: Bool
        var date: Date
    }
    var clips: [Clip]
    /// The user turned the widget's contents off in the app.
    var hidden: Bool
    var written: Date

    static let placeholder = WidgetClips(clips: [
        Clip(id: UUID(), text: "Meeting moved to 4:30 pm", isImage: false, pinned: true, date: Date()),
        Clip(id: UUID(), text: "https://example.com/report", isImage: false, pinned: false, date: Date()),
        Clip(id: UUID(), text: "Invoice 4521 due Friday", isImage: true, pinned: false, date: Date()),
    ], hidden: false, written: Date())
}

enum WidgetShared {
    /// "<TEAMID>.com.gopinath.clipboardhistory", written into Info.plist by build.sh from the signing identity.
    static var groupID: String? {
        guard let id = Bundle.main.object(forInfoDictionaryKey: "AppGroupID") as? String, !id.isEmpty else { return nil }
        return id
    }

    /// Where the widget file lives. CH_WIDGET_DIR points it elsewhere for the self-test.
    static var directory: URL? {
        if let dir = ProcessInfo.processInfo.environment["CH_WIDGET_DIR"] { return URL(fileURLWithPath: dir) }
        guard let groupID else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
    }

    static var fileURL: URL? { directory?.appendingPathComponent("widget.json") }

    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    static func read(from url: URL? = fileURL) -> WidgetClips? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(WidgetClips.self, from: data)
    }

    /// clipboardhistory://copy?id=<uuid> puts that clip back on the clipboard; clipboardhistory://open opens the panel.
    static func copyURL(_ id: UUID) -> URL { URL(string: "clipboardhistory://copy?id=\(id.uuidString)")! }
    static let openURL = URL(string: "clipboardhistory://open")!

    enum Command: Equatable { case copy(UUID), open }

    static func command(for url: URL) -> Command? {
        guard url.scheme == "clipboardhistory" else { return nil }
        switch url.host {
        case "copy":
            let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value
            return raw.flatMap(UUID.init(uuidString:)).map(Command.copy)
        case "open": return .open
        default: return nil
        }
    }
}
