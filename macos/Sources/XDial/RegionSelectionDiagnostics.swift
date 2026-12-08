import Foundation

/// Decides how automatic Scenario selection should re-evaluate after iCloud sync applies
/// a cloud configuration while disconnected.
enum PostCloudSyncScenarioAction: String, Equatable {
    /// Automatic Scenario selection is off after applying cloud preferences.
    case none = "none"
    /// `automaticScenario` transitioned from off to on inside `applyCloudPreferences`,
    /// whose `didSet` already ran region lookup and SSID/region evaluation.
    case alreadyHandledByToggle = "already-handled-by-toggle"
    /// Evaluate current Wi-Fi or already-known `exitCountry` immediately against the synced Scenarios.
    case evaluateNow = "evaluate-now"
    /// Evaluate Wi-Fi now and let the already-running exit-country lookup finish with the synced Scenarios.
    case evaluateNowAndAwaitInFlightSurvey = "evaluate-and-await-survey"
    /// No Wi-Fi match and no known `exitCountry` (nor in-flight lookup): start a fresh exit-country lookup
    /// and run immediate SSID evaluation.
    case refreshRegionAndEvaluate = "refresh-region-and-evaluate"

    static func decide(
        previousAutomaticScenario: Bool,
        automaticScenario: Bool,
        hasMatchedSSID: Bool,
        hasKnownExitCountry: Bool,
        surveyingRegion: Bool,
        canSurveyRegion: Bool
    ) -> Self {
        guard automaticScenario else { return .none }
        if !previousAutomaticScenario { return .alreadyHandledByToggle }
        if hasMatchedSSID || hasKnownExitCountry { return .evaluateNow }
        if surveyingRegion { return .evaluateNowAndAwaitInFlightSurvey }
        return canSurveyRegion ? .refreshRegionAndEvaluate : .evaluateNow
    }
}

/// Structured result of evaluating a region-based automatic Scenario pick on macOS,
/// capturing both the pick outcome and why a pick was skipped (e.g. target ID missing
/// from `profile.scenarios` or blocked by the bounce guard).
struct RegionMatchDecision: Equatable {
    enum Outcome: String, Equatable {
        case automaticDisabled = "automatic-disabled"
        case noCountry = "no-country"
        case noRegionRule = "no-rule"
        case targetMissing = "target-missing"
        case blockedByBounceGuard = "blocked-by-guard"
        case matched = "matched"
    }

    let country: String?
    let ruleKey: String?
    let mappedTargetID: String?
    let targetPresent: Bool
    let outcome: Outcome
    let selectedTargetID: String?

    static func evaluate(
        automaticScenario: Bool,
        exitCountry: String?,
        regionScenarios: [String: String],
        scenarioIDs: [String],
        mayAutoSwitch: (String) -> Bool
    ) -> Self {
        let normalizedCountry: String?
        if let raw = exitCountry?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
           raw.count == 2,
           raw.allSatisfy({ $0.isASCII && $0.isLetter }) {
            normalizedCountry = raw
        } else {
            normalizedCountry = nil
        }

        guard automaticScenario else {
            return .init(
                country: normalizedCountry,
                ruleKey: nil,
                mappedTargetID: nil,
                targetPresent: false,
                outcome: .automaticDisabled,
                selectedTargetID: nil
            )
        }
        guard let code = normalizedCountry else {
            return .init(
                country: nil,
                ruleKey: nil,
                mappedTargetID: nil,
                targetPresent: false,
                outcome: .noCountry,
                selectedTargetID: nil
            )
        }

        let ruleKey: String?
        let mappedTargetID: String?
        if let exact = regionScenarios[code] {
            ruleKey = code
            mappedTargetID = exact
        } else if let fallback = regionScenarios["*"] {
            ruleKey = "*"
            mappedTargetID = fallback
        } else {
            ruleKey = nil
            mappedTargetID = nil
        }

        guard let mappedTargetID else {
            return .init(
                country: code,
                ruleKey: nil,
                mappedTargetID: nil,
                targetPresent: false,
                outcome: .noRegionRule,
                selectedTargetID: nil
            )
        }

        guard let pick = ScenarioAutoDecision.regionPick(
            countryCode: code,
            regionScenarios: regionScenarios,
            scenarioIDs: scenarioIDs
        ) else {
            return .init(
                country: code,
                ruleKey: ruleKey,
                mappedTargetID: mappedTargetID,
                targetPresent: false,
                outcome: .targetMissing,
                selectedTargetID: nil
            )
        }

        guard mayAutoSwitch(pick.scenarioID) else {
            return .init(
                country: code,
                ruleKey: ruleKey,
                mappedTargetID: pick.scenarioID,
                targetPresent: true,
                outcome: .blockedByBounceGuard,
                selectedTargetID: nil
            )
        }

        return .init(
            country: code,
            ruleKey: ruleKey,
            mappedTargetID: pick.scenarioID,
            targetPresent: true,
            outcome: .matched,
            selectedTargetID: pick.scenarioID
        )
    }
}

