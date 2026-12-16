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

    // Merging several clips
    let parts = ["alpha", "beta\n", "gamma"]
    check(MergeSeparator.newLine.join(parts) == "alpha\nbeta\ngamma", "merge with new lines")
    check(MergeSeparator.blankLine.join(parts) == "alpha\n\nbeta\n\ngamma", "merge with blank lines")
    check(MergeSeparator.comma.join(parts) == "alpha, beta, gamma", "merge with commas")
    check(MergeSeparator.space.join(parts + ["  "]) == "alpha beta gamma", "merge skips empty clips")
    check(MergeSeparator.tab.join(parts) == "alpha\tbeta\tgamma", "merge with tabs")
    check(MergeSeparator.bullets.join(parts) == "• alpha\n• beta\n• gamma", "merge as bullets")
    check(MergeSeparator.numbered.join(parts) == "1. alpha\n2. beta\n3. gamma", "merge as numbered list")
    check(MergeSeparator.custom.join(parts, custom: " | ") == "alpha | beta | gamma", "merge with custom separator")
    check(MergeSeparator.custom.join(["a", "b"], custom: "\\n--\\n") == "a\n--\nb", "custom separator understands \\n")

    let m1 = ClipItem(kind: .text, text: "first", date: Date()), m2 = ClipItem(kind: .text, text: "second", date: Date())
    var m3 = ClipItem(kind: .text, text: "hidden", date: Date()); m3.locked = true
    var m4 = ClipItem(kind: .image, imageFile: "x.png", date: Date()); m4.ocr = "words in a picture"
    s.items += [m1, m2, m3, m4]
    let before = s.items.count
    let merged = s.merge([m2, m3, m1, m4], separator: .comma)
    check(merged == "second, first, words in a picture", "merge keeps the chosen order, skips private, uses image text -> \(merged ?? "nil")")
    check(NSPasteboard.general.string(forType: .string) == merged, "merge copies the result")
    check(s.items.count == before, "merge doesn't add a clip unless asked")
    check(s.merge([m1, m3], separator: .newLine, includePrivate: true) == "first\nhidden", "merge includes private items once unlocked")
    let saved = s.merge([m1, m2], separator: .space, saveAsClip: true)
    check(s.items.first?.text == saved && s.items.count == before + 1, "Save as clip adds the merged text to history")
    check(s.merge([m3], separator: .newLine) == nil, "merging only private items gives nothing")

    // Desktop widget file
    s.writeWidget()
    let wf = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CH_WIDGET_DIR"]!).appendingPathComponent("widget.json")
    let w = WidgetShared.read(from: wf)
    check(w != nil && !w!.hidden && w!.clips.count == min(ClipStore.widgetCount, s.items.filter { !$0.locked }.count), "widget file written (\(w?.clips.count ?? -1) clips)")
    check(w.map { !$0.clips.contains { $0.text.contains("hidden") || $0.text.contains("secret") } } ?? false, "widget never shows private clips")
    check(w?.clips.first?.text == saved, "widget shows the newest clip first")
    s.showInWidget = false
    let off = WidgetShared.read(from: wf)
    check(off?.hidden == true && off?.clips.isEmpty == true, "turning the widget off empties its file")
    s.showInWidget = true
    check(WidgetShared.read(from: wf)?.clips.isEmpty == false, "turning it back on fills it again")
    let id = UUID()
    check(WidgetShared.command(for: WidgetShared.copyURL(id)) == .copy(id), "widget copy link")
    check(WidgetShared.command(for: WidgetShared.openURL) == .open, "widget open link")
    check(WidgetShared.command(for: URL(string: "clipboardhistory://copy?id=nope")!) == nil, "bad widget link ignored")
    exit(failed ? 1 : 0)
}}
