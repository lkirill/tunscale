import Foundation
import Observation

public struct VPNLogin: Equatable, Sendable {
    public var user: String, password: String
    public init(user: String, password: String) { self.user = user; self.password = password }
}

/// Where logins are kept, by configuration. Reading a password may ask the user, so it is off the main thread.
public protocol LoginVault: Sendable {
    func user(_ id: String) -> String?
    func load(_ id: String) async -> VPNLogin?
    func save(_ login: VPNLogin?, _ id: String)
}

public struct VPNPrompt: Sendable {
    public let challenge: String?
    public let needsPassword: Bool
    public var allowsOTPOnly: Bool { challenge == nil }
    package init(challenge: String?, codeOnly: Bool, loginKnown: Bool) {
        self.challenge = challenge
        needsPassword = !codeOnly && !loginKnown
    }
}

@Observable @MainActor
public final class VPNStore: Identifiable {
    public nonisolated let id: String
    private let preferences: UserDefaults?
    private let vault: any LoginVault
    public private(set) var savedUser: String?
    public private(set) var otpUsername: String?
    public var otpOnly: Bool {
        didSet { preferences?.set(otpOnly, forKey: "otpOnly.\(id)") }
    }

    public init(id: String, vault: any LoginVault, preferences: UserDefaults? = nil) {
        self.id = id
        self.preferences = preferences
        self.vault = vault
        savedUser = vault.user(id)
        otpOnly = preferences?.bool(forKey: "otpOnly.\(id)") ?? false
        otpUsername = preferences?.string(forKey: "otpUsername.\(id)")
    }

    package func savedLogin() async -> VPNLogin? { await vault.load(id) }

    package func rememberOTPUsername(_ name: String) {
        otpUsername = name
        preferences?.set(name, forKey: "otpUsername.\(id)")
    }

    package func rememberLogin(_ value: VPNLogin?) {
        vault.save(value, id)
        savedUser = value?.user
    }

    public func forgetOTPUsername() {
        preferences?.removeObject(forKey: "otpUsername.\(id)")
        otpUsername = nil
    }

    public func forgetLogin() { rememberLogin(nil) }
}

@Observable @MainActor
public final class VPNList {
    public private(set) var items: [VPNStore] = []
    private let make: @MainActor (String) -> VPNStore

    public init(make: @escaping @MainActor (String) -> VPNStore) { self.make = make }

    public func sync(_ ids: [String]) {
        guard ids != items.map(\.id) else { return }
        let existing = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        items = ids.map { existing[$0] ?? make($0) }
    }
}
