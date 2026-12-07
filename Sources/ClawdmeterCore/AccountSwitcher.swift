import Foundation

public enum SwitchError: Error, Equatable, LocalizedError {
    case unrecognizedCredentials, notSaved, configLocked, busy, writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unrecognizedCredentials:
            "Claude Code stores its login in a way Clawdmeter doesn't recognize, so it can't switch directly. Use Add account to sign in."
        case .notSaved: "That account isn't saved yet. Add it first."
        case .configLocked: "Claude Code was busy saving its settings. Try again in a moment."
        case .busy: "Claude Code was changing its login just then. Try again in a moment."
        case .writeFailed(let reason): reason
        }
    }
}

/// The login itself stays in the Keychain.
public struct SavedLogin: Codable, Equatable, Sendable {
    public let key: String
    public let email: String?
    public let plan: String?
    public let organization: String?
    public let savedAt: Date
}

/// What a switch changed, so the guard afterwards can tell a renewal from a deliberate change.
public struct AccountChange: Sendable {
    public let key: String
    let previous: String
    let generation: Int
}

/// Changes only `claudeAiOauth` in the Keychain item and `oauthAccount` in the account file.
public final class AccountSwitcher: @unchecked Sendable {
    public static let claudeService = "Claude Code-credentials"
    public static let savedService = "Clawdmeter-accounts"

    private let paths: ClaudePaths
    private let secrets: SecretStore
    private let user: String
    private let lockTimeout: TimeInterval
    private let lock = NSLock()
    /// Bumped by every switch, so a guard from an earlier one stops instead of undoing a newer one.
    private var generation = 0

    public init(paths: ClaudePaths = ClaudePaths(), secrets: SecretStore = SecurityCLI(),
                user: String = AccountSwitcher.defaultUser, lockTimeout: TimeInterval = 5) {
        self.paths = paths
        self.secrets = secrets
        self.user = user
        self.lockTimeout = lockTimeout
    }

    public static var defaultUser: String {
        let user = ProcessInfo.processInfo.environment["USER"] ?? ""
        return user.isEmpty ? NSUserName() : user
    }

    public var isSupported: Bool { paths.isDefault && canSwitch }

    var canSwitch: Bool { activeKey() != nil || (isSignedOut() && !saved().isEmpty) }

    public func saved() -> [SavedLogin] {
        lock.withLock { loadIndex() }
    }

    public func activeKey() -> String? {
        credentials()?.key
    }

    /// Nil when not signed in with claude.ai, or Claude Code's two files disagree mid-change.
    @discardableResult
    public func saveActive() throws -> SavedLogin? {
        try lock.withLock { try saveActiveLocked() }
    }

    /// Nil when that account is already signed in.
    @discardableResult
    public func switchTo(_ key: String) throws -> AccountChange? {
        try lock.withLock {
            for _ in 0..<3 {
                do { return try switchLocked(to: key) } catch SwitchError.busy { Thread.sleep(forTimeInterval: 0.2) }
            }
            throw SwitchError.busy
        }
    }

    /// Ends any guard still running, for a sign-in the user starts.
    public func cancelGuards() {
        lock.withLock { generation += 1 }
    }

    public enum SyncOutcome: Equatable, Sendable { case unchanged, saved, restored }

    /// Copies a renewed login into its saved copy, so that copy's single-use refresh token never goes stale.
    /// Claude Code labels a renewal with the account already in the Keychain, even when a session left
    /// open across a switch renewed the old one, so `owner` asks Anthropic whose tokens they really are.
    public func sync(owner: (String) -> String?) throws -> SyncOutcome {
        guard let seen = lock.withLock({ credentials() }),
              let saved = secrets.read(service: Self.savedService, account: seen.key),
              let savedOauth = JSONText.value(of: "claudeAiOauth", in: saved), savedOauth != seen.oauth else {
            return .unchanged
        }
        let renewed = Self.refreshToken(in: savedOauth) != seen.refreshToken
        guard let ownerKey = renewed ? owner(seen.accessToken) : seen.key else { return .unchanged }
        return try lock.withLock {
            guard let current = credentials(), current.data == seen.data else { return .unchanged }
            if ownerKey == current.key {
                try updateSaved(current)
                return .saved
            }
            guard loadIndex().contains(where: { $0.key == ownerKey }),
                  let theirs = secrets.read(service: Self.savedService, account: ownerKey),
                  let relabelled = Self.relabel(current.oauth, as: ownerKey),
                  let updated = JSONText.replacing("claudeAiOauth", in: theirs, with: relabelled),
                  let mine = secrets.read(service: Self.savedService, account: current.key),
                  let chosen = JSONText.value(of: "claudeAiOauth", in: mine) else { return .unchanged }
            try secrets.write(updated, service: Self.savedService, account: ownerKey)
            try apply(oauth: chosen, account: nil, over: current.data)
            return .restored
        }
    }

