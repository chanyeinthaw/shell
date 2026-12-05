import Foundation
import Security

/// Generic-password items, one service per app data store (`shell.<storeId>.<appId>`).
enum Keychain {
  struct Failure: Error { let status: OSStatus }

  static func get(service: String, key: String) throws -> String? {
    var query = base(service, key)
    query[kSecReturnData as String] = true
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = item as? Data else { throw Failure(status: status) }
    return String(decoding: data, as: UTF8.self)
  }

  static func set(service: String, key: String, value: String) throws {
    let data = Data(value.utf8)
    let status = SecItemUpdate(base(service, key) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    if status == errSecItemNotFound {
      var query = base(service, key)
      query[kSecValueData as String] = data
      query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      let added = SecItemAdd(query as CFDictionary, nil)
      guard added == errSecSuccess else { throw Failure(status: added) }
    } else if status != errSecSuccess {
      throw Failure(status: status)
    }
  }

  static func delete(service: String, key: String?) {
    var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
    if let key { query[kSecAttrAccount as String] = key }
    SecItemDelete(query as CFDictionary)
  }

  private static func base(_ service: String, _ key: String) -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: key]
  }
}
