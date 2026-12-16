import AppKit
import SwiftUI
import Carbon.HIToolbox
import ServiceManagement
import CryptoKit
import Vision
import LocalAuthentication
import UniformTypeIdentifiers
import WidgetKit
import Combine

// MARK: - Model

struct ClipItem: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case text, image }
    var id = UUID()
    var kind: Kind
    var text: String?
    var imageFile: String?
    var date: Date
    var pinned = false
    /// Name of the list (folder) the item is filed under, if any.
    var list: String?
    /// Private items hide their content until you unlock with Touch ID or your password.
    var locked = false
    /// Text read from an image clip on the device (Vision), so images are searchable and copyable as text.
    var ocr: String?
    /// Last time anything about the item changed; used to merge synced copies.
    var modified: Date

    init(kind: Kind, text: String? = nil, imageFile: String? = nil, date: Date) {
        self.kind = kind; self.text = text; self.imageFile = imageFile; self.date = date; self.modified = date
    }

    enum CodingKeys: String, CodingKey { case id, kind, text, imageFile, date, pinned, list, locked, ocr, modified }

    // Older history files have none of the newer fields, so every field after `date` is optional when reading.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decode(Kind.self, forKey: .kind)
        text = try c.decodeIfPresent(String.self, forKey: .text)
        imageFile = try c.decodeIfPresent(String.self, forKey: .imageFile)
        date = try c.decode(Date.self, forKey: .date)
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        list = try c.decodeIfPresent(String.self, forKey: .list)
        locked = try c.decodeIfPresent(Bool.self, forKey: .locked) ?? false
        ocr = try c.decodeIfPresent(String.self, forKey: .ocr)
        modified = try c.decodeIfPresent(Date.self, forKey: .modified) ?? date
    }

    /// Text used for search: the clip itself, or the words found in an image. Private items are not searchable while locked.
    func searchText(unlocked: Bool) -> String {
        if locked && !unlocked { return "" }
        return (text ?? ocr ?? "").lowercased()
    }
}

/// A saved piece of text you reuse. {date}, {time}, {day}, {iso} and {clipboard} are filled in when you paste it.
struct Snippet: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var text: String
    var modified = Date()

    static let placeholderHelp = "{date}  {time}  {day}  {iso}  {clipboard}"

    func expanded(clipboard: String?, now: Date = Date()) -> String {
        func fmt(_ f: String) -> String { let d = DateFormatter(); d.dateFormat = f; return d.string(from: now) }
        let date = DateFormatter.localizedString(from: now, dateStyle: .medium, timeStyle: .none)
        let time = DateFormatter.localizedString(from: now, dateStyle: .none, timeStyle: .short)
        return text
            .replacingOccurrences(of: "{date}", with: date)
            .replacingOccurrences(of: "{time}", with: time)
            .replacingOccurrences(of: "{day}", with: fmt("EEEE"))
            .replacingOccurrences(of: "{iso}", with: fmt("yyyy-MM-dd"))
            .replacingOccurrences(of: "{clipboard}", with: clipboard ?? "")
    }
}

/// One-click action for a text clip: open a link, write an email, call a number or show an address on a map.
struct SmartAction {
    let label: String
    let icon: String
    let url: URL

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue
        | NSTextCheckingResult.CheckingType.phoneNumber.rawValue | NSTextCheckingResult.CheckingType.address.rawValue)

    static func find(in text: String) -> SmartAction? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count < 600, let detector else { return nil }
        guard let m = detector.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) else { return nil }
        switch m.resultType {
        case .link:
            guard let url = m.url else { return nil }
            return url.scheme == "mailto" ? SmartAction(label: "Write email", icon: "envelope", url: url)
                                          : SmartAction(label: "Open link", icon: "safari", url: url)
        case .phoneNumber:
            let digits = (m.phoneNumber ?? "").filter { $0.isNumber || $0 == "+" }
            guard digits.count >= 6, let url = URL(string: "tel:\(digits)") else { return nil }
            return SmartAction(label: "Call", icon: "phone", url: url)
        case .address:
            let q = (t as NSString).substring(with: m.range)
            guard let enc = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let url = URL(string: "maps://?q=\(enc)") else { return nil }
            return SmartAction(label: "Show on map", icon: "map", url: url)
        default: return nil
        }
    }
}

/// Reads text from an image on the device. Nothing leaves the Mac.
enum OCR {
    static func text(in png: Data) async -> String? {
        await Task.detached(priority: .utility) {
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = true
            req.automaticallyDetectsLanguage = true
            try? VNImageRequestHandler(data: png).perform([req])
            let lines = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return joined.isEmpty ? nil : joined
        }.value
    }
}

/// How merged clips are joined.
enum MergeSeparator: String, CaseIterable, Identifiable {
    case newLine, blankLine, space, comma, tab, bullets, numbered, custom
    var id: String { rawValue }
    var title: String {
        switch self {
        case .newLine: "New line"
        case .blankLine: "Blank line"
        case .space: "Space"
        case .comma: "Comma"
        case .tab: "Tab"
        case .bullets: "Bulleted list"
        case .numbered: "Numbered list"
        case .custom: "Custom…"
        }
    }

    /// Joins the texts in the given order. `custom` is the separator text for `.custom` ("\n" and "\t" are understood).
    func join(_ texts: [String], custom: String = "") -> String {
        let parts = texts.map { $0.trimmingCharacters(in: .newlines) }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        switch self {
        case .newLine: return parts.joined(separator: "\n")
        case .blankLine: return parts.joined(separator: "\n\n")
        case .space: return parts.joined(separator: " ")
        case .comma: return parts.joined(separator: ", ")
        case .tab: return parts.joined(separator: "\t")
        case .bullets: return parts.map { "• " + $0 }.joined(separator: "\n")
        case .numbered: return parts.enumerated().map { "\($0.offset + 1). " + $0.element }.joined(separator: "\n")
        case .custom:
            return parts.joined(separator: custom.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t"))
        }
    }
}

/// What a backup or the sync folder holds. Dates are ISO 8601 so the Windows app can read the same file.
struct Archive: Codable {
    var app = "ClipboardHistory"
    var version = 2
    var device: String
    var written: Date
    var items: [ClipItem]
    var snippets: [Snippet]
    var lists: [String]
    /// IDs removed on some device, with when; so a deletion syncs instead of coming back.
    var deleted: [String: Date]
    /// Backups embed the images (base64 PNG by file name); the sync folder keeps them as files instead.
    var images: [String: Data]?

    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]; return e }()
    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
}

// MARK: - Store (watches the pasteboard, keeps history on disk)

@MainActor
final class ClipStore: ObservableObject {
    static let limits = [50, 100, 200, 500, 1000]

    @Published private(set) var items: [ClipItem] = []
    @Published private(set) var snippets: [Snippet] = []
    @Published private(set) var lists: [String] = []
    @Published var paused = false
    @Published var limit: Int {
        didSet { UserDefaults.standard.set(limit, forKey: "historyLimit"); trim(); save() }
    }
    /// Folder (for example in iCloud Drive or Dropbox) that history is synced through. nil = sync off.
    @Published private(set) var syncFolder: URL?
    @Published private(set) var lastSync: Date?
    /// Show recent clips in the desktop widget. Private clips never appear there.
    @Published var showInWidget: Bool {
        didSet { UserDefaults.standard.set(showInWidget, forKey: "showInWidget"); writeWidget() }
    }
    static let widgetCount = 8
    private var widgetWrite: DispatchWorkItem?
    private var lastWidget: [WidgetClips.Clip]?
    private var lastWidgetHidden: Bool?

    private let pb = NSPasteboard.general
    private var lastChange: Int
    private var timer: Timer?
    private var syncTimer: Timer?
    private var syncWrite: DispatchWorkItem?
    private var lastSyncWritten: Date?
    private var deleted: [String: Date] = [:]
    private let dir: URL
    private var fileURL: URL { dir.appendingPathComponent("history.json") }
    private var snippetsURL: URL { dir.appendingPathComponent("snippets.json") }
    private var metaURL: URL { dir.appendingPathComponent("meta.json") }
    private var imagesDir: URL { dir.appendingPathComponent("images", isDirectory: true) }
    private let thumbs = NSCache<NSString, NSImage>()
    private let device = Host.current().localizedName ?? "Mac"
    /// Called whenever a new copy is saved.
    var onRecord: (() -> Void)?