    /// Puts the chosen login back when a session renews the one it replaced and writes that back.
    /// A change that also moved the account file is deliberate (`/login`, the CLI) and stays.
    /// Renewals of the chosen account are saved by `sync`, which checks whose they are.
    public func reapplyIfReverted(_ change: AccountChange) throws -> Bool {
        try lock.withLock {
            guard change.generation == generation else { throw CancellationError() }
            guard let current = credentials(), current.key != change.key else { return false }
            guard current.key == change.previous, configKey() == change.key,
                  let saved = secrets.read(service: Self.savedService, account: change.key),
                  let oauth = JSONText.value(of: "claudeAiOauth", in: saved) else { return false }
            // The old refresh token is spent, so keep the renewed one.
            try updateSaved(current)
            try apply(oauth: oauth, account: nil, over: current.data)
            return true
        }
    }

    /// Blocks while it watches; returns how many times it put the login back.
    @discardableResult
    public func guardSwitch(_ change: AccountChange, for duration: TimeInterval = 60, every interval: TimeInterval = 5,
                            maxReapplies: Int = 3, owner: ((String) -> String?)? = nil) -> Int {
        let end = Date.now.addingTimeInterval(duration)
        var reapplied = 0
        while Date.now < end, reapplied < maxReapplies {
            do {
                if let owner, try sync(owner: owner) == .restored { reapplied += 1 }
                if try reapplyIfReverted(change) { reapplied += 1 }
            } catch is CancellationError {
                break
            } catch {
                // Claude Code was mid-write; the next pass tries again.
            }
            Thread.sleep(forTimeInterval: interval)
        }
        return reapplied
    }

    public func forgetAll() {
        lock.withLock {
            for login in loadIndex() { secrets.delete(service: Self.savedService, account: login.key) }
            try? FileManager.default.removeItem(at: indexFile)
        }
    }

    public func forget(_ key: String) {
        lock.withLock {
            secrets.delete(service: Self.savedService, account: key)
            saveIndex(loadIndex().filter { $0.key != key })
        }
    }

    private func switchLocked(to key: String) throws -> AccountChange? {
        guard loadIndex().contains(where: { $0.key == key }),
              let saved = secrets.read(service: Self.savedService, account: key),
              let oauth = JSONText.value(of: "claudeAiOauth", in: saved),
              let account = JSONText.value(of: "oauthAccount", in: saved) else { throw SwitchError.notSaved }
        let current = credentials()
        if let current {
            if current.key == key { return nil }
            // Its newest refresh token must be kept before the item is overwritten.
            if try saveActiveLocked() == nil {
                guard try updateSaved(current) else { throw SwitchError.busy }
            }
        } else if !isSignedOut() {
            throw SwitchError.unrecognizedCredentials
        }
        try apply(oauth: oauth, account: account,
                  over: current?.data ?? secrets.read(service: Self.claudeService, account: user))
        generation += 1
        return AccountChange(key: key, previous: current?.key ?? "", generation: generation)
    }

    /// Writes only if the item is still what was read, and rolls back only its own write.
    private func apply(oauth: Data, account: Data?, over current: Data?) throws {
        guard let item = JSONText.setting("claudeAiOauth", in: current ?? Data("{}".utf8), to: oauth) else {
            throw SwitchError.unrecognizedCredentials
        }
        guard secrets.read(service: Self.claudeService, account: user) == current else { throw SwitchError.busy }
        try secrets.write(item, service: Self.claudeService, account: user)
        guard let account else { return }
        do {
            try ConfigFile.replaceOAuthAccount(account, in: paths.accountFile, lockTimeout: lockTimeout)
        } catch {
            if secrets.read(service: Self.claudeService, account: user) == item {
                if let current {
                    try? secrets.write(current, service: Self.claudeService, account: user)
                } else {
                    secrets.delete(service: Self.claudeService, account: user)
                }
            }
            throw error
        }
    }

