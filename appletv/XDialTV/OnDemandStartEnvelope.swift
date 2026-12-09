import Foundation
import Security

struct OnDemandStartEnvelope: Codable, Equatable, Sendable {
    static let currentFormat = "xdial-on-demand-start"
    // v3: acceptance_plan 同时记录所有生成的 Tailscale endpoint readiness；
    // 公网探针只记录适用的显式出口。拒绝旧计划，避免按需恢复漏验 endpoint。
    // v4: a deferred cold-cache preparation profile must never be read as a ready config by older builds.
    static let currentSchemaVersion = 4
    static let maxConfigBytes = 2 * 1024 * 1024
    static let ruleSetRefreshesParameterKey = "rule_set_refreshes"
    static let maxRuleSetRefreshesBytes = 256 * 1024

    /// Decodes a serialized array of rule-set refresh requests into individual
    /// JSON objects ready for `Libbox.refreshRuleSet(_:)`.
    static func decodeRuleSetRefreshRequests(_ rawJSON: String?) -> [String] {
        guard let rawJSON,
              !rawJSON.isEmpty,
              rawJSON.utf8.count <= maxRuleSetRefreshesBytes,
              let data = rawJSON.data(using: .utf8),
              let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              !items.isEmpty else {
            return []
        }
        return items.compactMap { item in
            guard JSONSerialization.isValidJSONObject(item),
                  let encoded = try? JSONSerialization.data(withJSONObject: item),
                  let text = String(data: encoded, encoding: .utf8) else {
                return nil
            }
            return text
        }
    }

    /// Returns local file paths referenced by `route.rule_set` entries of `type == "local"`.
    static func localRuleSetPaths(in configJSON: String) -> [String] {
        guard let data = configJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let route = object["route"] as? [String: Any],
              let ruleSets = route["rule_set"] as? [[String: Any]] else {
            return []
        }
        return ruleSets.compactMap { ruleSet in
            guard (ruleSet["type"] as? String) == "local",
                  let path = ruleSet["path"] as? String,
                  !path.isEmpty else {
                return nil
            }
            return path
        }
    }

    /// Whether a start bundle must regenerate its config from `preparationProfile`
    /// before starting sing-box (deferred cold-cache `"{}"`, or a cached local
    /// rule-set file reclaimed from disk such as tvOS purging `Library/Caches`).
    static func needsPreparation(
        configJSON: String,
        preparationProfile: String,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Bool {
        guard !preparationProfile.isEmpty else { return false }
        let trimmed = configJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "{}" {
            return true
        }
        return localRuleSetPaths(in: trimmed).contains { !fileExists($0) }
    }

    let format: String
    let schemaVersion: Int
    let transport: String
    let parameters: [String: String]
    let configJSON: String

    init(
        transport: String,
        parameters: [String: String],
        configJSON: String
    ) {
        format = Self.currentFormat
        schemaVersion = Self.currentSchemaVersion
        self.transport = transport
        self.parameters = parameters
        self.configJSON = configJSON
    }

    enum CodingKeys: String, CodingKey {
        case format
        case schemaVersion = "schema_version"
        case transport
        case parameters
        case configJSON = "config_json"
    }

    var isValid: Bool {
        format == Self.currentFormat
            && schemaVersion == Self.currentSchemaVersion
            && !transport.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !configJSON.isEmpty
            && configJSON.utf8.count <= Self.maxConfigBytes
            && (parameters["preparation_profile"]?.utf8.count ?? 0) <= Self.maxConfigBytes
    }
}

enum OnDemandStartEnvelopeFailurePolicy {
    static func shouldClear(
        startedFromSecureEnvelope: Bool,
        startupStage: String
    ) -> Bool {
        startedFromSecureEnvelope && !isTransient(stage: startupStage)
    }

    static func isTransient(stage: String?) -> Bool {
        switch stage {
        case "preparation_network_unavailable",
             "underlay_interface_failed",
             "engine_network_unavailable",
             "remote_address_lookup_unavailable",
             "network_settings_failed",
             "dns_settings_failed",
             "tun_unavailable",
             "engine_create_failed",
             "engine_disconnected",
             "tunnel_dns_missing":
            return true
        default:
            return false
        }
    }
}

/// Records in the shared App Group when iOS/tvOS terminated an active tunnel
/// specifically for an application update (`NEProviderStopReason.appUpdate`),
/// so the host app can immediately self-heal and refresh the On-Demand
/// envelope if the system did not bring the tunnel back up yet.
enum AppUpdateRecoveryMarker {
    static let key = "xdial.app-update-interrupted.at"
    static let defaultMaxAge: TimeInterval = 7 * 24 * 3600