    // Password managers and similar apps mark secrets with these types.
    private let ignoredTypes: Set<String> = [
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
        "org.nspasteboard.AutoGeneratedType",
        "com.agilebits.onepassword",
    ]

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        dir = base.appendingPathComponent("ClipboardHistory", isDirectory: true)
        let saved = UserDefaults.standard.integer(forKey: "historyLimit")
        limit = saved > 0 ? saved : 200
        showInWidget = UserDefaults.standard.object(forKey: "showInWidget") as? Bool ?? true
        lastChange = pb.changeCount
        try? FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        load()
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        if let path = UserDefaults.standard.string(forKey: "syncFolder") { startSync(URL(fileURLWithPath: path)) }
        readMissingOCR()
    }

    var unpinnedCount: Int { items.filter { !$0.pinned }.count }

    private func poll() {
        guard pb.changeCount != lastChange else { return }
        lastChange = pb.changeCount
        if paused { return }
        let types = pb.types ?? []
        if types.contains(where: { ignoredTypes.contains($0.rawValue) }) { return }

        if let s = pb.string(forType: .string),
           !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            addText(s)
            onRecord?()
        } else if let data = pb.data(forType: .png) ?? pb.data(forType: .tiff),
                  let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) {
            addImage(png)
            onRecord?()
        }
    }

    private func addText(_ s: String) {
        if let i = items.firstIndex(where: { $0.kind == .text && $0.text == s }) {
            var existing = items.remove(at: i)
            existing.date = Date(); existing.modified = Date()
            items.insert(existing, at: 0)
        } else {
            items.insert(ClipItem(kind: .text, text: s, date: Date()), at: 0)
        }
        trim(); save()
    }

    private func addImage(_ png: Data) {
        let name = String(SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined().prefix(32)) + ".png"
        if let i = items.firstIndex(where: { $0.imageFile == name }) {
            var existing = items.remove(at: i)
            existing.date = Date(); existing.modified = Date()
            items.insert(existing, at: 0)
        } else {
            try? png.write(to: imagesDir.appendingPathComponent(name))
            let item = ClipItem(kind: .image, imageFile: name, date: Date())
            items.insert(item, at: 0)
            readText(of: item.id, png: png)
        }
        trim(); save()
    }

    private func readText(of id: UUID, png: Data) {
        Task { @MainActor in
            guard let text = await OCR.text(in: png) else { return }
            self.update(id) { $0.ocr = text }
        }
    }

    /// Images saved before text recognition existed (or synced from another device) get read once, in the background.
    private func readMissingOCR() {
        for item in items where item.kind == .image && item.ocr == nil {
            guard let name = item.imageFile, let png = try? Data(contentsOf: imagesDir.appendingPathComponent(name)) else { continue }
            readText(of: item.id, png: png)
        }
    }

    /// Puts an item back on the clipboard. It keeps its original time and place in the list.
    func copy(_ item: ClipItem) {
        pb.clearContents()
        switch item.kind {
        case .text: pb.setString(item.text ?? "", forType: .string)
        case .image: if let img = image(for: item) { pb.writeObjects([img]) }
        }
        // A private item stays private in other clipboard tools too.
        if item.locked { pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) }
        lastChange = pb.changeCount // don't record the pick as a new copy
    }

    func copyText(_ s: String) {
        pb.clearContents()
        pb.setString(s, forType: .string)
        lastChange = pb.changeCount
    }

    /// Copies several items at once: all text joined by new lines, plus any images as extra clipboard items.
    /// Private items are always left out.
    func copyAll(_ list: [ClipItem]) {
        let list = list.filter { !$0.locked }
        guard !list.isEmpty else { return }
        let text = list.compactMap { $0.kind == .text ? $0.text : nil }.joined(separator: "\n")
        var objects: [NSPasteboardWriting] = []
        if !text.isEmpty { objects.append(text as NSString) }
        objects += list.compactMap { $0.kind == .image ? image(for: $0) : nil }
        pb.clearContents()
        pb.writeObjects(objects)
        lastChange = pb.changeCount // don't record the combined copy as a new history item
    }

    /// Merges the chosen clips, in the order given, into one piece of text and copies it.
    /// Images take part with the text read from them. Private items are left out unless `includePrivate`.
    /// With `saveAsClip` the result is also added to the history as a new clip.
    @discardableResult
    func merge(_ list: [ClipItem], separator: MergeSeparator, custom: String = "", includePrivate: Bool = false,
               saveAsClip: Bool = false) -> String? {
        let texts = list.filter { includePrivate || !$0.locked }.compactMap { $0.kind == .text ? $0.text : $0.ocr }
        let merged = separator.join(texts, custom: custom)
        guard !merged.isEmpty else { return nil }
        if saveAsClip { addText(merged) }
        copyText(merged)
        return merged
    }

    /// Text currently on the clipboard, for the {clipboard} snippet placeholder.
    var clipboardText: String? { pb.string(forType: .string) }

    private func update(_ id: UUID, _ change: (inout ClipItem) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[i])
        items[i].modified = Date()
        save()
    }

    func togglePin(_ item: ClipItem) { update(item.id) { $0.pinned.toggle() }; trim() }
    func toggleLock(_ item: ClipItem) { update(item.id) { $0.locked.toggle() } }
    func setList(_ item: ClipItem, _ name: String?) { update(item.id) { $0.list = name } }

    func addList(_ name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, !lists.contains(n) else { return }
        lists.append(n); lists.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        save()
    }

    func removeList(_ name: String) {
        lists.removeAll { $0 == name }
        for i in items.indices where items[i].list == name { items[i].list = nil; items[i].modified = Date() }
        save()
    }

    func delete(_ item: ClipItem) {
        items.removeAll { $0.id == item.id }
        deleted[item.id.uuidString] = Date()
        removeFileIfUnused(item)
        save()
    }

    func clearUnpinned() {
        let removed = items.filter { !$0.pinned }
        items.removeAll { !$0.pinned }
        removed.forEach { deleted[$0.id.uuidString] = Date() }
        removed.forEach(removeFileIfUnused)
        save()
    }

    // MARK: Snippets

    func saveSnippet(_ s: Snippet) {
        var s = s; s.modified = Date()
        if let i = snippets.firstIndex(where: { $0.id == s.id }) { snippets[i] = s } else { snippets.append(s) }
        snippets.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        save()
    }

    func deleteSnippet(_ s: Snippet) {
        snippets.removeAll { $0.id == s.id }
        deleted[s.id.uuidString] = Date()
        save()
    }

    func image(for item: ClipItem) -> NSImage? {
        guard let name = item.imageFile else { return nil }
        if let cached = thumbs.object(forKey: name as NSString) { return cached }
        guard let img = NSImage(contentsOf: imagesDir.appendingPathComponent(name)) else { return nil }
        thumbs.setObject(img, forKey: name as NSString)
        return img
    }

    /// Pinned and filed items never count against the limit; the oldest loose ones drop off.
    private func trim() {
        var unpinnedSeen = 0
        var kept: [ClipItem] = []
        var dropped: [ClipItem] = []
        for item in items {
            if item.pinned || item.list != nil || item.locked { kept.append(item); continue }
            unpinnedSeen += 1
            if unpinnedSeen <= limit { kept.append(item) } else { dropped.append(item) }
        }
        guard !dropped.isEmpty else { return }
        items = kept
        dropped.forEach(removeFileIfUnused)
    }

    private func removeFileIfUnused(_ item: ClipItem) {
        guard let name = item.imageFile, !items.contains(where: { $0.imageFile == name }) else { return }
        try? FileManager.default.removeItem(at: imagesDir.appendingPathComponent(name))
        thumbs.removeObject(forKey: name as NSString)
    }

    private struct Meta: Codable { var lists: [String] = []; var deleted: [String: Date] = [:] }

    private func load() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([ClipItem].self, from: data) { items = decoded }
        if let data = try? Data(contentsOf: snippetsURL),
           let decoded = try? JSONDecoder().decode([Snippet].self, from: data) { snippets = decoded }
        if let data = try? Data(contentsOf: metaURL),
           let meta = try? JSONDecoder().decode(Meta.self, from: data) { lists = meta.lists; deleted = meta.deleted }
    }

    private func save() {
        // Keep deletion records for 60 days; that is long enough for every synced device to see them.
        let cutoff = Date().addingTimeInterval(-60 * 86400)
        deleted = deleted.filter { $0.value > cutoff }
        if let data = try? JSONEncoder().encode(items) { try? data.write(to: fileURL, options: .atomic) }
        if let data = try? JSONEncoder().encode(snippets) { try? data.write(to: snippetsURL, options: .atomic) }
        if let data = try? JSONEncoder().encode(Meta(lists: lists, deleted: deleted)) { try? data.write(to: metaURL, options: .atomic) }
        scheduleSyncWrite()
        scheduleWidgetWrite()
    }

    // MARK: Desktop widget

    /// The newest clips that may be shown outside the app: never private ones, text cut short.
    var widgetClips: [WidgetClips.Clip] {
        items.filter { !$0.locked }.sorted { $0.date > $1.date }.prefix(Self.widgetCount).map { item in
            let raw = item.kind == .text ? (item.text ?? "") : (item.ocr ?? "")
            let text = raw.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.joined(separator: " ")
            return WidgetClips.Clip(id: item.id, text: String(text.prefix(240)), isImage: item.kind == .image,
                                    pinned: item.pinned, date: item.date)
        }
    }

    private func scheduleWidgetWrite() {
        guard WidgetShared.fileURL != nil else { return }
        widgetWrite?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.writeWidget() } }
        widgetWrite = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    /// Writes the widget file now (only when something it shows changed) and asks the widget to redraw.
    func writeWidget() {
        guard let url = WidgetShared.fileURL else { return }
        let clips = showInWidget ? widgetClips : []
        guard clips != lastWidget || lastWidgetHidden != !showInWidget else { return }
        let payload = WidgetClips(clips: clips, hidden: !showInWidget, written: Date())
        guard let data = try? WidgetShared.encoder.encode(payload) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? data.write(to: url, options: .atomic)) != nil else { return }
        lastWidget = clips; lastWidgetHidden = !showInWidget
        WidgetCenter.shared.reloadAllTimelines()
    }

    func item(id: UUID) -> ClipItem? { items.first { $0.id == id } }

    // MARK: Backup

    func makeArchive(embedImages: Bool) -> Archive {
        var images: [String: Data]? = nil
        if embedImages {
            images = [:]
            for name in Set(items.compactMap(\.imageFile)) {
                images?[name] = try? Data(contentsOf: imagesDir.appendingPathComponent(name))
            }
        }
        return Archive(device: device, written: Date(), items: items, snippets: snippets, lists: lists, deleted: deleted, images: images)
    }

    func exportBackup(to url: URL) throws {
        try Archive.encoder.encode(makeArchive(embedImages: true)).write(to: url, options: .atomic)
    }

    /// Plain text of every unlocked text clip, newest first, separated by a blank line.
    func exportText(to url: URL) throws {
        let text = items.filter { $0.kind == .text && !$0.locked }.compactMap(\.text).joined(separator: "\n\n")
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Adds everything from a backup to the current history. Nothing already here is removed.
    @discardableResult
    func importBackup(from url: URL) throws -> Int {
        let archive = try Archive.decoder.decode(Archive.self, from: Data(contentsOf: url))
        let before = items.count + snippets.count
        // Restoring brings back items deleted since the backup was made.
        for id in archive.items.map(\.id) + archive.snippets.map(\.id) { deleted[id.uuidString] = nil }
        merge(archive, imagesFrom: nil, applyDeletions: false)
        return items.count + snippets.count - before
    }

    // MARK: Sync through a shared folder

    private var syncFile: URL? { syncFolder?.appendingPathComponent("ClipboardHistory/sync.json") }
    private var syncImages: URL? { syncFolder?.appendingPathComponent("ClipboardHistory/images", isDirectory: true) }

    func startSync(_ folder: URL) {
        syncFolder = folder
        UserDefaults.standard.set(folder.path, forKey: "syncFolder")
        if let syncImages { try? FileManager.default.createDirectory(at: syncImages, withIntermediateDirectories: true) }
        readSync(force: true)
        writeSync()
        syncTimer?.invalidate()
        syncTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.readSync(force: false) }
        }
    }

    func stopSync() {
        syncTimer?.invalidate(); syncTimer = nil
        syncFolder = nil; lastSync = nil
        UserDefaults.standard.removeObject(forKey: "syncFolder")
    }

    private func scheduleSyncWrite() {
        guard syncFolder != nil else { return }
        syncWrite?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.writeSync() } }
        syncWrite = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func readSync(force: Bool) {
        guard let syncFile, let syncImages,
              let data = try? Data(contentsOf: syncFile),
              let remote = try? Archive.decoder.decode(Archive.self, from: data) else { return }
        // Skip our own last write, and anything not newer than what we already merged.
        if !force, let lastSyncWritten, remote.written <= lastSyncWritten { return }
        if remote.device == device && !force { return }
        merge(remote, imagesFrom: syncImages, applyDeletions: true)
        lastSync = Date()
    }

    private func writeSync() {
        guard let syncFile, let syncImages else { return }
        // Merge whatever another device wrote first, so its changes are not overwritten.
        if let data = try? Data(contentsOf: syncFile), let remote = try? Archive.decoder.decode(Archive.self, from: data),
           remote.device != device {
            mergeQuietly(remote, imagesFrom: syncImages)
        }
        for name in Set(items.compactMap(\.imageFile)) {
            let dest = syncImages.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: dest.path) {
                try? FileManager.default.copyItem(at: imagesDir.appendingPathComponent(name), to: dest)
            }
        }
        let archive = makeArchive(embedImages: false)
        guard let data = try? Archive.encoder.encode(archive) else { return }
        try? data.write(to: syncFile, options: .atomic)
        lastSyncWritten = archive.written
        lastSync = Date()
    }

    private func mergeQuietly(_ remote: Archive, imagesFrom: URL) {
        let saved = syncFolder; syncFolder = nil // don't schedule another write from inside a write
        merge(remote, imagesFrom: imagesFrom, applyDeletions: true)
        syncFolder = saved
    }

    /// Union of two histories. For an item on both sides, the most recently changed copy wins.
    private func merge(_ remote: Archive, imagesFrom: URL?, applyDeletions: Bool) {
        if applyDeletions {
            for (id, when) in remote.deleted where (deleted[id] ?? .distantPast) < when { deleted[id] = when }
        }
        var byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        for r in remote.items {
            if deleted[r.id.uuidString] != nil { continue }
            if let mine = byID[r.id] {
                if r.modified > mine.modified { byID[r.id] = r }
                continue
            }
            // The same text or picture copied on two devices is one clip, not two.
            if items.contains(where: { ($0.kind == .text && $0.text == r.text && r.kind == .text) || ($0.imageFile != nil && $0.imageFile == r.imageFile) }) { continue }
            if let name = r.imageFile {
                let local = imagesDir.appendingPathComponent(name)
                if !FileManager.default.fileExists(atPath: local.path) {
                    if let data = remote.images?[name] { try? data.write(to: local) }
                    else if let from = imagesFrom { try? FileManager.default.copyItem(at: from.appendingPathComponent(name), to: local) }
                }
                if !FileManager.default.fileExists(atPath: local.path) { continue }
            }
            byID[r.id] = r
        }
        let removed = items.filter { deleted[$0.id.uuidString] != nil }
        items = byID.values.filter { deleted[$0.id.uuidString] == nil }.sorted { $0.date > $1.date }
        removed.forEach(removeFileIfUnused)

        var snipByID = Dictionary(uniqueKeysWithValues: snippets.map { ($0.id, $0) })
        for r in remote.snippets where deleted[r.id.uuidString] == nil {
            if let mine = snipByID[r.id], mine.modified >= r.modified { continue }
            snipByID[r.id] = r
        }
        snippets = snipByID.values.filter { deleted[$0.id.uuidString] == nil }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        lists = Array(Set(lists + remote.lists + items.compactMap(\.list))).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        trim(); save()
        readMissingOCR()
    }
}

