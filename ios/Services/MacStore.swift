import Foundation
import Security

protocol MacStoring: Sendable {
    func load() async throws -> [PairedMac]
    func save(_ macs: [PairedMac]) async throws
}

actor KeychainMacStore: MacStoring {
    private let item = KeychainItem(account: "paired-macs")
    func load() throws -> [PairedMac] { try item.load() ?? [] }
    func save(_ macs: [PairedMac]) throws { try item.save(macs) }
}

/// One value of this app's in the Keychain, on this device only.
struct KeychainItem: Sendable {
    let account: String

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.alexcding.cascades.remote",
         kSecAttrAccount as String: account]
    }

    func load<Value: Decodable>() throws -> Value? {
        var request = query
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = value as? Data else {
            throw RemoteError(message: "Unlock this device to read paired Macs.")
        }
        return try JSONDecoder().decode(Value.self, from: bytes)
    }

    func save(_ value: some Encodable) throws {
        let values: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(value),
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
