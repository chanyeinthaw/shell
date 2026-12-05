@preconcurrency import ActivityKit
import Foundation

/// Owns mini app Live Activities and their Shell-generated IDs.
@MainActor enum ShellActivities {
  /// Starts a general-template activity and returns its Shell-owned ID.
  static func start(appID: String, content: ShellActivityContent) async throws -> String {
    guard ActivityAuthorizationInfo().areActivitiesEnabled else {
      throw NativeBridge.Failure(code: .unavailable, message: "Live Activities are off for Shell")
    }
    let appName = AppModel.shared.registry.app(appID)?.manifest.name ?? appID
    let attributes = ShellActivityAttributes(appID: appID, appName: appName, template: .general)
    do {
      let activity = try Activity<ShellActivityAttributes>.request(
        attributes: attributes,
        content: ActivityContent(state: content, staleDate: nil),
        pushType: nil
      )
      return activity.id
    } catch {
      throw NativeBridge.Failure(code: .failed, message: "Couldn't start Live Activity: \(error.localizedDescription)")
    }
  }

  /// Updates an activity if it is still active; unknown IDs are ignored.
  static func update(id: String, content: ShellActivityContent) async {
    guard let activity = activity(id: id), activity.activityState == .active else { return }
    await activity.update(ActivityContent(state: content, staleDate: nil))
  }

  /// Ends an activity immediately; unknown IDs are ignored.
  static func end(id: String) async {
    await activity(id: id)?.end(nil, dismissalPolicy: .immediate)
  }

  /// Ends every activity owned by one app when it closes or is uninstalled.
  static func endAll(appID: String) async {
    for activity in Activity<ShellActivityAttributes>.activities where activity.attributes.appID == appID {
      await activity.end(nil, dismissalPolicy: .immediate)
    }
  }

  /// Ends activities left visible by a previous Shell process. Call once at launch.
  static func endStale() async {
    for activity in Activity<ShellActivityAttributes>.activities {
      await activity.end(nil, dismissalPolicy: .immediate)
    }
  }

  /// Returns active activity IDs owned by one app.
  static func ids(appID: String) -> [String] {
    Activity<ShellActivityAttributes>.activities.compactMap { activity in
      activity.attributes.appID == appID && activity.activityState == .active ? activity.id : nil
    }
  }

  /// Returns the owning app ID for authorization checks.
  static func owner(of id: String) -> String? {
    activity(id: id)?.attributes.appID
  }

  private static func activity(id: String) -> Activity<ShellActivityAttributes>? {
    Activity<ShellActivityAttributes>.activities.first { $0.id == id }
  }
}
