import NetworkExtension
import XCTest
@testable import XDial

@MainActor
final class OnDemandReconnectTests: XCTestCase {
    func testStartEnvelopeIsVersionedAndRoundTripsStandaloneParameters() throws {
        let envelope = OnDemandStartEnvelope(
            transport: "standalone",
            parameters: ["acceptance_plan": "{\"kind\":\"standalone\"}"],
            configJSON: "{\"route\":{}}"
        )

        let decoded = try JSONDecoder().decode(
            OnDemandStartEnvelope.self,
            from: JSONEncoder().encode(envelope)
        )

        XCTAssertEqual(decoded, envelope)
        XCTAssertTrue(decoded.isValid)
        XCTAssertEqual(decoded.format, OnDemandStartEnvelope.currentFormat)
        XCTAssertEqual(decoded.schemaVersion, OnDemandStartEnvelope.currentSchemaVersion)
    }

    func testStartEnvelopeRejectsUnknownSchemaAndEmptyConfig() throws {
        let unknownSchema = Data("""
        {
          "format": "xdial-on-demand-start",
          "schema_version": 999,
          "transport": "anyconnect",
          "parameters": {},
          "config_json": "{}"
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(OnDemandStartEnvelope.self, from: unknownSchema)

        XCTAssertFalse(decoded.isValid)
        XCTAssertFalse(OnDemandStartEnvelope(
            transport: "anyconnect",
            parameters: [:],
            configJSON: ""
        ).isValid)
    }

    func testOnDemandArmsWhenTunnelIsReadyAndSecureEnvelopeIsAvailable() {
        XCTAssertTrue(SystemOnDemandReconnectPolicy.shouldArm(
            userEnabled: true,
            tunnelReady: true,
            hasStartEnvelope: true
        ))
        XCTAssertFalse(SystemOnDemandReconnectPolicy.shouldArm(
            userEnabled: false,
            tunnelReady: true,
            hasStartEnvelope: true
        ))
        XCTAssertFalse(SystemOnDemandReconnectPolicy.shouldArm(
            userEnabled: true,
            tunnelReady: false,
            hasStartEnvelope: true
        ))
        XCTAssertFalse(SystemOnDemandReconnectPolicy.shouldArm(
            userEnabled: true,
            tunnelReady: true,
            hasStartEnvelope: false
        ))
        XCTAssertTrue(SystemOnDemandReconnectPolicy.shouldSuspendActiveProfile(
            systemOnDemandActive: true,
            userEnabled: true,
            hasStartEnvelope: false
        ))
        XCTAssertFalse(SystemOnDemandReconnectPolicy.shouldSuspendActiveProfile(
            systemOnDemandActive: true,
            userEnabled: true,
            hasStartEnvelope: true
        ))
    }

    func testFreshTunnelManagerRestoresAcceptancePlanFromSystemProfileMetadata() throws {
        let expected = TunnelAcceptancePlan(
            requiresAnyConnect: false,
            currentRouteTag: "tailscale-home",
            targets: [
                TunnelAcceptanceTarget(tag: "tailscale-home", label: "Home"),
            ],
            generatedTailscaleTargets: [
                TunnelAcceptanceTarget(tag: "tailscale-home", label: "Home"),
            ]
        )
        let persistedConfiguration = TunnelManager.systemProviderConfiguration(
            acceptancePlan: expected
        )
        let restoredProtocol = NETunnelProviderProtocol()
        restoredProtocol.providerConfiguration = persistedConfiguration

        let freshManager = TunnelManager()
        XCTAssertNil(freshManager.activeAcceptancePlan)
        XCTAssertTrue(
            freshManager.restoreAcceptancePlanFromSystemProfileIfNeeded(restoredProtocol)
        )
        XCTAssertEqual(freshManager.activeAcceptancePlan, expected)
        XCTAssertNil(persistedConfiguration["configJSON"])
        XCTAssertNil(persistedConfiguration["password"])
    }

    func testPendingReconnectNoticeSurvivesStartupWithSystemOnDemandActive() throws {
        let suite = "xdial.tests.reconnect-notice." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        ConnectionNotice.setDisconnectEnabled(true, defaults: defaults)
        ConnectionNotice.markPendingReconnect(sessionID: "interrupted", defaults: defaults)

        let manager = TunnelManager(noticeDefaults: defaults)
        manager.setAppAutoReconnectEnabled(false)
        manager.cancelReconnectNoticeRecovery()
        XCTAssertEqual(ConnectionNotice.pendingReconnectSession(defaults: defaults), "interrupted")

        manager.applyLoadedSystemOnDemandState(true)
        manager.setAppAutoReconnectEnabled(false)
        XCTAssertTrue(ConnectionNotice.consumePendingReconnect(defaults: defaults))
        XCTAssertFalse(ConnectionNotice.consumePendingReconnect(defaults: defaults))
    }

    func testPendingReconnectNoticeClearsAfterLoadingInactiveOnDemandWithForegroundRetryOff() throws {
        let suite = "xdial.tests.reconnect-notice." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        ConnectionNotice.setDisconnectEnabled(true, defaults: defaults)
        ConnectionNotice.markPendingReconnect(sessionID: "interrupted", defaults: defaults)

        let manager = TunnelManager(noticeDefaults: defaults)
        manager.setAppAutoReconnectEnabled(false)
        XCTAssertEqual(ConnectionNotice.pendingReconnectSession(defaults: defaults), "interrupted")

        manager.applyLoadedSystemOnDemandState(false)
        XCTAssertFalse(ConnectionNotice.consumePendingReconnect(defaults: defaults))
    }

    func testSecureEnvelopeSurvivesTransientNetworkStartupFailures() {
        XCTAssertTrue(OnDemandStartEnvelopeFailurePolicy.shouldClear(
            startedFromSecureEnvelope: true,
            startupStage: "engine_failed"
        ))
        XCTAssertFalse(OnDemandStartEnvelopeFailurePolicy.shouldClear(
            startedFromSecureEnvelope: false,
            startupStage: "engine_failed"
        ))
        XCTAssertFalse(OnDemandStartEnvelopeFailurePolicy.shouldClear(
            startedFromSecureEnvelope: true,
            startupStage: "underlay_interface_failed"
        ))
        XCTAssertFalse(OnDemandStartEnvelopeFailurePolicy.shouldClear(
            startedFromSecureEnvelope: true,
            startupStage: "remote_address_lookup_unavailable"
        ))
        XCTAssertTrue(OnDemandStartEnvelopeFailurePolicy.shouldClear(
            startedFromSecureEnvelope: true,
            startupStage: "remote_address_resolution_failed"
        ))
        XCTAssertFalse(OnDemandStartEnvelopeFailurePolicy.shouldClear(
            startedFromSecureEnvelope: true, startupStage: "engine_network_unavailable"
        ))
        XCTAssertTrue(OnDemandStartEnvelopeFailurePolicy.shouldClear(
            startedFromSecureEnvelope: true, startupStage: "engine_failed"
        ))
    }

    func testPreparationNetworkFailureKeepsSecureIntentButTerminalFailureRevokesIt() throws {
        XCTAssertFalse(OnDemandStartEnvelopeFailurePolicy.shouldClear(
            startedFromSecureEnvelope: true, startupStage: "preparation_network_unavailable"
        ))
        XCTAssertTrue(OnDemandStartEnvelopeFailurePolicy.shouldClear(
            startedFromSecureEnvelope: true, startupStage: "preparation_failed"
        ))
        let envelope = OnDemandStartEnvelope(transport: "standalone",
            parameters: ["preparation_profile": "{\"lines\":[]}"], configJSON: "{}")
        let decoded = try JSONDecoder().decode(OnDemandStartEnvelope.self,
            from: JSONEncoder().encode(envelope))
        XCTAssertEqual(decoded.parameters["preparation_profile"], "{\"lines\":[]}")
        XCTAssertTrue(decoded.isValid)
    }

    func testNonemptySystemOptionsDoNotMasqueradeAsManualStart() {
        XCTAssertFalse(OnDemandManualStartContract.isComplete(
            configJSON: nil,
            usesAnyConnect: nil,
            server: nil,
            username: nil,
            password: nil
        ))
        XCTAssertFalse(OnDemandManualStartContract.isComplete(
            configJSON: "{}",
            usesAnyConnect: nil,
            server: "system-metadata",
            username: nil,
            password: nil
        ))
        XCTAssertTrue(OnDemandManualStartContract.isComplete(
            configJSON: "{}",
            usesAnyConnect: false,
            server: nil,
            username: nil,
            password: nil
        ))
        XCTAssertTrue(OnDemandManualStartContract.isComplete(
            configJSON: "{}",
            usesAnyConnect: true,
            server: "gateway.example.com",
            username: "user",
            password: "secret"
        ))
    }

    func testNetworkSettingsTimeoutRejectsLateCallbackAndNextJobCanFinish() {
        let first = OneShotNetworkSettingsResult()
        let timeout = NSError(
            domain: "XDialTests",
            code: 31,
            userInfo: [NSLocalizedDescriptionKey: "timeout"]
        )

        XCTAssertTrue(first.finish(timeout))
        XCTAssertFalse(first.finish(nil))
        XCTAssertEqual((first.snapshot().error as NSError?)?.code, 31)

        // stop barrier 之后的新启动使用全新的 gate，不受迟到的旧 callback 影响。
        let restarted = OneShotNetworkSettingsResult()
        XCTAssertTrue(restarted.finish(nil))
        XCTAssertTrue(restarted.snapshot().completed)
        XCTAssertNil(restarted.snapshot().error)
    }

    func testNetworkSettingsCallbackIsOneShotWhenSystemCallsTwice() {
        let result = OneShotNetworkSettingsResult()

        XCTAssertTrue(result.finish(nil))
        XCTAssertFalse(result.finish(NSError(domain: "late", code: 1)))
        XCTAssertTrue(result.snapshot().completed)
        XCTAssertNil(result.snapshot().error)
    }

    func testSystemOnDemandUsesOneConnectRuleForAnyInterface() throws {
        let rules = TunnelManager.makeSystemOnDemandRules()
        let connect = try XCTUnwrap(rules.first as? NEOnDemandRuleConnect)

        XCTAssertEqual(rules.count, 1)
        XCTAssertEqual(connect.interfaceTypeMatch, .any)
    }

    func testPostUpdateTransitionFailuresKeepSecureEnvelopeIntact() {
        for stage in [
            "network_settings_failed",
            "dns_settings_failed",
            "tun_unavailable",
            "engine_create_failed",
            "engine_disconnected",
            "tunnel_dns_missing",
        ] {
            XCTAssertFalse(
                OnDemandStartEnvelopeFailurePolicy.shouldClear(
                    startedFromSecureEnvelope: true,
                    startupStage: stage
                ),
                "stage \(stage) must not wipe the On-Demand start envelope"
            )
        }
    }

    func testTransientKeychainUnavailabilityDoesNotSuspendOnDemand() {
        XCTAssertFalse(SystemOnDemandReconnectPolicy.shouldSuspendActiveProfile(
            systemOnDemandActive: true,
            userEnabled: true,
            hasStartEnvelope: false,
            envelopeUnavailable: true
        ))
        XCTAssertTrue(SystemOnDemandReconnectPolicy.shouldSuspendActiveProfile(
            systemOnDemandActive: true,
            userEnabled: false,
            hasStartEnvelope: false,
            envelopeUnavailable: true
        ))
    }

    func testAppUpdateRecoveryMarkerLifecycle() {
        let suiteName = "xdial.tests.app-update-marker.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertFalse(AppUpdateRecoveryMarker.isPending(defaults: defaults, now: now))

        AppUpdateRecoveryMarker.recordInterrupted(defaults: defaults, now: now)
        XCTAssertTrue(AppUpdateRecoveryMarker.isPending(defaults: defaults, now: now.addingTimeInterval(60)))
        XCTAssertFalse(AppUpdateRecoveryMarker.isPending(
            defaults: defaults,
            now: now.addingTimeInterval(AppUpdateRecoveryMarker.defaultMaxAge + 10)
        ))

        AppUpdateRecoveryMarker.clear(defaults: defaults)
        XCTAssertFalse(AppUpdateRecoveryMarker.isPending(defaults: defaults, now: now))
    }

    func testNeedsPreparationDetectsDeferredConfigAndPurgedLocalRuleSets() {
        let localA = "/private/var/mobile/Containers/Shared/AppGroup/TEST/Library/Caches/xdial-rule-sets/a.srs"
        let localB = "/private/var/mobile/Containers/Shared/AppGroup/TEST/Library/Caches/xdial-rule-sets/b.srs"
        let configWithLocalRules = """
        {
          "route": {
            "rule_set": [
              {"tag": "rs-a", "type": "local", "format": "binary", "path": "\(localA)"},
              {"tag": "rs-inline", "type": "inline", "rules": []},
              {"tag": "rs-b", "type": "local", "format": "binary", "path": "\(localB)"}
            ]
          }
        }
        """
        let configWithoutLocalRules = """
        {"route": {"final": "direct"}}
        """

        XCTAssertEqual(OnDemandStartEnvelope.localRuleSetPaths(in: configWithLocalRules), [localA, localB])
        XCTAssertEqual(OnDemandStartEnvelope.localRuleSetPaths(in: configWithoutLocalRules), [])

        XCTAssertFalse(OnDemandStartEnvelope.needsPreparation(
            configJSON: "{}",
            preparationProfile: "",
            fileExists: { _ in false }
        ))
        XCTAssertTrue(OnDemandStartEnvelope.needsPreparation(
            configJSON: "{}",
            preparationProfile: "{\"lines\":[]}",
            fileExists: { _ in true }
        ))
        XCTAssertFalse(OnDemandStartEnvelope.needsPreparation(
            configJSON: configWithLocalRules,
            preparationProfile: "{\"lines\":[]}",
            fileExists: { _ in true }
        ))
        XCTAssertTrue(OnDemandStartEnvelope.needsPreparation(
            configJSON: configWithLocalRules,
            preparationProfile: "{\"lines\":[]}",
            fileExists: { $0 == localA }
        ))
        XCTAssertFalse(OnDemandStartEnvelope.needsPreparation(
            configJSON: configWithoutLocalRules,
            preparationProfile: "{\"lines\":[]}",
            fileExists: { _ in false }
        ))
    }
}
