import XCTest

final class RegionSelectionDiagnosticsTests: XCTestCase {
    func testPostCloudSyncActionDecisionMatrix() {
        // Automatic scenario off -> never re-evaluate.
        XCTAssertEqual(
            PostCloudSyncScenarioAction.decide(
                previousAutomaticScenario: true,
                automaticScenario: false,
                hasMatchedSSID: true,
                hasKnownExitCountry: true,
                surveyingRegion: false,
                canSurveyRegion: true
            ),
            .none
        )

        // Toggled off -> on inside applyCloudPreferences: didSet already handled refresh + evaluation.
        XCTAssertEqual(
            PostCloudSyncScenarioAction.decide(
                previousAutomaticScenario: false,
                automaticScenario: true,
                hasMatchedSSID: false,
                hasKnownExitCountry: false,
                surveyingRegion: true,
                canSurveyRegion: true
            ),
            .alreadyHandledByToggle
        )

        // Already automatic with known exit country (the fresh-install + iCloud sync case): evaluate immediately.
        XCTAssertEqual(
            PostCloudSyncScenarioAction.decide(
                previousAutomaticScenario: true,
                automaticScenario: true,
                hasMatchedSSID: false,
                hasKnownExitCountry: true,
                surveyingRegion: false,
                canSurveyRegion: true
            ),
            .evaluateNow
        )

        // Registered Wi-Fi matched: evaluate immediately without starting an exit lookup.
        XCTAssertEqual(
            PostCloudSyncScenarioAction.decide(
                previousAutomaticScenario: true,
                automaticScenario: true,
                hasMatchedSSID: true,
                hasKnownExitCountry: false,
                surveyingRegion: false,
                canSurveyRegion: true
            ),
            .evaluateNow
        )

        // In-flight region lookup: evaluate Wi-Fi now and let the running lookup finish cleanly.
        XCTAssertEqual(
            PostCloudSyncScenarioAction.decide(
                previousAutomaticScenario: true,
                automaticScenario: true,
                hasMatchedSSID: false,
                hasKnownExitCountry: false,
                surveyingRegion: true,
                canSurveyRegion: true
            ),
            .evaluateNowAndAwaitInFlightSurvey
        )

        // No known exit country and no running survey, with region rules available: start a fresh probe.
        XCTAssertEqual(
            PostCloudSyncScenarioAction.decide(
                previousAutomaticScenario: true,
                automaticScenario: true,
                hasMatchedSSID: false,
                hasKnownExitCountry: false,
                surveyingRegion: false,
                canSurveyRegion: true
            ),
            .refreshRegionAndEvaluate
        )

        // Public build without region rules (canSurveyRegion == false): evaluate SSID rules only.
        XCTAssertEqual(
            PostCloudSyncScenarioAction.decide(
                previousAutomaticScenario: true,
                automaticScenario: true,
                hasMatchedSSID: false,
                hasKnownExitCountry: false,
                surveyingRegion: false,
                canSurveyRegion: false
            ),
            .evaluateNow
        )
    }

    func testRegionMatchDecisionCapturesExactRuleWildcardMissingTargetAndBounceGuard() {
        let targets = ["CN": "domestic", "HK": "hkmo", "*": "overseas"]
        let scenarios = ["domestic", "hkmo", "overseas"]

        let exact = RegionMatchDecision.evaluate(
            automaticScenario: true,
            exitCountry: "cn",
            regionScenarios: targets,
            scenarioIDs: scenarios,
            mayAutoSwitch: { _ in true }
        )
        XCTAssertEqual(exact.outcome, .matched)
        XCTAssertEqual(exact.country, "CN")
        XCTAssertEqual(exact.ruleKey, "CN")
        XCTAssertEqual(exact.mappedTargetID, "domestic")
        XCTAssertTrue(exact.targetPresent)
        XCTAssertEqual(exact.selectedTargetID, "domestic")

        let wildcard = RegionMatchDecision.evaluate(
            automaticScenario: true,
            exitCountry: "NZ",
            regionScenarios: targets,
            scenarioIDs: scenarios,
            mayAutoSwitch: { _ in true }
        )
        XCTAssertEqual(wildcard.outcome, .matched)
        XCTAssertEqual(wildcard.ruleKey, "*")
        XCTAssertEqual(wildcard.selectedTargetID, "overseas")

        // Stale hashed target not present in synced scenarios is surfaced explicitly as target-missing.
        let missing = RegionMatchDecision.evaluate(
            automaticScenario: true,
            exitCountry: "CN",
            regionScenarios: ["CN": "scenario-918900000000000000000000", "*": "scenario-726800000000000000000000"],
            scenarioIDs: scenarios,
            mayAutoSwitch: { _ in true }
        )
        XCTAssertEqual(missing.outcome, .targetMissing)
        XCTAssertEqual(missing.ruleKey, "CN")
        XCTAssertEqual(missing.mappedTargetID, "scenario-918900000000000000000000")
        XCTAssertFalse(missing.targetPresent)
        XCTAssertNil(missing.selectedTargetID)

        let guarded = RegionMatchDecision.evaluate(
            automaticScenario: true,
            exitCountry: "CN",
            regionScenarios: targets,
            scenarioIDs: scenarios,
            mayAutoSwitch: { _ in false }
        )
        XCTAssertEqual(guarded.outcome, .blockedByBounceGuard)
        XCTAssertEqual(guarded.mappedTargetID, "domestic")
        XCTAssertTrue(guarded.targetPresent)
        XCTAssertNil(guarded.selectedTargetID)

        let noRule = RegionMatchDecision.evaluate(
            automaticScenario: true,
            exitCountry: "US",
            regionScenarios: ["CN": "domestic"],
            scenarioIDs: scenarios,
            mayAutoSwitch: { _ in true }
        )
        XCTAssertEqual(noRule.outcome, .noRegionRule)
        XCTAssertNil(noRule.mappedTargetID)

        let noCountry = RegionMatchDecision.evaluate(
            automaticScenario: true,
            exitCountry: nil,
            regionScenarios: targets,
            scenarioIDs: scenarios,
            mayAutoSwitch: { _ in true }
        )
        XCTAssertEqual(noCountry.outcome, .noCountry)

        let disabled = RegionMatchDecision.evaluate(
            automaticScenario: false,
            exitCountry: "CN",
            regionScenarios: targets,
            scenarioIDs: scenarios,
            mayAutoSwitch: { _ in true }
        )
        XCTAssertEqual(disabled.outcome, .automaticDisabled)
        XCTAssertNil(disabled.selectedTargetID)
    }