// MARK: - Settings

@MainActor
final class Settings: ObservableObject {
    @Published var launchAtLogin: Bool {
        didSet {
            guard launchAtLogin != (SMAppService.mainApp.status == .enabled) else { return }
            do {
                if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("Launch at login failed: \(error)")
            }
        }
    }
    @Published var autoPaste: Bool {
        didSet {
            UserDefaults.standard.set(autoPaste, forKey: "autoPaste")
            if autoPaste { Settings.requestAccessibility() }
        }
    }

    /// A small round button that floats above every window; click it to open the floating panel.
    @Published var floatingButton: Bool {
        didSet { UserDefaults.standard.set(floatingButton, forKey: "floatingButton") }
    }
    /// The floating panel stays on screen after you pick a clip, instead of closing.
    @Published var keepPanelOpen: Bool {
        didSet { UserDefaults.standard.set(keepPanelOpen, forKey: "keepPanelOpen") }
    }

    init() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
        autoPaste = UserDefaults.standard.bool(forKey: "autoPaste")
        floatingButton = UserDefaults.standard.bool(forKey: "floatingButton")
        keepPanelOpen = UserDefaults.standard.bool(forKey: "keepPanelOpen")
        // Turn on launch at login the first time the app runs, so history keeps recording after a restart.
        if !UserDefaults.standard.bool(forKey: "didFirstLaunch") {
            UserDefaults.standard.set(true, forKey: "didFirstLaunch")
            try? SMAppService.mainApp.register()
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    static func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }
}

