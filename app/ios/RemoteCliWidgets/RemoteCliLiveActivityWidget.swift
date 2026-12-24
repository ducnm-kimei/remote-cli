import ActivityKit
import SwiftUI
import WidgetKit

@available(iOS 16.2, *)
struct RemoteCliLiveActivityWidget: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: RemoteCliActivityAttributes.self) { context in
      LockScreenLiveStatusView(state: context.state)
        .environment(\.colorScheme, .dark)
        .widgetURL(URL(string: context.state.primaryDeepLink))
        .activityBackgroundTint(Color(red: 0.08, green: 0.10, blue: 0.15).opacity(0.95))
        .activitySystemActionForegroundColor(.white)
    } dynamicIsland: { context in
      DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          HStack(spacing: 4) {
            Image(systemName: "terminal.fill")
              .foregroundStyle(accentColor(for: context.state))
            Text("Remote CLI")
              .font(.caption.weight(.semibold))
          }
        }
        DynamicIslandExpandedRegion(.trailing) {
          statusBadge(for: context.state)
        }
        DynamicIslandExpandedRegion(.bottom) {
          VStack(alignment: .leading, spacing: 6) {
            Text(context.state.headline)
              .font(.caption.weight(.semibold))
              .foregroundStyle(.secondary)
              .lineLimit(1)
            ForEach(context.state.lanes.prefix(3)) { lane in
              LaneRowView(lane: lane, compact: true)
            }
          }
          .padding(.top, 2)
        }
      } compactLeading: {
        Image(systemName: "terminal.fill")
          .foregroundStyle(accentColor(for: context.state))
      } compactTrailing: {
        if context.state.waiting > 0 {
          Text("⚠️ \(context.state.waiting)")
            .font(.caption2.weight(.bold))
            .foregroundStyle(.orange)
        } else if context.state.errored > 0 {
          Text("❌ \(context.state.errored)")
            .font(.caption2.weight(.bold))
            .foregroundStyle(.red)
        } else if context.state.running > 0 {
          Text("\(context.state.running)")
            .font(.caption2.weight(.bold))
            .foregroundStyle(.blue)
        } else {
          Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(.green)
        }
      } minimal: {
        Image(systemName: minimalIcon(for: context.state))
          .foregroundStyle(accentColor(for: context.state))
      }
      .widgetURL(URL(string: context.state.primaryDeepLink))
    }
  }

  private func accentColor(for state: RemoteCliActivityAttributes.ContentState) -> Color {
    if state.connectionState == "offline" || state.errored > 0 { return .red }
    if state.waiting > 0 || state.connectionState == "reconnecting" { return .orange }
    if state.running > 0 { return .blue }
    return .green
  }

  private func minimalIcon(for state: RemoteCliActivityAttributes.ContentState) -> String {
    if state.waiting > 0 { return "exclamationmark.triangle.fill" }
    if state.errored > 0 { return "xmark.circle.fill" }
    if state.running > 0 { return "terminal.fill" }
    return "checkmark.circle.fill"
  }

  @ViewBuilder
  private func statusBadge(for state: RemoteCliActivityAttributes.ContentState) -> some View {
    if state.waiting > 0 {
      Text("⚠️ \(state.waiting)")
        .font(.caption.weight(.bold))
        .foregroundStyle(.orange)
    } else if state.running > 0 {
      Text("⏳ \(state.running)")
        .font(.caption.weight(.bold))
        .foregroundStyle(.blue)
    } else if state.errored > 0 {
      Text("❌ \(state.errored)")
        .font(.caption.weight(.bold))
        .foregroundStyle(.red)
    } else {
      Text("✅")
        .font(.caption)
    }
  }
}

@available(iOS 16.2, *)
private struct LockScreenLiveStatusView: View {
  let state: RemoteCliActivityAttributes.ContentState

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        if state.running > 0 {
          ProgressView()
            .progressViewStyle(.circular)
            .tint(.cyan)
            .scaleEffect(0.75)
            .frame(width: 16, height: 16)
        } else {
          Image(systemName: "terminal.fill")
            .font(.subheadline)
            .foregroundStyle(.cyan)
        }
        Text(state.headline)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.white)
          .lineLimit(1)
        Spacer()
      }
      if !state.lanes.isEmpty {
        VStack(alignment: .leading, spacing: 6) {
          ForEach(contextLanes) { lane in
            LaneRowView(lane: lane, compact: false)
          }
        }
      }
    }
    .padding(14)
    .background(Color(red: 0.08, green: 0.10, blue: 0.15).opacity(0.95))
  }

  private var contextLanes: [RemoteCliActivityAttributes.LaneSnapshot] {
    Array(state.lanes.prefix(3))
  }
}

@available(iOS 16.2, *)
private struct LaneRowView: View {
  let lane: RemoteCliActivityAttributes.LaneSnapshot
  let compact: Bool

  var body: some View {
    if let url = URL(string: lane.deepLink) {
      Link(destination: url) {
        rowContent
      }
    } else {
      rowContent
    }
  }

  private var rowContent: some View {
    HStack(alignment: .center, spacing: 8) {
      if lane.phase == "running" {
        ProgressView()
          .progressViewStyle(.circular)
          .tint(.cyan)
          .scaleEffect(compact ? 0.65 : 0.72)
          .frame(width: 16, height: 16)
      } else {
        Text(phaseEmoji(lane.phase))
          .font(compact ? .caption : .subheadline)
      }
      VStack(alignment: .leading, spacing: 1) {
        Text(lane.title)
          .font(compact ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
          .foregroundStyle(.white)
          .lineLimit(1)
        HStack(spacing: 4) {
          Text("\(lane.project) · \(lane.cli)")
            .font(.caption2)
            .foregroundStyle(Color.white.opacity(0.72))
            .lineLimit(1)
          if let detail = lane.detail, !detail.isEmpty {
            Text("· \(detail)")
              .font(.caption2)
              .foregroundStyle(Color.white.opacity(0.72))
              .lineLimit(1)
          }
        }
      }
      Spacer(minLength: 0)
    }
  }

  private func phaseEmoji(_ phase: String) -> String {
    switch phase {
    case "waiting": return "⚠️"
    case "errored": return "❌"
    case "running": return "⏳"
    default: return "✅"
    }
  }
}
