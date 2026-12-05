import ActivityKit
import Foundation

/// Dynamic content shown by Shell's host-owned Live Activity template.
nonisolated struct ShellActivityContent: Codable, Hashable, Sendable {
  var title: String
  var subtitle: String?
  var progress: Double?
  var status: Status?
  var deadline: Date?
  enum Status: String, Codable, Sendable { case playing, paused }
}

/// Fixed identity and template selection for one mini app's Live Activity.
nonisolated struct ShellActivityAttributes: ActivityAttributes {
  typealias ContentState = ShellActivityContent

  let appID: String
  let appName: String
  let template: Template

  enum Template: String, Codable, Hashable, Sendable { case general }
}