// MARK: - Panel state (search + keyboard selection)

enum Tab: Hashable { case history, snippets }
enum Filter: Hashable {
    case all, pinned, images, secret, list(String)
    var title: String {
        switch self {
        case .all: "All"
        case .pinned: "Pinned"
        case .images: "Images"
        case .secret: "Private"
        case .list(let n): n
        }
    }
}

@MainActor
final class Panel: ObservableObject {
    @Published var query = "" { didSet { selected = 0 } }
    @Published var selected = 0
    @Published var tab: Tab = .history { didSet { selected = 0 } }
    @Published var filter: Filter = .all { didSet { selected = 0 } }
    /// Private items show their content after Touch ID or password, until the panel closes.
    @Published var unlocked = false
    /// The snippet being written or edited, shown in place of the list.
    @Published var editing: Snippet?
    /// Clips chosen for merging, in the order they were chosen.
    @Published var picked: [UUID] = []
    @Published var mergeSeparator: MergeSeparator = MergeSeparator(rawValue: UserDefaults.standard.string(forKey: "mergeSeparator") ?? "") ?? .newLine {
        didSet { UserDefaults.standard.set(mergeSeparator.rawValue, forKey: "mergeSeparator") }
    }
    @Published var customSeparator = UserDefaults.standard.string(forKey: "customSeparator") ?? " | " {
        didSet { UserDefaults.standard.set(customSeparator, forKey: "customSeparator") }
    }
    /// True while the panel is shown as the floating window rather than the menu bar popover.
    @Published var floating = false
    /// One clock for every row, so all "… ago" labels are worked out from the same moment.
    @Published private(set) var now = Date()
    let store: ClipStore
    private var clock: Timer?

    init(store: ClipStore) {
        self.store = store
        clock = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.now = Date() }
        }
    }

    /// Pinned items first, then everything else — each group strictly newest first.
    var visible: [ClipItem] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let inFilter: [ClipItem] = store.items.filter {
            switch filter {
            case .all: true
            case .pinned: $0.pinned
            case .images: $0.kind == .image
            case .secret: $0.locked
            case .list(let n): $0.list == n
            }
        }
        let matched = (q.isEmpty ? inFilter : inFilter.filter { $0.searchText(unlocked: unlocked).contains(q) })
            .sorted { $0.date > $1.date }
        return matched.filter(\.pinned) + matched.filter { !$0.pinned }
    }

    var visibleSnippets: [Snippet] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? store.snippets : store.snippets.filter { ($0.name + " " + $0.text).lowercased().contains(q) }
    }

    private var count: Int { tab == .history ? visible.count : visibleSnippets.count }

    var selectedItem: ClipItem? {
        let v = visible
        return tab == .history && v.indices.contains(selected) ? v[selected] : nil
    }

    var selectedSnippet: Snippet? {
        let v = visibleSnippets
        return tab == .snippets && v.indices.contains(selected) ? v[selected] : nil
    }

    func move(_ delta: Int) {
        guard count > 0 else { return }
        selected = max(0, min(count - 1, selected + delta))
    }

    func reset() { query = ""; selected = 0; now = Date(); unlocked = false; editing = nil; picked = [] }

    /// Adds a clip to the merge selection, or takes it out.
    func togglePick(_ item: ClipItem) {
        if let i = picked.firstIndex(of: item.id) { picked.remove(at: i) } else { picked.append(item.id) }
    }

    /// Shift-click: adds every clip between the last one chosen and this one, in list order.
    func pickRange(to item: ClipItem) {
        let v = visible
        guard let last = picked.last, let a = v.firstIndex(where: { $0.id == last }),
              let b = v.firstIndex(where: { $0.id == item.id }) else { togglePick(item); return }
        for i in (a <= b ? Array(a...b) : Array((b...a).reversed())) where !picked.contains(v[i].id) { picked.append(v[i].id) }
    }

    /// Merge order (1-based) of a clip, if it is chosen.
    func pickOrder(_ item: ClipItem) -> Int? { picked.firstIndex(of: item.id).map { $0 + 1 } }
}

/// Everything the panel asks the app to do. Kept in one place so the views stay simple.
@MainActor
struct Actions {
    var pick: (ClipItem) -> Void
    var pickSnippet: (Snippet) -> Void
    var copyAll: ([ClipItem]) -> Void
    var copyText: (String) -> Void
    var open: (URL) -> Void
    var clear: () -> Void
    var unlock: () -> Void
    var newList: (ClipItem?) -> Void
    var exportBackup: () -> Void
    var importBackup: () -> Void
    var exportText: () -> Void
    var chooseSync: () -> Void
    var stopSync: () -> Void
    var merge: (_ saveAsClip: Bool) -> Void
    var openFloating: () -> Void
}

// MARK: - Views

