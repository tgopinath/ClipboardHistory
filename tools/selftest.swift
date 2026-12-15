import AppKit
nonisolated(unsafe) var failed = false
func check(_ ok: Bool, _ name: String) { print(ok ? "PASS" : "FAIL", name); if !ok { failed = true } }

@main enum SelfTest { @MainActor static func main() async {
    _ = NSApplication.shared
    UserDefaults.standard.set(true, forKey: "didFirstLaunch")
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    guard !base.path.hasPrefix("/Users/") else { print("HOME not honoured; abort"); exit(1) }
    let dir = base.appendingPathComponent("ClipboardHistory")
    try? FileManager.default.createDirectory(at: dir.appendingPathComponent("images"), withIntermediateDirectories: true)

    // A 1.0 history file has none of the newer fields.
    let old = #"[{"id":"11111111-1111-1111-1111-111111111111","kind":"text","text":"old clip","date":700000000,"pinned":true}]"#
    try! old.write(to: dir.appendingPathComponent("history.json"), atomically: true, encoding: .utf8)
    let s = ClipStore()
    check(s.items.count == 1 && s.items[0].pinned && !s.items[0].locked && s.items[0].modified == s.items[0].date, "reads 1.0 history")

    let d = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 17, minute: 5))!
    let e = Snippet(name: "x", text: "{iso} {day} {clipboard}").expanded(clipboard: "CB", now: d)
    check(e == "2026-12-15 Tuesday CB", "snippet placeholders -> \(e)")

    check(SmartAction.find(in: "see https://example.com now")?.label == "Open link", "link action")
    check(SmartAction.find(in: "mail me at a@b.co")?.label == "Write email", "email action")
    check(SmartAction.find(in: "call +91 98400 12345")?.label == "Call", "phone action")
    check(SmartAction.find(in: "just words") == nil, "no action on plain text")

    let img = NSImage(size: NSSize(width: 600, height: 120), flipped: false) { r in
        NSColor.white.setFill(); r.fill()
        ("Invoice 4521 due Friday" as NSString).draw(at: NSPoint(x: 20, y: 40),
            withAttributes: [.font: NSFont.systemFont(ofSize: 40), .foregroundColor: NSColor.black])
        return true
    }
    let png = NSBitmapImageRep(data: img.tiffRepresentation!)!.representation(using: .png, properties: [:])!
    let text = await OCR.text(in: png) ?? ""
    check(text.contains("Invoice 4521"), "OCR reads image -> \(text)")

    var a = ClipItem(kind: .text, text: "secret", date: Date()); a.locked = true
    var b = ClipItem(kind: .text, text: "filed", date: Date()); b.list = "Work"
    s.items += [a, b]; s.addList("Work")
    check(a.searchText(unlocked: false) == "" && a.searchText(unlocked: true) == "secret", "private items hidden from search")
    s.limit = 50
    check(s.items.contains { $0.id == a.id } && s.items.contains { $0.id == b.id }, "lists and private items survive trimming")
    s.saveSnippet(Snippet(name: "Sig", text: "Regards {date}"))

    let bk = base.appendingPathComponent("b.json")
    try! s.exportBackup(to: bk)
    s.delete(s.items.first { $0.text == "filed" }!); s.deleteSnippet(s.snippets[0])
    let added = try! s.importBackup(from: bk)
    check(added == 2 && s.items.contains { $0.text == "filed" && $0.list == "Work" } && s.snippets.count == 1, "backup restore (added \(added))")

    let folder = base.appendingPathComponent("iCloud")
    try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    s.startSync(folder)
    let sf = folder.appendingPathComponent("ClipboardHistory/sync.json")
    var remote = try! Archive.decoder.decode(Archive.self, from: Data(contentsOf: sf))
    check(remote.items.count == s.items.count && remote.snippets.count == 1, "sync file written")
    remote.device = "Other Mac"; remote.written = Date().addingTimeInterval(5)
    remote.items.append(ClipItem(kind: .text, text: "from other mac", date: Date()))
    remote.deleted[s.items.first { $0.text == "old clip" }!.id.uuidString] = Date().addingTimeInterval(5)
    if let i = remote.items.firstIndex(where: { $0.text == "filed" }) {
        remote.items[i].pinned = true; remote.items[i].modified = Date().addingTimeInterval(5)
    }
    try! Archive.encoder.encode(remote).write(to: sf)
    s.startSync(folder) // starting again forces a read
    check(s.items.contains { $0.text == "from other mac" }, "sync adds a remote item")
    check(!s.items.contains { $0.text == "old clip" }, "sync applies a remote delete")
    check(s.items.first { $0.text == "filed" }?.pinned == true, "sync keeps the newer change")
    let after = try! Archive.decoder.decode(Archive.self, from: Data(contentsOf: sf))
    check(after.device != "Other Mac" && after.items.contains { $0.text == "from other mac" }, "sync file rewritten with the union")

    s.copyAll(s.items)
    check(!(NSPasteboard.general.string(forType: .string) ?? "").contains("secret"), "Copy All leaves out private items")
    exit(failed ? 1 : 0)
}}