/// Privacy-safe diagnostic log formatters for macOS exit-country probes and
/// automatic Scenario decisions (never records raw SSIDs, gateway IPs, display
/// names, or raw HTTP responses).
enum RegionSelectionDiagnostics {
    static func targetsAlignedLog(_ resolution: SeedProfile.RegionTargetsResolution) -> String {
        "region scenario targets aligned source=\(resolution.source.rawValue) matched=\(resolution.matchedCount)/\(resolution.totalCount)"
    }

    static func underlayLookupLog(
        _ evidence: UnderlayCountryLookup.Evidence,
        networkToken: String
    ) -> String {
        let endpoint = evidence.endpoint ?? "none"
        let country = sanitizedCountry(evidence.code)
        let attempts = evidence.attempts.isEmpty ? "none" : evidence.attempts.joined(separator: ",")
        return "exit country check source=underlay endpoint=\(endpoint) country=\(country) attempts=\(attempts) ms=\(evidence.ms) network=\(networkToken)"
    }

    static func providerLookupLog(country: String?, attempts: Int, elapsedMS: Int) -> String {
        "exit country check source=provider country=\(sanitizedCountry(country)) attempts=\(attempts) ms=\(elapsedMS)"
    }

    static func providerLookupFailureLog(code: String, attempts: Int, elapsedMS: Int) -> String {
        "exit country check failed source=provider code=\(code) attempts=\(attempts) ms=\(elapsedMS)"
    }

    static func regionDecisionLog(
        _ decision: RegionMatchDecision,
        activeScenarioID: String,
        networkToken: String
    ) -> String {
        let country = decision.country ?? "none"
        let rule = decision.ruleKey ?? "none"
        let target = decision.mappedTargetID ?? "none"
        let active = activeScenarioID.isEmpty ? "none" : activeScenarioID
        return "region scenario decision country=\(country) rule=\(rule) target=\(target) present=\(decision.targetPresent) outcome=\(decision.outcome.rawValue) active=\(active) network=\(networkToken)"
    }

    static func cloudSyncEvaluationLog(
        action: PostCloudSyncScenarioAction,
        activeScenarioID: String,
        exitCountry: String?,
        hasMatchedSSID: Bool
    ) -> String {
        let active = activeScenarioID.isEmpty ? "none" : activeScenarioID
        return "cloud sync automatic scenario evaluation action=\(action.rawValue) active=\(active) country=\(sanitizedCountry(exitCountry)) wifiMatch=\(hasMatchedSSID)"
    }

    static func idleScenarioPersistedLog(from previousID: String, to targetID: String, source: String) -> String {
        let from = previousID.isEmpty ? "none" : previousID
        return "automatic scenario persisted from=\(from) to=\(targetID) source=\(source)"
    }

    private static func sanitizedCountry(_ raw: String?) -> String {
        guard let code = raw?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              code.count == 2,
              code.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            return "none"
        }
        return code
    }
}