struct HistoryView: View {
    @ObservedObject var store: ClipStore
    @ObservedObject var panel: Panel
    @ObservedObject var settings: Settings
    var actions: Actions
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let draft = panel.editing {
                SnippetEditor(draft: draft, onSave: { store.saveSnippet($0); panel.editing = nil; panel.tab = .snippets },
                              onCancel: { panel.editing = nil })
            } else {
                searchBar
                tabBar
                Divider()
                if panel.tab == .history { historyList } else { snippetList }
                Divider()
                if panel.tab == .history && !panel.picked.isEmpty { mergeBar } else { footer }
            }
        }
        .frame(width: 380, height: 480)
        .onAppear { searchFocused = true }
    }

    private var searchBar: some View {
        let visible = panel.visible
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(panel.tab == .history ? "Search clipboard history" : "Search snippets", text: $panel.query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
            if !panel.query.isEmpty {
                Button { panel.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
            }
            if panel.tab == .history {
                Button { actions.copyAll(visible) } label: {
                    Label(panel.query.isEmpty && panel.filter == .all ? "Copy All" : "Copy \(visible.filter { !$0.locked }.count)", systemImage: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.bordered).controlSize(.small)
                .disabled(visible.allSatisfy(\.locked))
                .help("Copy every item shown (⇧⌘C). Private items are left out.")
            } else {
                Button { panel.editing = Snippet(name: "", text: "") } label: { Label("New", systemImage: "plus").font(.caption) }
                    .buttonStyle(.bordered).controlSize(.small)
                    .help("New snippet (⌘N)")
            }
        }
        .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6)
    }

    private var tabBar: some View {
        HStack(spacing: 8) {
            Picker("", selection: $panel.tab) {
                Text("History").tag(Tab.history)
                Text("Snippets").tag(Tab.snippets)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            Spacer()
            if panel.tab == .history {
                Menu {
                    Picker("Show", selection: $panel.filter) {
                        Text("All").tag(Filter.all)
                        Text("Pinned").tag(Filter.pinned)
                        Text("Images").tag(Filter.images)
                        Text("Private").tag(Filter.secret)
                    }
                    .pickerStyle(.inline)
                    if !store.lists.isEmpty {
                        Section("Lists") {
                            ForEach(store.lists, id: \.self) { n in
                                Button { panel.filter = .list(n) } label: {
                                    if panel.filter == .list(n) { Label(n, systemImage: "checkmark") } else { Text(n) }
                                }
                            }
                        }
                    }
                    Divider()
                    Button("New list…") { actions.newList(nil) }
                    if case .list(let n) = panel.filter {
                        Button("Delete list “\(n)” (keeps its items)") { store.removeList(n); panel.filter = .all }
                    }
                } label: {
                    Label(panel.filter.title, systemImage: "line.3.horizontal.decrease.circle").font(.caption)
                }
                .menuStyle(.borderlessButton).fixedSize()
                if store.items.contains(where: \.locked) {
                    Button { panel.unlocked ? (panel.unlocked = false) : actions.unlock() } label: {
                        Image(systemName: panel.unlocked ? "lock.open" : "lock")
                    }
                    .buttonStyle(.borderless)
                    .help(panel.unlocked ? "Hide private items" : "Show private items (Touch ID or password)")
                }
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 8)
    }

    @ViewBuilder private var historyList: some View {
        let visible = panel.visible
        if visible.isEmpty {
            EmptyNote(icon: store.items.isEmpty ? "doc.on.clipboard" : "magnifyingglass",
                      text: store.items.isEmpty ? "Copy something and it will show up here." : "No matches")
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        let pinnedCount = visible.filter(\.pinned).count
                        ForEach(Array(visible.enumerated()), id: \.element.id) { index, item in
                            if pinnedCount > 0 && (index == 0 || index == pinnedCount) {
                                Text(index == 0 ? "Pinned" : "Recent")
                                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 8).padding(.top, index == 0 ? 2 : 8)
                            }
                            ClipRow(item: item, index: index, store: store, isSelected: index == panel.selected,
                                    now: panel.now, revealed: panel.unlocked, actions: actions,
                                    mergeOrder: panel.pickOrder(item), selecting: !panel.picked.isEmpty,
                                    onTogglePick: { panel.togglePick($0) },
                                    onSnippet: { panel.editing = Snippet(name: String(($0.text ?? "").prefix(30)), text: $0.text ?? "") })
                                .id(item.id)
                                .onTapGesture {
                                    // ⌘-click or ⇧-click chooses clips to merge; while choosing, a plain click does too.
                                    let mods = NSEvent.modifierFlags
                                    if mods.contains(.shift) { panel.pickRange(to: item) }
                                    else if mods.contains(.command) || !panel.picked.isEmpty { panel.togglePick(item) }
                                    else { actions.pick(item) }
                                }
                                .onHover { if $0 { panel.selected = index } }
                        }
                    }
                    .padding(6)
                }
                .onChange(of: panel.selected) { _, new in
                    if visible.indices.contains(new) { proxy.scrollTo(visible[new].id) }
                }
            }
        }
    }

    @ViewBuilder private var snippetList: some View {
        let list = panel.visibleSnippets
        if list.isEmpty {
            EmptyNote(icon: "text.badge.plus",
                      text: store.snippets.isEmpty ? "Save text you type often.\nPlaceholders: \(Snippet.placeholderHelp)" : "No matches")
        } else {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(Array(list.enumerated()), id: \.element.id) { index, snip in
                        SnippetRow(snippet: snip, index: index, isSelected: index == panel.selected,
                                   onEdit: { panel.editing = snip }, onDelete: { store.deleteSnippet(snip) })
                            .onTapGesture { actions.pickSnippet(snip) }
                            .onHover { if $0 { panel.selected = index } }
                    }
                }
                .padding(6)
            }
        }
    }

    /// Shown while clips are chosen: how to join them, then merge and copy (optionally keeping the result as a clip).
    private var mergeBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Text("\(panel.picked.count) to merge").font(.caption.weight(.semibold))
                Picker("Join with", selection: $panel.mergeSeparator) {
                    ForEach(MergeSeparator.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden().controlSize(.small).fixedSize()
                if panel.mergeSeparator == .custom {
                    TextField("Separator", text: $panel.customSeparator)
                        .textFieldStyle(.roundedBorder).controlSize(.small).frame(width: 70)
                        .help("Text placed between clips. \\n is a new line, \\t a tab.")
                }
                Spacer()
                Button { panel.picked = [] } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Clear the selection")
            }
            HStack(spacing: 8) {
                Text(mergePreview).font(.caption2).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.tail)
                Spacer()
                Button("Save as clip") { actions.merge(true) }
                    .controlSize(.small).help("Merge, copy, and keep the result in your history")
                Button("Merge & Copy") { actions.merge(false) }
                    .controlSize(.small).buttonStyle(.borderedProminent).help("Merge and copy (⌘M)")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var mergePreview: String {
        let chosen = panel.picked.compactMap(store.item(id:)).filter { panel.unlocked || !$0.locked }
        let text = panel.mergeSeparator.join(chosen.compactMap { $0.kind == .text ? $0.text : $0.ocr }, custom: panel.customSeparator)
        return text.isEmpty ? "Nothing to merge yet" : text.replacingOccurrences(of: "\n", with: " ↵ ").replacingOccurrences(of: "\t", with: " ⇥ ")
    }

    private var footer: some View {
        HStack {
            Text("\(store.unpinnedCount) of \(store.limit)")
                .font(.caption).foregroundStyle(.secondary)
            if store.paused {
                Label("Paused", systemImage: "pause.circle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
            if store.syncFolder != nil {
                Image(systemName: "arrow.triangle.2.circlepath").font(.caption).foregroundStyle(.secondary)
                    .help(store.lastSync.map { "Synced \(ClipRow.ago($0, now: panel.now))" } ?? "Sync on")
            }
            Spacer()
            Text("↩ paste  ⌘1–9 pick  ⌘-click merge")
                .font(.caption2).foregroundStyle(.tertiary)
            Menu {
                Picker("Keep last", selection: $store.limit) {
                    ForEach(ClipStore.limits, id: \.self) { Text("\($0) items").tag($0) }
                }
                Toggle("Paste automatically after picking", isOn: $settings.autoPaste)
                Toggle("Launch at login", isOn: $settings.launchAtLogin)
                Toggle("Pause recording", isOn: $store.paused)
                Divider()
                if !panel.floating {
                    Button("Open as floating panel", action: actions.openFloating)
                }
                Toggle("Show floating button", isOn: $settings.floatingButton)
                Toggle("Keep floating panel open after picking", isOn: $settings.keepPanelOpen)
                Toggle("Show recent clips in desktop widget", isOn: $store.showInWidget)
                Divider()
                if let folder = store.syncFolder {
                    Button("Sync folder: \(folder.lastPathComponent)") {}.disabled(true)
                    Button("Stop syncing", action: actions.stopSync)
                } else {
                    Button("Sync through a folder (iCloud Drive, Dropbox)…", action: actions.chooseSync)
                }
                Button("Back up history…", action: actions.exportBackup)
                Button("Restore from backup…", action: actions.importBackup)
                Button("Export text…", action: actions.exportText)
                Divider()
                Button("Clear history (keeps pinned, lists, private)…", action: actions.clear)
                Divider()
                Button("Quit Clipboard History") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "gearshape")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

struct EmptyNote: View {
    let icon: String
    let text: String
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 28)).foregroundStyle(.tertiary)
            Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center).font(.callout)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ClipRow: View {
    let item: ClipItem
    let index: Int
    @ObservedObject var store: ClipStore
    let isSelected: Bool
    let now: Date
    let revealed: Bool
    let actions: Actions
    var mergeOrder: Int? = nil
    var selecting = false
    var onTogglePick: (ClipItem) -> Void = { _ in }
    var onSnippet: (ClipItem) -> Void
    @State private var hovering = false

    private static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "d MMM, h:mm a"
        return f
    }()

    /// Always rounds down, so an older item never shows a smaller time than a newer one.
    static func ago(_ date: Date, now: Date) -> String {
        let secs = max(0, Int(now.timeIntervalSince(date)))
        switch secs {
        case ..<10: return "just now"
        case ..<60: return "\(secs) sec ago"
        case ..<3600: return "\(secs / 60) min ago"
        case ..<86400: return "\(secs / 3600) hr ago"
        default: return dayFormat.string(from: date)
        }
    }

    private var hidden: Bool { item.locked && !revealed }
    private var smart: SmartAction? { hidden || item.kind != .text ? nil : SmartAction.find(in: item.text ?? "") }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            if selecting {
                Image(systemName: mergeOrder.map { $0 <= 50 ? "\($0).circle.fill" : "checkmark.circle.fill" } ?? "circle")
                    .font(.system(size: 15))
                    .foregroundStyle(mergeOrder == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Color.accentColor))
                    .help(mergeOrder == nil ? "Click to add to the merge" : "Merge position \(mergeOrder!)")
            }
            preview
            Spacer(minLength: 4)
            if hovering && !selecting {
                if let smart {
                    Button { actions.open(smart.url) } label: { Image(systemName: smart.icon) }
                        .buttonStyle(.borderless).help(smart.label)
                }
                Button { actions.pick(item) } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless).help("Copy")
                Button { store.togglePin(item) } label: {
                    Image(systemName: item.pinned ? "pin.slash" : "pin")
                }
                .buttonStyle(.borderless).help(item.pinned ? "Unpin" : "Pin")
                Menu { menuItems } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("More")
            } else {
                VStack(alignment: .trailing, spacing: 2) {
                    if index < 9 {
                        Text("⌘\(index + 1)").font(.caption2.monospaced()).foregroundStyle(.tertiary)
                    }
                    HStack(spacing: 3) {
                        if item.locked { Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary) }
                        if item.list != nil { Image(systemName: "folder.fill").font(.caption2).foregroundStyle(.secondary) }
                        if item.pinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.orange) }
                        Text(Self.ago(item.date, now: now))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(mergeOrder != nil ? Color.accentColor.opacity(0.12) : isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(isSelected && mergeOrder != nil ? Color.accentColor.opacity(0.5) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu { menuItems }
    }

    @ViewBuilder private var menuItems: some View {
        Button("Copy") { actions.pick(item) }
        Button(mergeOrder == nil ? "Select to merge (⌘-click)" : "Remove from merge") { onTogglePick(item) }
        if let smart { Button(smart.label) { actions.open(smart.url) } }
        if item.kind == .image, let text = item.ocr, !hidden {
            Button("Copy text from image") { actions.copyText(text) }
        }
        if item.kind == .text, !hidden { Button("Save as snippet…") { onSnippet(item) } }
        Menu("Move to list") {
            Button("None") { store.setList(item, nil) }.disabled(item.list == nil)
            ForEach(store.lists, id: \.self) { n in
                Button(n) { store.setList(item, n) }.disabled(item.list == n)
            }
            Divider()
            Button("New list…") { actions.newList(item) }
        }
        Button(item.pinned ? "Unpin" : "Pin") { store.togglePin(item) }
        Button(item.locked ? "Make not private" : "Make private") { store.toggleLock(item) }
        Divider()
        Button("Delete", role: .destructive) { store.delete(item) }
    }

    @ViewBuilder private var preview: some View {
        if hidden {
            HStack(spacing: 6) {
                Image(systemName: "lock.fill").foregroundStyle(.secondary)
                Text(item.kind == .image ? "Private image" : "Private • " + String(repeating: "•", count: 8))
                    .font(.system(size: 12.5)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            switch item.kind {
            case .text:
                Text(collapsed(item.text ?? ""))
                    .font(.system(size: 12.5))
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .image:
                HStack(spacing: 8) {
                    if let img = store.image(for: item) {
                        // Size the frame to the image itself so it sits flush left, in line with text rows.
                        let fit = min(120 / max(img.size.width, 1), 48 / max(img.size.height, 1))
                        Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                            .frame(width: max(img.size.width * fit, 12), height: max(img.size.height * fit, 12))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(Int(img.size.width))×\(Int(img.size.height))")
                                .font(.caption).foregroundStyle(.secondary)
                            if let ocr = item.ocr {
                                Text(collapsed(ocr)).font(.caption2).foregroundStyle(.tertiary).lineLimit(2)
                            }
                        }
                    } else {
                        Label("Image", systemImage: "photo").foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func collapsed(_ s: String) -> String {
        s.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ↵ ")
    }
}

struct SnippetRow: View {
    let snippet: Snippet
    let index: Int
    let isSelected: Bool
    var onEdit: () -> Void
    var onDelete: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(snippet.name.isEmpty ? "Untitled" : snippet.name).font(.system(size: 12.5, weight: .medium))
                Text(snippet.text.split(whereSeparator: \.isNewline).joined(separator: " ↵ "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if hovering {
                Button(action: onEdit) { Image(systemName: "pencil") }.buttonStyle(.borderless).help("Edit")
                Button(action: onDelete) { Image(systemName: "trash") }.buttonStyle(.borderless).help("Delete")
            } else if index < 9 {
                Text("⌘\(index + 1)").font(.caption2.monospaced()).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 6).fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Edit…", action: onEdit)
            Button("Delete", role: .destructive, action: onDelete)
        }
    }
}

struct SnippetEditor: View {
    @State var draft: Snippet
    var onSave: (Snippet) -> Void
    var onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(draft.name.isEmpty && draft.text.isEmpty ? "New snippet" : "Edit snippet").font(.headline)
            TextField("Name", text: $draft.name).textFieldStyle(.roundedBorder)
            TextEditor(text: $draft.text)
                .font(.system(size: 12.5))
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
            Text("Filled in when you paste: \(Snippet.placeholderHelp)")
                .font(.caption).foregroundStyle(.secondary)
            if !draft.text.isEmpty {
                Text("Preview: " + draft.expanded(clipboard: "(clipboard)"))
                    .font(.caption).foregroundStyle(.tertiary).lineLimit(3)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Save") { onSave(draft) }
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - Global hot key (⌃⌘V), no Accessibility permission needed

final class HotKey {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void

    init(keyCode: Int, modifiers: Int, action: @escaping () -> Void) {
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, _, user in
            guard let user else { return noErr }
            let hk = Unmanaged<HotKey>.fromOpaque(user).takeUnretainedValue()
            DispatchQueue.main.async { hk.action() }
            return noErr
        }, 1, &spec, me, &handler)
        let id = EventHotKeyID(signature: OSType(0x434C_4950), id: 1) // 'CLIP'
        RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), id, GetApplicationEventTarget(), 0, &ref)
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
    }
}

// MARK: - Menu bar icon

/// The full-colour app icon, cropped to its rounded tile so it fills the menu bar slot.
func statusIcon() -> NSImage {
    let size = NSSize(width: 18, height: 18)
    guard let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
          let icon = NSImage(contentsOf: url) else {
        return NSImage(systemSymbolName: "list.clipboard", accessibilityDescription: nil) ?? NSImage(size: size)
    }
    return NSImage(size: size, flipped: false) { rect in
        // The tile spans 100…924 of the 1024-point icon canvas.
        let s = icon.size.width / 1024
        let tile = NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
        icon.draw(in: rect, from: tile, operation: .sourceOver, fraction: 1)
        return true
    }
}

// MARK: - Floating panel and floating button

/// A panel that floats above other windows and can take typing without bringing the app forward,
/// so the app you were in stays active and auto-paste goes straight into it.
final class FloatingPanel: NSPanel {
    init(content: NSView) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 380, height: 500),
                   styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel, .utilityWindow],
                   backing: .buffered, defer: false)
        title = "Clipboard History"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let wrapper = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 500))
        content.frame = NSRect(x: 0, y: 0, width: 380, height: 480)
        content.autoresizingMask = [.width, .height]
        wrapper.addSubview(content)
        contentView = wrapper
        setContentSize(NSSize(width: 380, height: 500))
        setFrameAutosaveName("ClipboardHistoryFloatingPanel")
    }
    override var canBecomeKey: Bool { true }
}

