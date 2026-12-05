import Foundation

/// Handles `activities.*` bridge methods for the calling mini app.
func handleActivities(_ method: String, _ params: NativeBridge.Params, _ session: MiniAppSession) async throws -> Any? {
  let appID = session.app.id
  switch method {
  case "activities.start":
    struct P: Decodable { var content: ActivityWireContent }
    return try await ShellActivities.start(appID: appID, content: params.decode(P.self).content.makeContent())

  case "activities.update":
    struct P: Decodable { var id: String; var content: ActivityWireContent }
    let p: P = try params.decode()
    try requireActivityOwner(p.id, appID: appID)
    await ShellActivities.update(id: p.id, content: try p.content.makeContent())
    return nil

  case "activities.end":
    struct P: Decodable { var id: String }
    let id = try params.decode(P.self).id
    try requireActivityOwner(id, appID: appID)
    await ShellActivities.end(id: id)
    return nil

  case "activities.list":
    return ShellActivities.ids(appID: appID)

  default:
    throw NativeBridge.Failure(code: .unavailable, message: "Unknown method \(method)")
  }
}

/// JSON shape of `ShellActivityContent`; `deadline` crosses the bridge as epoch milliseconds.
private struct ActivityWireContent: Decodable {
  var title: String
  var subtitle: String?
  var progress: Double?
  var status: ShellActivityContent.Status?
  var deadline: Double?

  func makeContent() throws -> ShellActivityContent {
    if let progress, !(0...1).contains(progress) {
      throw NativeBridge.Failure(code: .failed, message: "Activity progress must be between 0 and 1")
    }
    return ShellActivityContent(
      title: title,
      subtitle: subtitle,
      progress: progress,
      status: status,
      deadline: deadline.map { Date(timeIntervalSince1970: $0 / 1000) }
    )
  }
}

/// Apps can mutate only activities Shell issued to that same app.
private func requireActivityOwner(_ id: String, appID: String) throws {
  switch ShellActivities.owner(of: id) {
  case .some(appID): return
  case .some(_): throw NativeBridge.Failure(code: .denied, message: "Live Activity belongs to another app")
  case nil: throw NativeBridge.Failure(code: .failed, message: "Unknown Live Activity")
  }
}
