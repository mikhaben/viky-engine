import Foundation
import Security
import Synchronization
import Testing

@testable import VikyEngineAppleDesktop

private final class FakeKeychain: KeychainBackend {
    private struct State {
        var items: [String: Data] = [:]
        var calls: [String] = []
        var inserted: [String: String] = [:]
        var refusal: OSStatus?
        var dropsWrites = false
        var services: Set<String> = []
    }

    private let state = Mutex(State())

    var calls: [String] { state.withLock { $0.calls } }
    var inserted: [String: String] { state.withLock { $0.inserted } }
    var services: Set<String> { state.withLock { $0.services } }
    func refuse(_ status: OSStatus?) { state.withLock { $0.refusal = status } }
    func dropWrites() { state.withLock { $0.dropsWrites = true } }

    private func call(
        _ name: String, _ query: [String: Any], _ body: (inout State, String) -> OSStatus
    ) -> OSStatus {
        state.withLock { state in
            let account = query[kSecAttrAccount as String] as? String ?? "*"
            state.calls.append("\(name) \(account)")
            state.services.insert(query[kSecAttrService as String] as? String ?? "none")
            return state.refusal ?? body(&state, account)
        }
    }

    func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?) {
        var found: Data?
        let status = call("read", query) { state, account in
            found = state.items[account]
            return found == nil ? errSecItemNotFound : errSecSuccess
        }
        return (status, found as NSData?)
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        let value = attributes[kSecValueData as String] as? Data
        let accessible = attributes[kSecAttrAccessible as String] as? String
        return call("add", attributes) { state, account in
            guard state.items[account] == nil else { return errSecDuplicateItem }
            if !state.dropsWrites { state.items[account] = value }
            state.inserted[account] = accessible ?? "default"
            return errSecSuccess
        }
    }

    func update(_ query: [String: Any], _ changes: [String: Any]) -> OSStatus {
        let value = changes[kSecValueData as String] as? Data
        return call("update", query) { state, account in
            guard state.items[account] != nil else { return errSecItemNotFound }
            state.items[account] = value
            return errSecSuccess
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        call("delete", query) { state, account in
            if account == "*" {
                state.items.removeAll()
                return errSecSuccess
            }
            return state.items.removeValue(forKey: account) == nil ? errSecItemNotFound : errSecSuccess
        }
    }
}

@Suite("Keychain secret store")
struct KeychainSecretStoreTests {
    private let keychain = FakeKeychain()

    private func store(accessible: CFString? = nil) -> KeychainSecretStore {
        KeychainSecretStore(
            service: "com.example.host", accessibleOnInsert: accessible as String?, backend: keychain)
    }

    @Test("a verified write adds first, updates a duplicate and reads back each time")
    func verifiedWriteOrder() {
        let store = store()
        #expect(store.addOrUpdateVerified(Data("one".utf8), account: "a") == .verified)
        #expect(store.addOrUpdateVerified(Data("two".utf8), account: "a") == .verified)
        #expect(store.read(account: "a") == .value(Data("two".utf8)))
        #expect(keychain.calls == ["add a", "read a", "add a", "update a", "read a", "read a"])
        #expect(keychain.inserted == ["a": "default"])
        #expect(keychain.services == ["com.example.host"])
    }

    @Test("the other write updates first, and its insert carries the accessibility it was given")
    func updateFirstOrder() {
        let store = store(accessible: kSecAttrAccessibleWhenUnlocked)
        #expect(store.updateOrAdd(Data("one".utf8), account: "a") == errSecSuccess)
        #expect(store.updateOrAdd(Data("two".utf8), account: "a") == errSecSuccess)
        #expect(keychain.calls == ["update a", "add a", "update a"])
        #expect(keychain.inserted == ["a": kSecAttrAccessibleWhenUnlocked as String])
        #expect(store.read(account: "a") == .value(Data("two".utf8)))
    }

    @Test("a refused write reports its status and keeps the earlier secret")
    func refusedWrite() {
        let store = store()
        #expect(store.addOrUpdateVerified(Data("one".utf8), account: "a") == .verified)
        keychain.refuse(errSecInteractionNotAllowed)
        #expect(
            store.addOrUpdateVerified(Data("two".utf8), account: "a") == .rejected(errSecInteractionNotAllowed))
        #expect(store.updateOrAdd(Data("two".utf8), account: "a") == errSecInteractionNotAllowed)
        #expect(store.read(account: "a") == .failed(errSecInteractionNotAllowed))
        #expect(store.remove(account: "a") == errSecInteractionNotAllowed)
        keychain.refuse(nil)
        #expect(store.read(account: "a") == .value(Data("one".utf8)))
    }

    @Test("a write the Keychain accepts but does not keep is unverified")
    func droppedWrite() {
        keychain.dropWrites()
        #expect(store().addOrUpdateVerified(Data("one".utf8), account: "a") == .unverified)
    }

    @Test("removing something that is not there succeeds")
    func removal() {
        let store = store()
        #expect(store.remove(account: "a") == errSecSuccess)
        #expect(store.updateOrAdd(Data("one".utf8), account: "a") == errSecSuccess)
        #expect(store.removeAll() == errSecSuccess)
        #expect(store.read(account: "a") == .notFound)
    }
    @Test("only the system backend calls the Keychain")
    func onlyTheSystemBackendCallsSecItem() throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        var calls: [String: Int] = [:]
        for file in files {
            let found = try String(contentsOf: file, encoding: .utf8).matches(of: /\bSecItem[A-Z]\w*\(/).count
            if found > 0 { calls[file.lastPathComponent] = found }
        }
        #expect(calls == ["SystemKeychain.swift": 4])
    }
}
