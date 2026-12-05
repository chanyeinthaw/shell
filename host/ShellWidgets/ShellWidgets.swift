import ActivityKit
import SwiftUI
import WidgetKit

/// Shell's Live Activity renderer. Mini apps supply content only; presentation stays host-owned.
@main
struct ShellWidgets: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: ShellActivityAttributes.self) { context in
      LockScreenActivityView(context: context)
    } dynamicIsland: { context in
      let openURL = ShellActivityLinks.open(appID: context.attributes.appID)
      return DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          Label(context.attributes.appName, systemImage: "app.fill")
            .font(.caption.weight(.semibold))
            .lineLimit(1)
        }
        DynamicIslandExpandedRegion(.trailing) {
          if let deadline = context.state.deadline {
            CountdownText(deadline: deadline)
          } else if let progress = context.state.progress {
            ProgressPercent(progress: progress)
          } else if let status = context.state.status {
            StatusGlyph(status: status)
          }
        }
        DynamicIslandExpandedRegion(.bottom) {
          VStack(alignment: .leading, spacing: 6) {
            ActivityText(state: context.state)
            if let progress = context.state.progress {
              ActivityProgress(progress: progress)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
      } compactLeading: {
        if let status = context.state.status {
          StatusGlyph(status: status)
        } else {
          Image(systemName: "app.fill")
        }
      } compactTrailing: {
        if let deadline = context.state.deadline {
          CountdownText(deadline: deadline)
        } else if let progress = context.state.progress {
          ProgressPercent(progress: progress)
        }
      } minimal: {
        if let status = context.state.status {
          StatusGlyph(status: status)
        } else {
          Image(systemName: "app.fill")
        }
      }
      .widgetURL(openURL)
      .keylineTint(.primary)
    }
  }
}

/// The lock screen and banner presentation of the general template.
private struct LockScreenActivityView: View {
  let context: ActivityViewContext<ShellActivityAttributes>

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .firstTextBaseline) {
        Text(context.attributes.appName)
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
          .lineLimit(1)
        Spacer(minLength: 12)
        if let deadline = context.state.deadline {
          CountdownText(deadline: deadline)
        }
      }
      HStack(alignment: .center, spacing: 10) {
        if let status = context.state.status {
          StatusGlyph(status: status)
            .font(.title3)
        }
        ActivityText(state: context.state)
      }
      if let progress = context.state.progress {
        ActivityProgress(progress: progress)
      }
    }
    .padding(16)
    .widgetURL(ShellActivityLinks.open(appID: context.attributes.appID))
  }
}

/// Title and optional subtitle shared by the template's sizes.
private struct ActivityText: View {
  let state: ShellActivityContent

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(state.title)
        .font(.headline)
        .lineLimit(2)
      if let subtitle = state.subtitle {
        Text(subtitle)
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .lineLimit(2)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

/// Static playback glyph for the optional playing/paused state.
private struct StatusGlyph: View {
  let status: ShellActivityContent.Status

  var body: some View {
    Image(systemName: status == .playing ? "play.fill" : "pause.fill")
      .accessibilityLabel(status == .playing ? "Playing" : "Paused")
  }
}

/// Linear progress, clamped so invalid edge values never distort the template.
private struct ActivityProgress: View {
  let progress: Double

  var body: some View {
    ProgressView(value: min(max(progress, 0), 1))
      .progressViewStyle(.linear)
  }
}

/// Integer percentage used where the Dynamic Island has little horizontal space.
private struct ProgressPercent: View {
  let progress: Double

  var body: some View {
    Text("\(Int((min(max(progress, 0), 1) * 100).rounded()))%")
      .font(.caption.monospacedDigit())
  }
}

/// System-rendered countdown to the content's deadline.
private struct CountdownText: View {
  let deadline: Date

  var body: some View {
    Text(timerInterval: Date.now...max(Date.now, deadline), countsDown: true)
      .font(.caption.monospacedDigit())
      .multilineTextAlignment(.trailing)
  }
}

private enum ShellActivityLinks {
  /// The route ShellApp.swift already handles as `shell://open/<appID>/<path>`.
  static func open(appID: String) -> URL? {
    var components = URLComponents()
    components.scheme = "shell"
    components.host = "open"
    components.path = "/\(appID)/"
    return components.url
  }
}