    /// Copies the current login into its saved copy. False when it was never saved.
    @discardableResult
    private func updateSaved(_ current: Credentials) throws -> Bool {
        guard let saved = secrets.read(service: Self.savedService, account: current.key),
              let updated = JSONText.replacing("claudeAiOauth", in: saved, with: current.oauth) else { return false }
        if updated != saved { try secrets.write(updated, service: Self.savedService, account: current.key) }
        return true
    }

    private func configKey() -> String? {
        configOAuthAccount().flatMap(Self.key)
    }

    private static func key(_ config: (raw: Data, parsed: [String: Any])) -> String? {
        guard let account = config.parsed["accountUuid"] as? String else { return nil }
        return "\(account):\(config.parsed["organizationUuid"] as? String ?? "")"
    }

    @discardableResult
    private func saveActiveLocked() throws -> SavedLogin? {
        guard let current = credentials(), let config = configOAuthAccount(),
              Self.key(config) == current.key else { return nil }
        var blob = Data(#"{"claudeAiOauth":"#.utf8)
        blob += current.oauth + Data(#","oauthAccount":"#.utf8) + config.raw + Data("}".utf8)
        // One line is stored as text, half the size of the hex a multi-line value needs.
        blob.removeAll { $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }
        if secrets.read(service: Self.savedService, account: current.key) != blob {
            try secrets.write(blob, service: Self.savedService, account: current.key)
        }
        let login = SavedLogin(key: current.key, email: config.parsed["emailAddress"] as? String,
                               plan: Account.plan(config.parsed), organization: Account.organization(config.parsed),
                               savedAt: .now)
        var index = loadIndex()
        if let existing = index.first(where: { $0.key == login.key }),
           existing.email == login.email, existing.plan == login.plan, existing.organization == login.organization {
            return existing
        }
        index.removeAll { $0.key == login.key }
        index.append(login)
        saveIndex(index)
        return login
    }

    private struct Credentials {
        let data: Data
        /// `claudeAiOauth` exactly as Claude Code wrote it.
        let oauth: Data
        let key: String
        let accessToken: String
        let refreshToken: String
    }

    private static func refreshToken(in oauth: Data) -> String? {
        ((try? JSONSerialization.jsonObject(with: oauth)) as? [String: Any])?["refreshToken"] as? String
    }

    private static func relabel(_ oauth: Data, as key: String) -> Data? {
        guard var json = (try? JSONSerialization.jsonObject(with: oauth)) as? [String: Any],
              let colon = key.firstIndex(of: ":") else { return nil }
        json["accountUuid"] = String(key[..<colon])
        json["organizationUuid"] = String(key[key.index(after: colon)...])
        return try? JSONSerialization.data(withJSONObject: json)
    }

    /// Nil unless it's the plain JSON format this was built against.
    private func credentials() -> Credentials? {
        guard let data = secrets.read(service: Self.claudeService, account: user),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let oauth = json["claudeAiOauth"] as? [String: Any],
              let access = oauth["accessToken"] as? String, !access.isEmpty,
              let refresh = oauth["refreshToken"] as? String, !refresh.isEmpty,
              let account = oauth["accountUuid"] as? String, !account.isEmpty,
              let raw = JSONText.value(of: "claudeAiOauth", in: data) else { return nil }
        let organization = oauth["organizationUuid"] as? String ?? ""
        return Credentials(data: data, oauth: raw, key: "\(account):\(organization)", accessToken: access, refreshToken: refresh)
    }

    /// No item, or one whose login Claude Code dropped after it expired or on `/logout`.
    private func isSignedOut() -> Bool {
        guard let data = secrets.read(service: Self.claudeService, account: user) else { return true }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        let oauth = json["claudeAiOauth"] as? [String: Any]
        return ["accessToken", "refreshToken"].contains { (oauth?[$0] as? String ?? "").isEmpty }
    }

    private func configOAuthAccount() -> (raw: Data, parsed: [String: Any])? {
        guard let data = try? Data(contentsOf: paths.accountFile),
              let raw = JSONText.value(of: "oauthAccount", in: data),
              let parsed = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else { return nil }
        return (raw, parsed)
    }

    private var indexFile: URL { paths.appDir.appending(path: "accounts.json") }

    private func loadIndex() -> [SavedLogin] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: indexFile),
              let index = try? decoder.decode([SavedLogin].self, from: data) else { return [] }
        return index
    }

    private func saveIndex(_ index: [SavedLogin]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let sorted = index.sorted { ($0.email ?? $0.key) < ($1.email ?? $1.key) }
        guard let data = try? encoder.encode(sorted) else { return }
        try? writeAtomically(data, to: indexFile)
    }
}
