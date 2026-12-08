import Foundation
import Libbox
import OSLog

struct PathInterfaceSnapshot: Codable {
    let name: String
    let index: Int
    let type: String
}

struct InterfaceSnapshot {
    let defaultInterface: PathInterfaceSnapshot
    let interfacesJSON: String
    let systemDNSJSON: String
}

struct ApplicationProcessCredential: Sendable {
    let selector: TransparentProxyProcessSelector
    let credentials: SOCKSCredentials
    let ruleSetID: String
    let lineID: String?
    let subscriptionID: String?
}

final class EmbeddedSingBoxRuntime {
    private static let networkStateGroup =
        XDialBuildIdentity.appGroupIdentifier

    struct Session {
        let networkEpochID: String
        let port: UInt16
        let credentials: SOCKSCredentials
        /// Active Surge-style process selectors in Scenario binding order, each
        /// paired with its per-session SOCKS credentials. This list is never
        /// persisted or exposed in diagnostics.
        let applicationProcessCredentials: [ApplicationProcessCredential]
        let lineOutbounds: [String: String]
        /// Opaque, Provider-memory-only identities for runtime Line leases.
        /// They never enter ConnectionPlan, reports, logs, or diagnostics.
        let lineRuntimeIdentities: [String: String]
        let ruleSetTags: Set<String>
        let directExcludedNetworks: [TransparentProxyRemoteNetwork]
        let dnsCaptureDomains: [String]
        let tailscaleDNSRecordCount: Int
        /// The process-singleton AnyConnect capability held by this complete
        /// generation. `nil` means the generation does not use AnyConnect.
        /// The value is opaque and must never leave Provider memory.
        let anyConnectRuntimeIdentity: String?
        /// Opaque identity of the process-owned Tailscale capability borrowed
        /// by this generation. `nil` means the generation has no Tailscale Line.
        let tailscaleRuntimeIdentity: String?
        let tailscaleIdentityProfileID: String?
        let tailscaleEndpointTag: String?
    }

    struct PreparedSwitch {
        fileprivate let id: UUID
        let session: Session
    }

    private struct SessionEnvelope: Decodable {
        // Preserve the Go-generated envelope verbatim; Swift never rebuilds Line identities.
        var rawJSON = ""
        struct ApplicationProcessCredential: Decodable {
            let kind: TransparentProxyProcessSelectorKind
            let value: String
            let username: String
            let ruleSetID: String
            let lineID: String?
            let subscriptionID: String?

            enum CodingKeys: String, CodingKey {
                case kind
                case value
                case username
                case ruleSetID = "rule_set_id"
                case lineID = "line_id"
                case subscriptionID = "subscription_id"
            }
        }

        struct AnyConnect: Codable {
            let lineID: String
            let server: String
            let username: String
            let password: String
            let allowInsecure: Bool

            enum CodingKeys: String, CodingKey {
                case lineID = "line_id"
                case server
                case username
                case password
                case allowInsecure = "allow_insecure"
            }
        }

        struct Tailscale: Codable {
            let identityProfileID: String?
            let endpointTag: String
            let exitNode: String
            let magicDNSEnabled: Bool
            let dnsServerTag: String?

            enum CodingKeys: String, CodingKey {
                case identityProfileID = "identity_profile_id"
                case endpointTag = "endpoint_tag"
                case exitNode = "exit_node"
                case magicDNSEnabled = "magic_dns_enabled"
                case dnsServerTag = "dns_server_tag"
            }
        }

        let configJSON: String
        let plan: ConnectionPlan
        let lineOutbounds: [String: String]
        let lineRuntimeIdentities: [String: String]
        let subscriptionOutbounds: [String: [String]]
        let ruleSetTags: [String]
        let applicationProcessCredentials: [ApplicationProcessCredential]?
        var directExcludedNetworks: [TransparentProxyRemoteNetwork]?
        let anyConnect: AnyConnect?
        let tailscale: Tailscale?

        enum CodingKeys: String, CodingKey {
            case configJSON = "config_json"
            case plan
            case lineOutbounds = "line_outbounds"
            case lineRuntimeIdentities = "line_runtime_identities"
            case subscriptionOutbounds = "subscription_outbounds"
            case ruleSetTags = "rule_set_tags"
            case applicationProcessCredentials = "application_process_credentials"
            case directExcludedNetworks = "direct_excluded_networks"
            case anyConnect = "anyconnect"
            case tailscale
        }
    }

    private struct RuleSetBootstrapEnvelope: Decodable {
        struct Refresh: Codable {
            let ruleSetID: String
            let url: String
            let localPath: String
            let inputFormat: String
            let storedFormat: String
            let outboundTag: String
            let resolverTag: String

            enum CodingKeys: String, CodingKey {
                case ruleSetID = "rule_set_id"
                case url
                case localPath = "local_path"
                case inputFormat = "input_format"
                case storedFormat = "stored_format"
                case outboundTag = "outbound_tag"
                case resolverTag = "resolver_tag"
            }
        }

        struct BootstrapSession: Decodable {
            let configJSON: String
            let lineID: String
            let outboundTag: String
            let refreshes: [Refresh]
            let reuseActive: Bool
            let anyConnect: SessionEnvelope.AnyConnect?
            let tailscale: SessionEnvelope.Tailscale?

            enum CodingKeys: String, CodingKey {
                case configJSON = "config_json"
                case lineID = "line_id"
                case outboundTag = "outbound_tag"
                case refreshes
                case reuseActive = "reuse_active"
                case anyConnect = "anyconnect"
                case tailscale
            }
        }

        let preflightSessions: [BootstrapSession]?
        let backgroundSessions: [BootstrapSession]?

        enum CodingKeys: String, CodingKey {
            case preflightSessions = "preflight_sessions"
            case backgroundSessions = "background_sessions"
        }
    }

    private struct TailscaleStatus: Decodable {
        struct Readiness: Decodable {
            struct DERP: Decodable {
                let observed: Bool
                let clientCount: Int
                let protocolReadyCount: Int
                let homeConfigured: Bool
                let homeState: String
                let homeKeyRelation: String
                let homeIdealKnown: Bool
                let homeIdeal: Bool
                let homeConnectionGeneration: UInt64
                let homeServerChangeSequence: UInt64

                enum CodingKeys: String, CodingKey {
                    case observed
                    case clientCount = "client_count"
                    case protocolReadyCount = "protocol_ready_count"
                    case homeConfigured = "home_configured"
                    case homeState = "home_state"
                    case homeKeyRelation = "home_key_relation"
                    case homeIdealKnown = "home_ideal_known"
                    case homeIdeal = "home_ideal"
                    case homeConnectionGeneration =
                        "home_connection_generation"
                    case homeServerChangeSequence =
                        "home_server_change_sequence"
                }
            }

            struct Control: Decodable {
                let generation: UInt64
                let observed: Bool
                let clientPresent: Bool
                let resetForCurrentClient: Bool
                let setForCurrentClient: Bool
                let preferredDERPRelation: String

                enum CodingKeys: String, CodingKey {
                    case generation
                    case observed
                    case clientPresent = "client_present"
                    case resetForCurrentClient =
                        "reset_for_current_client"
                    case setForCurrentClient = "set_for_current_client"
                    case preferredDERPRelation =
                        "preferred_derp_relation"
                }
            }

            let derp: DERP
            let control: Control
        }

        struct ExitNode: Decodable {
            let id: String
            let ip: String
            let online: Bool
            let selected: Bool
            let active: Bool
            let pathCandidate: String
            let txBytes: Int64
            let rxBytes: Int64
            let hasHandshake: Bool
            let inNetworkMap: Bool
            let inMagicSock: Bool
            let inEngine: Bool
            let controlHomeRelation: String
            let derpPath: TailscalePeerDERPPath

            enum CodingKeys: String, CodingKey {
                case id
                case ip
                case online
                case selected
                case active
                case pathCandidate = "path_candidate"
                case txBytes = "tx_bytes"
                case rxBytes = "rx_bytes"
                case hasHandshake = "has_handshake"
                case inNetworkMap = "in_network_map"
                case inMagicSock = "in_magic_sock"
                case inEngine = "in_engine"
                case controlHomeRelation = "control_home_relation"
                case derpPath = "derp_path"
            }
        }

        let backendState: String
        let authURL: String
        let healthCount: Int
        let controlSelfHomePresent: Bool
        let magicDNSReady: Bool
        let readiness: Readiness
        let exitNodes: [ExitNode]

        enum CodingKeys: String, CodingKey {
            case backendState = "backend_state"
            case authURL = "auth_url"
            case healthCount = "health_count"
            case controlSelfHomePresent = "control_self_home_present"
            case magicDNSReady = "magic_dns_ready"
            case readiness
            case exitNodes = "exit_nodes"
        }
    }

    private struct RuntimeDiagnostics: Decodable {
        let handshakeCompleted: Bool

        enum CodingKeys: String, CodingKey {
            case handshakeCompleted = "handshake_completed"
        }
    }

    private struct TailscalePeerDERPPathObservation {
        let nodeID: String
        let path: TailscalePeerDERPPath
    }

    private enum TailscaleRuntimeGeneration {
        case active
        case preparedSwitch
    }

    private struct GenerationReadiness {
        let lineCapabilities: [String: LineAddressFamilyCapability]
        let preparedTailscaleDNS: TransparentProxyPreparedTailscaleDNS?
    }

    private struct TailscaleReadinessResult {
        let capability: LineAddressFamilyCapability
        let preparedDNS: TransparentProxyPreparedTailscaleDNS?
    }

    private struct PreparedBoxGeneration {
        let anyConnectTaskID: String?
        let anyConnectRuntimeIdentity: String?
        let tailscaleRuntime: TailscaleRuntimeReference?
        let reusedLineIDs: [String]
    }

    private let logger: Logger
    private let callback: EngineCallback
    private let engineLock = NSLock()
    private var engine: LibboxLibbox?
    private var backgroundRuleSetSessions:
        [RuleSetBootstrapEnvelope.BootstrapSession] = []
    private var backgroundNetworkSnapshot: InterfaceSnapshot?
    // Physical network observation survives candidate failure. The committed
    // Box can still belong to the previous network while its Lines recover on
    // the newly observed one.
    private var observedNetworkSnapshot: InterfaceSnapshot?
    private var observedNetworkEpochID: String?
    private var backgroundCancellation: ConnectionCancellation?
    private let acquisitionLock = NSLock()
    private var acquisitionEngine: LibboxLibbox?
    private struct PreparedSwitchState {
        let id: UUID
        let backgroundRuleSetSessions:
            [RuleSetBootstrapEnvelope.BootstrapSession]
        let networkSnapshot: InterfaceSnapshot
        let cancellation: ConnectionCancellation
        let anyConnectTaskID: String?
    }
    private var preparedSwitchState: PreparedSwitchState?
    private let lineRecoveryConditions: LineRecoveryConditionsRelay?

    init(
        logger: Logger,
        lineRecoveryConditions: LineRecoveryConditionsRelay? = nil,
        onFatalError:
            @escaping @Sendable (ConnectionRuntimeFailure) -> Void
    ) {
        self.logger = logger
        self.lineRecoveryConditions = lineRecoveryConditions
        callback = EngineCallback(
            logger: logger,
            onFatalError: onFatalError
        )
    }

