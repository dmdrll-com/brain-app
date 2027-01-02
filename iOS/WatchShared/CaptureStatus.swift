import Foundation
import Security
import WidgetKit

// Both targets use the same first keychain group. Only a short-lived
// timestamp is shared with the complication, never speech or notes.
enum CaptureStatus {
    static let kind = "brain.quick-capture"
    private static var item: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: kind, kSecAttrAccount as String: "listening"]
    }
    static func expires() -> Date? {
        var query = item
        query[kSecReturnData as String] = true
        var raw: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &raw) == errSecSuccess,
              let data = raw as? Data,
              let seconds = Double(String(decoding: data, as: UTF8.self)) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
    static func publish(_ active: Bool) {
        if active {
            let data = Data(String(Date.now.addingTimeInterval(75).timeIntervalSince1970).utf8)
            let values: [String: Any] = [kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
            if SecItemUpdate(item as CFDictionary, values as CFDictionary) == errSecItemNotFound {
                SecItemAdd(item.merging(values) { _, new in new } as CFDictionary, nil)
            }
        } else {
            BrainControlStatus.publish(nil)
            SecItemDelete(item as CFDictionary)
        }
        WidgetCenter.shared.reloadTimelines(ofKind: kind)
    }
}