/// The round button: drag it anywhere, click it to show or hide the floating panel. Its spot is remembered.
final class FloatingButtonView: NSView {
    var onClick: () -> Void = {}
    private var downAt: NSPoint = .zero
    private var dragged = false

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 3, dy: 3)
        NSGraphicsContext.current?.saveGraphicsState()
        let shadow = NSShadow(); shadow.shadowBlurRadius = 3; shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35); shadow.set()
        NSColor.controlAccentColor.setFill()
        NSBezierPath(ovalIn: r).fill()
        NSGraphicsContext.current?.restoreGraphicsState()
        if let sym = NSImage(systemSymbolName: "list.clipboard", accessibilityDescription: "Clipboard History")?
            .withSymbolConfiguration(.init(pointSize: 17, weight: .semibold)) {
            let tinted = NSImage(size: sym.size, flipped: false) { rect in
                sym.draw(in: rect); NSColor.white.set(); rect.fill(using: .sourceAtop); return true
            }
            tinted.draw(at: NSPoint(x: bounds.midX - sym.size.width / 2, y: bounds.midY - sym.size.height / 2),
                        from: .zero, operation: .sourceOver, fraction: 1)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { downAt = NSEvent.mouseLocation; dragged = false }
    override func mouseDragged(with event: NSEvent) {
        guard let window else { return }
        let now = NSEvent.mouseLocation
        if !dragged && hypot(now.x - downAt.x, now.y - downAt.y) < 3 { return }
        dragged = true
        window.setFrameOrigin(NSPoint(x: window.frame.origin.x + event.deltaX, y: window.frame.origin.y - event.deltaY))
    }
    override func mouseUp(with event: NSEvent) {
        if dragged { window?.saveFrame(usingName: "ClipboardHistoryFloatingButton") } else { onClick() }
    }
}