    func start(
        profileJSON: String,
        networkSnapshot: InterfaceSnapshot,
        reporter: ConnectionTransactionReporter,
        cancellation: ConnectionCancellation
    ) throws -> Session {
        try checkCancellation(cancellation)
        guard currentEngine() == nil else {
            throw RuntimeError.alreadyRunning
        }

        let port = UInt16.random(in: 20_000 ... 60_000)
        let credentials = SOCKSCredentials(
            username: UUID().uuidString,
            password: UUID().uuidString + UUID().uuidString
        )
        let basePath = try runtimeDirectory(profileJSON: profileJSON)
        let networkEpochID = selectNetworkEpoch(
            networkSnapshot, requested: nil, forceNew: true
        )

        try checkCancellation(cancellation)
        reporter.setState(.preparing)
        let directIPv6Available = try probeDirectIPv6Capability(
            reporter: reporter,
            cancellation: cancellation
        )
        var bootstrapPort = UInt16.random(in: 20_000 ... 60_000)
        while bootstrapPort == port {
            bootstrapPort = UInt16.random(in: 20_000 ... 60_000)
        }
        let bootstrap = try generateRuleSetBootstrap(
            profileJSON: profileJSON,
            basePath: basePath,
            port: bootstrapPort,
            networkSnapshot: networkSnapshot,
            directIPv6Available: directIPv6Available
        )
        for bootstrapSession in bootstrap.preflightSessions ?? [] {
            try runRuleSetAcquisitionSession(
                bootstrapSession,
                networkSnapshot: networkSnapshot,
                reporter: reporter,
                cancellation: cancellation
            )
        }
        let preparationCallback = PreparationCallback(
            reporter: reporter
        )
        let envelope = try generateSessionEnvelope(
            profileJSON: profileJSON,
            basePath: basePath,
            port: port,
            credentials: credentials,
            networkSnapshot: networkSnapshot,
            directIPv6Available: directIPv6Available,
            preparationCallback: preparationCallback
        )
        try checkCancellation(cancellation)
        try reporter.validate(plan: envelope.plan)
        reporter.setPendingTasks(kind: "rule_set", state: .ready)
        reporter.setTasks(kind: "line", state: .running)
        reporter.setTasks(kind: "subscription", state: .running)
        reporter.setTask(id: "dns:scenario", state: .running)
        reporter.setTask(id: "data-plane:sing-box", state: .running)
        try checkCancellation(cancellation)
        LibboxSetClientVersion(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
        guard let instance = LibboxNew(callback) else {
            throw RuntimeError.unavailable
        }
        // Before any Line can start its local recovery, so a sleep report that
        // arrived during preparation already gates it.
        lineRecoveryConditions?.attach { [weak instance, logger = self.logger] json in
            do {
                try instance?.setLineRecoveryConditions(json)
            } catch {
                logger.error(
                    "line-recovery-conditions-rejected error=\(error.localizedDescription, privacy: .public)"
                )
            }
        }
        let anyConnectTaskID = envelope.plan.tasks.first {
            $0.kind == "line" && $0.resourceType == "vpn"
        }?.id
        let anyConnectRuntimeIdentity = try self.anyConnectRuntimeIdentity(
            in: envelope
        )
        let tailscaleRuntime = try self.tailscaleRuntime(in: envelope)
        callback.attach(
            engine: instance,
            taskID: anyConnectTaskID ?? "data-plane:sing-box",
            reporter: reporter
        )
#if DEBUG
        instance.setDebugRoutingProbeEnabled(true)
#endif
        instance.setUnderlayInterfaceBinding(true)
        try instance.setNetworkInterfaces(networkSnapshot.interfacesJSON)
        instance.setDefaultInterface(
            networkSnapshot.defaultInterface.name,
            index: networkSnapshot.defaultInterface.index
        )
        logger.notice(
            "platform-interface name=\(networkSnapshot.defaultInterface.name, privacy: .public) socketBinding=true"
        )

        do {
            try withLineReadinessFailure(instance) {
                try instance.start(
                    forNetwork: envelope.rawJSON,
                    networkContextJSON: try networkContextJSON(
                        networkSnapshot, epoch: networkEpochID
                    ),
                    anyConnectDialAddress: try resolveAnyConnectAddress(envelope)
                )
            }
            try checkCancellation(cancellation)
            let baselineReadiness = try prepareGenerationReadiness(
                instance,
                envelope: envelope,
                directIPv6Available: directIPv6Available,
                reporter: reporter,
                cancellation: cancellation,
                generation: .active
            )
            var finalEnvelope = envelope
            var finalPort = port
            var finalCredentials = credentials
            var finalReadiness = baselineReadiness
            if requiresConstrainedRegeneration(
                baselineReadiness,
                envelope: envelope
            ) {
                let capabilitiesJSON = try
                    LineAddressFamilyCapabilityCodec.encodeSnapshot(
                        baselineReadiness.lineCapabilities
                    )
                var constrainedPort = UInt16.random(
                    in: 20_000 ... 60_000
                )
                while constrainedPort == port ||
                    constrainedPort == bootstrapPort
                {
                    constrainedPort = UInt16.random(
                        in: 20_000 ... 60_000
                    )
                }
                let constrainedCredentials = SOCKSCredentials(
                    username: UUID().uuidString,
                    password:
                        UUID().uuidString + UUID().uuidString
                )
                let constrainedEnvelope = try generateSessionEnvelope(
                    profileJSON: profileJSON,
                    basePath: basePath,
                    port: constrainedPort,
                    credentials: constrainedCredentials,
                    networkSnapshot: networkSnapshot,
                    directIPv6Available: directIPv6Available,
                    lineCapabilitiesJSON: capabilitiesJSON,
                    preparationCallback: preparationCallback
                )
                try validateConstrainedEnvelope(
                    constrainedEnvelope,
                    matches: envelope
                )
                _ = try prepareBoxGeneration(
                    instance,
                    envelope: constrainedEnvelope,
                    sourceAnyConnectRuntimeIdentity:
                        anyConnectRuntimeIdentity,
                    networkSnapshot: networkSnapshot,
                    networkEpochID: networkEpochID,
                    cancellation: cancellation
                )
                let constrainedReadiness = try
                    prepareGenerationReadiness(
                        instance,
                        envelope: constrainedEnvelope,
                        directIPv6Available: directIPv6Available,
                        reporter: reporter,
                        cancellation: cancellation,
                        generation: .preparedSwitch
                    )
                try validateConstrainedReadiness(
                    constrainedReadiness,
                    matches: baselineReadiness
                )
                try verifySubscriptionReadiness(
                    instance,
                    envelope: constrainedEnvelope,
                    reporter: reporter,
                    cancellation: cancellation,
                    generation: .preparedSwitch
                )
                try instance.commitPreparedSwitch()
                try instance.retireCommittedSwitch()
                finalEnvelope = constrainedEnvelope
                finalPort = constrainedPort
                finalCredentials = constrainedCredentials
                // The constrained configuration was compiled from the
                // baseline facts; the second probe only confirmed them.
                finalReadiness = GenerationReadiness(
                    lineCapabilities:
                        baselineReadiness.lineCapabilities,
                    preparedTailscaleDNS:
                        constrainedReadiness.preparedTailscaleDNS
                )
                logger.notice(
                    "line-address-family-config-converged degraded=true"
                )
            } else {
                try verifySubscriptionReadiness(
                    instance,
                    envelope: envelope,
                    reporter: reporter,
                    cancellation: cancellation,
                    generation: .active
                )
            }
            try reportLineCapabilities(
                finalReadiness.lineCapabilities,
                envelope: finalEnvelope,
                reporter: reporter
            )
            reporter.setTask(id: "dns:scenario", state: .ready)
            try checkCancellation(cancellation)
            let safeBackgroundSessions =
                (bootstrap.backgroundSessions ?? []).filter { candidate in
                    let conflictsWithActiveSingleton =
                        !candidate.reuseActive &&
                        ((candidate.anyConnect != nil &&
                            finalEnvelope.anyConnect != nil) ||
                            (candidate.tailscale != nil &&
                                finalEnvelope.tailscale != nil))
                    if conflictsWithActiveSingleton {
                        logger.warning(
                            "rule-set-refresh-deferred reason=active-singleton-conflict line=\(candidate.lineID, privacy: .public)"
                        )
                    }
                    return !conflictsWithActiveSingleton
                }
            engineLock.lock()
            engine = instance
            backgroundRuleSetSessions =
                safeBackgroundSessions
            backgroundNetworkSnapshot = networkSnapshot
            backgroundCancellation = cancellation
            engineLock.unlock()
            reporter.setTask(
                id: "data-plane:sing-box",
                state: .ready
            )
            logger.notice("sing-box-started port=\(finalPort)")
            return Session(
                networkEpochID: networkEpochID,
                port: finalPort,
                credentials: finalCredentials,
                applicationProcessCredentials:
                    (finalEnvelope.applicationProcessCredentials ?? []).map { entry in
                        ApplicationProcessCredential(
                            selector: TransparentProxyProcessSelector(
                                kind: entry.kind,
                                value: entry.value
                            )!,
                            credentials: SOCKSCredentials(
                                username: entry.username,
                                password: finalCredentials.password
                            ),
                            ruleSetID: entry.ruleSetID,
                            lineID: entry.lineID,
                            subscriptionID: entry.subscriptionID
                        )
                    },
                lineOutbounds: finalEnvelope.lineOutbounds,
                lineRuntimeIdentities:
                    finalEnvelope.lineRuntimeIdentities,
                ruleSetTags: Set(finalEnvelope.ruleSetTags),
                directExcludedNetworks:
                    finalEnvelope.directExcludedNetworks ?? [],
                dnsCaptureDomains:
                    finalReadiness.preparedTailscaleDNS?
                        .captureDomains ?? [],
                tailscaleDNSRecordCount:
                    finalReadiness.preparedTailscaleDNS?
                        .recordCount ?? 0,
                anyConnectRuntimeIdentity:
                    anyConnectRuntimeIdentity,
                tailscaleRuntimeIdentity:
                    tailscaleRuntime?.identity,
                tailscaleIdentityProfileID: finalEnvelope.tailscale?.identityProfileID,
                tailscaleEndpointTag: finalEnvelope.tailscale?.endpointTag
            )
        } catch {
            callback.markStopped()
            try? instance.stop()
            throw error
        }
    }

    /// Builds a complete unpublished generation beside the currently running
    /// one. The active engine, callback reporter and background refresh state
    /// are intentionally left untouched until `commitPreparedSwitch`.
    func prepareSwitch(
        profileJSON: String,
        networkSnapshot: InterfaceSnapshot,
        refreshLineRuntimes: Bool,
        networkEpochID requestedNetworkEpochID: String?,
        sourceSession: Session,
        reporter: ConnectionTransactionReporter,
        cancellation: ConnectionCancellation
    ) throws -> PreparedSwitch {
        try checkCancellation(cancellation)
        guard let instance = currentEngine() else {
            throw RuntimeError.switchSourceUnavailable
        }
        engineLock.lock()
        let alreadyPrepared = preparedSwitchState != nil
        engineLock.unlock()
        guard !alreadyPrepared else {
            throw RuntimeError.switchAlreadyPreparing
        }
        // A retry retains the host's settled epoch. Manual Scenario changes on
        // the same Underlay borrow the current epoch, while an older host's
        // refresh request still creates a fresh network boundary.
        let networkEpochID = selectNetworkEpoch(
            networkSnapshot,
            requested: requestedNetworkEpochID,
            forceNew: refreshLineRuntimes
        )

        var port = UInt16.random(in: 20_000 ... 60_000)
        while port == sourceSession.port {
            port = UInt16.random(in: 20_000 ... 60_000)
        }
        let credentials = SOCKSCredentials(
            username: UUID().uuidString,
            password: UUID().uuidString + UUID().uuidString
        )
        let basePath = try runtimeDirectory(profileJSON: profileJSON)

        reporter.setState(.preparing)
        reporter.markUnderlaySnapshotReady()
        let directIPv6Available = try probeDirectIPv6Capability(
            reporter: reporter,
            cancellation: cancellation
        )
        var bootstrapPort = UInt16.random(in: 20_000 ... 60_000)
        while bootstrapPort == port || bootstrapPort == sourceSession.port {
            bootstrapPort = UInt16.random(in: 20_000 ... 60_000)
        }
        let bootstrap = try generateRuleSetBootstrap(
            profileJSON: profileJSON,
            basePath: basePath,
            port: bootstrapPort,
            networkSnapshot: networkSnapshot,
            directIPv6Available: directIPv6Available
        )
        for session in bootstrap.preflightSessions ?? [] {
            try checkCancellation(cancellation)
            if session.lineID == "direct" && sourceSession.networkEpochID == networkEpochID {
                for refresh in session.refreshes {
                    try checkCancellation(cancellation)
                    try instance.refreshRuleSet(encodedRuleSetRefreshRequest(refresh))
                }
            } else {
                // Isolated fetches may coexist with the active Box, except for
                // adapters that own process-wide protocol state.
                guard session.anyConnect == nil, session.tailscale == nil else {
                    throw RuntimeError.switchRuleSetPreflightUnavailable
                }
                try runRuleSetAcquisitionSession(session, networkSnapshot: networkSnapshot,
                                                 reporter: reporter, cancellation: cancellation)
            }
        }

        let preparationCallback = PreparationCallback(reporter: reporter)
        let envelope = try generateSessionEnvelope(
            profileJSON: profileJSON,
            basePath: basePath,
            port: port,
            credentials: credentials,
            networkSnapshot: networkSnapshot,
            directIPv6Available: directIPv6Available,
            preparationCallback: preparationCallback
        )
        try checkCancellation(cancellation)
        try reporter.validate(plan: envelope.plan)
        reporter.setPendingTasks(kind: "rule_set", state: .ready)
        reporter.setTasks(kind: "line", state: .running)
        reporter.setTasks(kind: "subscription", state: .running)
        reporter.setTask(id: "dns:scenario", state: .running)
        reporter.setTask(id: "data-plane:sing-box", state: .running)

        do {
            let baselinePreparedGeneration = try prepareBoxGeneration(
                instance,
                envelope: envelope,
                sourceAnyConnectRuntimeIdentity:
                    sourceSession.anyConnectRuntimeIdentity,
                networkSnapshot: networkSnapshot,
                networkEpochID: networkEpochID,
                cancellation: cancellation
            )
            let baselineReadiness = try prepareGenerationReadiness(
                instance,
                envelope: envelope,
                directIPv6Available: directIPv6Available,
                reporter: reporter,
                cancellation: cancellation,
                generation: .preparedSwitch
            )
            var finalEnvelope = envelope
            var finalReadiness = baselineReadiness
            var finalPreparedGeneration =
                baselinePreparedGeneration
            if requiresConstrainedRegeneration(
                baselineReadiness,
                envelope: envelope
            ) {
                let capabilitiesJSON = try
                    LineAddressFamilyCapabilityCodec.encodeSnapshot(
                        baselineReadiness.lineCapabilities
                    )
                try instance.abortPreparedSwitch()
                try checkCancellation(cancellation)
                let constrainedEnvelope = try generateSessionEnvelope(
                    profileJSON: profileJSON,
                    basePath: basePath,
                    port: port,
                    credentials: credentials,
                    networkSnapshot: networkSnapshot,
                    directIPv6Available: directIPv6Available,
                    lineCapabilitiesJSON: capabilitiesJSON,
                    preparationCallback: preparationCallback
                )
                try validateConstrainedEnvelope(
                    constrainedEnvelope,
                    matches: envelope
                )
                let constrainedPreparedGeneration = try
                    prepareBoxGeneration(
                        instance,
                        envelope: constrainedEnvelope,
                        sourceAnyConnectRuntimeIdentity:
                            sourceSession.anyConnectRuntimeIdentity,
                        networkSnapshot: networkSnapshot,
                        // This is configuration convergence inside the same
                        // network epoch. Shared Line runtimes already consumed
                        // the epoch refresh while preparing the baseline.
                        networkEpochID: networkEpochID,
                        cancellation: cancellation
                    )
                let constrainedReadiness = try
                    prepareGenerationReadiness(
                        instance,
                        envelope: constrainedEnvelope,
                        directIPv6Available: directIPv6Available,
                        reporter: reporter,
                        cancellation: cancellation,
                        generation: .preparedSwitch
                    )
                try validateConstrainedReadiness(
                    constrainedReadiness,
                    matches: baselineReadiness
                )
                finalEnvelope = constrainedEnvelope
                // The constrained configuration was compiled from the
                // baseline facts; the second probe only confirmed them.
                finalReadiness = GenerationReadiness(
                    lineCapabilities:
                        baselineReadiness.lineCapabilities,
                    preparedTailscaleDNS:
                        constrainedReadiness.preparedTailscaleDNS
                )
                finalPreparedGeneration =
                    constrainedPreparedGeneration
                logger.notice(
                    "line-address-family-config-converged degraded=true"
                )
            }
            try verifySubscriptionReadiness(
                instance,
                envelope: finalEnvelope,
                reporter: reporter,
                cancellation: cancellation,
                generation: .preparedSwitch
            )
            for lineID in finalPreparedGeneration.reusedLineIDs {
                reporter.note(
                    code:
                        ConnectionReportRuntimeFacts.lineRuntimeReusedCode,
                    // The capability is shared; its owner may have recovered
                    // the transport while this candidate waited for readiness.
                    message: "已复用现有线路运行能力",
                    taskID: "line:\(lineID)",
                    facts: ["reused": true]
                )
            }
            try reportLineCapabilities(
                finalReadiness.lineCapabilities,
                envelope: finalEnvelope,
                reporter: reporter
            )
            reporter.setTask(id: "dns:scenario", state: .ready)
            reporter.setTask(id: "data-plane:sing-box", state: .ready)
            try checkCancellation(cancellation)

            let safeBackgroundSessions =
                (bootstrap.backgroundSessions ?? []).filter { candidate in
                    let conflictsWithActiveSingleton =
                        !candidate.reuseActive &&
                        ((candidate.anyConnect != nil &&
                            finalEnvelope.anyConnect != nil) ||
                            (candidate.tailscale != nil &&
                                finalEnvelope.tailscale != nil))
                    return !conflictsWithActiveSingleton
                }
            let preparedID = UUID()
            let candidateSession = Session(
                networkEpochID: networkEpochID,
                port: port,
                credentials: credentials,
                applicationProcessCredentials:
                    (finalEnvelope.applicationProcessCredentials ?? []).map { entry in
                        ApplicationProcessCredential(
                            selector: TransparentProxyProcessSelector(
                                kind: entry.kind,
                                value: entry.value
                            )!,
                            credentials: SOCKSCredentials(
                                username: entry.username,
                                password: credentials.password
                            ),
                            ruleSetID: entry.ruleSetID,
                            lineID: entry.lineID,
                            subscriptionID: entry.subscriptionID
                        )
                    },
                lineOutbounds: finalEnvelope.lineOutbounds,
                lineRuntimeIdentities:
                    finalEnvelope.lineRuntimeIdentities,
                ruleSetTags: Set(finalEnvelope.ruleSetTags),
                directExcludedNetworks:
                    finalEnvelope.directExcludedNetworks ?? [],
                dnsCaptureDomains:
                    finalReadiness.preparedTailscaleDNS?
                        .captureDomains ?? [],
                tailscaleDNSRecordCount:
                    finalReadiness.preparedTailscaleDNS?
                        .recordCount ?? 0,
                anyConnectRuntimeIdentity:
                    finalPreparedGeneration
                        .anyConnectRuntimeIdentity,
                tailscaleRuntimeIdentity:
                    finalPreparedGeneration.tailscaleRuntime?
                        .identity,
                tailscaleIdentityProfileID: finalEnvelope.tailscale?.identityProfileID,
                tailscaleEndpointTag: finalEnvelope.tailscale?.endpointTag
            )
            engineLock.lock()
            let mayPublish = engine === instance &&
                !cancellation.isCancelled &&
                preparedSwitchState == nil
            if mayPublish {
                preparedSwitchState = PreparedSwitchState(
                    id: preparedID,
                    backgroundRuleSetSessions:
                        safeBackgroundSessions,
                    networkSnapshot: networkSnapshot,
                    cancellation: cancellation,
                    anyConnectTaskID:
                        finalPreparedGeneration.anyConnectTaskID
                )
            }
            engineLock.unlock()
            guard mayPublish else {
                throw cancellation.isCancelled
                    ? RuntimeError.cancelled
                    : RuntimeError.switchSourceUnavailable
            }
            return PreparedSwitch(
                id: preparedID,
                session: candidateSession
            )
        } catch {
            let failure = lineReadinessFailure(instance, underlying: error)
            try? instance.abortPreparedSwitch()
            engineLock.lock()
            preparedSwitchState = nil
            engineLock.unlock()
            if cancellation.isCancelled {
                throw RuntimeError.cancelled
            }
            throw failure
        }
    }

    /// Publishes only the already-prepared immutable Box. Libbox retains the
    /// source generation so its existing relay claims remain valid until the
    /// Provider completes bounded drain and calls `retireCommittedSwitch()`.
    func commitPreparedSwitch(
        _ prepared: PreparedSwitch,
        reporter: ConnectionTransactionReporter
    ) throws {
        guard let instance = currentEngine() else {
            throw RuntimeError.switchSourceUnavailable
        }
        engineLock.lock()
        guard let state = preparedSwitchState,
              state.id == prepared.id else {
            engineLock.unlock()
            throw RuntimeError.switchCandidateUnavailable
        }
        engineLock.unlock()

        try withLineReadinessFailure(instance) {
            try instance.commitPreparedSwitch()
        }

        engineLock.lock()
        let oldCancellation = backgroundCancellation
        backgroundRuleSetSessions = state.backgroundRuleSetSessions
        backgroundNetworkSnapshot = state.networkSnapshot
        backgroundCancellation = state.cancellation
        preparedSwitchState = nil
        engineLock.unlock()
        oldCancellation?.cancel()
        callback.retarget(
            engine: instance,
            taskID: state.anyConnectTaskID ?? "data-plane:sing-box",
            reporter: reporter
        )
    }

    func retireCommittedSwitch() throws {
        guard let instance = currentEngine() else {
            throw RuntimeError.switchSourceUnavailable
        }
        try instance.retireCommittedSwitch()
    }

    /// Safe from a queue other than the Provider engine queue. Go invalidates
    /// the preparation token before returning, so a blocked Prepare cannot
    /// later publish a cancelled candidate.
    func abortPreparedSwitch() {
        guard let instance = currentEngine() else { return }
        let abortError: Error?
        do {
            try instance.abortPreparedSwitch()
            abortError = nil
        } catch {
            abortError = error
        }
        engineLock.lock()
        preparedSwitchState = nil
        engineLock.unlock()
        if let abortError {
            logger.warning(
                "scenario-switch-abort-failed error=\(abortError.localizedDescription, privacy: .public)"
            )
        }
    }

    static func switchFailureCode(for error: Error) -> String {
        (error as? RuntimeError)?.reportCode ??
            (error as? ConnectionRuntimeFailure)?.code ??
            "scenario-switch-prepare-failed"
    }

    private struct LineReadinessFailureSnapshot: Decodable {
        let state: String
        let code: String
    }

    private func lineReadinessFailureCode(_ instance: LibboxLibbox) -> String? {
        guard let data = instance.lineReadiness().data(using: .utf8),
              let status = try? JSONDecoder().decode(
                LineReadinessFailureSnapshot.self, from: data
              ),
              status.state == "failed",
              ["line-readiness-transient", "line-readiness-terminal",
               "line-readiness-cancelled", "network-superseded"].contains(status.code)
        else { return nil }
        return status.code
    }

    private func lineReadinessFailure(
        _ instance: LibboxLibbox,
        underlying error: Error
    ) -> Error {
        // Preserve existing protocol-specific terminal evidence. Go errors
        // cross gomobile as NSError, so their retry class uses a separate,
        // structured result instead of parsing a display message.
        if error is ConnectionRuntimeFailure || error is RuntimeError {
            return error
        }
        guard let code = lineReadinessFailureCode(instance)
        else { return error }
        return ConnectionRuntimeFailure(
            code: code,
            message: error.localizedDescription,
            taskID: "data-plane:sing-box",
            evidence: nil
        )
    }

    private func withLineReadinessFailure<T>(
        _ instance: LibboxLibbox,
        operation: () throws -> T
    ) throws -> T {
        do { return try operation() }
        catch { throw lineReadinessFailure(instance, underlying: error) }
    }

    private func resolveAnyConnectAddress(
        _ envelope: SessionEnvelope
    ) throws -> String {
        guard let anyConnect = envelope.anyConnect else { return "" }
        let taskID = envelope.plan.tasks.first {
            $0.kind == "line" && $0.resourceType == "vpn"
        }?.id ?? ConnectionRuntimeFailure.dataPlaneTaskID
        return try resolveAnyConnectServerIPv4(
            anyConnect.server,
            taskID: taskID
        )
    }

    private func resolveAnyConnectServerIPv4(
        _ server: String,
        taskID: String
    ) throws -> String {
        let resolution = LibboxResolveVPNServer(server)
        return try AnyConnectServerResolution.resolve(
            value: resolution?.value ?? "",
            message: resolution?.message ?? "",
            retryable: resolution?.retryable ?? false,
            taskID: taskID
        )
    }

    private func networkContextJSON(
        _ snapshot: InterfaceSnapshot,
        epoch: String
    ) throws -> String {
        guard let interfacesData = snapshot.interfacesJSON.data(using: .utf8),
              let interfaces = try JSONSerialization.jsonObject(
                with: interfacesData
              ) as? [[String: Any]],
              let dnsData = snapshot.systemDNSJSON.data(using: .utf8),
              let systemDNS = try JSONSerialization.jsonObject(
                with: dnsData
              ) as? [String] else {
            throw RuntimeError.invalidSessionEnvelope
        }
        let data = try JSONSerialization.data(withJSONObject: [
            "epoch": epoch,
            "network_interfaces": interfaces,
            "default_interface_name": snapshot.defaultInterface.name,
            "default_interface_index": snapshot.defaultInterface.index,
            "system_dns": systemDNS,
        ], options: [.sortedKeys])
        guard let encoded = String(data: data, encoding: .utf8) else {
            throw RuntimeError.invalidSessionEnvelope
        }
        return encoded
    }

    private func sameNetworkSnapshot(
        _ source: InterfaceSnapshot?,
        _ target: InterfaceSnapshot
    ) -> Bool {
        guard let source else { return false }
        return source.defaultInterface.name == target.defaultInterface.name
            && source.defaultInterface.index == target.defaultInterface.index
            && source.interfacesJSON == target.interfacesJSON
            && source.systemDNSJSON == target.systemDNSJSON
    }

    private func selectNetworkEpoch(
        _ snapshot: InterfaceSnapshot,
        requested: String?,
        forceNew: Bool
    ) -> String {
        engineLock.lock()
        defer { engineLock.unlock() }
        let epoch: String
        if let requested {
            epoch = requested
        } else if !forceNew,
                  sameNetworkSnapshot(observedNetworkSnapshot, snapshot),
                  let observedNetworkEpochID {
            epoch = observedNetworkEpochID
        } else {
            epoch = UUID().uuidString
        }
        observedNetworkEpochID = epoch
        observedNetworkSnapshot = snapshot
        return epoch
    }

    private func anyConnectRuntimeIdentity(
        in envelope: SessionEnvelope
    ) throws -> String? {
        let vpnLineIDs = envelope.plan.tasks.compactMap { task in
            task.kind == "line" && task.resourceType == "vpn"
                ? task.resourceID
                : nil
        }
        if envelope.anyConnect == nil {
            guard vpnLineIDs.isEmpty else {
                throw RuntimeError.invalidSessionEnvelope
            }
            return nil
        }
        guard
            vpnLineIDs.count == 1,
            let lineID = vpnLineIDs.first,
            envelope.anyConnect?.lineID == lineID,
            let identity = envelope.lineRuntimeIdentities[lineID]
        else {
            throw RuntimeError.invalidSessionEnvelope
        }
        return identity
    }

    private struct TailscaleRuntimeReference {
        let lineID: String
        let identity: String
    }

    private func tailscaleRuntime(
        in envelope: SessionEnvelope
    ) throws -> TailscaleRuntimeReference? {
        let lineIDs = envelope.plan.tasks.compactMap { task in
            task.kind == "line" && task.resourceType == "tailscale"
                ? task.resourceID
                : nil
        }
        if envelope.tailscale == nil {
            guard lineIDs.isEmpty else {
                throw RuntimeError.invalidSessionEnvelope
            }
            return nil
        }
        guard
            lineIDs.count == 1,
            let lineID = lineIDs.first,
            envelope.tailscale?.endpointTag == "tailscale-\(lineID)",
            let identity = envelope.lineRuntimeIdentities[lineID]
        else {
            throw RuntimeError.invalidSessionEnvelope
        }
        return TailscaleRuntimeReference(
            lineID: lineID,
            identity: identity
        )
    }

    private func generateSessionEnvelope(
        profileJSON: String,
        basePath: URL,
        port: UInt16,
        credentials: SOCKSCredentials,
        networkSnapshot: InterfaceSnapshot,
        directIPv6Available: Bool,
        lineCapabilitiesJSON: String? = nil,
        preparationCallback: PreparationCallback
    ) throws -> SessionEnvelope {
        var generationError: NSError?
        let envelopeJSON: String
        if let lineCapabilitiesJSON {
            envelopeJSON =
                LibboxGenerateTransparentProxySessionWithLineCapabilitiesAndCallback(
                    profileJSON,
                    basePath.path,
                    Int(port),
                    credentials.username,
                    credentials.password,
                    networkSnapshot.defaultInterface.name,
                    networkSnapshot.systemDNSJSON,
                    directIPv6Available,
                    lineCapabilitiesJSON,
                    preparationCallback,
                    &generationError
                )
        } else {
            envelopeJSON =
                LibboxGenerateTransparentProxySessionWithCapabilitiesAndCallback(
                    profileJSON,
                    basePath.path,
                    Int(port),
                    credentials.username,
                    credentials.password,
                    networkSnapshot.defaultInterface.name,
                    networkSnapshot.systemDNSJSON,
                    directIPv6Available,
                    preparationCallback,
                    &generationError
                )
        }
        if let generationError {
            throw generationError
        }
        return try decodeSessionEnvelope(envelopeJSON)
    }

    private func generateRuleSetBootstrap(
        profileJSON: String,
        basePath: URL,
        port: UInt16,
        networkSnapshot: InterfaceSnapshot,
        directIPv6Available: Bool,
        useBundledRules: Bool = true
    ) throws -> RuleSetBootstrapEnvelope {
        var generationError: NSError?
        let username = UUID().uuidString
        let password = UUID().uuidString + UUID().uuidString
        let bootstrapJSON =
            LibboxGenerateTransparentProxyRuleSetBootstrapWithCapabilities(
                profileJSON,
                basePath.path,
                Int(port),
                username,
                password,
                networkSnapshot.defaultInterface.name,
                networkSnapshot.systemDNSJSON,
                directIPv6Available,
                &generationError
            )
        if let generationError {
            throw generationError
        }
        guard
            let bootstrapData = bootstrapJSON.data(using: .utf8),
            let bootstrap = try? JSONDecoder().decode(
                RuleSetBootstrapEnvelope.self,
                from: bootstrapData
            ),
            (bootstrap.preflightSessions ?? []).allSatisfy(
                isValidRuleSetBootstrapSession
            ),
            (bootstrap.backgroundSessions ?? []).allSatisfy(
                isValidRuleSetBootstrapSession
            )
        else {
            throw RuntimeError.invalidSessionEnvelope
        }
        if useBundledRules, installBundledRules(for: bootstrap, basePath: basePath) {
            // Re-run the Go cache validator and freshness policy on the signed copies.
            return try generateRuleSetBootstrap(profileJSON: profileJSON, basePath: basePath, port: port,
                                                networkSnapshot: networkSnapshot, directIPv6Available: directIPv6Available,
                                                useBundledRules: false)
        }
        return bootstrap
    }

    private func installBundledRules(for bootstrap: RuleSetBootstrapEnvelope, basePath: URL) -> Bool {
        guard let folder = Bundle.main.resourceURL?.appendingPathComponent("SeedProfile/RuleSets"),
              let data = try? Data(contentsOf: folder.appendingPathComponent("manifest.json")),
              let files = try? JSONDecoder().decode([String: String].self, from: data) else { return false }
        let cache = basePath.appendingPathComponent("xdial-rule-sets", isDirectory: true)
        var installed = false
        for refresh in (bootstrap.preflightSessions ?? []).flatMap(\.refreshes) where refresh.storedFormat == "binary" {
            let target = URL(fileURLWithPath: refresh.localPath)
            guard target.deletingLastPathComponent().standardizedFileURL.path == cache.standardizedFileURL.path,
                  let name = files[refresh.url], name.hasSuffix(".srs"), name == (name as NSString).lastPathComponent,
                  !FileManager.default.fileExists(atPath: target.path) else { continue }
            do {
                try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true,
                                                       attributes: [.posixPermissions: 0o700])
                // Publish the complete resource once. A concurrent refresh may already own the cache entry.
                let staging = cache.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: staging) }
                try FileManager.default.copyItem(at: folder.appendingPathComponent(name), to: staging)
                try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-172_800)], ofItemAtPath: staging.path)
                try FileManager.default.linkItem(at: staging, to: target)
                installed = true
            } catch { continue }
        }
        return installed
    }

    private func decodeSessionEnvelope(
        _ envelopeJSON: String
    ) throws -> SessionEnvelope {
        guard
            let envelopeData = envelopeJSON.data(using: .utf8),
            var envelope = try? JSONDecoder().decode(
                SessionEnvelope.self,
                from: envelopeData
            )
        else {
            throw RuntimeError.invalidSessionEnvelope
        }
        let plannedLineIDs = Set(
            envelope.plan.tasks
                .filter { $0.kind == "line" }
                .map(\.resourceID)
        )
        let plannedSubscriptionIDs = Set(
            envelope.plan.tasks
                .filter { $0.kind == "subscription" }
                .map(\.resourceID)
        )
        guard
            !plannedLineIDs.contains(""),
            Set(envelope.lineOutbounds.keys) == plannedLineIDs,
            envelope.lineOutbounds.values.allSatisfy({ !$0.isEmpty }),
            Set(envelope.lineRuntimeIdentities.keys) == plannedLineIDs,
            envelope.lineRuntimeIdentities.values.allSatisfy({ identity in
                identity.hasPrefix("line-runtime-v1:") &&
                    identity.utf8.count == 80
            }),
            !plannedSubscriptionIDs.contains(""),
            Set(envelope.subscriptionOutbounds.keys) ==
                plannedSubscriptionIDs,
            envelope.subscriptionOutbounds.values.allSatisfy({ tags in
                !tags.isEmpty &&
                    tags.allSatisfy({ !$0.isEmpty }) &&
                    Set(tags).count == tags.count
            }),
            !envelope.ruleSetTags.contains(""),
            Set(envelope.ruleSetTags).count ==
                envelope.ruleSetTags.count,
            (envelope.applicationProcessCredentials ?? []).allSatisfy({ entry in
                TransparentProxyProcessSelector(
                    kind: entry.kind,
                    value: entry.value
                ) != nil &&
                    !entry.username.isEmpty &&
                    entry.username.utf8.count <= 255 &&
                    !entry.ruleSetID.isEmpty &&
                    ((entry.lineID?.isEmpty == false)
                        != (entry.subscriptionID?.isEmpty == false))
            }),
            Set((envelope.applicationProcessCredentials ?? []).map({ entry in
                entry.kind.rawValue + "\u{0}" + entry.value
            })).count ==
                (envelope.applicationProcessCredentials ?? []).count,
            envelope.tailscale.map({ tailscale in
                !tailscale.magicDNSEnabled ||
                    !(tailscale.dnsServerTag ?? "").isEmpty
            }) ?? true
        else {
            throw RuntimeError.invalidSessionEnvelope
        }
        if let rawDirectExcludedNetworks = envelope.directExcludedNetworks {
            guard let validated = try? TransparentProxyNetworkRulePlan
                .validateDirectExcludedNetworks(rawDirectExcludedNetworks) else {
                throw RuntimeError.invalidSessionEnvelope
            }
            envelope.directExcludedNetworks = validated
        }
        envelope.rawJSON = envelopeJSON
        return envelope
    }

    private func validateConstrainedEnvelope(
        _ constrained: SessionEnvelope,
        matches baseline: SessionEnvelope
    ) throws {
        guard
            constrained.plan == baseline.plan,
            constrained.lineOutbounds == baseline.lineOutbounds,
            constrained.lineRuntimeIdentities ==
                baseline.lineRuntimeIdentities,
            constrained.subscriptionOutbounds ==
                baseline.subscriptionOutbounds,
            constrained.ruleSetTags == baseline.ruleSetTags
        else {
            throw RuntimeError.invalidSessionEnvelope
        }
    }

    private func prepareBoxGeneration(
        _ instance: LibboxLibbox,
        envelope: SessionEnvelope,
        sourceAnyConnectRuntimeIdentity: String?,
        networkSnapshot: InterfaceSnapshot,
        networkEpochID: String,
        cancellation: ConnectionCancellation
    ) throws -> PreparedBoxGeneration {
        try checkCancellation(cancellation)
        let targetAnyConnectTaskID = envelope.plan.tasks.first {
            $0.kind == "line" && $0.resourceType == "vpn"
        }?.id
        let targetAnyConnectIdentity = try anyConnectRuntimeIdentity(
            in: envelope
        )
        let targetTailscaleRuntime = try tailscaleRuntime(in: envelope)

        if let sourceAnyConnectRuntimeIdentity,
           let targetAnyConnectIdentity,
           sourceAnyConnectRuntimeIdentity != targetAnyConnectIdentity {
            throw RuntimeError.switchRequiresAnyConnectRebuild
        }
        try withLineReadinessFailure(instance) {
            try instance.prepareSwitch(
                forNetwork: envelope.rawJSON,
                networkContextJSON: try networkContextJSON(
                    networkSnapshot, epoch: networkEpochID
                ),
                anyConnectDialAddress: sourceAnyConnectRuntimeIdentity == nil
                    ? try resolveAnyConnectAddress(envelope) : ""
            )
        }
        try checkCancellation(cancellation)

        var reusedLineIDsError: NSError?
        let reusedLineIDsJSON = instance.preparedSwitchReusedLineIDs(
            &reusedLineIDsError
        )
        if let reusedLineIDsError {
            throw reusedLineIDsError
        }
        guard
            let reusedLineIDsData = reusedLineIDsJSON.data(
                using: .utf8
            ),
            let reusedLineIDs = try? JSONDecoder().decode(
                [String].self,
                from: reusedLineIDsData
            ),
            Set(reusedLineIDs).count == reusedLineIDs.count,
            reusedLineIDs.allSatisfy({ lineID in
                !lineID.isEmpty &&
                    envelope.plan.tasks.contains(where: { task in
                        task.kind == "line" &&
                            (task.resourceType == "vpn" ||
                                task.resourceType == "tailscale") &&
                            task.resourceID == lineID &&
                            task.id == "line:\(lineID)"
                    })
            })
        else {
            throw RuntimeError.invalidSessionEnvelope
        }
        return PreparedBoxGeneration(
            anyConnectTaskID: targetAnyConnectTaskID,
            anyConnectRuntimeIdentity: targetAnyConnectIdentity,
            tailscaleRuntime: targetTailscaleRuntime,
            reusedLineIDs: reusedLineIDs
        )
    }

    private func prepareGenerationReadiness(
        _ instance: LibboxLibbox,
        envelope: SessionEnvelope,
        directIPv6Available: Bool,
        reporter: ConnectionTransactionReporter,
        cancellation: ConnectionCancellation,
        generation: TailscaleRuntimeGeneration
    ) throws -> GenerationReadiness {
        var capabilities: [String: LineAddressFamilyCapability] = [:]
        var preparedTailscaleDNS:
            TransparentProxyPreparedTailscaleDNS?

        if let tailscale = envelope.tailscale {
            guard
                let task = envelope.plan.tasks.first(where: {
                    $0.kind == "line" &&
                        $0.resourceType == "tailscale"
                })
            else {
                throw RuntimeError.invalidSessionEnvelope
            }
            do {
                let readiness = try waitForTailscale(
                    instance,
                    target: tailscale,
                    reporter: reporter,
                    taskID: task.id,
                    cancellation: cancellation,
                    generation: generation
                )
                capabilities[task.resourceID] = readiness.capability
                preparedTailscaleDNS = readiness.preparedDNS
            } catch {
                if cancellation.isCancelled ||
                    error is ConnectionRuntimeFailure
                {
                    throw error
                }
                let reportCode =
                    (error as? RuntimeError)?.reportCode ??
                    "tailscale-readiness-failed"
                let failureTaskID =
                    reportCode ==
                        ConnectionFailureCode.underlayEgressUnavailable
                        ? "underlay:system"
                        : task.id
                throw ConnectionRuntimeFailure(
                    code: reportCode,
                    message: error.localizedDescription,
                    taskID: failureTaskID,
                    evidence: nil
                )
            }
        }

        if envelope.anyConnect != nil && generation == .active {
            try waitForAnyConnectRecovery(
                instance,
                cancellation: cancellation
            )
        }

        for task in envelope.plan.tasks
        where task.kind == "line" && task.resourceType == "direct" {
            capabilities[task.resourceID] = LineAddressFamilyCapability(
                ipv4Available: true,
                ipv6Available: directIPv6Available
            )
        }

        let pendingTasks = envelope.plan.tasks.filter { task in
            task.kind == "line" && capabilities[task.resourceID] == nil
        }
        let probeState = LineAddressFamilyProbeState()
        let queue = OperationQueue()
        queue.name = XDialBuildIdentity.queueLabelPrefix
            + ".line-address-family"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = max(
            1,
            min(4, pendingTasks.count)
        )
        for task in pendingTasks {
            guard let outboundTag =
                envelope.lineOutbounds[task.resourceID]
            else {
                throw RuntimeError.invalidSessionEnvelope
            }
            queue.addOperation {
                guard probeState.shouldStart else { return }
                do {
                    try self.checkCancellation(cancellation)
                    let capability = try
                        self.probeGenerationLineCapability(
                            instance,
                            generation: generation,
                            outboundTag: outboundTag,
                            timeoutMS: 8_000
                        )
                    try self.checkCancellation(cancellation)
                    guard capability.isUsable else {
                        probeState.recordFailure(
                            ConnectionRuntimeFailure(
                                code: self.lineReadinessFailureCode(instance)
                                    ?? capability.reportCode,
                                message: capability.reportMessage,
                                taskID: task.id,
                                evidence: nil
                            ),
                            diagnostic: (task.id, capability)
                        )
                        return
                    }
                    probeState.record(
                        capability,
                        lineID: task.resourceID
                    )
                } catch {
                    if cancellation.isCancelled {
                        probeState.recordFailure(error)
                        return
                    }
                    if let failure = error as? ConnectionRuntimeFailure {
                        probeState.recordFailure(ConnectionRuntimeFailure(
                            code: failure.code,
                            message: failure.message,
                            taskID: task.id,
                            evidence: failure.evidence
                        ))
                        return
                    }
                    probeState.recordFailure(
                        ConnectionRuntimeFailure(
                            code: "line-address-family-probe-failed",
                            message:
                                "线路地址族探测失败（\(error.localizedDescription)）",
                            taskID: task.id,
                            evidence: nil
                        )
                    )
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        if let diagnostic = probeState.failureDiagnostic {
            reporter.note(
                code: diagnostic.capability.reportCode,
                message: diagnostic.capability.reportMessage,
                taskID: diagnostic.taskID,
                facts: diagnostic.capability.reportFacts
            )
        }
        if let failure = probeState.failure {
            throw failure
        }
        capabilities.merge(
            probeState.capabilities,
            uniquingKeysWith: { current, _ in current }
        )
        try checkCancellation(cancellation)
        for task in envelope.plan.tasks where task.kind == "line" {
            guard let capability = capabilities[task.resourceID] else {
                throw RuntimeError.invalidSessionEnvelope
            }
            logger.notice(
                "line-address-family-ready line=\(task.resourceID, privacy: .public) ipv4=\(capability.ipv4Available, privacy: .public) ipv6=\(capability.ipv6Available, privacy: .public)"
            )
        }
        guard capabilities.count == envelope.lineOutbounds.count else {
            throw RuntimeError.invalidSessionEnvelope
        }
        try withLineReadinessFailure(instance) {
            var readinessError: NSError?
            switch generation {
            case .active:
                _ = instance.ensureActiveLinesReady(8_000, error: &readinessError)
            case .preparedSwitch:
                _ = instance.ensurePreparedSwitchLinesReady(8_000, error: &readinessError)
            }
            if let readinessError { throw readinessError }
        }
        try checkCancellation(cancellation)
        return GenerationReadiness(
            lineCapabilities: capabilities,
            preparedTailscaleDNS: preparedTailscaleDNS
        )
    }

    private func probeGenerationLineCapability(
        _ instance: LibboxLibbox,
        generation: TailscaleRuntimeGeneration,
        outboundTag: String,
        timeoutMS: Int
    ) throws -> LineAddressFamilyCapability {
        var probeError: NSError?
        let resultJSON: String
        switch generation {
        case .active:
            resultJSON = instance.probeOutboundTLSCapabilities(
                outboundTag,
                timeoutMS: timeoutMS,
                error: &probeError
            )
        case .preparedSwitch:
            resultJSON =
                instance.probePreparedSwitchOutboundTLSCapabilities(
                    outboundTag,
                    timeoutMS: timeoutMS,
                    error: &probeError
                )
        }
        if let probeError {
            throw lineReadinessFailure(instance, underlying: probeError)
        }
        return LineAddressFamilyCapabilityCodec.capability(
            from: try LineAddressFamilyCapabilityCodec.decodeProbe(
                resultJSON
            )
        )
    }

    private func requiresConstrainedRegeneration(
        _ readiness: GenerationReadiness,
        envelope: SessionEnvelope
    ) -> Bool {
        let nonDirectLineIDs = Set(
            envelope.plan.tasks.compactMap { task in
                task.kind == "line" && task.resourceType != "direct"
                    ? task.resourceID
                    : nil
            }
        )
        return LineAddressFamilyCapabilityConvergence
            .requiresRegeneration(
                capabilities: readiness.lineCapabilities,
                nonDirectLineIDs: nonDirectLineIDs
            )
    }

    private func validateConstrainedReadiness(
        _ constrained: GenerationReadiness,
        matches baseline: GenerationReadiness
    ) throws {
        guard
            LineAddressFamilyCapabilityConvergence.isStable(
                baseline: baseline.lineCapabilities,
                constrained: constrained.lineCapabilities
            )
        else {
            throw ConnectionRuntimeFailure(
                code: "line-address-family-capability-changed",
                message:
                    "线路地址族能力在候选重建期间发生变化，本次事务未提交",
                taskID: "data-plane:sing-box",
                evidence: nil
            )
        }
    }

    private func reportLineCapabilities(
        _ capabilities: [String: LineAddressFamilyCapability],
        envelope: SessionEnvelope,
        reporter: ConnectionTransactionReporter
    ) throws {
        for task in envelope.plan.tasks where task.kind == "line" {
            guard let capability = capabilities[task.resourceID] else {
                throw RuntimeError.invalidSessionEnvelope
            }
            reporter.note(
                code: capability.reportCode,
                message: capability.reportMessage,
                taskID: task.id,
                facts: capability.reportFacts
            )
            reporter.setTask(id: task.id, state: .ready)
        }
    }

    private func verifySubscriptionReadiness(
        _ instance: LibboxLibbox,
        envelope: SessionEnvelope,
        reporter: ConnectionTransactionReporter,
        cancellation: ConnectionCancellation,
        generation: TailscaleRuntimeGeneration
    ) throws {
        let targets = try ProxyResourceReadiness.targets(
            plan: envelope.plan,
            lineOutbounds: envelope.lineOutbounds,
            subscriptionOutbounds: envelope.subscriptionOutbounds
        ).filter { $0.taskKind == "subscription" }
        try ProxyResourceReadiness.verifyConcurrently(
            targets,
            probe: { target, outboundTag in
                do {
                    try self.checkCancellation(cancellation)
                    var probeError: NSError?
                    let address: String
                    switch generation {
                    case .active:
                        address = instance.probeOutboundIP(
                            outboundTag,
                            timeoutMS: 8_000,
                            error: &probeError
                        )
                    case .preparedSwitch:
                        address = instance.probePreparedSwitchOutboundIP(
                            outboundTag,
                            timeoutMS: 8_000,
                            error: &probeError
                        )
                    }
                    try self.checkCancellation(cancellation)
                    guard probeError == nil, !address.isEmpty else {
                        throw ProxyResourceReadiness.failure(
                            target: target,
                            reason:
                                probeError?.localizedDescription ??
                                "exact outbound probe returned no address"
                        )
                    }
                } catch {
                    if cancellation.isCancelled ||
                        error is ConnectionRuntimeFailure
                    {
                        throw error
                    }
                    throw ProxyResourceReadiness.failure(
                        target: target,
                        reason: error.localizedDescription
                    )
                }
            },
            markReady: { target in
                reporter.note(
                    code: target.readyCode,
                    message: target.readyMessage,
                    taskID: target.taskID
                )
                reporter.setTask(id: target.taskID, state: .ready)
            }
        )
    }

    private func isValidRuleSetBootstrapSession(
        _ session: RuleSetBootstrapEnvelope.BootstrapSession
    ) -> Bool {
        !session.configJSON.isEmpty &&
            !session.lineID.isEmpty &&
            !session.outboundTag.isEmpty &&
            !session.refreshes.isEmpty &&
            session.refreshes.allSatisfy { refresh in
                !refresh.ruleSetID.isEmpty &&
                    !refresh.url.isEmpty &&
                    !refresh.localPath.isEmpty &&
                    !refresh.inputFormat.isEmpty &&
                    !refresh.storedFormat.isEmpty &&
                    !refresh.outboundTag.isEmpty &&
                    !refresh.resolverTag.isEmpty
            } &&
            (session.tailscale.map { tailscale in
                !tailscale.endpointTag.isEmpty &&
                    !tailscale.exitNode.isEmpty &&
                    (!tailscale.magicDNSEnabled ||
                        !(tailscale.dnsServerTag ?? "").isEmpty)
            } ?? true)
    }

    private func encodedRuleSetRefreshRequest(
        _ refresh: RuleSetBootstrapEnvelope.Refresh
    ) throws -> String {
        let data = try JSONEncoder().encode(refresh)
        guard let request = String(data: data, encoding: .utf8) else {
            throw RuntimeError.invalidSessionEnvelope
        }
        return request
    }

    private func configureBootstrapInstance(
        _ instance: LibboxLibbox,
        networkSnapshot: InterfaceSnapshot
    ) throws {
        instance.setUnderlayInterfaceBinding(true)
        try instance.setNetworkInterfaces(networkSnapshot.interfacesJSON)
        instance.setDefaultInterface(
            networkSnapshot.defaultInterface.name,
            index: networkSnapshot.defaultInterface.index
        )
    }

    private func startBootstrapInstance(
        _ instance: LibboxLibbox,
        session: RuleSetBootstrapEnvelope.BootstrapSession,
        cancellation: ConnectionCancellation
    ) throws {
        try checkCancellation(cancellation)
        if let anyConnect = session.anyConnect {
            let taskID = session.refreshes.first.map {
                "rule-set:\($0.ruleSetID)"
            } ?? ConnectionRuntimeFailure.dataPlaneTaskID
            let dialAddress = try resolveAnyConnectServerIPv4(
                anyConnect.server,
                taskID: taskID
            )
            try instance.startResolved(
                withInsecure: anyConnect.server,
                dialAddress: dialAddress,
                username: anyConnect.username,
                password: anyConnect.password,
                allowInsecure: anyConnect.allowInsecure,
                configJSON: session.configJSON
            )
            try waitForAnyConnectRecovery(
                instance,
                cancellation: cancellation
            )
        } else {
            try instance.startStandalone(session.configJSON)
        }
    }

    private func runRuleSetAcquisitionSession(
        _ session: RuleSetBootstrapEnvelope.BootstrapSession,
        networkSnapshot: InterfaceSnapshot,
        reporter: ConnectionTransactionReporter?,
        cancellation: ConnectionCancellation,
        continueAfterRefreshFailure: Bool = false
    ) throws {
        acquisitionLock.lock()
        defer { acquisitionLock.unlock() }
        try checkCancellation(cancellation)
        let bootstrapCallback = BootstrapEngineCallback(logger: logger)
        LibboxSetClientVersion(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
        guard let instance = LibboxNew(bootstrapCallback) else {
            throw RuntimeError.unavailable
        }
        engineLock.lock()
        acquisitionEngine = instance
        engineLock.unlock()
        defer {
            engineLock.lock()
            if acquisitionEngine === instance {
                acquisitionEngine = nil
            }
            engineLock.unlock()
        }
        do {
            try configureBootstrapInstance(
                instance,
                networkSnapshot: networkSnapshot
            )
            try startBootstrapInstance(
                instance,
                session: session,
                cancellation: cancellation
            )
            if let tailscale = session.tailscale {
                _ = try waitForTailscale(
                    instance,
                    target: tailscale,
                    reporter: reporter,
                    taskID: "rule-set:" +
                        (session.refreshes.first?.ruleSetID ?? ""),
                    cancellation: cancellation
                )
            } else if session.anyConnect == nil {
                try checkCancellation(cancellation)
                var probeError: NSError?
                let address = instance.probeOutboundIP(
                    session.outboundTag,
                    timeoutMS: 8_000,
                    error: &probeError
                )
                guard probeError == nil, !address.isEmpty else {
                    throw probeError ?? RuntimeError.lineCapabilityUnavailable
                }
            }
            for (index, refresh) in session.refreshes.enumerated() {
                try checkCancellation(cancellation)
                let taskID = "rule-set:" + refresh.ruleSetID
                reporter?.setTask(id: taskID, state: .running)
                let request = try encodedRuleSetRefreshRequest(refresh)
                do {
                    try instance.refreshRuleSet(request)
                } catch {
                    reporter?.fail(
                        error,
                        code: "rule-set-refresh-failed",
                        taskID: taskID
                    )
                    if !continueAfterRefreshFailure {
                        throw error
                    }
                    logger.warning(
                        "rule-set-refresh-failed phase=isolated index=\(index, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                    )
                    continue
                }
                reporter?.setTask(id: taskID, state: .ready)
                logger.notice(
                    "rule-set-refresh-ready phase=isolated index=\(index, privacy: .public)"
                )
            }
        } catch {
            try? instance.stop()
            throw error
        }
        try instance.stop()
    }

    func beginRuleSetRefreshes() {
        engineLock.lock()
        let sessions = backgroundRuleSetSessions
        let networkSnapshot = backgroundNetworkSnapshot
        let cancellation = backgroundCancellation
        backgroundRuleSetSessions = []
        engineLock.unlock()
        guard
            !sessions.isEmpty,
            let networkSnapshot,
            let cancellation
        else {
            return
        }
        DispatchQueue.global(qos: .utility).async {
            for (sessionIndex, session) in sessions.enumerated() {
                if cancellation.isCancelled {
                    return
                }
                do {
                    if session.reuseActive {
                        guard let instance = self.currentEngine() else {
                            return
                        }
                        for (refreshIndex, refresh) in
                            session.refreshes.enumerated()
                        {
                            do {
                                let request = try
                                    self.encodedRuleSetRefreshRequest(refresh)
                                try instance.refreshRuleSet(request)
                                self.logger.notice(
                                    "rule-set-refresh-ready phase=active session=\(sessionIndex, privacy: .public) index=\(refreshIndex, privacy: .public)"
                                )
                            } catch {
                                self.logger.warning(
                                    "rule-set-refresh-failed phase=active session=\(sessionIndex, privacy: .public) index=\(refreshIndex, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                                )
                            }
                        }
                    } else {
                        try self.runRuleSetAcquisitionSession(
                            session,
                            networkSnapshot: networkSnapshot,
                            reporter: nil,
                            cancellation: cancellation,
                            continueAfterRefreshFailure: true
                        )
                    }
                } catch {
                    self.logger.warning(
                        "rule-set-refresh-failed phase=background session=\(sessionIndex, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                    )
                }
            }
        }
    }

    func tailscaleControl(_ command: TailscaleControlCommand, session: Session) throws -> String {
        guard let engine = currentEngine(), let tag = session.tailscaleEndpointTag else {
            throw RuntimeError.lineCapabilityUnavailable
        }
        var failure: NSError?
        let raw: String
        switch command {
        case .status:
            raw = engine.tailscaleStatus(tag, error: &failure)
        case .login:
            raw = engine.beginTailscaleLogin(tag, error: &failure)
        case .logout:
            throw RuntimeError.lineCapabilityUnavailable
        }
        if let failure { throw failure }
        return raw
    }

    func lineLatencySnapshot(session: Session) throws -> [ProviderLineLatency] {
        guard let engine = currentEngine() else { throw RuntimeError.diagnosticsUnavailable }
        let catalog = String(decoding: try JSONEncoder().encode(session.lineOutbounds), as: UTF8.self)
        var failure: NSError?
        let raw = engine.lineLatencySnapshot(catalog, error: &failure)
        if let failure { throw failure }
        return try JSONDecoder().decode([ProviderLineLatency].self, from: Data(raw.utf8))
    }

    func probeLineLatency(lineID: String, groupID: String?, session: Session) throws -> [ProviderLineLatency] {
        guard let engine = currentEngine(), let tag = session.lineOutbounds[lineID] else {
            throw RuntimeError.lineCapabilityUnavailable
        }
        var delay = 0
        let groupTag: String
        if let groupID {
            guard let committedTag = session.lineOutbounds[groupID] else { throw RuntimeError.lineCapabilityUnavailable }
            groupTag = committedTag
        } else { groupTag = "" }
        try engine.testLineLatency(tag, groupTag: groupTag, timeoutMS: 5_000, ret0_: &delay)
        return try lineLatencySnapshot(session: session)
    }

    func probeDirectCountry() throws -> String {
        guard let engine = currentEngine() else { throw RuntimeError.diagnosticsUnavailable }
        var error: NSError?
        let code = engine.probeOutboundCountry("direct", timeoutMS: 5_000, error: &error)
        if let error { throw error }
        return code
    }

    func probeLineOutboundAddress(
        lineID: String,
        addressFamily: LineAddressFamily,
        session: Session
    ) throws -> ProviderLineOutboundAddress {
        guard
            let engine = currentEngine(),
            let outboundTag = session.lineOutbounds[lineID],
            !outboundTag.isEmpty
        else {
            throw RuntimeError.lineCapabilityUnavailable
        }
        var probeError: NSError?
        let address = engine.probeOutboundIP(
            forFamily: outboundTag,
            addressFamily: addressFamily.rawValue,
            timeoutMS: 5_000,
            error: &probeError
        )
        guard probeError == nil, !address.isEmpty else {
            self.logger.warning(
                "line-outbound-address-probe-failed line=\(lineID, privacy: .private) family=\(addressFamily.rawValue, privacy: .public) code=\(probeError?.localizedDescription ?? "empty-result", privacy: .public)"
            )
            throw RuntimeError.diagnosticsUnavailable
        }
        return ProviderLineOutboundAddress(
            lineID: lineID,
            address: address
        )
    }

    func routingProbeSnapshot() throws
        -> ProviderRoutingProbeSnapshot
    {
        guard let engine = currentEngine() else {
            throw RuntimeError.diagnosticsUnavailable
        }
        let raw = engine.routingProbeSnapshot()
        guard
            let data = raw.data(using: .utf8),
            let snapshot = try? JSONDecoder().decode(
                ProviderRoutingProbeSnapshot.self,
                from: data
            )
        else {
            throw RuntimeError.diagnosticsUnavailable
        }
        return snapshot
    }

    func beginRouteProbe(
        hostname: String,
        timeoutMS: Int
    ) throws -> ProviderBegunRouteProbe {
        guard let engine = currentEngine() else {
            throw RuntimeError.diagnosticsUnavailable
        }
        var probeError: NSError?
        let probeID = engine.beginRoutingProbe(
            hostname,
            timeoutMS: timeoutMS,
            error: &probeError
        )
        guard probeError == nil, !probeID.isEmpty else {
            throw RuntimeError.diagnosticsUnavailable
        }
        return ProviderBegunRouteProbe(probeID: probeID)
    }

    func stop() throws {
        callback.markStopped()
        lineRecoveryConditions?.detach()
        engineLock.lock()
        let current = engine
        let currentAcquisition = acquisitionEngine
        engine = nil
        acquisitionEngine = nil
        backgroundRuleSetSessions = []
        backgroundNetworkSnapshot = nil
        backgroundCancellation = nil
        preparedSwitchState = nil
        engineLock.unlock()
        try? currentAcquisition?.stop()
        guard let current else {
            return
        }
        try current.stop()
        logger.notice("sing-box-stopped")
    }

    private func currentEngine() -> LibboxLibbox? {
        engineLock.lock()
        let current = engine
        engineLock.unlock()
        return current
    }

    private func runtimeDirectory(profileJSON: String) throws -> URL {
        guard let groupContainer = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier:
                Self.networkStateGroup
        ) else {
            throw RuntimeError.storageUnavailable
        }
        let baseDirectory = groupContainer.appendingPathComponent(
            "NetworkExtension",
            isDirectory: true
        )
        var error: NSError?
        let path = LibboxProfileStoragePath(profileJSON, baseDirectory.path, &error)
        if let error { throw error }
        guard !path.isEmpty else { throw RuntimeError.storageUnavailable }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        logger.notice(
            "runtime-directory path=\(directory.path, privacy: .public)"
        )
        return directory
    }

    private func waitForTailscale(
        _ instance: LibboxLibbox,
        target: SessionEnvelope.Tailscale,
        reporter: ConnectionTransactionReporter?,
        taskID: String,
        cancellation: ConnectionCancellation,
        generation: TailscaleRuntimeGeneration = .active
    ) throws -> TailscaleReadinessResult {
        try checkCancellation(cancellation)
        var underlayProbeError: NSError?
        let underlayAddress = probeTailscaleGenerationOutbound(
            instance,
            generation: generation,
            outboundTag: "direct",
            timeoutMS: 5_000,
            error: &underlayProbeError
        )
        guard underlayProbeError == nil, !underlayAddress.isEmpty else {
            throw RuntimeError.underlayEgressUnavailable(
                underlayProbeError?.localizedDescription
                    ?? "direct outbound address probe returned no address"
            )
        }
        logger.notice("underlay-egress-ready")

        let deadline = Date().addingTimeInterval(30)
        var lastState = "NoState"
        var lastProbeError: Error?
        var lastUnavailableCapability:
            LineAddressFamilyCapability?
        var lastObservedExitNode: TailscaleStatus.ExitNode?
        var lastMagicDNSReady = false
        var lastPostProbeSample:
            (status: TailscaleStatus, node: TailscaleStatus.ExitNode)?
        var lastReadinessSummary = ""
        var firstDERPPathObservation:
            TailscalePeerDERPPathObservation?
        var finalDERPPathObservation:
            TailscalePeerDERPPathObservation?
        var runtimeRefreshAttempted = false
        var nonHomeDERPReleased = false
        while Date() < deadline {
            try checkCancellation(cancellation)
            var statusError: NSError?
            let statusJSON = tailscaleGenerationStatus(
                instance,
                generation: generation,
                endpointTag: target.endpointTag,
                error: &statusError
            )
            if let statusError {
                throw statusError
            }
            guard
                let data = statusJSON.data(using: String.Encoding.utf8),
                let status = try? JSONDecoder().decode(
                    TailscaleStatus.self,
                    from: data
                )
            else {
                throw RuntimeError.invalidTailscaleStatus
            }
            lastState = status.backendState
            lastMagicDNSReady =
                status.backendState == "Running" && status.magicDNSReady
            if generation == .preparedSwitch,
                !runtimeRefreshAttempted,
                status.backendState != "Running"
            {
                try instance.refreshPreparedSwitchLineRuntimes()
                runtimeRefreshAttempted = true
            }
            let readinessSummary =
                "controlGeneration=\(status.readiness.control.generation) " +
                "controlClient=\(status.readiness.control.clientPresent) " +
                "controlObserved=\(status.readiness.control.observed) " +
                "netInfoReset=\(status.readiness.control.resetForCurrentClient) " +
                "netInfoSet=\(status.readiness.control.setForCurrentClient) " +
                "preferredRelation=\(status.readiness.control.preferredDERPRelation) " +
                "derpClients=\(status.readiness.derp.clientCount) " +
                "derpObserved=\(status.readiness.derp.observed) " +
                "derpReady=\(status.readiness.derp.protocolReadyCount) " +
                "homeConfigured=\(status.readiness.derp.homeConfigured) " +
                "homeState=\(status.readiness.derp.homeState) " +
                "homeKeyRelation=\(status.readiness.derp.homeKeyRelation) " +
                "homeIdealKnown=\(status.readiness.derp.homeIdealKnown) " +
                "homeIdeal=\(status.readiness.derp.homeIdeal) " +
                "homeGeneration=\(status.readiness.derp.homeConnectionGeneration) " +
                "homeServerChangeSeq=\(status.readiness.derp.homeServerChangeSequence)"
            if readinessSummary != lastReadinessSummary {
                lastReadinessSummary = readinessSummary
                logger.notice(
                    "tailscale-bootstrap \(readinessSummary, privacy: .public)"
                )
            }
            if !status.authURL.isEmpty {
                throw RuntimeError.tailscaleLoginRequired
            }
            if status.backendState == "Running" {
                if target.magicDNSEnabled && !status.magicDNSReady {
                    Thread.sleep(forTimeInterval: 0.2)
                    continue
                }
                let selected = status.exitNodes.first {
                    $0.id == target.exitNode || $0.ip == target.exitNode
                }
                lastObservedExitNode = selected
                if selected?.online != true ||
                    selected?.selected != true {
                    lastPostProbeSample = nil
                    firstDERPPathObservation = nil
                    finalDERPPathObservation = nil
                }
                if let selected, selected.online, selected.selected {
                    try checkCancellation(cancellation)
                    let remainingMS = Int(
                        deadline.timeIntervalSinceNow * 1_000
                    )
                    if remainingMS < 500 {
                        break
                    }
                    let capability: LineAddressFamilyCapability?
                    do {
                        capability = try probeGenerationLineCapability(
                            instance,
                            generation: generation,
                            outboundTag: target.endpointTag,
                            timeoutMS: min(5_000, remainingMS)
                        )
                        lastProbeError = nil
                    } catch {
                        capability = nil
                        lastProbeError = error
                    }
                    if let capability, capability.isUsable {
                        lastUnavailableCapability = nil
                        logger.notice(
                            "tailscale-ready endpoint=\(target.endpointTag, privacy: .public)"
                        )
                        if !target.magicDNSEnabled {
                            return TailscaleReadinessResult(
                                capability: capability,
                                preparedDNS: nil
                            )
                        }
                        guard let dnsServerTag = target.dnsServerTag else {
                            throw RuntimeError.invalidSessionEnvelope
                        }
                        try checkCancellation(cancellation)
                        var preparationError: NSError?
                        // Snapshot and replace happen atomically in Libbox.
                        // Only bounded ingress metadata crosses into Swift so
                        // member address mappings cannot reach reports or
                        // Provider configuration.
                        let metadataJSON =
                            prepareTailscaleGenerationDNS(
                                instance,
                                generation: generation,
                                endpointTag: target.endpointTag,
                                dnsServerTag: dnsServerTag,
                                error: &preparationError
                            )
                        if preparationError != nil {
                            throw ConnectionRuntimeFailure(
                                code:
                                    "tailscale-dns-preparation-failed",
                                message:
                                    "无法准备当前 Tailnet 的内存 DNS 记录",
                                taskID: "dns:scenario",
                                evidence: nil
                            )
                        }
                        let prepared:
                            TransparentProxyPreparedTailscaleDNS
                        do {
                            prepared = try
                                TransparentProxyDNSCapturePlan
                                .decodePreparedTailscaleDNS(
                                    metadataJSON
                                )
                        } catch {
                            throw ConnectionRuntimeFailure(
                                code:
                                    "tailscale-dns-preparation-failed",
                                message: error.localizedDescription,
                                taskID: "dns:scenario",
                                evidence: nil
                            )
                        }
                        try checkCancellation(cancellation)
                        logger.notice(
                            "tailscale-dns-prepared records=\(prepared.recordCount) capture-domains=\(prepared.captureDomains.count)"
                        )
                        return TailscaleReadinessResult(
                            capability: capability,
                            preparedDNS: prepared
                        )
                    }
                    if let capability {
                        lastUnavailableCapability = capability
                    }
                    if let latest = latestSelectedExitNode(
                            instance,
                            target: target,
                            generation: generation
                        )
                    {
                        lastPostProbeSample = latest
                        let observation =
                            TailscalePeerDERPPathObservation(
                                nodeID: latest.node.id,
                                path: latest.node.derpPath
                            )
                        if firstDERPPathObservation == nil {
                            firstDERPPathObservation = observation
                        }
                        finalDERPPathObservation = observation
                        logger.notice(
                            "tailscale-egress-probe-failed sample=post-probe active=\(latest.node.active) pathCandidate=\(latest.node.pathCandidate, privacy: .public) tx=\(latest.node.txBytes) rx=\(latest.node.rxBytes) handshake=\(latest.node.hasHandshake) map=\(latest.node.inNetworkMap) magic=\(latest.node.inMagicSock) engine=\(latest.node.inEngine) controlGeneration=\(latest.status.readiness.control.generation) derpClients=\(latest.status.readiness.derp.clientCount) derpReady=\(latest.status.readiness.derp.protocolReadyCount) homeState=\(latest.status.readiness.derp.homeState, privacy: .public) netInfoSet=\(latest.status.readiness.control.setForCurrentClient) preferredRelation=\(latest.status.readiness.control.preferredDERPRelation, privacy: .public) health=\(latest.status.healthCount) controlSelfHome=\(latest.status.controlSelfHomePresent) controlHomeRelation=\(latest.node.controlHomeRelation, privacy: .public) derpPath=\(latest.node.derpPath.logSummary, privacy: .public)"
                        )
                        if !nonHomeDERPReleased,
                            let probeError = lastProbeError,
                            shouldReleaseTailscaleNonHomeDERP(
                                clientCount: latest.status.readiness.derp
                                    .clientCount,
                                homeState: latest.status.readiness.derp
                                    .homeState,
                                pathCandidate: latest.node.pathCandidate,
                                probeTimedOut: tailscaleRealEgressTimedOut(
                                    probeError
                                )
                            )
                        {
                            nonHomeDERPReleased = true
                            releaseTailscaleNonHomeDERP(
                                instance,
                                generation: generation,
                                endpointTag: target.endpointTag
                            )
                        }
                    } else {
                        // The post-probe sample is the chronology authority.
                        // Do not classify from the pre-probe snapshot if the
                        // node disappeared or status became unreadable.
                        lastPostProbeSample = nil
                        firstDERPPathObservation = nil
                        finalDERPPathObservation = nil
                    }
                    if generation == .preparedSwitch,
                        !runtimeRefreshAttempted
                    {
                        try instance.refreshPreparedSwitchLineRuntimes()
                        runtimeRefreshAttempted = true
                    }
                }
            } else {
                lastObservedExitNode = nil
                lastPostProbeSample = nil
                firstDERPPathObservation = nil
                finalDERPPathObservation = nil
                if ![
                    "NoState",
                    "Starting",
                    "NeedsLogin",
                ].contains(status.backendState) {
                    throw RuntimeError.tailscaleUnavailable(
                        status.backendState
                    )
                }
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        try checkCancellation(cancellation)
        if target.magicDNSEnabled, !lastMagicDNSReady {
            throw RuntimeError.tailscaleMagicDNSUnavailable
        }
        if let selected = lastObservedExitNode,
            (!selected.online || !selected.selected)
        {
            throw RuntimeError.tailscaleExitNodeUnavailable
        }
        if let sample = lastPostProbeSample {
            let readiness = sample.status.readiness
            let selected = sample.node
            let failure = classifyTailscaleReadinessFailure(
                TailscaleReadinessFacts(
                    pathCandidate: selected.pathCandidate,
                    exitNodeOnline: selected.online,
                    exitNodeSelected: selected.selected,
                    controlGeneration:
                        readiness.control.generation,
                    controlObserved: readiness.control.observed,
                    controlClientPresent:
                        readiness.control.clientPresent,
                    netInfoResetForCurrentClient:
                        readiness.control.resetForCurrentClient,
                    netInfoSetForCurrentClient:
                        readiness.control.setForCurrentClient,
                    preferredDERPRelation:
                        readiness.control.preferredDERPRelation,
                    derpObserved: readiness.derp.observed,
                    homeDERPState: readiness.derp.homeState,
                    homeDERPKeyRelation:
                        readiness.derp.homeKeyRelation
                )
            )
            switch failure {
            case .controlClientMissing:
                throw RuntimeError.tailscaleControlClientMissing
            case .netInfoResetMissing:
                throw RuntimeError.tailscaleNetInfoResetMissing
            case .netInfoSetMissing:
                throw RuntimeError.tailscaleNetInfoSetMissing
            case .homeDERPReportMismatch:
                throw RuntimeError.tailscaleHomeDERPReportMismatch
            case .derpIdentityMismatch:
                throw RuntimeError.tailscaleDERPIdentityMismatch
            case let .homeDERPNotReady(state):
                throw RuntimeError.tailscaleHomeDERPNotReady(state)
            case nil:
                break
            }
        }
        if let sample = lastPostProbeSample {
            let node = sample.node
            if node.online,
                node.selected,
                node.inNetworkMap,
                node.inMagicSock,
                node.inEngine,
                node.txBytes > 0,
                node.rxBytes == 0,
                !node.hasHandshake
            {
                let initialObservation =
                    firstDERPPathObservation ??
                    TailscalePeerDERPPathObservation(
                        nodeID: node.id,
                        path: node.derpPath
                    )
                let finalObservation =
                    finalDERPPathObservation ??
                    TailscalePeerDERPPathObservation(
                        nodeID: node.id,
                        path: node.derpPath
                    )
                let comparison = TailscalePeerDERPPathComparison(
                    initial: initialObservation.path,
                    final: finalObservation.path,
                    sameExitNode:
                        initialObservation.nodeID ==
                        finalObservation.nodeID
                )
                var facts = comparison.reportFacts
                facts["final_control_observed"] =
                    sample.status.readiness.control.observed
                facts["final_control_client_present"] =
                    sample.status.readiness.control.clientPresent
                facts["final_netinfo_reset_for_current_client"] =
                    sample.status.readiness.control
                    .resetForCurrentClient
                facts["final_netinfo_set_for_current_client"] =
                    sample.status.readiness.control
                    .setForCurrentClient
                facts["final_preferred_derp_matches"] =
                    sample.status.readiness.control
                    .preferredDERPRelation == "match"
                facts["final_derp_observed"] =
                    sample.status.readiness.derp.observed
                facts["final_home_derp_configured"] =
                    sample.status.readiness.derp.homeConfigured
                facts["final_home_derp_protocol_ready"] =
                    sample.status.readiness.derp.homeState ==
                    "protocol_ready"
                facts["final_home_derp_key_matches"] =
                    sample.status.readiness.derp.homeKeyRelation ==
                    "match"
                facts["final_home_derp_ideal_known"] =
                    sample.status.readiness.derp.homeIdealKnown
                facts["final_home_derp_ideal"] =
                    sample.status.readiness.derp.homeIdeal
                facts["final_home_derp_connection_established"] =
                    sample.status.readiness.derp
                    .homeConnectionGeneration > 0
                facts["final_home_derp_server_changed"] =
                    sample.status.readiness.derp
                    .homeServerChangeSequence > 0
                facts["final_control_self_home_present"] =
                    sample.status.controlSelfHomePresent
                facts["final_peer_control_home_matches"] =
                    tailscaleControlHomeRelationIsSame(
                        node.controlHomeRelation
                    )
                facts["final_path_candidate_relay"] =
                    node.pathCandidate == "relay"
                reporter?.note(
                    code: "tailscale-peer-derp-path-observation",
                    message:
                        "DERP 路径首尾观察：\(comparison.logSummary)",
                    taskID: taskID,
                    facts: facts
                )
                logger.notice(
                    "tailscale-peer-derp-path-final \(comparison.logSummary, privacy: .public)"
                )
                throw RuntimeError.tailscalePeerHandshakeUnavailable
            }
        }
        if let lastUnavailableCapability {
            reporter?.note(
                code: lastUnavailableCapability.reportCode,
                message: lastUnavailableCapability.reportMessage,
                taskID: taskID,
                facts: lastUnavailableCapability.reportFacts
            )
            throw ConnectionRuntimeFailure(
                code: lastUnavailableCapability.reportCode,
                message: lastUnavailableCapability.reportMessage,
                taskID: taskID,
                evidence: nil
            )
        }
        if let lastProbeError {
            throw TailscaleEgressFailure.wrap(lastProbeError, taskID: taskID)
        }
        throw RuntimeError.tailscaleReadinessTimedOut(lastState)
    }

    private func releaseTailscaleNonHomeDERP(
        _ instance: LibboxLibbox,
        generation: TailscaleRuntimeGeneration,
        endpointTag: String
    ) {
        var releaseError: NSError?
        let closed: String
        switch generation {
        case .active:
            closed = instance.releaseNonHomeDERP(
                endpointTag,
                error: &releaseError
            )
        case .preparedSwitch:
            closed = instance.releasePreparedSwitchNonHomeDERP(
                endpointTag,
                error: &releaseError
            )
        }
        if releaseError == nil {
            logger.notice(
                "tailscale-non-home-derp-released closed=\(closed, privacy: .public)"
            )
        } else {
            logger.error("tailscale-non-home-derp-release-failed")
        }
    }

    private func probeTailscaleGenerationOutbound(
        _ instance: LibboxLibbox,
        generation: TailscaleRuntimeGeneration,
        outboundTag: String,
        timeoutMS: Int,
        error: inout NSError?
    ) -> String {
        switch generation {
        case .active:
            instance.probeOutboundIP(
                outboundTag,
                timeoutMS: timeoutMS,
                error: &error
            )
        case .preparedSwitch:
            instance.probePreparedSwitchOutboundIP(
                outboundTag,
                timeoutMS: timeoutMS,
                error: &error
            )
        }
    }

    private func latestSelectedExitNode(
        _ instance: LibboxLibbox,
        target: SessionEnvelope.Tailscale,
        generation: TailscaleRuntimeGeneration
    ) -> (status: TailscaleStatus, node: TailscaleStatus.ExitNode)? {
        var statusError: NSError?
        let statusJSON = tailscaleGenerationStatus(
            instance,
            generation: generation,
            endpointTag: target.endpointTag,
            error: &statusError
        )
        guard
            statusError == nil,
            let data = statusJSON.data(using: .utf8),
            let status = try? JSONDecoder().decode(
                TailscaleStatus.self,
                from: data
            ),
            let selected = status.exitNodes.first(where: {
                $0.id == target.exitNode || $0.ip == target.exitNode
            })
        else {
            return nil
        }
        return (status, selected)
    }

    private func tailscaleGenerationStatus(
        _ instance: LibboxLibbox,
        generation: TailscaleRuntimeGeneration,
        endpointTag: String,
        error: inout NSError?
    ) -> String {
        switch generation {
        case .active:
            instance.tailscaleStatus(endpointTag, error: &error)
        case .preparedSwitch:
            instance.preparedSwitchTailscaleStatus(
                endpointTag,
                error: &error
            )
        }
    }

    private func prepareTailscaleGenerationDNS(
        _ instance: LibboxLibbox,
        generation: TailscaleRuntimeGeneration,
        endpointTag: String,
        dnsServerTag: String,
        error: inout NSError?
    ) -> String {
        switch generation {
        case .active:
            instance.prepareTailscaleDNS(
                endpointTag,
                dnsServerTag: dnsServerTag,
                error: &error
            )
        case .preparedSwitch:
            instance.preparePreparedSwitchTailscaleDNS(
                endpointTag,
                dnsServerTag: dnsServerTag,
                error: &error
            )
        }
    }

    private func waitForAnyConnectRecovery(
        _ instance: LibboxLibbox,
        cancellation: ConnectionCancellation
    ) throws {
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            try checkCancellation(cancellation)
            let diagnosticsJSON = instance.diagnostics()
            if let data = diagnosticsJSON.data(using: .utf8),
               let diagnostics = try? JSONDecoder().decode(
                    RuntimeDiagnostics.self,
                    from: data
               ),
               diagnostics.handshakeCompleted {
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw RuntimeError.anyConnectRecoveryTimedOut
    }

    private func probeDirectIPv6Capability(
        reporter: ConnectionTransactionReporter,
        cancellation: ConnectionCancellation
    ) throws -> Bool {
        try checkCancellation(cancellation)
        let available = UnderlayIPv6TLSProbe.probe(
            isCancelled: { cancellation.isCancelled }
        )
        try checkCancellation(cancellation)
        logger.notice(
            "underlay-direct-ipv6-tls available=\(available, privacy: .public)"
        )
        reporter.note(
            code: "underlay-direct-ipv6-capability",
            message: available
                ? "直连 IPv6 TLS 已验证可用"
                : "直连 IPv6 TLS 不可用，本次事务的直连解析仅返回 IPv4",
            taskID: "underlay:system",
            facts: ["direct_ipv6_tls_available": available]
        )
        return available
    }

    private func checkCancellation(
        _ cancellation: ConnectionCancellation
    ) throws {
        try callback.throwIfFailed()
        if cancellation.isCancelled {
            throw RuntimeError.cancelled
        }
    }

}

private final class LineAddressFamilyProbeState: @unchecked Sendable {
    struct FailureDiagnostic {
        let taskID: String
        let capability: LineAddressFamilyCapability
    }

    private let lock = NSLock()
    private var storedCapabilities:
        [String: LineAddressFamilyCapability] = [:]
    private var storedFailure: Error?
    private var storedFailureDiagnostic: FailureDiagnostic?

    var shouldStart: Bool {
        lock.lock()
        let result = storedFailure == nil
        lock.unlock()
        return result
    }

    var capabilities: [String: LineAddressFamilyCapability] {
        lock.lock()
        let result = storedCapabilities
        lock.unlock()
        return result
    }

    var failure: Error? {
        lock.lock()
        let result = storedFailure
        lock.unlock()
        return result
    }

    var failureDiagnostic: FailureDiagnostic? {
        lock.lock()
        let result = storedFailureDiagnostic
        lock.unlock()
        return result
    }

    func record(
        _ capability: LineAddressFamilyCapability,
        lineID: String
    ) {
        lock.lock()
        if storedFailure == nil {
            storedCapabilities[lineID] = capability
        }
        lock.unlock()
    }

    func recordFailure(
        _ error: Error,
        diagnostic: (String, LineAddressFamilyCapability)? = nil
    ) {
        lock.lock()
        if storedFailure == nil {
            storedFailure = error
            if let diagnostic {
                storedFailureDiagnostic = FailureDiagnostic(
                    taskID: diagnostic.0,
                    capability: diagnostic.1
                )
            }
        }
        lock.unlock()
    }
}

private final class BootstrapEngineCallback:
    NSObject,
    LibboxCallbackProtocol
{
    private let logger: Logger

    init(logger: Logger) {
        self.logger = logger
    }

    func onStatusChanged(_ statusJSON: String?) {
        logger.debug(
            "rule-set-bootstrap-status value=\(statusJSON ?? "-", privacy: .private)"
        )
    }

    func onError(_ code: Int, message: String?) {
        logger.warning(
            "rule-set-bootstrap-error code=\(code, privacy: .public) message=\(message ?? "-", privacy: .private)"
        )
    }
}

private final class PreparationCallback:
    NSObject,
    LibboxConnectionPreparationCallbackProtocol
{
    private let reporter: ConnectionTransactionReporter

    init(reporter: ConnectionTransactionReporter) {
        self.reporter = reporter
    }

    func onPreparationEvent(_ eventJSON: String?) {
        guard let eventJSON else { return }
        reporter.consumePreparationEvent(eventJSON)
    }
}

private final class EngineCallback: NSObject, LibboxCallbackProtocol {
    private struct DiagnosticsEnvelope: Decodable {
        let anyConnect: AnyConnectFailureEvidence?

        enum CodingKeys: String, CodingKey {
            case anyConnect = "anyconnect"
        }
    }

    private let logger: Logger
    private let onFatalError:
        @Sendable (ConnectionRuntimeFailure) -> Void
    private let lock = NSLock()
    private var gate = EngineCallbackRuntimeGate()
    private weak var engine: LibboxLibbox?
    private weak var reporter: ConnectionTransactionReporter?
    private var taskID = "data-plane:sing-box"
    private var fatalFailure: ConnectionRuntimeFailure?

    init(
        logger: Logger,
        onFatalError:
            @escaping @Sendable (ConnectionRuntimeFailure) -> Void
    ) {
        self.logger = logger
        self.onFatalError = onFatalError
    }

    func attach(
        engine: LibboxLibbox,
        taskID: String,
        reporter: ConnectionTransactionReporter
    ) {
        lock.lock()
        self.engine = engine
        self.reporter = reporter
        self.taskID = taskID
        fatalFailure = nil
        gate.beginStart()
        lock.unlock()
    }

    /// Changes only which committed report receives future runtime events.
    /// Unlike `attach`, this does not reset the live runtime gate or discard a
    /// fatal event observed while the Switch candidate was being committed.
    func retarget(
        engine: LibboxLibbox,
        taskID: String,
        reporter: ConnectionTransactionReporter
    ) {
        lock.lock()
        self.engine = engine
        self.reporter = reporter
        self.taskID = taskID
        if fatalFailure == nil {
            // CommitPreparedSwitch has already proven that the complete
            // candidate Box is running. The retired AnyConnect generation may
            // have emitted `disconnected`; do not let that stale status leave
            // the newly committed standalone Box outside the fatal gate.
            gate.consumeStatus("{\"status\":\"connected\"}")
        }
        lock.unlock()
    }

    func markStopped() {
        lock.lock()
        gate.stop()
        engine = nil
        reporter = nil
        lock.unlock()
    }

    func onStatusChanged(_ statusJSON: String?) {
        let lineStatus: AnyConnectLineRuntimeStatus?
        if let statusJSON,
           let data = statusJSON.data(using: .utf8) {
            lineStatus = try? JSONDecoder().decode(
                AnyConnectLineRuntimeStatus.self,
                from: data
            )
        } else {
            lineStatus = nil
        }
        lock.lock()
        gate.consumeStatus(statusJSON)
        let currentReporter = reporter
        let currentTaskID = taskID
        lock.unlock()
        if let lineStatus,
           lineStatus.isAnyConnect,
           let currentReporter {
            switch lineStatus.state {
            case .reconnecting:
                currentReporter.setTask(
                    id: currentTaskID,
                    state: .running
                )
                currentReporter.note(
                    code: "anyconnect-line-reconnecting",
                    message:
                        "AnyConnect 线路正在局部重连（\(lineStatus.attempt)/\(lineStatus.maxAttempts)）",
                    taskID: currentTaskID
                )
            case .connected:
                currentReporter.setTask(
                    id: currentTaskID,
                    state: .ready
                )
                currentReporter.note(
                    code: "anyconnect-line-reconnected",
                    message: "AnyConnect 线路已恢复，其他线路未重启",
                    taskID: currentTaskID
                )
            case .waiting:
                currentReporter.setTask(
                    id: currentTaskID,
                    state: .running
                )
                currentReporter.note(
                    code: "anyconnect-line-waiting-for-network",
                    message: lineStatus.reason == "system-asleep"
                        ? "AnyConnect 线路等待系统完整唤醒后重连，不消耗重试次数"
                        : "AnyConnect 线路等待可用网络后重连，不消耗重试次数",
                    taskID: currentTaskID
                )
            }
        }
        logger.notice(
            "engine-status value=\(statusJSON ?? "-", privacy: .private)"
        )
    }

    func onError(_ code: Int, message: String?) {
        lock.lock()
        let shouldCancel = gate.consumeFatalError()
        let currentEngine = engine
        let failureTaskID = taskID
        guard shouldCancel else {
            lock.unlock()
            logger.error(
                "engine-error ignored phase=not-running code=\(code)"
            )
            return
        }

        let anyConnect: AnyConnectFailureEvidence?
        if let diagnosticsJSON = currentEngine?.diagnostics(),
           let data = diagnosticsJSON.data(using: .utf8) {
            anyConnect = try? JSONDecoder().decode(
                DiagnosticsEnvelope.self,
                from: data
            ).anyConnect
        } else {
            anyConnect = nil
        }
        let anyConnectReportCode = anyConnect?.reportCode
        let reportCode =
            anyConnectReportCode ?? "data-plane-failed"
        let reportMessage: String
        if anyConnectReportCode != nil {
            reportMessage =
                anyConnect?.publicFailureMessage ??
                "AnyConnect 会话意外结束"
        } else {
            reportMessage =
                message ?? "sing-box data plane failed"
        }
        let evidence = anyConnect.map {
            ConnectionFailureEvidence(anyConnect: $0)
        }
        let failure = ConnectionRuntimeFailure(
            code: reportCode,
            message: reportMessage,
            taskID: anyConnectReportCode == nil
                ? "data-plane:sing-box"
                : failureTaskID,
            evidence: evidence
        )
        fatalFailure = failure
        engine = nil
        lock.unlock()
        logger.error(
            "engine-error code=\(code) report-code=\(reportCode, privacy: .public)"
        )
        onFatalError(failure)
    }

    func throwIfFailed() throws {
        lock.lock()
        let failure = fatalFailure
        lock.unlock()
        if let failure {
            throw failure
        }
    }
}

private enum RuntimeError: Error {
    case alreadyRunning
    case unavailable
    case invalidSessionEnvelope
    case storageUnavailable
    case invalidTailscaleStatus
    case underlayEgressUnavailable(String)
    case tailscaleLoginRequired
    case tailscaleReadinessTimedOut(String)
    case tailscaleMagicDNSUnavailable
    case tailscaleExitNodeUnavailable
    case tailscaleControlClientMissing
    case tailscaleNetInfoResetMissing
    case tailscaleNetInfoSetMissing
    case tailscaleHomeDERPReportMismatch
    case tailscaleDERPIdentityMismatch
    case tailscaleHomeDERPNotReady(String)
    case tailscalePeerHandshakeUnavailable
    case tailscaleUnavailable(String)
    case anyConnectRecoveryTimedOut
    case lineCapabilityUnavailable
    case diagnosticsUnavailable
    case cancelled
    case switchSourceUnavailable
    case switchAlreadyPreparing
    case switchCandidateUnavailable
    case switchRuleSetPreflightUnavailable
    case switchRequiresAnyConnectRebuild
}

extension RuntimeError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .alreadyRunning:
            "sing-box 已经在运行"
        case .unavailable:
            "无法创建 sing-box 数据面"
        case .invalidSessionEnvelope:
            "Transparent Proxy 会话配置无效"
        case .storageUnavailable:
            "XDial 运行目录不可用"
        case .invalidTailscaleStatus:
            "内置 Tailscale 返回了无效状态"
        case let .underlayEgressUnavailable(reason):
            "启动前的系统网络无法承载 sing-box 真实流量（\(reason)）"
        case .tailscaleLoginRequired:
            "内置 Tailscale 需要重新登录"
        case let .tailscaleReadinessTimedOut(state):
            "内置 Tailscale 出口未在 30 秒内就绪（\(state)）"
        case .tailscaleMagicDNSUnavailable:
            "当前 Tailnet 未启用或尚未发布可用的 MagicDNS 配置"
        case .tailscaleExitNodeUnavailable:
            "所选 Tailscale Exit Node 已离线或未被当前运行时选中"
        case .tailscaleControlClientMissing:
            "内置 Tailscale 当前没有可用的控制连接"
        case .tailscaleNetInfoResetMissing:
            "当前 Tailscale 控制连接建立后，NetInfo 缓存没有完成重置"
        case .tailscaleNetInfoSetMissing:
            "当前 Tailscale 控制连接没有收到本轮 NetInfo"
        case .tailscaleHomeDERPReportMismatch:
            "本轮 NetInfo 上报的 Home DERP 与运行时裁决不一致"
        case .tailscaleDERPIdentityMismatch:
            "Home DERP 客户端使用的节点身份与当前运行时不一致"
        case let .tailscaleHomeDERPNotReady(state):
            "Home DERP 尚未完成本代协议注册（\(state)）"
        case .tailscalePeerHandshakeUnavailable:
            "所选 Tailscale Exit Node 已在线并进入节点地图，但没有完成握手（已发送数据，未收到回包）"
        case let .tailscaleUnavailable(state):
            "内置 Tailscale 不可用（\(state)）"
        case .anyConnectRecoveryTimedOut:
            "AnyConnect 线路未能在 60 秒内完成局部重连"
        case .lineCapabilityUnavailable:
            "所选线路不属于当前连接计划"
        case .diagnosticsUnavailable:
            "当前数据面诊断不可用"
        case .cancelled:
            "XDial 连接已取消"
        case .switchSourceUnavailable:
            "当前数据面无法执行场景切换"
        case .switchAlreadyPreparing:
            "已有场景切换正在准备"
        case .switchCandidateUnavailable:
            "场景切换候选数据面已经失效"
        case .switchRuleSetPreflightUnavailable:
            "目标场景需要冷获取规则，当前连接暂不支持无断流准备"
        case .switchRequiresAnyConnectRebuild:
            "目标场景需要重建不同的 AnyConnect 线路，原场景保持连接"
        }
    }

    var reportCode: String {
        switch self {
        case .underlayEgressUnavailable:
            ConnectionFailureCode.underlayEgressUnavailable
        case .tailscaleLoginRequired:
            "tailscale-login-required"
        case .tailscaleUnavailable:
            "tailscale-unavailable"
        case .invalidTailscaleStatus:
            "tailscale-status-invalid"
        case .tailscaleExitNodeUnavailable:
            "tailscale-exit-node-unavailable"
        case .tailscaleMagicDNSUnavailable:
            "tailscale-magic-dns-unavailable"
        case .tailscaleControlClientMissing:
            "tailscale-control-client-missing"
        case .tailscaleNetInfoResetMissing:
            "tailscale-netinfo-reset-missing"
        case .tailscaleNetInfoSetMissing:
            "tailscale-netinfo-set-missing"
        case .tailscaleHomeDERPReportMismatch:
            "tailscale-home-derp-report-mismatch"
        case .tailscaleDERPIdentityMismatch:
            "tailscale-derp-key-mismatch"
        case .tailscaleHomeDERPNotReady:
            "tailscale-home-derp-not-ready"
        case .tailscalePeerHandshakeUnavailable:
            "tailscale-peer-handshake-failed"
        case .tailscaleReadinessTimedOut:
            "tailscale-readiness-timeout"
        case .anyConnectRecoveryTimedOut:
            "anyconnect-line-reconnect-timeout"
        case .switchRequiresAnyConnectRebuild:
            "switch-anyconnect-rebuild-required"
        case .switchRuleSetPreflightUnavailable:
            "switch-rule-set-preflight-unavailable"
        default:
            "scenario-switch-prepare-failed"
        }
    }
}
