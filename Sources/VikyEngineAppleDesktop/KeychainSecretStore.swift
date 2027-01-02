import Foundation
import Security

public struct KeychainSecretStore: Sendable {
    public enum ReadResult: Equatable, Sendable {
        case value(Data)
        case notFound
        case failed(OSStatus)
    }

    public enum VerifiedWrite: Equatable, Sendable {
        case verified
        case unverified
        case rejected(OSStatus)
    }

    private let service: String
    private let accessibleOnInsert: String?
    private let backend: any KeychainBackend

    public init(
        service: String, accessibleOnInsert: String? = nil, backend: any KeychainBackend = SystemKeychain()
    ) {
        self.service = service
        self.accessibleOnInsert = accessibleOnInsert
        self.backend = backend
    }

    public func read(account: String) -> ReadResult {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, result) = backend.copyMatching(query)
        switch status {
        case errSecSuccess: return (result as? Data).map(ReadResult.value) ?? .failed(errSecDecode)
        case errSecItemNotFound: return .notFound
        default: return .failed(status)
        }
    }

    public func addOrUpdateVerified(_ value: Data, account: String) -> VerifiedWrite {
        var status = add(value, account: account)
        if status == errSecDuplicateItem { status = update(value, account: account) }
        guard status == errSecSuccess else { return .rejected(status) }
        return read(account: account) == .value(value) ? .verified : .unverified
    }

    public func updateOrAdd(_ value: Data, account: String) -> OSStatus {
        let status = update(value, account: account)
        return status == errSecItemNotFound ? add(value, account: account) : status
    }

    public func remove(account: String) -> OSStatus {
        delete(query(account))
    }

    public func removeAll() -> OSStatus {
        delete(query(nil))
    }

    private func query(_ account: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }

    private func add(_ value: Data, account: String) -> OSStatus {
        var attributes = query(account)
        attributes[kSecValueData as String] = value
        if let accessibleOnInsert { attributes[kSecAttrAccessible as String] = accessibleOnInsert }
        return backend.add(attributes)
    }

    private func update(_ value: Data, account: String) -> OSStatus {
        backend.update(query(account), [kSecValueData as String: value])
    }

    private func delete(_ query: [String: Any]) -> OSStatus {
        let status = backend.delete(query)
        return status == errSecItemNotFound ? errSecSuccess : status
    }
}