final class FloatingButton: NSPanel {
    let button = FloatingButtonView(frame: NSRect(x: 0, y: 0, width: 46, height: 46))
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 46, height: 46),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .floating
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        contentView = button
        button.toolTip = "Clipboard History: click to open, drag to move"
        if !setFrameUsingName("ClipboardHistoryFloatingButton"), let screen = NSScreen.main {
            setFrameOrigin(NSPoint(x: screen.visibleFrame.maxX - 70, y: screen.visibleFrame.midY))
        }
    }
    override var canBecomeKey: Bool { false }
}

// MARK: - App delegate (status bar item + popover)

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private let store = ClipStore()
    private let settings = Settings()
    private lazy var panel = Panel(store: store)
    private var hotKey: HotKey?
    private var keyMonitor: Any?
    private var floatingPanel: FloatingPanel?
    private var floatingButton: FloatingButton?
    private var subscriptions = Set<AnyCancellable>()
    /// Popover or floating panel: whichever is in front and taking keys.
    private var panelIsActive: Bool { popover.isShown || (floatingPanel?.isKeyWindow ?? false) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = statusIcon()
            button.setAccessibilityLabel("Clipboard History")
            button.action = #selector(statusClicked(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        popover.behavior = .transient
        popover.animates = false
        let host = NSHostingController(rootView: HistoryView(
            store: store, panel: panel, settings: settings, actions: makeActions()
        ))
        // Fixed size: if SwiftUI resizes the popover after it opens, it grows upward behind the menu bar.
        host.sizingOptions = []
        host.view.frame = NSRect(x: 0, y: 0, width: 380, height: 480)
        popover.contentViewController = host
        popover.contentSize = NSSize(width: 380, height: 480)

        hotKey = HotKey(keyCode: kVK_ANSI_V, modifiers: controlKey | cmdKey) { [weak self] in
            MainActor.assumeIsolated { self?.togglePopover() }
        }

        store.onRecord = { [weak self] in self?.pulseIcon() }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panelIsActive, self.panel.editing == nil else { return event }
            return self.handleKey(event) ? nil : event
        }

        settings.$floatingButton.removeDuplicates()
            .sink { [weak self] on in DispatchQueue.main.async { MainActor.assumeIsolated { self?.showFloatingButton(on) } } }
            .store(in: &subscriptions)

        // Links from the desktop widget: clipboardhistory://copy?id=… and clipboardhistory://open
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURL(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass),
                                                     andEventID: AEEventID(kAEGetURL))
        store.writeWidget()
    }

    @objc private func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let raw = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue, let url = URL(string: raw) else { return }
        switch WidgetShared.command(for: url) {
        case .copy(let id):
            // The widget never shows private clips, and a link can't copy one either.
            guard let item = store.item(id: id), !item.locked else { return }
            store.copy(item)
            pulseIcon()
        case .open: togglePopover()
        case nil: break
        }
    }

    // MARK: Floating panel and button

    private func showFloatingButton(_ on: Bool) {
        if on {
            if floatingButton == nil {
                let b = FloatingButton()
                b.button.onClick = { [weak self] in self?.toggleFloating() }
                floatingButton = b
            }
            floatingButton?.orderFrontRegardless()
        } else {
            floatingButton?.orderOut(nil)
        }
    }

    private func makeFloatingPanel() -> FloatingPanel {
        if let floatingPanel { return floatingPanel }
        let host = NSHostingView(rootView: HistoryView(store: store, panel: panel, settings: settings, actions: makeActions()))
        let p = FloatingPanel(content: host)
        if !p.setFrameUsingName("ClipboardHistoryFloatingPanel") { p.center() }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: p, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.panel.floating = false }
        }
        floatingPanel = p
        return p
    }

    /// Shows the floating panel (next to the floating button when there is one), or hides it.
    private func toggleFloating() {
        if let p = floatingPanel, p.isVisible { p.orderOut(nil); panel.floating = false; return }
        openFloating()
    }

    private func openFloating() {
        popover.performClose(nil)
        let p = makeFloatingPanel()
        if !p.isVisible { panel.reset() }
        panel.floating = true
        if let b = floatingButton, b.isVisible, let screen = b.screen ?? NSScreen.main {
            // Open beside the button, on whichever side has room.
            let f = b.frame, vis = screen.visibleFrame
            var x = f.minX - p.frame.width - 8
            if x < vis.minX { x = f.maxX + 8 }
            let y = min(max(f.maxY - p.frame.height, vis.minY), vis.maxY - p.frame.height)
            p.setFrameOrigin(NSPoint(x: x, y: y))
        }
        p.makeKeyAndOrderFront(nil)
    }

    /// After a pick from the floating panel: close it, or keep it showing but hand the keyboard back.
    private func releaseFloating() {
        guard let p = floatingPanel, p.isVisible else { return }
        if settings.keepPanelOpen {
            p.orderOut(nil); p.orderFrontRegardless()
        } else {
            p.orderOut(nil); panel.floating = false
        }
    }

    private func makeActions() -> Actions {
        Actions(
            pick: { [weak self] in self?.pick($0) },
            pickSnippet: { [weak self] in self?.pickSnippet($0) },
            copyAll: { [weak self] in self?.copyAll($0) },
            copyText: { [weak self] in self?.store.copyText($0); self?.closeAndReturn() },
            open: { [weak self] url in self?.popover.performClose(nil); NSWorkspace.shared.open(url) },
            clear: { [weak self] in self?.confirmClear() },
            unlock: { [weak self] in self?.authenticate("show your private clipboard items") { self?.panel.unlocked = true; self?.reopen() } },
            newList: { [weak self] in self?.newList(for: $0) },
            exportBackup: { [weak self] in self?.exportBackup() },
            importBackup: { [weak self] in self?.importBackup() },
            exportText: { [weak self] in self?.exportText() },
            chooseSync: { [weak self] in self?.chooseSync() },
            stopSync: { [weak self] in self?.store.stopSync() },
            merge: { [weak self] in self?.mergePicked(saveAsClip: $0) },
            openFloating: { [weak self] in self?.openFloating() }
        )
    }

    /// Brief dip-and-return of the menu bar icon to show a copy was saved.
    private func pulseIcon() {
        guard let button = statusItem.button else { return }
        button.alphaValue = 0.25
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.45
            button.animator().alphaValue = 1
        }
    }

    @objc private func statusClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showContextMenu()
        } else {
            togglePopover()
        }
    }

    private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        panel.reset()
        reopen()
    }

    /// Shows the popover without resetting search, tab or unlock state.
    private func reopen() {
        if panel.floating, let p = floatingPanel { p.makeKeyAndOrderFront(nil); return }
        guard let button = statusItem.button, !popover.isShown else { return }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func showContextMenu() {
        let menu = NSMenu()
        let pause = NSMenuItem(title: store.paused ? "Resume Recording" : "Pause Recording",
                               action: #selector(togglePause), keyEquivalent: "")
        pause.target = self
        menu.addItem(pause)
        let clear = NSMenuItem(title: "Clear History…", action: #selector(clearFromMenu), keyEquivalent: "")
        clear.target = self
        menu.addItem(clear)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Clipboard History", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func togglePause() { store.paused.toggle() }
    @objc private func clearFromMenu() { confirmClear() }

    private func handleKey(_ event: NSEvent) -> Bool {
        let cmd = event.modifierFlags.contains(.command)
        switch Int(event.keyCode) {
        case kVK_DownArrow: panel.move(1); return true
        case kVK_UpArrow: panel.move(-1); return true
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if let item = panel.selectedItem { pick(item) } else if let s = panel.selectedSnippet { pickSnippet(s) }
            return true
        case kVK_Escape:
            if !panel.picked.isEmpty { panel.picked = [] }
            else if popover.isShown { popover.performClose(nil) }
            else { floatingPanel?.orderOut(nil); panel.floating = false }
            return true
        case kVK_ANSI_M where cmd:
            if !panel.picked.isEmpty { mergePicked(saveAsClip: false) }
            return true
        case kVK_Tab:
            panel.tab = panel.tab == .history ? .snippets : .history
            return true
        case kVK_Delete where cmd:
            if let item = panel.selectedItem { store.delete(item); panel.move(0) }
            else if let s = panel.selectedSnippet { store.deleteSnippet(s); panel.move(0) }
            return true
        case kVK_ANSI_C where cmd && event.modifierFlags.contains(.shift):
            if panel.tab == .history { copyAll(panel.visible) }
            return true
        case kVK_ANSI_P where cmd:
            if let item = panel.selectedItem { store.togglePin(item) }
            return true
        case kVK_ANSI_L where cmd:
            if let item = panel.selectedItem { store.toggleLock(item) }
            return true
        case kVK_ANSI_N where cmd:
            panel.editing = Snippet(name: "", text: "")
            return true
        default:
            if cmd, let c = event.charactersIgnoringModifiers, let n = Int(c), (1...9).contains(n) {
                if panel.tab == .history {
                    let v = panel.visible
                    if v.indices.contains(n - 1) { pick(v[n - 1]) }
                } else {
                    let v = panel.visibleSnippets
                    if v.indices.contains(n - 1) { pickSnippet(v[n - 1]) }
                }
                return true
            }
            return false
        }
    }

    private func copyAll(_ list: [ClipItem]) {
        store.copyAll(list)
        if floatingPanel?.isKeyWindow == true { releaseFloating() } else { popover.performClose(nil); NSApp.hide(nil) }
        pulseIcon()
    }

    /// Joins the chosen clips in the order they were picked, copies the result and pastes it if that option is on.
    private func mergePicked(saveAsClip: Bool) {
        let chosen = panel.picked.compactMap(store.item(id:))
        guard store.merge(chosen, separator: panel.mergeSeparator, custom: panel.customSeparator,
                          includePrivate: panel.unlocked, saveAsClip: saveAsClip) != nil else { NSSound.beep(); return }
        panel.picked = []
        closeAndReturn()
    }

    private func pick(_ item: ClipItem) {
        if item.locked && !panel.unlocked {
            authenticate("copy a private clipboard item") { [weak self] in
                self?.store.copy(item)
                self?.closeAndReturn()
            }
            return
        }
        store.copy(item)
        closeAndReturn()
    }

    private func pickSnippet(_ s: Snippet) {
        store.copyText(s.expanded(clipboard: store.clipboardText))
        closeAndReturn()
    }

    /// Closes the panel, hands focus back to the app the user was in and pastes if that option is on.
    private func closeAndReturn() {
        if floatingPanel?.isKeyWindow == true {
            // The floating panel never made the app active, so the app you were in is still in front.
            releaseFloating()
        } else {
            popover.performClose(nil)
            NSApp.hide(nil)
        }
        guard settings.autoPaste, AXIsProcessTrusted() else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            let src = CGEventSource(stateID: .combinedSessionState)
            let down = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true)
            let up = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
            down?.flags = .maskCommand
            up?.flags = .maskCommand
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)
        }
    }

    /// Touch ID, or the Mac password when Touch ID isn't available.
    private func authenticate(_ reason: String, then: @escaping @MainActor () -> Void) {
        popover.performClose(nil)
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            // No password or Touch ID set up on this Mac: there is nothing to check against.
            then(); return
        }
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, _ in
            guard ok else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { then() } }
        }
    }

    /// Asks for a list name; files `item` under it when one is given.
    private func newList(for item: ClipItem?) {
        popover.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "New list"
        alert.informativeText = "Items in a list are kept until you delete them."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "For example: Work, Addresses, Replies"
        alert.accessoryView = field
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        store.addList(name)
        if let item { store.setList(item, name) }
        panel.filter = .list(name)
        reopen()
    }

    private func stamp() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: Date())
    }

    private func exportBackup() {
        popover.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)
        let save = NSSavePanel()
        save.nameFieldStringValue = "Clipboard History \(stamp()).json"
        save.allowedContentTypes = [.json]
        guard save.runModal() == .OK, let url = save.url else { return }
        do { try store.exportBackup(to: url) } catch { showError("Couldn't save the backup", error) }
    }

    private func exportText() {
        popover.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)
        let save = NSSavePanel()
        save.nameFieldStringValue = "Clipboard History \(stamp()).txt"
        save.allowedContentTypes = [.plainText]
        guard save.runModal() == .OK, let url = save.url else { return }
        do { try store.exportText(to: url) } catch { showError("Couldn't export the text", error) }
    }

    private func importBackup() {
        popover.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)
        let open = NSOpenPanel()
        open.allowedContentTypes = [.json]
        open.allowsMultipleSelection = false
        guard open.runModal() == .OK, let url = open.url else { return }
        do {
            let added = try store.importBackup(from: url)
            let alert = NSAlert()
            alert.messageText = added == 0 ? "Nothing new in that backup" : "Restored \(added) item\(added == 1 ? "" : "s")"
            alert.informativeText = "Items already in your history were kept as they are."
            alert.runModal()
        } catch { showError("That file isn't a Clipboard History backup", error) }
    }

    private func chooseSync() {
        popover.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)
        let open = NSOpenPanel()
        open.canChooseDirectories = true
        open.canChooseFiles = false
        open.canCreateDirectories = true
        open.prompt = "Sync Here"
        open.message = "Pick a folder that your other Macs also see, such as one in iCloud Drive or Dropbox. Private items stay locked on every Mac."
        if let icloud = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Mobile Documents/com~apple~CloudDocs"), FileManager.default.fileExists(atPath: icloud.path) {
            open.directoryURL = icloud
        }
        guard open.runModal() == .OK, let url = open.url else { return }
        store.startSync(url)
    }

    private func showError(_ title: String, _ error: Error) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    private func confirmClear() {
        popover.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)
        let n = store.items.filter { !$0.pinned }.count
        let alert = NSAlert()
        alert.messageText = "Clear clipboard history?"
        alert.informativeText = "This removes \(n) items. Pinned items are kept. This can't be undone."
        alert.addButton(withTitle: "Clear")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        if alert.runModal() == .alertFirstButtonReturn { store.clearUnpinned() }
    }
}

// MARK: - Entry point

@main
enum ClipboardHistoryApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory) // menu bar only, no Dock icon
        app.run()
    }
}
