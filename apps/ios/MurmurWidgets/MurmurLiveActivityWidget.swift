import ActivityKit
import SwiftUI
import WidgetKit

/// Dynamic Island & Lock Screen Live Activity indicating an active warm offline dictation session.
struct MurmurActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        var state: String
        var language: String
        var preview: String
    }
    var sessionId: String
}

struct MurmurLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MurmurActivityAttributes.self) { context in
            HStack(spacing: 12) {
                Circle()
                    .fill(context.state.state == "listening" ? Color(red: 0.78, green: 0.27, blue: 0.19) : .green)
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Murmur · \(context.state.language.uppercased())")
                        .font(.caption.weight(.semibold))
                    Text(context.state.preview.isEmpty ? "Offline dictation ready" : context.state.preview)
                        .font(.caption2)
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Text("Murmur").font(.caption.bold())
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.state.language.uppercased()).font(.caption.monospaced())
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(context.state.preview.isEmpty ? "Listening offline…" : context.state.preview)
                        .font(.caption)
                        .lineLimit(1)
                }
            } compactLeading: {
                Image(systemName: "waveform")
                    .foregroundStyle(context.state.state == "listening" ? Color(red: 0.78, green: 0.27, blue: 0.19) : .primary)
            } compactTrailing: {
                Text(context.state.language.uppercased()).font(.caption2.monospaced())
            } minimal: {
                Image(systemName: "waveform")
            }
        }
    }
}

@main
struct MurmurWidgetsBundle: WidgetBundle {
    var body: some Widget {
        MurmurLiveActivityWidget()
    }
}
