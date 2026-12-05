import Foundation

/// Encodes a bridge payload into the property-list types WKScriptMessageHandlerWithReply can return.
private func supertonicReply(_ value: some Encodable) throws -> Any {
  try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: [.fragmentsAllowed])
}

/// Handles the Supertonic model-pack bridge methods for one mini app session.
func handleSupertonic(_ method: String, _ params: NativeBridge.Params, _ session: MiniAppSession) async throws -> Any? {
  switch method {
  case "speech.models.status":
    return try supertonicReply(SupertonicModels.shared.status)

  case "speech.models.install":
    do {
      try await SupertonicModels.shared.install { [weak session] status in
        session?.emit("speech.models.progress", status)
      }
    } catch is CancellationError {
      throw NativeBridge.Failure(code: .cancelled, message: "Supertonic install cancelled")
    }
    return nil

  case "speech.models.cancel":
    SupertonicModels.shared.cancel()
    return nil

  case "speech.models.remove":
    try await SupertonicModels.shared.remove()
    return nil

  default:
    throw NativeBridge.Failure(code: .unavailable, message: "Unknown method \(method)")
  }
}