    static func recordInterrupted(
        defaults: UserDefaults?,
        now: Date = Date()
    ) {
        defaults?.set(now.timeIntervalSince1970, forKey: key)
        defaults?.synchronize()
    }

    static func clear(defaults: UserDefaults?) {
        defaults?.removeObject(forKey: key)
        defaults?.synchronize()
    }

    static func isPending(
        defaults: UserDefaults?,
        now: Date = Date(),
        maxAge: TimeInterval = defaultMaxAge
    ) -> Bool {
        guard let timestamp = defaults?.object(forKey: key) as? Double,
              timestamp > 0
        else {
            return false
        }
        let age = now.timeIntervalSince1970 - timestamp
        return age >= -60 && age <= maxAge
    }
}

enum OnDemandManualStartContract {
    static func isComplete(
        configJSON: String?,
        usesAnyConnect: Bool?,
        server: String?,
        username: String?,
        password: String?
    ) -> Bool {
        guard let configJSON, !configJSON.isEmpty, let usesAnyConnect else {
            return false
        }
        guard usesAnyConnect else { return true }
        return [server, username, password].allSatisfy {
            guard let value = $0 else { return false }
            return !value.isEmpty
        }
    }
}

final class OneShotNetworkSettingsResult: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var error: Error?

    @discardableResult
    func finish(_ error: Error?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !completed else { return false }
        completed = true
        self.error = error
        return true
    }

    func snapshot() -> (completed: Bool, error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        return (completed, error)
    }
}

enum OnDemandStartEnvelopeStore {
    enum LoadResult: Equatable {
        case missing
        case available(OnDemandStartEnvelope)
        case unavailable(OSStatus)
        case corrupt
    }

    private static let infoKey = "XDialSharedKeychainAccessGroup"
    private static let productionAccessGroup = "UVZM439VGU.com.kafeifei.xdial.shared"
    private static let service = "com.kafeifei.xdial.on-demand"
    private static let account = "start-envelope-v1"

    static func load(bundle: Bundle = .main) -> LoadResult {
        guard let accessGroup = accessGroup(bundle: bundle) else {
            return .unavailable(errSecMissingEntitlement)
        }
        var query = baseQuery(accessGroup: accessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var output: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &output)
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess else { return .unavailable(status) }
        guard let data = output as? Data,
              let envelope = try? JSONDecoder().decode(OnDemandStartEnvelope.self, from: data),
              envelope.isValid else {
            return .corrupt
        }
        return .available(envelope)
    }

    @discardableResult
    static func save(_ envelope: OnDemandStartEnvelope, bundle: Bundle = .main) -> OSStatus {
        guard envelope.isValid,
              let data = try? JSONEncoder().encode(envelope) else {
            return errSecParam
        }
        guard let accessGroup = accessGroup(bundle: bundle) else {
            return errSecMissingEntitlement
        }

        let query = baseQuery(accessGroup: accessGroup)
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if updateStatus == errSecSuccess { return errSecSuccess }
        guard updateStatus == errSecItemNotFound else { return updateStatus }

        var item = query
        item.merge(values) { _, newValue in newValue }
        return SecItemAdd(item as CFDictionary, nil)
    }

    @discardableResult
    static func clear(bundle: Bundle = .main) -> OSStatus {
        guard let accessGroup = accessGroup(bundle: bundle) else {
            return errSecMissingEntitlement
        }
        let status = SecItemDelete(baseQuery(accessGroup: accessGroup) as CFDictionary)
        return status == errSecItemNotFound ? errSecSuccess : status
    }

    private static func accessGroup(bundle: Bundle) -> String? {
        let configured = bundle.object(forInfoDictionaryKey: infoKey) as? String
        let trimmed = configured?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !trimmed.isEmpty && !trimmed.contains("$(") ? trimmed : productionAccessGroup
    }

    private static func baseQuery(accessGroup: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
        ]
    }
}
