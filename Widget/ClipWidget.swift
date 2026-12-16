import SwiftUI
import WidgetKit

struct ClipEntry: TimelineEntry {
    let date: Date
    let data: WidgetClips?
}

struct ClipProvider: TimelineProvider {
    func placeholder(in context: Context) -> ClipEntry { ClipEntry(date: Date(), data: .placeholder) }
    func getSnapshot(in context: Context, completion: @escaping (ClipEntry) -> Void) {
        let data = WidgetShared.read()
        completion(ClipEntry(date: Date(), data: context.isPreview && (data?.clips.isEmpty ?? true) ? .placeholder : data))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<ClipEntry>) -> Void) {
        // The app asks for a reload whenever the history changes; the hourly refresh only updates the "ago" labels.
        completion(Timeline(entries: [ClipEntry(date: Date(), data: WidgetShared.read())],
                            policy: .after(Date().addingTimeInterval(3600))))
    }
}

struct ClipWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: ClipEntry
    /// Lets the render check pick a size; WidgetKit sets the real one.
    var size: WidgetFamily?
    /// Off only for the screenshot renderer, which can't draw links.
    var links = true

    private var rows: Int {
        switch size ?? family {
        case .systemSmall: 2
        case .systemMedium: 3
        default: 8
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "list.clipboard.fill").foregroundStyle(.tint)
                Text("Clipboard").font(.caption.weight(.semibold))
                Spacer()
            }
            if let data = entry.data, data.hidden {
                note("Turned off in Clipboard History")
            } else if let clips = entry.data?.clips, !clips.isEmpty {
                ForEach(clips.prefix(rows)) { clip in
                    if links { Link(destination: WidgetShared.copyURL(clip.id)) { row(clip) } } else { row(clip) }
                }
                Spacer(minLength: 0)
            } else {
                note(entry.data == nil ? "Open Clipboard History once to show recent clips here." : "Copy something and it shows up here.")
            }
        }
        .containerBackground(for: .widget) { Color(nsColor: .windowBackgroundColor) }
        .widgetURL(WidgetShared.openURL)
    }

    private func row(_ clip: WidgetClips.Clip) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: clip.isImage ? "photo" : clip.pinned ? "pin.fill" : "doc.on.doc")
                .font(.caption2).foregroundStyle(clip.pinned ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .frame(width: 12)
            Text(clip.text.isEmpty ? (clip.isImage ? "Image" : " ") : clip.text)
                .font(.system(size: 11.5)).lineLimit((size ?? family) == .systemSmall ? 3 : 1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            .multilineTextAlignment(.center)
    }
}

@main
struct ClipWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "ClipboardHistoryRecent", provider: ClipProvider()) { ClipWidgetView(entry: $0) }
            .configurationDisplayName("Recent clips")
            .description("Your latest copies. Click one to put it back on the clipboard. Private clips never show here.")
            .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}