    func testDiagnosticLogFormattersEmitStructuredRedactedFields() {
        let token = ScenarioNetworkIdentity.diagnosticToken(path: "satisfied [en4] [192.168.1.1]", ssid: "SecretOfficeWiFi")
        XCTAssertFalse(token.contains("192.168.1.1"))
        XCTAssertFalse(token.contains("SecretOfficeWiFi"))

        let underlaySuccess = RegionSelectionDiagnostics.underlayLookupLog(
            .init(code: "CN", failure: nil, endpoint: "apple-gcc", attempts: [], ms: 629),
            networkToken: token
        )
        XCTAssertEqual(
            underlaySuccess,
            "exit country check source=underlay endpoint=apple-gcc country=CN attempts=none ms=629 network=\(token)"
        )

        let underlayFailure = RegionSelectionDiagnostics.underlayLookupLog(
            .init(
                code: nil,
                failure: "Apple 无回应；Cloudflare 回复无效",
                endpoint: nil,
                attempts: ["apple-gcc:no-reply", "cloudflare-trace:invalid"],
                ms: 4200
            ),
            networkToken: token
        )
        XCTAssertEqual(
            underlayFailure,
            "exit country check source=underlay endpoint=none country=none attempts=apple-gcc:no-reply,cloudflare-trace:invalid ms=4200 network=\(token)"
        )

        XCTAssertEqual(
            RegionSelectionDiagnostics.providerLookupLog(country: "cn", attempts: 2, elapsedMS: 310),
            "exit country check source=provider country=CN attempts=2 ms=310"
        )
        XCTAssertEqual(
            RegionSelectionDiagnostics.providerLookupFailureLog(code: "probe-busy", attempts: 15, elapsedMS: 28000),
            "exit country check failed source=provider code=probe-busy attempts=15 ms=28000"
        )

        let decision = RegionMatchDecision.evaluate(
            automaticScenario: true,
            exitCountry: "CN",
            regionScenarios: ["CN": "domestic"],
            scenarioIDs: ["domestic", "overseas"],
            mayAutoSwitch: { _ in true }
        )
        XCTAssertEqual(
            RegionSelectionDiagnostics.regionDecisionLog(decision, activeScenarioID: "overseas", networkToken: token),
            "region scenario decision country=CN rule=CN target=domestic present=true outcome=matched active=overseas network=\(token)"
        )

        XCTAssertEqual(
            RegionSelectionDiagnostics.targetsAlignedLog(
                .init(targets: ["CN": "domestic", "*": "overseas"], source: .rawSeed, matchedCount: 2, totalCount: 2)
            ),
            "region scenario targets aligned source=seed-raw matched=2/2"
        )
        XCTAssertEqual(
            RegionSelectionDiagnostics.cloudSyncEvaluationLog(
                action: .evaluateNow,
                activeScenarioID: "overseas",
                exitCountry: "CN",
                hasMatchedSSID: false
            ),
            "cloud sync automatic scenario evaluation action=evaluate-now active=overseas country=CN wifiMatch=false"
        )
        XCTAssertEqual(
            RegionSelectionDiagnostics.idleScenarioPersistedLog(from: "overseas", to: "domestic", source: "region"),
            "automatic scenario persisted from=overseas to=domestic source=region"
        )
    }
}
