import Foundation
import Security

protocol MacStoring: Sendable {
    func load() async throws -> [PairedMac]
    func save(_ macs: [PairedMac]) async throws
}

actor KeychainMacStore: MacStoring {
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.alexcding.cascades.remote",
         kSecAttrAccount as String: "paired-macs"]
    }

    func load() throws -> [PairedMac] {
        var request = query
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let bytes = value as? Data else {
            throw RemoteError(message: "Unlock this device to read paired Macs.")
        }
        return try JSONDecoder().decode([PairedMac].self, from: bytes)
    }

    func save(_ macs: [PairedMac]) throws {
        let values: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(macs),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw RemoteError(message: "Couldn’t save paired Macs in Keychain. Check access on your Mac.")
        }
    }
}
