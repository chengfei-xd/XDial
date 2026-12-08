import AppKit
import Combine
import Foundation
import Network
import Libbox
import ServiceManagement
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    #if DEBUG
    static private(set) weak var current: AppState?
    #endif

    let cloudSync = ConfigurationSync(defaults: xdialDefaults)
    var isApplyingCloudConfiguration = false
    var lastPersistedCanonicalCloudDigest: String?
    private var lastCloudSyncEngineStatus = ""
    @Published var profile: Profile
    @Published var profileLibrary = ProfileLibrary() {
        didSet { configurationCatalogCache = nil }
    }
    var configurationCatalogCache: ConfigurationCatalog?
    @Published var browsedProfileID = ""
    let editorPosition = ProfileEditorPosition()
    @Published var profilePersistenceError: String?
    @Published var profileOperationError: String?
    @Published var refreshingProfileIDs: Set<String> = []
    var profileRefreshRetryAfter: [String: Date] = [:]
    @Published private(set) var scenarioSwitchTargetProfileID: String?
    let profileLibraryStore = ProfileLibraryStore()
    private var profileRefreshTimer: AnyCancellable?
    let lineLatencies = LineLatencyStore()
    private var lineLatencyTimer: AnyCancellable?
    var profileLibraryLoaded = false
    private var isLayoutPreview = false
    @Published private(set) var currentSSID: String?
    @Published private(set) var wifiSSIDAccessState:
        WiFiSSIDAccessState = .checking

    var bundledSeedProfile: SeedProfile?
    var regionScenarioTargets: [String: String] = [:]
    /// The App Store build shows what it contacts before it first goes online (App Review 5.4).
    /// Until the notice is confirmed it starts no connection, prepares no system component and
    /// runs no automatic network check; other builds do not require it.
    @Published private(set) var dataUseNoticeAccepted = DataUseNoticeAcceptance.isAccepted(
        defaults: xdialDefaults, required: DataUseNoticeAcceptance.requiredByBuild
    )
    private var connectionAwaitsDataUseNotice = false
    @Published private(set) var exitCountry: String?
    @Published private(set) var surveyingRegion = false
    /// An exit lookup actually ran for the current network and gave no answer. A check that
    /// is waiting for the connection to settle, or never started, is not a failure.
    @Published private(set) var regionSurveyFailed = false
    private let scenarioPathMonitor = NWPathMonitor()
    private var gatewayNoticeMonitor: NetworkGatewayNoticeMonitor?
    private var networkNoticeTask: Task<Void, Never>?
    private var networkNoticeBaseline = NetworkChangeNoticeBaseline()
    private var noticePath: NetworkChangeNoticeBaseline.Path?
    private var scenarioSwitchGuard = ScenarioAutoSwitchGuard()
    private var currentScenarioNetwork: String {
        ScenarioNetworkIdentity.key(path: scenarioPathSignature, ssid: currentSSID)
    }
    private var currentScenarioNetworkToken: String {
        ScenarioNetworkIdentity.diagnosticToken(path: scenarioPathSignature, ssid: currentSSID)
    }
    private var lastRegionMatchDiagnostic: String?
    private var regionSurveyStatus: String?
    private var scenarioPathSignature: String?
    private var regionSurvey: Task<Void, Never>?
    @Published var automaticScenario = xdialDefaults.object(forKey: "xdial.auto-scenario") as? Bool ?? true {
        didSet {
            guard oldValue != automaticScenario else { return }
            xdialDefaults.set(automaticScenario, forKey: "xdial.auto-scenario")
            supersedeAutomaticScenarioSwitchForNewEpoch(reason: .automaticModeChanged)
            cancelNetworkEpochQuietWindow()
            refreshRegionSelection()
            if automaticScenario { activateScenarioForCurrentSSIDIfNeeded(forceMatching: true) }
            cloudPreferencesDidChange()
        }
    }

    func refreshAutomaticScenario() {
        refreshRegionSelection()
        activateScenarioForCurrentSSIDIfNeeded(forceMatching: true)
    }

    private func observeScenarioPath() {
        gatewayNoticeMonitor = NetworkGatewayNoticeMonitor { [weak self] in
            self?.scheduleNetworkNotice()
        }
        scenarioPathMonitor.pathUpdateHandler = { [weak self] path in
            let physical = path.availableInterfaces.filter { [.wifi, .wiredEthernet, .cellular].contains($0.type) }
            let signature = "\(path.status) \(physical.map(\.name).sorted()) \(path.gateways)"
            let available = path.status == .satisfied
            let noticePath = NetworkChangeNoticeBaseline.Path(
                available: available, usesWiFi: available && path.usesInterfaceType(.wifi),
                interfaces: [],
                gateways: []
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.noticePath != noticePath {
                    self.noticePath = noticePath
                    self.scheduleNetworkNotice()
                }
                guard !self.regionScenarioTargets.isEmpty, self.scenarioPathSignature != signature else { return }
                self.scenarioPathSignature = signature
                self.refreshRegionSelection()
            }
        }
        scenarioPathMonitor.start(queue: DispatchQueue(label: "xdial.scenario-path"))
    }

    private func scheduleNetworkNotice() {
        networkNoticeTask?.cancel()
        guard noticePath != nil, !networkEpochPowerGate.defersNetworkWork else { return }
        networkNoticeTask = Task { @MainActor [weak self] in
            // CoreWLAN settles its SSID for one second after a link change.
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled, let self, !networkEpochPowerGate.defersNetworkWork,
                  var noticePath = self.noticePath else { return }
            // Read the actual primary interfaces, not all available adapters of a type.
            let facts = NetworkGatewayNoticeMonitor.currentFacts()
            noticePath.interfaces = noticePath.available ? facts.interfaces : []
            noticePath.gateways = noticePath.available ? facts.gateways : []
            if networkNoticeBaseline.changed(path: noticePath, ssid: currentSSID) {
                ConnectionNotice.network(available: noticePath.available).post()
            }
        }
    }

    private func refreshRegionSelection() {
        regionSurvey?.cancel()
        exitCountry = nil
        surveyingRegion = false
        regionSurveyFailed = false
        lastRegionMatchDiagnostic = nil
        guard dataUseNoticeAccepted, automaticScenario, !regionScenarioTargets.isEmpty,
              currentSSID.flatMap({ profile.scenario(matchingSSID: $0) }) == nil else { return }
        surveyingRegion = true
        regionSurvey = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            let code: String?
            guard initialStatusSynchronized else {
                surveyingRegion = false
                return
            }
            // While connecting or switching there is no exit to ask; the next status runs the check.
            let queried: Bool
            if let transaction = TransparentProxyManager.shared.committedProviderTransactionID {
                code = await TransparentProxyManager.shared.directCountry(transactionID: transaction)
                queried = true
            } else if engine.status == "disconnected" {
                let evidence = await UnderlayCountryLookup.lookupWithEvidence()
                guard !Task.isCancelled else { return }
                appLog(
                    RegionSelectionDiagnostics.underlayLookupLog(
                        evidence,
                        networkToken: currentScenarioNetworkToken
                    )
                )
                code = evidence.code
                queried = true
            } else {
                code = nil
                queried = false
            }
            guard !Task.isCancelled else { return }
            surveyingRegion = false
            exitCountry = code
            regionSurveyFailed = queried && code == nil
            activateScenarioForCurrentSSIDIfNeeded()
            runLaunchAutoConnectIfNeeded()
        }
    }

    func reconcileAutomaticScenarioAfterCloudSync(previousAutomaticScenario: Bool) {
        lastRegionMatchDiagnostic = nil
        let hasMatchedSSID = currentSSID.flatMap { profile.scenario(matchingSSID: $0) } != nil
        let action = PostCloudSyncScenarioAction.decide(
            previousAutomaticScenario: previousAutomaticScenario,
            automaticScenario: automaticScenario,
            hasMatchedSSID: hasMatchedSSID,
            hasKnownExitCountry: exitCountry != nil,
            surveyingRegion: surveyingRegion,
            canSurveyRegion: dataUseNoticeAccepted && !regionScenarioTargets.isEmpty
        )
        appLog(
            RegionSelectionDiagnostics.cloudSyncEvaluationLog(
                action: action,
                activeScenarioID: profile.activeScenarioID,
                exitCountry: exitCountry,
                hasMatchedSSID: hasMatchedSSID
            )
        )
        switch action {
        case .none, .alreadyHandledByToggle:
            break
        case .evaluateNow, .evaluateNowAndAwaitInFlightSurvey:
            activateScenarioForCurrentSSIDIfNeeded(forceMatching: true)
        case .refreshRegionAndEvaluate:
            refreshRegionSelection()
            activateScenarioForCurrentSSIDIfNeeded(forceMatching: true)
        }
    }

    private func regionMatch() -> String? {
        let decision = RegionMatchDecision.evaluate(
            automaticScenario: automaticScenario,
            exitCountry: exitCountry,
            regionScenarios: regionScenarioTargets,
            scenarioIDs: profile.scenarios.map(\.id)
        ) { target in
            scenarioSwitchGuard.mayAutoSwitch(to: target, network: currentScenarioNetwork)
        }
        if !regionScenarioTargets.isEmpty || decision.country != nil {
            let line = RegionSelectionDiagnostics.regionDecisionLog(
                decision,
                activeScenarioID: profile.activeScenarioID,
                networkToken: currentScenarioNetworkToken
            )
            if line != lastRegionMatchDiagnostic {
                lastRegionMatchDiagnostic = line
                appLog(line)
            }
        }
        return decision.selectedTargetID
    }

    var requiresSSIDAccess: Bool {
        automaticScenario && profile.usesSSIDScenarioMatching
    }

    @Published var helperInstalled: Bool = false
    /// SMAppService 已注册但等用户在系统设置「登录项」里批准
    @Published var helperNeedsApproval: Bool = false

    /// 当前事务实际依赖的配置已改，但尚未下发引擎。
    ///
    /// 引擎只在 start 时拿一次有效运行配置快照，之后 UI 的编辑只落盘、不下发；
    /// 未被本次 ConnectionPlan 引用的对象、SSID 与纯展示字段不属于这份快照。
    /// v1 的语义是「提示 + 一键重连」：绝不在用户没点的时候自动重启数据面，
    /// 那会造成连接期间无提示断流。
    ///
    /// 这里刻意用「存储位 AND 引擎仍攥着快照」而不是只靠存储位：引擎自己掉线
    /// （链路断了、daemon 重启）时旧快照已经不存在，提示必须立刻消失，而
    /// objectWillChange 是变更前触发的，靠事件回调去清位会慢一拍。
    @Published private var configDirtyFlag = false
    private var configurationChanges =
        ConfigurationDirtyTracker<RuntimeConfigurationSignature>()

    var configDirty: Bool {
        (configDirtyFlag && engineHoldsSnapshot)
            || localSOCKSShare.ingressRequiresReconnect
    }

    /// 当前已提交连接的入口；未连接时为 nil。
    var committedIngress: ConnectionIngress? {
        localSOCKSShare.committedIngress
    }

    @Published var language: Lang {
        didSet {
            xdialDefaults.set(language.rawValue, forKey: "xdial.language")
            if oldValue != language { cloudPreferencesDidChange() }
        }
    }
    @Published var appearance: AppAppearance {
        didSet {
            xdialDefaults.set(
                appearance.rawValue,
                forKey: "xdial.appearance"
            )
            XDialWindowAppearanceController.applyToApplication(appearance)
            if oldValue != appearance { cloudPreferencesDidChange() }
        }
    }
    @Published var showsMenuBarTraffic = true {
        didSet {
            xdialDefaults.set(
                showsMenuBarTraffic,
                forKey: "xdial.showsMenuBarTraffic"
            )
            if oldValue != showsMenuBarTraffic { cloudPreferencesDidChange() }
        }
    }
    @Published var launchAtLogin: Bool {
        didSet {
            xdialDefaults.set(launchAtLogin, forKey: "xdial.launchAtLogin")
            updateLaunchAtLogin()
            if oldValue != launchAtLogin { cloudPreferencesDidChange() }
        }
    }
    @Published var autoConnect: Bool {
        didSet {
            xdialDefaults.set(autoConnect, forKey: "xdial.autoConnect")
            if !autoConnect {
                launchAutoConnectPending = false
            }
            if oldValue != autoConnect { cloudPreferencesDidChange() }
        }
    }

    lazy var engine = GoEngine.shared
    lazy var localSOCKSShare = LocalSOCKSShareController(
        defaults: xdialDefaults
    ) { [weak self] request, completion in
        guard let self else {
            completion(.failure(CocoaError(.userCancelled)))
            return
        }
        self.engine.sendLocalSOCKSShare(request, completion: completion)
    }
    lazy var installation = InstallationCoordinator.shared
    private var engineSubs = Set<AnyCancellable>()
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var screenWakeObserver: NSObjectProtocol?
    private var sessionActiveObserver: NSObjectProtocol?
    private var connectionDesired = ConnectionDesiredState() {
        didSet {
            guard oldValue != connectionDesired else { return }
            switch connectionDesired.value {
            case let .connected(scenarioID, _):
                MacConnectionContinuityStore.recordConnected(
                    scenarioID: scenarioID,
                    defaults: xdialDefaults
                )
                StoreUpdateRecoveryCoordinator.shared.noteConnectionWanted(
                    scenarioID: scenarioID
                )
            case .disconnected(explicit: true):
                MacConnectionContinuityStore.clear(defaults: xdialDefaults)
                StoreUpdateRecoveryCoordinator.shared.noteDisconnected()
            case .unresolved, .disconnected(explicit: false):
                break
            }
        }
    }
    private var wakeReconnectGeneration = 0
    private var wakeStatusSyncGeneration = 0
    private var wakeReconnectTask: Task<Void, Never>?
    @Published private(set) var wakeReconnectPhase:
        WakeReconnectPhase?
    private var initialStatusSynchronized = false
    private var launchAutoConnectPending = false
    private var updateRelaunchDecision:
        AppUpdateRelaunchDecision?
    private var continuityRelaunchDecision:
        MacConnectionContinuityDecision?
    private var connectionAttempts = ConnectionAttemptGate()
    @Published private(set) var scenarioSwitchTargetID: String?
    @Published private var scenarioSwitchFailureAcknowledgement:
        ScenarioSwitchFailureAcknowledgement?
    private var scenarioSwitchGeneration = 0
    private var scenarioSwitchInFlight: ScenarioSwitchAttempt?
    private var scenarioSwitchCancellationRequested = false
    private var pendingSwitchMode: HostScenarioSwitchMode = .select
    private var networkEpochSwitchCoordinator =
        NetworkEpochSwitchCoordinator()
    private var activeNetworkEpochScenarioSwitchIntent:
        NetworkEpochSwitchCoordinator.Intent?
    private var automaticScenarioSwitchRetryState =
        AutomaticScenarioSwitchRetryState()
    private var automaticScenarioSwitchRetryWorkItem: DispatchWorkItem?
    private var suspendedAutomaticScenarioIDForWake: String?
    private var resumingAutomaticScenarioIDAfterWake: String?
    private let networkEpochIDPrefix =
        "host-" + UUID().uuidString.lowercased()
    private var ssidScenarioSelection = SSIDScenarioSelectionState()
    /// Sampled together with `currentSSID`; it never enters UI, Debug or the
    /// network epoch fingerprint.
    private var currentWiFiLink: WiFiLinkState = .unknown
    private var networkEpochSSIDSelectionReason = "ssid-unavailable"
    private var automaticReconnectPreparation:
        ((AutomaticReconnectPreparation?) -> Void)?
    private var networkEpochPowerGate = SystemSleepNetworkEpochGate()
    private var networkEpochQuietWorkItem: DispatchWorkItem?
    private var initialSSIDAccessCheck = WiFiSSIDInitialAccessCheck()
    private var ssidAccessActivationObserver: NSObjectProtocol?
    private var ssidAccessActivationGeneration = 0
    private lazy var wifiSSIDMonitor: WiFiSSIDMonitor = WiFiSSIDMonitor(
        onSettling: { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleWiFiSSIDSettling()
            }
        },
        onUpdate: { [weak self] ssid, accessState, link, revision in
            Task { @MainActor [weak self] in
                guard let self,
                      self.wifiSSIDMonitor.isCurrentUpdate(revision) else { return }
                self.handleWiFiSSIDUpdate(
                    ssid: ssid,
                    accessState: accessState,
                    link: link
                )
            }
        }
    )



    /// Tailscale 的登录/节点发现属于配置态，不是 LineRow 的视图状态。
    ///
    /// 关闭设置窗口不能丢掉刚读取的状态；浏览器登录轮询也不能因为卡片被收起而停止。
    /// 这里不持久化 auth URL 或节点列表，App 重启后由显式配置操作重新读取；运行中的
    /// Line 是否已连接则始终由 committed ConnectionReport 决定。
    @Published private var tailscaleConfigurationStatuses:
        [String: TailscaleRuntimeStatus] = [:]
    @Published private var tailscaleConfigurationErrors:
        [String: String] = [:]
    @Published private var tailscaleConfigurationBusyLineIDs:
        Set<String> = []
    private var tailscaleConfigurationPollGenerations:
        [String: Int] = [:]

    func tr(_ zh: String, _ en: String) -> String {
        language == .zh ? zh : en
    }

    var isConnected: Bool { engine.isConnected }
    var hasMenuBarError: Bool {
        MenuBarErrorPresentationPolicy.hasError(
            installationFailed: installation.report.state == .failed,
            connectionReportHasError:
                presentedConnectionReport?.error != nil,
            visibleScenarioSwitchFailureID:
                presentedScenarioSwitchFailureProjection?
                    .candidateTransactionID,
            currentScenarioSwitchFailureID:
                currentScenarioSwitchFailureProjection?
                    .candidateTransactionID,
            engineError: engine.lastError,
            acknowledgement: scenarioSwitchFailureAcknowledgement
        )
    }
    var isBusy: Bool {
        engine.isBusy || wakeReconnectPhase != nil
            || scenarioSwitchTargetID != nil
    }
    var automaticReconnectState: AutomaticReconnectRuntimeState {
        engine.automaticReconnectState
    }

    /// Full recovery exhausted its budget and waits for a network change;
    /// the Popover offers an immediate retry with a fresh budget.
    var showsParkedRecoveryNotice: Bool {
        engine.isAutomaticRecoveryParked && !isConnected && !isBusy
    }

    var presentedConnectionReport: ConnectionReport? {
        if let wakeReconnectPhase,
           !wakeReconnectPhase.presentsConnectionReport {
            return nil
        }
        return engine.presentedConnectionReport
    }

    /// The failed candidate is a presentation sidecar to the still-committed
    /// source transaction. It is current only while every transaction and
    /// Scenario identity still agrees with that source.
    private var currentScenarioSwitchFailureProjection:
        HostScenarioSwitchProjection? {
        guard
            let projection = engine.scenarioSwitchProjection,
            !projection.inFlight,
            projection.status == "failed"
                || projection.status == "timed-out",
            isConnected,
            let report = presentedConnectionReport,
            report.state == .committed,
            !report.systemTakeoverRemoved,
            report.transactionID
                == projection.sourceCommittedTransactionID,
            report.transactionID
                == projection.activeCommittedTransactionID,
            report.scenario.id == projection.fromScenarioID
        else {
            return nil
        }
        return projection
    }

    var presentedScenarioSwitchFailureProjection:
        HostScenarioSwitchProjection? {
        guard let projection = currentScenarioSwitchFailureProjection,
              projection.candidateTransactionID
                != scenarioSwitchFailureAcknowledgement?
                    .candidateTransactionID else {
            return nil
        }
        return projection
    }

    func dismissScenarioSwitchFailure(
        candidateTransactionID: String
    ) {
        guard
            let projection = currentScenarioSwitchFailureProjection,
            projection.candidateTransactionID == candidateTransactionID
        else {
            return
        }
        let acknowledgement = ScenarioSwitchFailureAcknowledgement(
            candidateTransactionID: candidateTransactionID,
            messages: [
                engine.lastError,
                projection.message,
                projection.candidateReport.error?.message,
            ]
        )
        scenarioSwitchFailureAcknowledgement = acknowledgement
        if acknowledgement.suppresses(
            candidateTransactionID: candidateTransactionID,
            engineError: engine.lastError
        ) {
            engine.lastError = nil
        }
    }

    var dismissedScenarioSwitchFailureIDForDiagnostics: String? {
        scenarioSwitchFailureAcknowledgement?.candidateTransactionID
    }

    func tailscaleConfigurationStatus(
        for lineID: String
    ) -> TailscaleRuntimeStatus? {
        tailscaleConfigurationStatuses[lineID]
    }

    func tailscaleConfigurationError(
        for lineID: String
    ) -> String? {
        tailscaleConfigurationErrors[lineID]
    }

    func isTailscaleConfigurationBusy(
        for lineID: String
    ) -> Bool {
        tailscaleConfigurationBusyLineIDs.contains(lineID)
    }

    func setTailscaleConfigurationStatus(
        _ status: TailscaleRuntimeStatus,
        for lineID: String
    ) {
        tailscaleConfigurationStatuses[lineID] = status
        tailscaleConfigurationErrors.removeValue(forKey: lineID)
    }

    func setTailscaleConfigurationError(
        _ error: String?,
        for lineID: String
    ) {
        if let error, !error.isEmpty {
            tailscaleConfigurationErrors[lineID] = error
        } else {
            tailscaleConfigurationErrors.removeValue(forKey: lineID)
        }
    }

    func setTailscaleConfigurationBusy(
        _ busy: Bool,
        for lineID: String
    ) {
        if busy {
            tailscaleConfigurationBusyLineIDs.insert(lineID)
        } else {
            tailscaleConfigurationBusyLineIDs.remove(lineID)
        }
    }

    func startTailscaleConfigurationPolling(
        lineID: String,
        attempts: Int = 90
    ) {
        let generation =
            (tailscaleConfigurationPollGenerations[lineID] ?? 0) + 1
        tailscaleConfigurationPollGenerations[lineID] = generation
        scheduleTailscaleConfigurationPoll(
            lineID: lineID,
            generation: generation,
            remaining: attempts
        )
    }

    func cancelTailscaleConfigurationPolling(
        lineID: String
    ) {
        tailscaleConfigurationPollGenerations[lineID] =
            (tailscaleConfigurationPollGenerations[lineID] ?? 0) + 1
        tailscaleConfigurationBusyLineIDs.remove(lineID)
    }

    private func scheduleTailscaleConfigurationPoll(
        lineID: String,
        generation: Int,
        remaining: Int
    ) {
        guard remaining > 0 else {
            setTailscaleConfigurationBusy(false, for: lineID)
            setTailscaleConfigurationError(tr("登录等待已结束；可重新打开浏览器继续登录。",
                "Sign-in timed out. Open the browser again to continue."), for: lineID)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            [weak self] in
            guard let self else { return }
            guard
                self.tailscaleConfigurationPollGenerations[lineID]
                    == generation
            else {
                return
            }
            self.engine.tailscaleStatus(lineID: lineID) {
                [weak self] result in
                guard let self else { return }
                guard
                    self.tailscaleConfigurationPollGenerations[lineID]
                        == generation
                else {
                    return
                }
                switch result {
                case let .success(status):
                    self.setTailscaleConfigurationStatus(
                        status,
                        for: lineID
                    )
                    if status.isRunning {
                        self.setTailscaleConfigurationBusy(
                            false,
                            for: lineID
                        )
                        return
                    }
                    self.scheduleTailscaleConfigurationPoll(
                        lineID: lineID,
                        generation: generation,
                        remaining: remaining - 1
                    )
                case let .failure(error):
                    self.setTailscaleConfigurationBusy(
                        false,
                        for: lineID
                    )
                    self.setTailscaleConfigurationError(
                        error.localizedDescription,
                        for: lineID
                    )
                }
            }
        }
    }

    /// 引擎手里是否攥着一份 profile 快照。攥着的时候改配置才产生「双头真相」，
    /// 未连接时改配置下次 connect 自然生效，不需要提示。
    private var engineHoldsSnapshot: Bool {
        switch engine.status {
        case "connected", "connecting", "reconnecting": return true
        default: return false
        }
    }

    var canConnect: Bool {
        guard profileLibraryLoaded, profilePersistenceError == nil else { return false }
        // 宿主的唤醒恢复态会让 UI 显示忙碌，但它最终仍要进入这里发起连接。
        // 真正阻止新事务的只能是引擎自身的连接/断开状态。
        guard !engine.isBusy else { return false }
        guard installation.isReady else { return false }
        guard let scenario = activeScenario else { return false }
        return connectionBlocker(for: scenario) == nil
    }

    private func connectionBlocker(for scenario: Scenario, in candidate: Profile? = nil) -> ConnectionConfigurationBlocker? {
        ConnectionConfigurationBlocker.evaluate(scenario, in: candidate ?? profile)
    }

    /// 最近一次被配置缺口拦下的场景。缺口本身每次从当前配置重新判定：
    /// 补全配置后提示自然消失，不需要额外清理。
    @Published private var blockedConnectionScenarioID: String?

    var connectionConfigurationBlocker: ConnectionConfigurationBlocker? {
        guard let id = blockedConnectionScenarioID,
              let scenario = profile.scenarios.first(where: { $0.id == id }) else { return nil }
        return connectionBlocker(for: scenario)
    }

    /// 连接入口被配置缺口拦下时必须留下可见原因，不能静默返回。
    private func noteConnectionBlocked(_ blocker: ConnectionConfigurationBlocker) {
        appLog("connection blocked: Scenario \(blocker.scenarioID) configuration is incomplete")
        blockedConnectionScenarioID = blocker.scenarioID
    }

    /// 打开设置并定位到需要补全的对象。
    func revealConnectionBlocker(_ blocker: ConnectionConfigurationBlocker) {
        if let lineID = blocker.lineID {
            if let record = profileLibrary.profiles.first(where: { record in
                record.profile.lines.contains(where: { $0.id == lineID })
            }), record.id != profileLibrary.editingProfileID {
                selectEditingProfile(record.id)
            }
            editorPosition.tab = 0
            editorPosition.expandedLineIDs.insert(lineID)
            editorPosition.revealLine(lineID)
        } else {
            editorPosition.tab = 2
            editorPosition.expandedScenarioID = blocker.scenarioID
        }
    }

    var statusText: String {
        if let scenarioSwitchTargetID,
           let scenario = profile.scenarios.first(where: {
               $0.id == scenarioSwitchTargetID
           }) {
            return tr(
                "正在切换至 \(scenario.name)…",
                "Switching to \(scenario.name)…"
            )
        }
        if let wakeReconnectPhase {
            return tr(
                wakeReconnectPhase.zhStatusText,
                wakeReconnectPhase.enStatusText
            )
        }
        switch engine.status {
        case "connected": return tr("已连接", "Connected")
        case "connecting":
            if let task = engine.presentedConnectionReport?.currentTask {
                return task.name
            }
            return tr("正在连接…", "Connecting…")
        case "disconnecting": return tr("正在断开…", "Disconnecting…")
        case "reconnecting":
            if let task = engine.presentedConnectionReport?.currentTask {
                return task.name
            }
            return tr("正在重连…", "Reconnecting…")
        default:
            if let report = presentedConnectionReport,
               let failure = report.error,
               !failure.message.isEmpty {
                return failure.message
            }
            if let err = engine.lastError { return err }
            return tr("未连接", "Not Connected")
        }
    }

    var activeScenario: Scenario? {
        profile.scenarios.first { $0.id == profile.activeScenarioID }
    }

    var activeSubscriptions: [Subscription] {
        guard let scenario = activeScenario else { return [] }
        var ids = Set(scenario.bindings.compactMap {
            $0.subscriptionID.isEmpty ? nil : $0.subscriptionID
        })
        if !scenario.defaultSubscriptionID.isEmpty {
            ids.insert(scenario.defaultSubscriptionID)
        }
        return profile.subscriptions.filter { ids.contains($0.id) && $0.enabled }
    }

    init(previewLibrary: ProfileLibrary? = nil) {
        if let previewLibrary {
            self.profile = previewLibrary.snapshot()
            self.profileLibrary = previewLibrary
            self.language = .zh
            self.appearance = .light
            self.launchAtLogin = false
            self.autoConnect = false
            self.isLayoutPreview = true
            self.lineLatencies.updateCatalogs([previewLibrary.runtimeRecord])
            return
        }
        // 先用 bootstrap 初始化，loadSaved 后会被覆盖
        self.profile = Profile.bootstrap()

        // 语言：先读已保存，没有则用系统语言
        if let savedLang = xdialDefaults.string(forKey: "xdial.language"),
           let lang = Lang(rawValue: savedLang) {
            self.language = lang
        } else {
            self.language = .system
        }
        self.appearance = AppAppearance.persisted(in: xdialDefaults)
        self.showsMenuBarTraffic = xdialDefaults.object(
            forKey: "xdial.showsMenuBarTraffic"
        ) as? Bool ?? true
        self.launchAtLogin = xdialDefaults.bool(forKey: "xdial.launchAtLogin")
        if let savedAutoConnect = xdialDefaults.object(
            forKey: "xdial.autoConnect"
        ) as? Bool {
            self.autoConnect = savedAutoConnect
        } else {
            self.autoConnect = false // A new independent installation starts without network takeover.
            xdialDefaults.set(
                self.autoConnect,
                forKey: "xdial.autoConnect"
            )
        }

        engine.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &engineSubs)
        localSOCKSShare.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &engineSubs)
        localSOCKSShare.onPreferenceChange = { [weak self] in
            self?.cloudPreferencesDidChange()
        }
        engine.underlayChangeHandler = {
            [weak self] fingerprint, connectivityRestored in
            self?.handleUnderlayChange(
                underlayFingerprint: fingerprint,
                forceNewEpoch: connectivityRestored
            )
        }
        engine.automaticReconnectPreparationHandler = {
            [weak self] fingerprint, completion in
            guard let self else {
                completion(nil)
                return
            }
            self.prepareAutomaticReconnect(
                underlayFingerprint: fingerprint,
                completion: completion
            )
        }
        installation.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &engineSubs)
        installation.$report
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.checkHelper()
                    self.runLaunchAutoConnectIfNeeded()
                }
            }
            .store(in: &engineSubs)
        engine.$status
            .combineLatest(engine.$connectionReport)
            .sink { [weak self] _, _ in
                // @Published 在 willSet 时发送。延后一轮再读取两份属性，避免把
                // “旧 status + 新 report”或“新 status + 旧 report”拼成假事实。
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let status = self.engine.status
                    let report = self.engine.connectionReport
                    let previousCloudStatus = self.lastCloudSyncEngineStatus
                    self.lastCloudSyncEngineStatus = status
                    if !previousCloudStatus.isEmpty,
                       previousCloudStatus != "disconnected",
                       status == "disconnected" {
                        self.cloudSync.scheduleSync(immediate: true, force: true)
                    }
                    if self.initialStatusSynchronized, self.regionSurveyStatus != status {
                        self.regionSurveyStatus = status
                        self.refreshRegionSelection()
                    }
                    if self.initialStatusSynchronized {
                        self.synchronizeConnectionDesiredState(
                            runtimeStatus: status,
                            report: report
                        )
                    }
                    if self.wakeReconnectPhase == .startingConnection,
                       AutomaticConnectionPolicy.holdsConnectionIntent(
                           runtimeStatus: status
                       ) {
                        self.wakeReconnectPhase = nil
                    }
                    if status == "connected", let report {
                        self.markUsedLinesVerified(report: report)
                    }
                    self.synchronizeLineObservations(
                        status: status,
                        report: report
                    )
                    self.synchronizeLineLatencies()
                    let committed = status == "connected"
                        && report?.state == .committed
                        && report?.systemTakeoverRemoved == false
                    self.localSOCKSShare.connectionChanged(
                        transactionID: committed ? report?.transactionID : nil,
                        ingress: committed ? report?.ingress : nil
                    )
                    self.synchronizeAppliedConfiguration(
                        status: status,
                        report: report
                    )
                    self.runLaunchAutoConnectIfNeeded()
                    self.restoreAdoptedRuntimeIfNeeded(
                        runtimeStatus: status
                    )
                    self.driveScenarioSwitchIfPossible()
                }
            }
            .store(in: &engineSubs)
        loadSaved()
        configureCloudSync(noticeAccepted: DataUseNoticeAcceptance.isAccepted(defaults: xdialDefaults, required: true))
        lineLatencies.standaloneRequest = { line, url in try await StandaloneLineLatencyService.probe(line, testURL: url) }
        lineLatencies.permitsNetworkTests = { [weak self] in
            guard let self else { return false }
            if !self.dataUseNoticeAccepted { self.presentDataUseNotice() }
            return self.dataUseNoticeAccepted
        }
        lineLatencies.groupSelectionRequest = { lines, facts in try await StandaloneLineLatencyService.evaluateGroups(lines, facts: facts) }
        lineLatencies.updateCatalogs([profileLibrary.runtimeRecord])
        $profileLibrary.sink { [weak self] library in
            self?.lineLatencies.updateCatalogs([library.runtimeRecord])
        }.store(in: &engineSubs)
        lineLatencies.request = { [weak self] tx, id, groupID, completion in
            guard let self else { completion(.failure(CocoaError(.userCancelled))); return }
            self.engine.lineLatencies(transactionID: tx, probeLineID: id, groupID: groupID, completion: completion)
        }
        lineLatencyTimer = Timer.publish(every: 5, on: .main, in: .common)
            .autoconnect().sink { [weak self] _ in self?.synchronizeLineLatencies() }
        profileRefreshTimer = Timer.publish(every: 60, on: .main, in: .common)
            .autoconnect().sink { [weak self] _ in self?.refreshDueProfiles() }
        updateRelaunchDecision =
            AppUpdateRelaunchIntentStore.loadDecision(
                bundleInfo: Bundle.main.infoDictionary ?? [:],
                activeScenarioID: profile.activeScenarioID
            )
        continuityRelaunchDecision =
            MacConnectionContinuityStore.loadDecision(
                activeScenarioID: profile.activeScenarioID,
                defaults: xdialDefaults
            )
#if XDIAL_STORE
        if updateRelaunchDecision == nil {
            updateRelaunchDecision =
                StoreUpdateRecoveryCoordinator.shared.consumeLaunchRecoveryDecision(
                    activeScenarioID: profile.activeScenarioID,
                    validScenarioIDs: Set(profile.scenarios.map(\.id))
                )
        }
#endif
        // 启动时只读取授权状态。位置授权弹窗必须由安装窗口或设置页中
        // 可见、前台的用户动作触发，不能在菜单栏进程初始化时裸请求。
        wifiSSIDMonitor.start()
        observeScenarioPath()
        configurationChanges.load(
            runtimeConfigurationSignature()
        )
        checkHelper()
        // Fresh installations can edit Profiles before opting into system
        // components. An upgrade must resume even though its outgoing helper
        // was deliberately unregistered before the bundle replacement.
        if dataUseNoticeAccepted, installation.shouldPrepareAtLaunch { installation.start() }
        switch updateRelaunchDecision {
        case .reconnect:
            launchAutoConnectPending = true
        case .stayDisconnected:
            launchAutoConnectPending = false
            AppUpdateRelaunchIntentStore.clear()
            updateRelaunchDecision = nil
            continuityRelaunchDecision = nil
            MacConnectionContinuityStore.clear(defaults: xdialDefaults)
        case nil:
            launchAutoConnectPending = autoConnect || continuityRelaunchDecision != nil
        }
        registerWakeObservers()
        engine.syncStatus { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.initialStatusSynchronized = true
                self.refreshRegionSelection()
                self.synchronizeConnectionDesiredState(
                    runtimeStatus: self.engine.status,
                    report: self.engine.connectionReport
                )
                self.synchronizeAppliedConfiguration(
                    status: self.engine.status,
                    report: self.engine.connectionReport
                )
                self.runLaunchAutoConnectIfNeeded()
            }
        }
        MacIntentHost.register(self)
        #if DEBUG
        Self.current = self
        Self.debugServer.start()
        #endif
    }

    deinit {
        wakeReconnectTask?.cancel()
        let notificationCenter = NSWorkspace.shared.notificationCenter
        if let sleepObserver {
            notificationCenter.removeObserver(sleepObserver)
        }
        if let wakeObserver {
            notificationCenter.removeObserver(wakeObserver)
        }
        if let screenWakeObserver {
            notificationCenter.removeObserver(screenWakeObserver)
        }
        if let sessionActiveObserver {
            notificationCenter.removeObserver(sessionActiveObserver)
        }
    }

    #if DEBUG
    private static let debugServer = DebugServer()
    #endif

    private func synchronizeLineLatencies() {
        // Measurements go online, through the running session or a temporary one.
        guard dataUseNoticeAccepted else { return }
        defer {
            if !engine.isBusy, let scenario = activeScenario {
                lineLatencies.ensureScenarioMeasurements(scenario, profileID: profileLibrary.activeProfileID)
            }
        }
        guard let runtime = ConnectionReportRuntimeFacts.committedLines(status: engine.status, report: engine.connectionReport) else {
            lineLatencies.bind(transactionID: nil)
            return
        }
        if lineLatencies.transactionID != runtime.transactionID {
            // On adoption, never attribute old runtime measurements to unapplied edits.
            guard let report = engine.connectionReport,
                  runtimeConfigurationSignature() == .valid(report.configurationFingerprint) else {
                lineLatencies.bind(transactionID: nil)
                return
            }
            lineLatencies.bind(transactionID: runtime.transactionID,
                               profileID: profileLibrary.activeProfileID,
                               lines: profile.lines.filter { runtime.lineIDs.contains($0.id) })
        }
        lineLatencies.refresh()
    }

    private let lineObservationQueue = LineObservationQueue()
    private var lineObservationTransactionID: String?
    private var lineObservationWorkerID: UUID?

    /// 出口观察跟随已提交的事务，串行使用 Provider 的单个探测租约。
    /// 重试由连接生命周期驱动，Popover 的展开和地址族选择不产生网络请求。
    private func synchronizeLineObservations(
        status: String,
        report: ConnectionReport?
    ) {
        guard let runtime = ConnectionReportRuntimeFacts.committedLines(
            status: status, report: report
        ), let report else {
            clearLineObservations()
            return
        }
        // Exit address lookups go online; an adopted session waits for the data use notice.
        guard dataUseNoticeAccepted,
              lineObservationTransactionID != runtime.transactionID else { return }
        lineObservationTransactionID = runtime.transactionID
        startLineObservationWorker(report: report)
    }

    func retryLineAddress(
        lineID: String,
        transactionID: String,
        family: LineAddressFamily
    ) {
        guard isCurrentObservationTransaction(transactionID),
              NetworkInfo.shared.retry(lineID: lineID, transactionID: transactionID, family: family),
              let report = engine.connectionReport else { return }
        if lineObservationWorkerID == nil {
            startLineObservationWorker(report: report)
        }
    }

    private func startLineObservationWorker(report: ConnectionReport) {
        guard let runtime = ConnectionReportRuntimeFacts.committedLines(
            status: engine.status, report: report
        ) else { return }
        let workerID = UUID()
        lineObservationWorkerID = workerID
        let capabilities = Dictionary(uniqueKeysWithValues: report.tasks.compactMap { task in
            guard task.kind == "line", let capability =
                LineConnectionSummaryProjection.addressFamilyCapability(taskID: task.id, report: report)
            else { return nil as (String, LineAddressFamilyCapability)? }
            return (task.resourceID, capability)
        })
        lineObservationQueue.replace { [weak self] in
            defer {
                if self?.lineObservationWorkerID == workerID {
                    self?.lineObservationWorkerID = nil
                }
            }
            while !Task.isCancelled {
                guard let self, self.isCurrentObservationTransaction(runtime.transactionID) else { return }
                let pending = NetworkInfo.shared.begin(
                    transactionID: runtime.transactionID,
                    lineIDs: runtime.lineIDs,
                    capabilities: capabilities
                )
                for request in pending {
                    guard !Task.isCancelled,
                          self.isCurrentObservationTransaction(runtime.transactionID) else { return }
                    let result: Result<String, Error> = await withCheckedContinuation { continuation in
                        self.engine.probeLineOutboundAddress(
                            transactionID: runtime.transactionID,
                            lineID: request.lineID,
                            addressFamily: request.family
                        ) { continuation.resume(returning: $0) }
                    }
                    guard !Task.isCancelled,
                          self.isCurrentObservationTransaction(runtime.transactionID) else { return }
                    switch result {
                    case let .success(address):
                        NetworkInfo.shared.recordAddress(
                            address, lineID: request.lineID,
                            transactionID: runtime.transactionID, family: request.family
                        )
                    case let .failure(error):
                        NetworkInfo.shared.recordFailure(
                            code: (error as? ProviderDiagnosticsHostError)?.code ?? "provider-line-probe-failed",
                            lineID: request.lineID, transactionID: runtime.transactionID,
                            family: request.family
                        )
                    }
                }
                guard let retryDate = NetworkInfo.shared.nextRetryDate else { return }
                // 短等待只检查本地队列；手动点击可及时入队，不取消占用租约的请求。
                let delay = min(0.25, max(0, retryDate.timeIntervalSinceNow))
                do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                catch { return }
            }
        }
    }

    private func clearLineObservations() {
        lineObservationQueue.cancel()
        lineObservationTransactionID = nil
        lineObservationWorkerID = nil
        NetworkInfo.shared.clear()
    }

    private func isCurrentObservationTransaction(
        _ transactionID: String
    ) -> Bool {
        guard
            let report = engine.connectionReport,
            report.transactionID == transactionID,
            ConnectionReportRuntimeFacts.committedLines(
                status: engine.status,
                report: report
            )?.transactionID == transactionID
        else {
            return false
        }
        return true
    }

    private func updateLaunchAtLogin() {
        if #available(macOS 13.0, *) {
            do {
                if launchAtLogin {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                engine.lastError = tr("设置开机启动失败: \(error.localizedDescription)",
                                      "Failed to update login item: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Automatic connection and wake recovery

    var desiredConnectionStateForDiagnostics: String {
        switch connectionDesired.value {
        case .unresolved:
            return "unresolved"
        case .disconnected(explicit: true):
            return "disconnected_explicit"
        case .disconnected(explicit: false):
            return "disconnected"
        case .connected:
            return "connected"
        }
    }

    var desiredConnectionScenarioIDForDiagnostics: String {
        connectionDesired.scenarioID ?? ""
    }

    var desiredConnectionOwnershipForDiagnostics: String {
        connectionDesired.runtimeOwnership?.rawValue ?? ""
    }

    var hasPendingScenarioSwitch: Bool {
        scenarioSwitchInFlight != nil || scenarioSwitchTargetID != nil
    }

    var scenarioSwitchInFlightForDiagnostics: Bool {
        scenarioSwitchInFlight != nil
    }

    var scenarioSwitchSourceTransactionIDForDiagnostics: String {
        scenarioSwitchInFlight?.sourceTransactionID ?? ""
    }

    private func synchronizeConnectionDesiredState(
        runtimeStatus: String,
        report: ConnectionReport?
    ) {
        if AutomaticConnectionPolicy.holdsConnectionIntent(
            runtimeStatus: runtimeStatus
        ) {
            let scenarioID = report?.scenario.id ?? activeScenario?.id ?? ""
            if !scenarioID.isEmpty {
                connectionDesired.observeExistingConnection(scenarioID: scenarioID)
            }
            return
        }

        if runtimeStatus == "disconnected", !launchAutoConnectPending {
            connectionDesired.settleInitialDisconnection()
        }
    }

    private func runLaunchAutoConnectIfNeeded() {
        guard initialStatusSynchronized,
              !networkEpochPowerGate.defersNetworkWork else { return }
        synchronizeConnectionDesiredState(
            runtimeStatus: engine.status,
            report: engine.connectionReport
        )
        // The pending launch connection waits for the data use notice instead of being dropped.
        guard dataUseNoticeAccepted else { return }
        let hasRelaunchRecovery =
            updateRelaunchDecision != nil || continuityRelaunchDecision != nil
        guard launchAutoConnectPending, !surveyingRegion || hasRelaunchRecovery else { return }

        if AutomaticConnectionPolicy.holdsConnectionIntent(
            runtimeStatus: engine.status
        ) {
            // 冷启动时系统里已经有一笔有效事务，不能再创建第二笔；但这份
            // 自动连接请求也不能在这里被消费。安装事务可能紧接着替换
            // System Extension，使旧 Provider 会话掉线。请求要一直保留到
            // 真正发起新连接，或用户明确断开。
            if installation.isReady {
                if case let .reconnect(scenarioID) = updateRelaunchDecision,
                   engine.connectionReport?.scenario.id == scenarioID {
                    AppUpdateRelaunchIntentStore.clear()
                    updateRelaunchDecision = nil
                    continuityRelaunchDecision = nil
                    launchAutoConnectPending = false
                } else if updateRelaunchDecision == nil,
                          continuityRelaunchDecision != nil {
                    continuityRelaunchDecision = nil
                    launchAutoConnectPending = false
                }
            }
            return
        }
        guard installation.isReady else { return }
        guard engine.status == "disconnected" else { return }
        guard canConnect else {
            if let activeScenario, let blocker = connectionBlocker(for: activeScenario) {
                noteConnectionBlocked(blocker)
            }
            launchAutoConnectPending = false
            AppUpdateRelaunchIntentStore.clear()
            updateRelaunchDecision = nil
            continuityRelaunchDecision = nil
            connectionDesired.settleInitialDisconnection()
            appLog(
                "launch auto-connect skipped: active Scenario is not ready"
            )
            return
        }
        guard AutomaticConnectionPolicy.shouldConnectOnLaunch(
            enabled: autoConnect || hasRelaunchRecovery,
            initialStatusSynchronized: initialStatusSynchronized,
            installationReady: installation.isReady,
            runtimeStatus: engine.status,
            canConnect: canConnect
        ) else {
            launchAutoConnectPending = false
            AppUpdateRelaunchIntentStore.clear()
            updateRelaunchDecision = nil
            continuityRelaunchDecision = nil
            connectionDesired.settleInitialDisconnection()
            return
        }

        launchAutoConnectPending = false
        let expectedScenarioID: String?
        if case let .reconnect(scenarioID) = updateRelaunchDecision {
            expectedScenarioID = scenarioID
        } else if let continuity = continuityRelaunchDecision {
            expectedScenarioID = continuity.expectedScenarioID
        } else {
            expectedScenarioID = nil
        }
        AppUpdateRelaunchIntentStore.clear()
        updateRelaunchDecision = nil
        continuityRelaunchDecision = nil
        appLog("launch auto-connect started")
        connectAutomatically(expectedScenarioID: expectedScenarioID)
    }

    private func registerWakeObservers() {
        let notificationCenter = NSWorkspace.shared.notificationCenter
        sleepObserver = notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                MenuBarRecoveryController.shared.setSessionAvailable(false)
                self?.handleSystemWillSleep()
            }
        }
        wakeObserver = notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                MenuBarRecoveryController.shared.setSessionAvailable(true)
                self?.handleWakeSignal(trigger: "workspace_did_wake")
            }
        }
        screenWakeObserver = notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWakeSignal(trigger: "screens_did_wake")
            }
        }
        sessionActiveObserver = notificationCenter.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWakeSignal(trigger: "session_did_become_active")
            }
        }
    }

    private func handleSystemWillSleep() {
        // Any quiet-window sample that started before clamshell sleep is no
        // longer adjacent to a stable physical network. Drop it and let the
        // first full wake capture the one authoritative post-wake Underlay.
        networkEpochPowerGate.noteSystemWillSleep()
        suspendAutomaticScenarioSwitchForSleep()
        cancelNetworkEpochQuietWindow(
            preserveSuspendedAutomaticIntent: true
        )
        cancelWakeReconnectTask()
        appLog(
            "sleep signal workspace_will_sleep: deferring network epochs"
        )
        engine.systemWillSleep()
    }

    private func handleWakeSignal(trigger: String) {
        if trigger == "workspace_did_wake" {
            networkEpochPowerGate.noteSystemDidWake()
            scheduleNetworkNotice()
            cloudSync.scheduleSync()
        }
        wakeStatusSyncGeneration += 1
        let generation = wakeStatusSyncGeneration
        appLog("wake signal \(trigger): synchronizing runtime status")
        engine.systemDidWake(
            isSystemWake: trigger == "workspace_did_wake"
        ) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      generation == self.wakeStatusSyncGeneration else {
                    return
                }
                self.synchronizeConnectionDesiredState(
                    runtimeStatus: self.engine.status,
                    report: self.engine.connectionReport
                )
                let resumedAutomaticScenario = trigger
                    == "workspace_did_wake"
                    && self.resumeAutomaticScenarioSwitchAfterWake()
                if !resumedAutomaticScenario,
                   self.resumingAutomaticScenarioIDAfterWake == nil {
                    self.reconcileDesiredConnection(trigger: trigger)
                }
            }
        }
    }

    private func restoreAdoptedRuntimeIfNeeded(
        runtimeStatus: String
    ) {
        guard initialStatusSynchronized,
              installation.isReady,
              runtimeStatus == "disconnected",
              connectionDesired.beginRestoringAdoptedRuntime()
        else {
            return
        }
        appLog(
            "adopted runtime disconnected: current host claimed recovery"
        )
        reconcileDesiredConnection(trigger: "adopted_runtime_lost")
    }

    private func reconcileDesiredConnection(trigger: String) {
        // Preserve the desired connection while asleep, but never let a Dark
        // Wake status/SSID/path callback start or stop a full transaction.
        // The full wake synchronizes system state and resumes this reconcile.
        guard !networkEpochPowerGate.defersNetworkWork else { return }
        guard connectionDesired.wantsConnection else {
            let action = DesiredConnectionReconcilePolicy.decide(
                desired: connectionDesired,
                activeScenarioID: activeScenario?.id ?? "",
                runtimeStatus: engine.status,
                canConnect: canConnect,
                networkWaitCompleted: false
            )
            if action == .stopRuntime {
                cancelWakeReconnectTask()
                engine.stop(userInitiated: true)
            }
            runLaunchAutoConnectIfNeeded()
            return
        }
        if wakeReconnectTask != nil
            || wakeReconnectPhase == .startingConnection {
            appLog("wake signal \(trigger): reconcile already in progress")
            return
        }
        if engine.isAutomaticRecoveryParked,
           engine.parkedRecoveryScenarioID == connectionDesired.scenarioID {
            // Parked recovery owns the disconnected runtime. A wake keeps its
            // one attempt there (upgraded to a full budget only if the
            // settled network changed) instead of starting a manual-style
            // connection that would immediately "exhaust" again.
            if engine.resumeParkedRecoveryAfterWake() {
                appLog("wake signal \(trigger): parked recovery attempt")
            }
            return
        }

        let action = DesiredConnectionReconcilePolicy.decide(
            desired: connectionDesired,
            activeScenarioID: activeScenario?.id ?? "",
            runtimeStatus: engine.status,
            canConnect: canConnect,
            networkWaitCompleted: false
        )
        switch action {
        case .none:
            cancelWakeReconnectTask()
        case .waitForRuntime, .waitForNetwork:
            scheduleDesiredConnectionReconcile(trigger: trigger)
        case .stopRuntime:
            cancelWakeReconnectTask()
            engine.stop(userInitiated: true)
        case let .scenarioChanged(expectedScenarioID, activeScenarioID):
            failDesiredConnectionReconcile(
                message: tr(
                    "无法恢复连接：当前场景已变化，请手动连接",
                    "Could not restore the connection because the active Scenario changed"
                ),
                log: "connection restore blocked: desired Scenario \(expectedScenarioID), active Scenario \(activeScenarioID)"
            )
        case .configurationUnavailable:
            failDesiredConnectionReconcile(
                message: tr(
                    "无法自动恢复连接，请检查当前场景配置",
                    "Could not restore the connection; check the active Scenario configuration"
                ),
                log: "connection restore blocked: active Scenario is not ready"
            )
        case .startAutomatically:
            // networkWaitCompleted 为 false 时不会直接进入 start。
            scheduleDesiredConnectionReconcile(trigger: trigger)
        }
    }

    private func scheduleDesiredConnectionReconcile(trigger: String) {
        wakeReconnectGeneration += 1
        let generation = wakeReconnectGeneration
        wakeReconnectTask?.cancel()
        wakeReconnectPhase = engine.status == "disconnected"
            ? .waitingForNetwork
            : .finishingDisconnect
        appLog(
            "connection reconcile trigger \(trigger)"
        )
        wakeReconnectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if generation == self.wakeReconnectGeneration {
                    self.wakeReconnectTask = nil
                }
            }
            let disconnected = await self.waitForEngineToDisconnect(
                generation: generation,
                timeout: 12
            )
            guard
                disconnected,
                generation == self.wakeReconnectGeneration,
                !Task.isCancelled
            else {
                if generation == self.wakeReconnectGeneration,
                   !Task.isCancelled {
                    self.wakeReconnectPhase = nil
                    self.engine.lastError = self.tr(
                        "唤醒后无法完成断开，请手动重连",
                        "Could not finish disconnecting after wake; reconnect manually"
                    )
                }
                return
            }

            self.wakeReconnectPhase = .waitingForNetwork
            let networkReady = await NetworkAvailabilityWaiter.wait(
                timeout: 8
            )
            guard generation == self.wakeReconnectGeneration,
                  !Task.isCancelled else {
                return
            }
            if !networkReady {
                // 与 CorpVPN 一致：等待有上限；超时后仍进入正常连接事务，
                // 由 Underlay 捕获与结构化报告 fail-closed，而不是无限挂起。
                appLog(
                    "wake reconnect network wait timed out; "
                        + "starting bounded connection transaction"
                )
            }
            let action = DesiredConnectionReconcilePolicy.decide(
                desired: self.connectionDesired,
                activeScenarioID: self.activeScenario?.id ?? "",
                runtimeStatus: self.engine.status,
                canConnect: self.canConnect,
                networkWaitCompleted: true
            )
            switch action {
            case let .startAutomatically(scenarioID):
                appLog("wake reconnect started for Scenario \(scenarioID)")
                self.wakeReconnectPhase = .startingConnection
                if !self.connectAutomatically(expectedScenarioID: scenarioID) {
                    self.wakeReconnectPhase = nil
                }
            case .none:
                self.wakeReconnectPhase = nil
            case let .scenarioChanged(expectedScenarioID, activeScenarioID):
                self.failDesiredConnectionReconcile(
                    message: self.tr(
                        "无法恢复连接：当前场景已变化，请手动连接",
                        "Could not restore the connection because the active Scenario changed"
                    ),
                    log: "connection restore blocked: desired Scenario \(expectedScenarioID), active Scenario \(activeScenarioID)"
                )
            case .configurationUnavailable:
                self.failDesiredConnectionReconcile(
                    message: self.tr(
                        "无法自动恢复连接，请检查当前场景配置",
                        "Could not restore the connection; check the active Scenario configuration"
                    ),
                    log: "connection restore blocked: active Scenario is not ready"
                )
            case .stopRuntime:
                self.wakeReconnectPhase = nil
                self.engine.stop(userInitiated: true)
            case .waitForRuntime, .waitForNetwork:
                self.wakeReconnectPhase = nil
            }
        }
    }

    private func failDesiredConnectionReconcile(
        message: String,
        log: String
    ) {
        cancelWakeReconnectTask()
        engine.lastError = message
        appLog(log)
    }

    private func waitForEngineToDisconnect(
        generation: Int,
        timeout: TimeInterval
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if engine.status == "disconnected" { return true }
            if generation != wakeReconnectGeneration { return false }
            if Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return engine.status == "disconnected"
    }

    private func cancelWakeReconnectTask() {
        wakeReconnectGeneration += 1
        wakeReconnectTask?.cancel()
        wakeReconnectTask = nil
        wakeReconnectPhase = nil
    }

    func uninstall(deleteData: Bool, completion: @escaping (Bool, String?) -> Void) {
        do {
            if deleteData { try ConfigurationDataDeletion.validateExclusiveAccess() }
        } catch {
            completion(false, error.localizedDescription)
            return
        }
        connectionDesired.userRequestedDisconnection()
        connectionAttempts.cancel()
        launchAutoConnectPending = false
        cancelWakeReconnectTask()
        if launchAtLogin { launchAtLogin = false }
        ApplicationUninstaller.run(
            deleteData: deleteData
        ) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                self.helperInstalled = false
                completion(true, nil)
            case let .failure(error):
                completion(false, error.localizedDescription)
            }
        }
    }

    private var lastVerifiedTransactionID = ""

    private func markUsedLinesVerified(report: ConnectionReport) {
        guard
            let runtime = ConnectionReportRuntimeFacts.committedLines(
                status: engine.status,
                report: report
            ),
            engine.connectionReport?.transactionID ==
                runtime.transactionID
        else {
            return
        }
        if lastVerifiedTransactionID == runtime.transactionID {
            return
        }
        lastVerifiedTransactionID = runtime.transactionID
        let usedIDs = Set(runtime.lineIDs)

        var changed = false
        for i in profile.lines.indices where usedIDs.contains(profile.lines[i].id) {
            if !profile.lines[i].verified {
                profile.lines[i].verified = true
                changed = true
            }
        }
        // verified 只是"这条线路通过过"的展示标记，不进数据面，
        // 不能因为它把刚连上的会话标成"配置已修改"
        if changed { save(markDirty: false) }
    }

    // MARK: - Connect

    func presentDataUseNotice() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .xdialOpenDataUseNotice, object: nil)
        }
    }

    /// Resumes what launch held back: system component preparation, the automatic
    /// scenario check, line measurements and the launch connection.
    func acceptDataUseNotice() {
        DataUseNoticeAcceptance.accept(defaults: xdialDefaults)
        cloudSync.acceptNotice()
        guard !dataUseNoticeAccepted else { return }
        dataUseNoticeAccepted = true
        if installation.shouldPrepareAtLaunch { installation.start() }
        refreshRegionSelection()
        synchronizeLineLatencies()
        synchronizeLineObservations(status: engine.status, report: engine.connectionReport)
        refreshDueProfiles()
        runLaunchAutoConnectIfNeeded()
        driveScenarioSwitchIfPossible()
        if connectionAwaitsDataUseNotice {
            connectionAwaitsDataUseNotice = false
            if connectionDesired.wantsConnection, engine.status == "disconnected" { beginConnection() }
        }
    }

    /// The notice was closed without confirming: the blocked connection is not resumed later.
    func postponeDataUseNotice() {
        guard !dataUseNoticeAccepted else { return }
        connectionAwaitsDataUseNotice = false
    }

    func connect(onStartupFinished: ((Bool) -> Void)? = nil) {
        guard let activeScenario else {
            onStartupFinished?(false)
            return
        }
        connectionDesired.userRequestedConnection(scenarioID: activeScenario.id)
        // An explicit retry is a new user intent even when the desired-state
        // value is equal to the previous failed attempt.
        MacConnectionContinuityStore.recordConnected(
            scenarioID: activeScenario.id,
            defaults: xdialDefaults
        )
        StoreUpdateRecoveryCoordinator.shared.noteConnectionWanted(
            scenarioID: activeScenario.id
        )
        cancelWakeReconnectTask()
        beginConnection(onStartupFinished: onStartupFinished)
    }

    @discardableResult
    private func connectAutomatically(
        expectedScenarioID: String? = nil
    ) -> Bool {
        guard let activeScenario else { return false }
        if let expectedScenarioID, expectedScenarioID != activeScenario.id {
            appLog(
                "automatic connection ignored: desired Scenario "
                    + "\(expectedScenarioID), active Scenario \(activeScenario.id)"
            )
            return false
        }
        guard connectionDesired.automaticConnectionRequested(
            scenarioID: activeScenario.id
        ) else {
            appLog("automatic connection ignored after explicit disconnect")
            return false
        }
        beginConnection(automaticRetryTrigger: .automaticConnection)
        return true
    }

    private func beginConnection(
        automaticRetryTrigger: AutomaticReconnectTrigger? = nil,
        onStartupFinished: ((Bool) -> Void)? = nil
    ) {
        var startupDeferred = false
        var engineStarted = false
        defer {
            if !startupDeferred { onStartupFinished?(engineStarted) }
        }
        guard dataUseNoticeAccepted else {
            // A connection the user asked for continues once the notice is confirmed.
            if automaticRetryTrigger == nil { connectionAwaitsDataUseNotice = true }
            presentDataUseNotice()
            return
        }
        guard installation.isReady else {
            installation.start()
            installation.present()
            return
        }
        if let activeScenario, let blocker = connectionBlocker(for: activeScenario) {
            noteConnectionBlocked(blocker)
            return
        }
        guard canConnect else { return }
        // An app-side source download opens sockets the takeover would capture
        // and route by Scenario. Connecting wins: stop it, wait until it has
        // exited, then begin with whatever the user still wants.
        if ProfileSourceLineFetcher.hasApplicationSession {
            startupDeferred = true
            Task { [weak self] in
                await ProfileSourceLineFetcher.cancelApplicationSessions()
                guard let self, self.connectionDesired.wantsConnection else {
                    onStartupFinished?(false)
                    return
                }
                self.beginConnection(
                    automaticRetryTrigger: automaticRetryTrigger,
                    onStartupFinished: onStartupFinished
                )
            }
            return
        }
        blockedConnectionScenarioID = nil
        _ = connectionAttempts.begin()
        clearLineObservations()
        // 这次 save 本身就是在下发前落盘，不该把自己标成"未下发"
        save(markDirty: false)
        let profileJSON = buildProfileJSON()
        configurationChanges.markApplied(
            runtimeConfigurationSignature(profileJSON: profileJSON)
        )
        configDirtyFlag = false
        let tailscaleLineIDs = profile.lines
            .filter { $0.type == "tailscale" }
            .map(\.id)
        for lineID in tailscaleLineIDs {
            cancelTailscaleConfigurationPolling(lineID: lineID)
        }
        // GoEngine serializes account operations and releases the setup owner
        // once for the whole connection, including leases from an earlier UI.
        engine.start(profileJSON: profileJSON, automaticRetryTrigger: automaticRetryTrigger)
        engineStarted = true
    }

    func retryAutomaticReconnectNow() {
        guard engine.retryAutomaticReconnectNow() else { return }
        objectWillChange.send()
    }

    func disconnect() {
        cancelNetworkEpochQuietWindow()
        // 用户明确断开必须压过尚未消费的冷启动自动连接意图。
        connectionDesired.userRequestedDisconnection()
        continuityRelaunchDecision = nil
        launchAutoConnectPending = false
        blockedConnectionScenarioID = nil
        connectionAttempts.cancel()
        cancelWakeReconnectTask()
        cancelScenarioSwitch()
        clearLineObservations()
        // 引擎不再攥着旧快照，残留提示没有意义
        configDirtyFlag = false
        configurationChanges.clear()
        engine.stop(userInitiated: true)
    }

    /// 一键重连：把当前配置重新下发给引擎。
    func reconnect() {
        if !dataUseNoticeAccepted { presentDataUseNotice() }
        ssidScenarioSelection.noteManualSelection()
        guard let activeScenario else { return }
        // 改变连接方式会改变系统接管，不能用保留旧连接的 Switch 完成。
        if localSOCKSShare.ingressRequiresReconnect {
            connect()
            return
        }
        cancelNetworkEpochQuietWindow()
        _ = enqueueScenarioSwitch(
            to: activeScenario.id,
            mode: .reapply
        )
    }

    /// Changing the home selection while idle must never start the engine.
    func selectHomeScenario(_ id: String) {
        guard profileLibraryLoaded, profilePersistenceError == nil,
              profile.scenarios.contains(where: { $0.id == id }),
              engine.status != "disconnecting" else { return }
        if isBusy || isConnected {
            connectScenario(id)
        } else {
            ssidScenarioSelection.noteManualSelection()
            // Cancel parked recovery, but an ordinary idle selection has no
            // connection lifecycle to stop.
            if connectionDesired.wantsConnection || engine.isAutomaticRecoveryParked {
                disconnect()
            }
            launchAutoConnectPending = false
            _ = persistActiveScenario(id)
        }
    }

    @discardableResult
    func connectScenario(_ id: String, profileID: String? = nil) -> Bool {
        if !dataUseNoticeAccepted { presentDataUseNotice() }
        ssidScenarioSelection.noteManualSelection()
        cancelNetworkEpochQuietWindow()
        return enqueueScenarioSwitch(
            to: id,
            profileID: profileID
        )
    }

    /// 切换场景是一个保持“仍需连接”意图的一等操作。已提交会话通过
    /// Provider 的 staged Switch 保留旧事务，绝不先 `stopVPNTunnel`；新点击只
    /// 覆盖待切目标，控制面始终 single-flight。
    @discardableResult
    func switchScenario(to id: String) -> Bool {
        if !dataUseNoticeAccepted { presentDataUseNotice() }
        ssidScenarioSelection.noteManualSelection()
        // 手动选择在当前稳定网络上拥有优先级；若 quiet window 中还有
        // 旧 SSID/Underlay 样本，本次 Switch 自己会重新捕获最终 Underlay。
        cancelNetworkEpochQuietWindow()
        // D39 keeps an explicit Disconnect authoritative. The same public
        // selection entrypoint still persists the Scenario, but it must not
        // turn that selection into a new connection intent until the user
        // explicitly connects again.
        if case .disconnected(explicit: true) = connectionDesired.value {
            return persistActiveScenario(id)
        }
        return enqueueScenarioSwitch(
            to: id
        )
    }

    @discardableResult
    private func enqueueScenarioSwitch(
        to id: String,
        mode: HostScenarioSwitchMode = .select,
        automaticIntent: NetworkEpochSwitchCoordinator.Intent? = nil,
        profileID: String? = nil
    ) -> Bool {
        guard profileLibraryLoaded, profilePersistenceError == nil else { return false }
        let targetProfileID = ProfileLibrary.configurationID
        let targetProfile = profileLibrary.snapshot()
        guard let scenario = targetProfile.scenarios.first(where: { $0.id == id }) else {
            return false
        }
        if let blocker = connectionBlocker(for: scenario, in: targetProfile) {
            noteConnectionBlocked(blocker)
            return false
        }
        blockedConnectionScenarioID = nil

        if let inFlight = scenarioSwitchInFlight,
           inFlight.targetScenarioID == id,
           inFlight.targetProfileID == targetProfileID,
           !scenarioSwitchCancellationRequested,
           mode == .select {
            return true
        }
        if scenarioSwitchInFlight == nil,
           scenarioSwitchTargetID == id,
           scenarioSwitchTargetProfileID == targetProfileID,
           mode == .select {
            return true
        }

        connectionDesired.userRequestedConnection(scenarioID: id)
        launchAutoConnectPending = false
        connectionAttempts.cancel()
        cancelWakeReconnectTask()
        scenarioSwitchGeneration += 1
        if let automaticIntent {
            automaticScenarioSwitchRetryWorkItem?.cancel()
            automaticScenarioSwitchRetryWorkItem = nil
            activeNetworkEpochScenarioSwitchIntent = automaticIntent
            automaticScenarioSwitchRetryState.begin(
                .init(
                    epoch: automaticIntent.epoch,
                    scenarioGeneration: scenarioSwitchGeneration,
                    targetScenarioID: id
                )
            )
        } else {
            invalidateAutomaticScenarioSwitchRetry()
        }
        scenarioSwitchTargetID = id
        scenarioSwitchTargetProfileID = targetProfileID
        pendingSwitchMode = pendingSwitchMode.including(mode)

        if let inFlight = scenarioSwitchInFlight,
           (inFlight.targetScenarioID != id
                || inFlight.targetProfileID != targetProfileID
                || mode != .select),
           !scenarioSwitchCancellationRequested {
            scenarioSwitchCancellationRequested = true
            engine.cancelScenarioSwitch(reason: .superseded)
        }
        driveScenarioSwitchIfPossible()
        return true
    }

    private func driveScenarioSwitchIfPossible() {
        guard scenarioSwitchInFlight == nil,
              let targetScenarioID = scenarioSwitchTargetID,
              connectionDesired.scenarioID == targetScenarioID,
              !automaticScenarioSwitchRetryState.hasPendingRetry else {
            return
        }

        let targetProfileID = scenarioSwitchTargetProfileID ?? profileLibrary.activeProfileID
        let targetRecord = profileLibrary.runtimeRecord
        if engine.status == "disconnected" {
            let generation = scenarioSwitchGeneration
            profileLibrary.activeProfileID = targetProfileID
            profile = targetRecord.profile
            guard persistActiveScenario(targetScenarioID) else {
                scenarioSwitchTargetID = nil
                scenarioSwitchTargetProfileID = nil
                pendingSwitchMode = .select
                return
            }
            if scenarioSwitchGeneration == generation {
                scenarioSwitchTargetID = nil
                scenarioSwitchTargetProfileID = nil
                pendingSwitchMode = .select
            }
            connect()
            return
        }

        // A staged switch prepares a new candidate and goes online. Before the data use
        // notice is confirmed it stays queued; the running session is left as it is.
        guard dataUseNoticeAccepted else { return }

        guard
            engine.status == "connected",
            let sourceReport = engine.connectionReport,
            sourceReport.state == .committed,
            !sourceReport.systemTakeoverRemoved
        else {
            // Connecting/reconnecting/disconnecting is already a single
            // system transaction. Keep only the latest target and resume when
            // the structured runtime reaches a settled state.
            return
        }

        let generation = scenarioSwitchGeneration
        let mode = pendingSwitchMode
        let profileJSON = buildProfileJSON(
            activeScenarioID: targetScenarioID,
            sourceProfile: targetRecord.profile,
            profileID: targetProfileID
        )
        let automaticIntent = activeNetworkEpochScenarioSwitchIntent.flatMap {
            intent -> NetworkEpochSwitchCoordinator.Intent? in
            guard let identity = automaticScenarioSwitchRetryState.identity,
                  identity.epoch == intent.epoch,
                  identity.scenarioGeneration == generation,
                  identity.targetScenarioID == targetScenarioID else {
                return nil
            }
            return intent
        }
        scenarioSwitchInFlight = ScenarioSwitchAttempt(
            targetProfileID: targetProfileID,
            sourceProfileID: profileLibrary.activeProfileID,
            generation: generation,
            targetScenarioID: targetScenarioID,
            sourceTransactionID: sourceReport.transactionID,
            sourceScenarioID: sourceReport.scenario.id,
            automaticIntent: automaticIntent
        )
        pendingSwitchMode = .select
        scenarioSwitchCancellationRequested = false
        engine.switchScenario(
            profileJSON: profileJSON,
            mode: mode,
            networkEpochID: automaticIntent.map {
                networkEpochID(for: $0)
            },
            expectedUnderlayFingerprint: automaticIntent.map {
                $0.underlayFingerprint
            }
        ) {
            [weak self] result in
            guard let self else { return }
            self.finishScenarioSwitch(
                generation: generation,
                targetScenarioID: targetScenarioID,
                result: result
            )
        }
    }

    private func finishScenarioSwitch(
        generation: Int,
        targetScenarioID: String,
        result: Result<ConnectionReport, Error>
    ) {
        guard
            let inFlight = scenarioSwitchInFlight,
            inFlight.generation == generation,
            inFlight.targetScenarioID == targetScenarioID
        else {
            return
        }
        if engine.automaticReconnectState.inProgress {
            // The Provider that owned this candidate is gone. A late failure
            // must not restore its source over the pending recovery target.
            scenarioSwitchInFlight = nil
            scenarioSwitchCancellationRequested = false
            if let automaticIntent = inFlight.automaticIntent {
                finishAutomaticScenarioSwitchIntent(
                    automaticIntent,
                    outcome: .invalidated
                )
            }
            return
        }
        let cancellationWasRequested =
            scenarioSwitchCancellationRequested
        let cancellationNeedsSourceRestore =
            cancellationWasRequested
            && scenarioSwitchTargetID == nil
            && (targetScenarioID != inFlight.sourceScenarioID || inFlight.targetProfileID != inFlight.sourceProfileID)
        scenarioSwitchInFlight = nil
        scenarioSwitchCancellationRequested = false

        switch result {
        case let .success(report):
            if
                report.scenario.id == targetScenarioID,
                !report.configurationFingerprint.isEmpty,
                report.state == .committed,
                !report.systemTakeoverRemoved
            {
                let targetRecord = profileLibrary.runtimeRecord
                profileLibrary.activeProfileID = inFlight.targetProfileID
                var updated = targetRecord.profile
                updated.activeScenarioID = targetScenarioID
                profile = updated
                if inFlight.sourceScenarioID != targetScenarioID {
                    ConnectionNotice.scenario.post(scenarioName: activeScenario?.name ?? "")
                }
                save(markDirty: false)
                configurationChanges.adoptApplied(
                    .valid(report.configurationFingerprint)
                )
                configDirtyFlag = configurationChanges.isDirty
                if let automaticIntent = inFlight.automaticIntent {
                    if inFlight.sourceScenarioID != targetScenarioID {
                        scenarioSwitchGuard.note(from: inFlight.sourceScenarioID, to: targetScenarioID, network: currentScenarioNetwork)
                    }
                    finishAutomaticScenarioSwitchIntent(
                        automaticIntent,
                        outcome: .succeeded
                    )
                }
                // save() 已按新 report 对齐观察；此处不能清空刚排入的探测。
                if cancellationNeedsSourceRestore {
                    // Cancellation can race the Provider's commit point. Once
                    // the target is already committed it is too late to abort,
                    // so restore the user's source intent with a second staged
                    // Switch instead of tearing down the live session.
                    scenarioSwitchTargetID = inFlight.sourceScenarioID
                    scenarioSwitchTargetProfileID = inFlight.sourceProfileID
                    pendingSwitchMode = .select
                }
            } else {
                engine.lastError = tr(
                    "场景切换返回了不一致的运行状态",
                    "Scenario switch returned inconsistent runtime state"
                )
                if let automaticIntent = inFlight.automaticIntent {
                    finishAutomaticScenarioSwitchIntent(
                        automaticIntent,
                        outcome: .terminalFailure
                    )
                }
            }
        case let .failure(error):
            // The Provider contract guarantees that a failed/aborted staged
            // switch leaves the source transaction committed. Do not persist
            // the target Scenario or replace the source report.
            let failureCode =
                (error as? ProviderScenarioSwitchRejectedError)?.code
            let failureStatus = HostScenarioSwitchProjection.failureStatus(
                code: failureCode ?? "",
                cancellationRequested: cancellationWasRequested,
                timedOut: false
            )
            engine.lastError = failureStatus == "cancelled"
                ? nil : error.localizedDescription
            if !cancellationWasRequested,
               scenarioSwitchGeneration == generation,
               let automaticIntent = inFlight.automaticIntent,
               activeNetworkEpochScenarioSwitchIntent == automaticIntent {
                let failureCode =
                    (error as? ProviderScenarioSwitchRejectedError)?.code
                if let retry = automaticScenarioSwitchRetryState
                    .scheduleRetry(failureCode: failureCode) {
                    _ = networkEpochSwitchCoordinator.complete(
                        automaticIntent,
                        outcome: .retryableFailure
                    )
                    pendingSwitchMode = .refreshUnderlay
                    scheduleAutomaticScenarioSwitchRetry(
                        retry,
                        intent: automaticIntent
                    )
                    appLog(
                        "Network epoch \(automaticIntent.epoch) Scenario "
                            + "switch retry \(retry.token.retryNumber)/"
                            + "\(automaticScenarioSwitchRetryState.maxRetries) "
                            + "in \(Int(retry.delay))s code="
                            + ScenarioSwitchFailureCode
                                .lineReadinessTransient
                    )
                    return
                }
                if failureCode == ScenarioSwitchFailureCode
                    .lineReadinessTransient {
                    appLog(
                        "Network epoch \(automaticIntent.epoch) Scenario "
                            + "switch retry budget exhausted"
                    )
                }
                finishAutomaticScenarioSwitchIntent(
                    automaticIntent,
                    outcome: .terminalFailure
                )
                escalateStaleCommittedGenerationIfNeeded(
                    after: automaticIntent,
                    committedTransactionID: inFlight.sourceTransactionID
                )
            } else if let automaticIntent = inFlight.automaticIntent {
                finishAutomaticScenarioSwitchIntent(
                    automaticIntent,
                    outcome: .invalidated
                )
            }
            if scenarioSwitchGeneration == generation {
                connectionDesired.userRequestedConnection(
                    scenarioID: inFlight.sourceScenarioID
                )
            }
        }

        if scenarioSwitchGeneration == generation {
            scenarioSwitchTargetID = nil
            scenarioSwitchTargetProfileID = nil
            pendingSwitchMode = .select
            return
        }
        driveScenarioSwitchIfPossible()
    }

    /// An automatic network epoch's Switch finally failed, so the committed
    /// generation keeps running on its old Underlay. When that Underlay's
    /// default interface is gone or no longer carries the default path, the
    /// generation cannot be healthy: roll it back with a full automatic
    /// recovery toward the epoch's Scenario, which may itself end parked.
    /// While the old interface is still the default nothing escalates.
    private func escalateStaleCommittedGenerationIfNeeded(
        after intent: NetworkEpochSwitchCoordinator.Intent,
        committedTransactionID: String
    ) {
        let targetScenarioID = intent.desiredScenarioID
        engine.committedDefaultInterfaceIsStale(
            expectedUnderlayFingerprint: intent.underlayFingerprint
        ) { [weak self] stale in
            guard let self, stale else { return }
            guard
                self.engine.status == "connected",
                self.engine.connectionReport?.transactionID
                    == committedTransactionID,
                self.scenarioSwitchTargetID == nil,
                self.scenarioSwitchInFlight == nil,
                !self.networkEpochSwitchCoordinator.hasPendingIntent,
                !self.networkEpochPowerGate.defersNetworkWork,
                self.automaticScenarioChangeKeepsConnection,
                self.profile.scenarios.contains(where: {
                    $0.id == targetScenarioID
                })
            else {
                return
            }
            if targetScenarioID != self.profile.activeScenarioID,
               !self.persistActiveScenario(targetScenarioID) {
                return
            }
            appLog(
                "Network epoch \(intent.epoch) Switch failed and the "
                    + "committed generation's default interface no longer "
                    + "carries the default path; "
                    + "escalating to full automatic recovery Scenario "
                    + targetScenarioID
            )
            self.connectAutomatically(expectedScenarioID: targetScenarioID)
        }
    }

    private func scheduleAutomaticScenarioSwitchRetry(
        _ retry: AutomaticScenarioSwitchRetryState.ScheduledRetry,
        intent: NetworkEpochSwitchCoordinator.Intent
    ) {
        automaticScenarioSwitchRetryWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.automaticScenarioSwitchRetryWorkItem = nil
            guard self.activeNetworkEpochScenarioSwitchIntent == intent,
                  self.networkEpochSwitchCoordinator.hasActiveIntent,
                  self.scenarioSwitchGeneration
                    == retry.token.identity.scenarioGeneration,
                  self.scenarioSwitchTargetID
                    == retry.token.identity.targetScenarioID,
                  self.connectionDesired.scenarioID
                    == retry.token.identity.targetScenarioID,
                  !self.networkEpochPowerGate.defersNetworkWork,
                  self.automaticScenarioChangeKeepsConnection,
                  self.automaticScenarioSwitchRetryState.takeRetry(
                    retry.token
                  ) else {
                return
            }
            self.driveScenarioSwitchIfPossible()
        }
        automaticScenarioSwitchRetryWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + retry.delay,
            execute: workItem
        )
    }

    private func finishAutomaticScenarioSwitchIntent(
        _ intent: NetworkEpochSwitchCoordinator.Intent,
        outcome: NetworkEpochSwitchCoordinator.CompletionOutcome
    ) {
        guard activeNetworkEpochScenarioSwitchIntent == intent else {
            return
        }
        _ = networkEpochSwitchCoordinator.complete(intent, outcome: outcome)
        guard outcome != .retryableFailure else { return }
        invalidateAutomaticScenarioSwitchRetry()
    }

    private func invalidateAutomaticScenarioSwitchRetry() {
        automaticScenarioSwitchRetryWorkItem?.cancel()
        automaticScenarioSwitchRetryWorkItem = nil
        automaticScenarioSwitchRetryState.cancel()
        activeNetworkEpochScenarioSwitchIntent = nil
    }

    private func networkEpochID(
        for intent: NetworkEpochSwitchCoordinator.Intent
    ) -> String {
        networkEpochIDPrefix + "-" + String(intent.epoch)
    }

    /// Clicking the candidate again cancels only that staged Switch. The
    /// committed source generation remains connected and authoritative.
    func cancelPendingScenarioSwitch() {
        ssidScenarioSelection.noteManualSelection()
        cancelNetworkEpochQuietWindow()
        guard scenarioSwitchTargetID != nil
                || scenarioSwitchInFlight != nil else {
            return
        }
        scenarioSwitchGeneration += 1
        scenarioSwitchTargetID = nil
        scenarioSwitchTargetProfileID = nil
        pendingSwitchMode = .select
        if let sourceScenarioID = scenarioSwitchInFlight?.sourceScenarioID
                ?? engine.connectionReport?.scenario.id,
           !sourceScenarioID.isEmpty {
            connectionDesired.userRequestedConnection(
                scenarioID: sourceScenarioID
            )
        }
        if scenarioSwitchInFlight != nil,
           !scenarioSwitchCancellationRequested {
            scenarioSwitchCancellationRequested = true
            engine.cancelScenarioSwitch(reason: .userCancelled)
        }
    }

    private func cancelScenarioSwitch() {
        invalidateAutomaticScenarioSwitchRetry()
        scenarioSwitchGeneration += 1
        if scenarioSwitchInFlight != nil {
            engine.cancelScenarioSwitch(reason: .disconnected)
        }
        scenarioSwitchInFlight = nil
        scenarioSwitchCancellationRequested = false
        scenarioSwitchTargetID = nil
        scenarioSwitchTargetProfileID = nil
        pendingSwitchMode = .select
    }

    // MARK: - Wi-Fi scenario activation

    func requestSSIDAccess() {
        ssidAccessActivationGeneration &+= 1
        let generation = ssidAccessActivationGeneration
        clearSSIDAccessActivationObserver()

        if NSApp.isActive {
            performSSIDAccessRequest()
            return
        }

        ssidAccessActivationObserver = NotificationCenter.default
            .addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: NSApp,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.completeSSIDAccessActivation(
                        generation: generation
                    )
                }
            }
        NSApp.activate(ignoringOtherApps: true)
        if NSApp.isActive {
            completeSSIDAccessActivation(generation: generation)
        }

        // Activation normally settles immediately, but do not leave a stale
        // observer that could surprise the user with a prompt much later.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self,
                  generation == self.ssidAccessActivationGeneration,
                  self.ssidAccessActivationObserver != nil else {
                return
            }
            self.clearSSIDAccessActivationObserver()
            appLog(
                "Wi-Fi SSID access request skipped: app did not become active"
            )
        }
    }

    private func completeSSIDAccessActivation(generation: Int) {
        guard generation == ssidAccessActivationGeneration,
              ssidAccessActivationObserver != nil,
              NSApp.isActive else {
            return
        }
        clearSSIDAccessActivationObserver()
        performSSIDAccessRequest()
    }

    private func clearSSIDAccessActivationObserver() {
        guard let observer = ssidAccessActivationObserver else { return }
        NotificationCenter.default.removeObserver(observer)
        ssidAccessActivationObserver = nil
    }

    private func performSSIDAccessRequest() {
        guard NSApp.isActive else { return }
        let disposition = wifiSSIDMonitor.requestAuthorizationAndRefresh()
        guard disposition == .openSystemSettings,
              let url = URL(
                  string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices"
              ) else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    @discardableResult
    func addSSID(_ rawSSID: String, to scenarioID: String) -> String? {
        let ssid = Self.normalizedSSID(rawSSID)
        guard !ssid.isEmpty else {
            return tr("SSID 不能为空", "SSID cannot be empty")
        }
        guard let index = editingProfile.scenarios.firstIndex(where: {
            $0.id == scenarioID
        }) else {
            return tr("场景不存在", "Scenario does not exist")
        }
        if let owner = editingProfile.scenarios.first(where: {
            $0.id != scenarioID && $0.matchSSIDs.contains(ssid)
        }) {
            return tr(
                "这个 SSID 已用于「\(owner.name)」",
                "This SSID is already used by “\(owner.name)”"
            )
        }
        guard !editingProfile.scenarios[index].matchSSIDs.contains(ssid) else {
            return nil
        }
        editingProfile.scenarios[index].matchSSIDs.append(ssid)
        saveEditingProfile()
        if wifiSSIDAccessState == .ready {
            wifiSSIDMonitor.start()
        } else {
            requestSSIDAccess()
        }
        return nil
    }

    func removeSSID(_ ssid: String, from scenarioID: String) {
        guard let index = editingProfile.scenarios.firstIndex(where: {
            $0.id == scenarioID
        }) else {
            return
        }
        editingProfile.scenarios[index].matchSSIDs.removeAll { $0 == ssid }
        saveEditingProfile()
    }

    private func handleWiFiSSIDUpdate(
        ssid: String?,
        accessState: WiFiSSIDAccessState,
        link: WiFiLinkState
    ) {
        currentSSID = ssid
        scheduleNetworkNotice()
        currentWiFiLink = link
        wifiSSIDAccessState = accessState
        if initialSSIDAccessCheck.shouldPresent(
            accessState: accessState, requiresSSIDAccess: requiresSSIDAccess
        ) {
            appLog(
                "Wi-Fi Scenario setup requires SSID access state="
                    + accessState.logValue
            )
            installation.present()
        }
        refreshRegionSelection()
        activateScenarioForCurrentSSIDIfNeeded()
    }

    private func handleWiFiSSIDSettling() {
        guard networkEpochPowerGate.observeNetworkSignal()
            == .evaluateCurrentPath else {
            return
        }
        // A new CoreWLAN transition starts before its stable SSID is readable.
        // Stop the old automatic candidate during the quiet window so it
        // cannot commit using proof from the network being left behind.
        supersedeAutomaticScenarioSwitchForNewEpoch(reason: .wifiSettling)
        let currentDesiredScenarioID = scenarioSwitchTargetID
            ?? connectionDesired.scenarioID
            ?? engine.connectionReport?.scenario.id
            ?? profile.activeScenarioID
        guard let token = networkEpochSwitchCoordinator
            .observeSSIDSettling(
                currentDesiredScenarioID: currentDesiredScenarioID
            ) else {
            return
        }
        scheduleNetworkEpochSettlement(token)
    }

    private func activateScenarioForCurrentSSIDIfNeeded(
        forceMatching: Bool = false
    ) {
        guard networkEpochPowerGate.observeNetworkSignal()
            == .evaluateCurrentPath else {
            return
        }
        guard automaticScenario else { return }
        let rawMatch = currentSSID.flatMap {
            profile.scenario(matchingSSID: $0)?.id
        }
        let resolvedRegionMatch = rawMatch == nil ? regionMatch() : nil
        if let activeIntent = activeNetworkEpochScenarioSwitchIntent,
           (rawMatch ?? resolvedRegionMatch) != activeIntent.desiredScenarioID {
            supersedeAutomaticScenarioSwitchForNewEpoch(reason: .scenarioMatchChanged)
        }
        let currentDesiredScenarioID = scenarioSwitchTargetID
            ?? connectionDesired.scenarioID
            ?? engine.connectionReport?.scenario.id
            ?? profile.activeScenarioID
        // Behind the sleep gate: a Wi-Fi drop during sleep is a power
        // lifecycle boundary, not the user leaving that Wi-Fi.
        let wifiMatch = ssidScenarioSelection.observe(
            ssid: currentSSID,
            link: currentWiFiLink,
            matchedScenarioID: rawMatch,
            forceMatching: forceMatching
        )
        let matchedScenarioID = rawMatch == nil ? resolvedRegionMatch : wifiMatch
        if engine.status == "disconnected", !automaticScenarioChangeKeepsConnection,
           let target = matchedScenarioID, target != profile.activeScenarioID {
            let previousID = profile.activeScenarioID
            if persistActiveScenario(target) {
                appLog(
                    RegionSelectionDiagnostics.idleScenarioPersistedLog(
                        from: previousID,
                        to: target,
                        source: rawMatch == nil ? "region" : "wifi"
                    )
                )
            }
            return
        }
        recordSSIDSelectionReason(
            ssid: currentSSID,
            link: currentWiFiLink,
            rawMatch: rawMatch,
            allowedMatch: matchedScenarioID
        )
        if rawMatch == nil, matchedScenarioID == nil, currentSSID != nil {
            supersedeAutomaticScenarioSwitchForNewEpoch(reason: .unmatchedWiFi)
            networkEpochSwitchCoordinator.noteUnmatchedSSID()
        }
        guard let resolvedScenarioID = matchedScenarioID
                ?? (networkEpochSwitchCoordinator.hasPendingIntent
                    ? currentDesiredScenarioID
                    : nil) else {
            return
        }
        if resolvedScenarioID == currentDesiredScenarioID,
           !networkEpochSwitchCoordinator.hasPendingIntent {
            return
        }
        guard let token =
            networkEpochSwitchCoordinator.observeSSIDResolution(
                desiredScenarioID: resolvedScenarioID
            )
        else {
            return
        }
        scheduleNetworkEpochSettlement(token)
    }

    private func handleUnderlayChange(
        underlayFingerprint: String,
        forceNewEpoch: Bool
    ) {
        guard networkEpochPowerGate.observeNetworkSignal()
            == .evaluateCurrentPath else {
            return
        }
        guard automaticScenarioChangeKeepsConnection else {
            return
        }
        if forceNewEpoch
            || activeNetworkEpochScenarioSwitchIntent?
                .underlayFingerprint != underlayFingerprint {
            supersedeAutomaticScenarioSwitchForNewEpoch(reason: .underlayChanged)
        }
        let desiredScenarioID = scenarioSwitchTargetID
            ?? connectionDesired.scenarioID
            ?? engine.connectionReport?.scenario.id
            ?? profile.activeScenarioID
        guard let token =
            networkEpochSwitchCoordinator.observeUnderlayChange(
                currentDesiredScenarioID: desiredScenarioID,
                underlayFingerprint: underlayFingerprint,
                forceNewEpoch: forceNewEpoch,
                // The host monitor forces a new epoch only for a real
                // unsatisfied -> satisfied edge (or a wake re-sample whose
                // snapshot is not the committed / parked one).
                connectivityRestored: forceNewEpoch
            ) else {
            return
        }
        scheduleNetworkEpochSettlement(token)
    }

    private func prepareAutomaticReconnect(
        underlayFingerprint: String,
        completion: @escaping (AutomaticReconnectPreparation?) -> Void
    ) {
        // Declining reschedules the attempt; recovery resumes once the notice is confirmed.
        guard dataUseNoticeAccepted,
              !networkEpochPowerGate.defersNetworkWork,
              automaticScenarioChangeKeepsConnection else {
            completion(nil)
            return
        }
        supersedeAutomaticScenarioSwitchForNewEpoch(reason: .recovery)
        let desiredScenarioID = scenarioSwitchTargetID
            ?? connectionDesired.scenarioID
            ?? profile.activeScenarioID
        guard automaticReconnectPreparation == nil,
              let token = networkEpochSwitchCoordinator.observeUnderlayChange(
                currentDesiredScenarioID: desiredScenarioID,
                underlayFingerprint: underlayFingerprint,
                forceNewEpoch: true
              ) else {
            completion(nil)
            return
        }
        // Preserve the latest target above, then release the dead Provider's
        // candidate before waiting: its late completion must not rewrite the
        // desired Scenario during the quiet window.
        scenarioSwitchGeneration += 1
        scenarioSwitchInFlight = nil
        scenarioSwitchCancellationRequested = false
        automaticReconnectPreparation = completion
        scheduleNetworkEpochSettlement(token)
    }

    private func scheduleNetworkEpochSettlement(
        _ token: NetworkEpochSwitchCoordinator.QuietToken
    ) {
        networkEpochQuietWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.networkEpochQuietWorkItem = nil
            guard self.networkEpochSwitchCoordinator.isCurrent(token) else {
                return
            }
            self.engine.captureCurrentUnderlayFingerprint {
                [weak self] result in
                guard let self,
                      self.networkEpochSwitchCoordinator.isCurrent(token)
                else {
                    return
                }
                let underlayIsStable: Bool
                if case let .success(fingerprint) = result {
                    underlayIsStable = self.networkEpochSwitchCoordinator
                        .hasUnderlayFingerprint(fingerprint)
                } else {
                    underlayIsStable = false
                }
                guard case let .success(fingerprint) = result,
                      var stableToken = self
                        .networkEpochSwitchCoordinator
                        .refreshUnderlayFingerprint(fingerprint)
                else {
                    // Do not launch a candidate from a stale or partial
                    // Underlay. Keep the same epoch pending until a complete
                    // adjacent sample becomes readable.
                    self.scheduleNetworkEpochSettlement(token)
                    return
                }

                var ssidIsStable = true
                if let wifi = self.wifiSSIDMonitor
                    .sampleCurrentForNetworkEpoch() {
                    ssidIsStable = self.currentSSID == wifi.ssid
                    self.currentSSID = wifi.ssid
                    if !ssidIsStable { self.scheduleNetworkNotice() }
                    self.currentWiFiLink = wifi.link
                    self.wifiSSIDAccessState = wifi.accessState
                    let rawMatch = self.automaticScenario ? wifi.ssid.flatMap {
                        self.profile.scenario(matchingSSID: $0)?.id
                    } : nil
                    let resolvedRegionMatch = (self.automaticScenario && rawMatch == nil) ? self.regionMatch() : nil
                    if let activeIntent = self
                        .activeNetworkEpochScenarioSwitchIntent,
                       (rawMatch ?? resolvedRegionMatch) != activeIntent.desiredScenarioID {
                        self.supersedeAutomaticScenarioSwitchForNewEpoch(reason: .scenarioMatchChanged)
                    }
                    let currentDesiredScenarioID =
                        self.scenarioSwitchTargetID
                        ?? self.connectionDesired.scenarioID
                        ?? self.engine.connectionReport?.scenario.id
                        ?? self.profile.activeScenarioID
                    let wifiMatch = self.ssidScenarioSelection.observe(
                        ssid: wifi.ssid,
                        link: wifi.link,
                        matchedScenarioID: rawMatch
                    )
                    let matchedScenarioID = rawMatch == nil ? resolvedRegionMatch : wifiMatch
                    self.recordSSIDSelectionReason(
                        ssid: wifi.ssid,
                        link: wifi.link,
                        rawMatch: rawMatch,
                        allowedMatch: matchedScenarioID
                    )
                    if rawMatch == nil, matchedScenarioID == nil, wifi.ssid != nil {
                        self.supersedeAutomaticScenarioSwitchForNewEpoch(reason: .unmatchedWiFi)
                        self.networkEpochSwitchCoordinator
                            .noteUnmatchedSSID()
                    }
                    if let refreshed = self
                        .networkEpochSwitchCoordinator
                        .observeSSIDResolution(
                            desiredScenarioID: matchedScenarioID
                                ?? currentDesiredScenarioID
                        ) {
                        stableToken = refreshed
                    }
                } else {
                    self.networkEpochSSIDSelectionReason = "ssid-unavailable"
                }

                guard underlayIsStable, ssidIsStable else {
                    self.scheduleNetworkEpochSettlement(stableToken)
                    return
                }
                guard let intent = self
                    .networkEpochSwitchCoordinator.settle(stableToken) else {
                    return
                }
                self.consumeNetworkEpochSwitchIntent(intent)
            }
        }
        networkEpochQuietWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            // CoreWLAN deliberately waits one second before reading SSID.
            // Keep this adjacent-sample window slightly longer so the stable
            // value joins the same physical epoch.
            deadline: .now() + 1.2,
            execute: workItem
        )
    }

    private func consumeNetworkEpochSwitchIntent(
        _ intent: NetworkEpochSwitchCoordinator.Intent
    ) {
        resumingAutomaticScenarioIDAfterWake = nil
        guard profile.scenarios.contains(where: {
            $0.id == intent.desiredScenarioID
        }) else {
            cancelNetworkEpochQuietWindow()
            return
        }
        if let completion = automaticReconnectPreparation {
            // Recovery already owns the disconnected Provider transaction.
            // Hand it the settled decision, rather than queueing a Switch
            // that waits for this very recovery to become connected.
            automaticReconnectPreparation = nil
            connectionDesired.userRequestedConnection(
                scenarioID: intent.desiredScenarioID
            )
            scenarioSwitchTargetID = nil
            scenarioSwitchTargetProfileID = nil
            pendingSwitchMode = .select
            _ = persistActiveScenario(intent.desiredScenarioID)
            let preparation = AutomaticReconnectPreparation(
                profileJSON: buildProfileJSON(
                    activeScenarioID: intent.desiredScenarioID
                ),
                underlayFingerprint: intent.underlayFingerprint,
                scenarioID: intent.desiredScenarioID
            )
            appLog(
                "Network epoch \(intent.epoch) prepared automatic recovery Scenario "
                    + intent.desiredScenarioID
                    + " reason=" + networkEpochSSIDSelectionReason
            )
            // The manager now owns this disconnected recovery transaction and
            // its own bounded retry policy. Mark the host decision consumed so
            // duplicate SSID/NWPath notifications cannot launch a Switch beside it.
            _ = networkEpochSwitchCoordinator.complete(
                intent,
                outcome: .succeeded
            )
            completion(preparation)
            return
        }
        let currentDesiredScenarioID = scenarioSwitchTargetID
            ?? connectionDesired.scenarioID
            ?? engine.connectionReport?.scenario.id
            ?? profile.activeScenarioID
        let action = NetworkEpochTransitionPolicy.decide(
            desiredScenarioID: intent.desiredScenarioID,
            currentDesiredScenarioID: currentDesiredScenarioID,
            committedScenarioID:
                engine.connectionReport?.scenario.id ?? "",
            underlayChanged: intent.underlayChanged,
            keepsConnection: automaticScenarioChangeKeepsConnection,
            runtimeStatus: engine.status,
            hasPendingScenarioSwitch:
                scenarioSwitchTargetID != nil
                    || scenarioSwitchInFlight != nil,
            automaticRecoveryParked: engine.isAutomaticRecoveryParked
        )
        switch action {
        case .none:
            _ = networkEpochSwitchCoordinator.complete(
                intent,
                outcome: .succeeded
            )
            return
        case .resumeParkedRecovery:
            resumeParkedRecovery(for: intent)
        case let .switchScenario(requiresUnderlayRefresh):
            appLog(
                "Network epoch \(intent.epoch) selected Scenario "
                    + intent.desiredScenarioID
                    + " reason=" + networkEpochSSIDSelectionReason
                    + " underlay-refresh=\(requiresUnderlayRefresh)"
            )
            let accepted = enqueueScenarioSwitch(
                to: intent.desiredScenarioID,
                mode: requiresUnderlayRefresh ? .refreshUnderlay : .select,
                automaticIntent: intent
            )
            if !accepted {
                _ = networkEpochSwitchCoordinator.complete(
                    intent,
                    outcome: .terminalFailure
                )
            } else if activeNetworkEpochScenarioSwitchIntent != intent {
                // An identical already-running target consumed the decision;
                // no second automatic candidate or retry budget was created.
                _ = networkEpochSwitchCoordinator.complete(
                    intent,
                    outcome: .succeeded
                )
            }
        case .persistScenario:
            let persisted = persistActiveScenario(intent.desiredScenarioID)
            _ = networkEpochSwitchCoordinator.complete(
                intent,
                outcome: persisted ? .succeeded : .terminalFailure
            )
        }
    }

    /// A settled epoch while full recovery is parked. An SSID that selected
    /// another Scenario becomes the recovery target and keeps the automatic
    /// intent; the manager's ledger decides whether the epoch earns a new
    /// budget. This is never a manual `connect()`, so failures stay bounded
    /// automatic attempts.
    private func resumeParkedRecovery(
        for intent: NetworkEpochSwitchCoordinator.Intent
    ) {
        let targetScenarioID = intent.desiredScenarioID
        if targetScenarioID != profile.activeScenarioID,
           !persistActiveScenario(targetScenarioID) {
            _ = networkEpochSwitchCoordinator.complete(
                intent,
                outcome: .terminalFailure
            )
            return
        }
        _ = networkEpochSwitchCoordinator.complete(
            intent,
            outcome: .succeeded
        )
        guard connectionDesired.automaticConnectionRequested(
            scenarioID: targetScenarioID
        ) else {
            return
        }
        appLog(
            "Network epoch \(intent.epoch) offered to parked recovery "
                + "Scenario " + targetScenarioID
                + " reason=" + networkEpochSSIDSelectionReason
                + " underlay-changed=\(intent.underlayChanged)"
                + " connectivity-restored=\(intent.connectivityRestored)"
        )
        engine.resumeParkedRecovery(
            scenarioID: targetScenarioID,
            underlayFingerprint: intent.underlayFingerprint,
            connectivityRestored: intent.connectivityRestored
        )
    }

    /// Ends a parked recovery whose target Scenario no longer exists.
    private func endParkedRecoveryIfTargetScenarioRemoved() {
        guard let scenarioID = engine.parkedRecoveryScenarioID,
              !profile.scenarios.contains(where: { $0.id == scenarioID })
        else {
            return
        }
        engine.endParkedRecovery(code: "scenario-removed")
    }

    private func recordSSIDSelectionReason(
        ssid: String?,
        link: WiFiLinkState,
        rawMatch: String?,
        allowedMatch: String?
    ) {
        if ssid == nil {
            networkEpochSSIDSelectionReason = link == .disconnected
                ? "wifi-disconnected" : "ssid-unavailable"
        } else if allowedMatch != nil {
            networkEpochSSIDSelectionReason = "ssid-match"
        } else if rawMatch != nil {
            networkEpochSSIDSelectionReason = "manual-selection-preserved"
        } else {
            networkEpochSSIDSelectionReason = "unmatched-ssid-preserved"
        }
    }

    private func cancelNetworkEpochQuietWindow(
        preserveSuspendedAutomaticIntent: Bool = false
    ) {
        networkEpochQuietWorkItem?.cancel()
        networkEpochQuietWorkItem = nil
        networkEpochSwitchCoordinator.cancel()
        invalidateAutomaticScenarioSwitchRetry()
        let completion = automaticReconnectPreparation
        automaticReconnectPreparation = nil
        completion?(nil)
        if !preserveSuspendedAutomaticIntent {
            suspendedAutomaticScenarioIDForWake = nil
        }
        resumingAutomaticScenarioIDAfterWake = nil
    }

    private func suspendAutomaticScenarioSwitchForSleep() {
        resumingAutomaticScenarioIDAfterWake = nil
        let suspendedScenarioID =
            activeNetworkEpochScenarioSwitchIntent?.desiredScenarioID
            ?? networkEpochSwitchCoordinator.pendingDesiredScenarioID
        if let suspendedScenarioID, !suspendedScenarioID.isEmpty {
            suspendedAutomaticScenarioIDForWake = suspendedScenarioID
            if suspendedScenarioID
                != engine.connectionReport?.scenario.id {
                connectionDesired.userRequestedConnection(
                    scenarioID: suspendedScenarioID
                )
            }
        }
        guard let intent = activeNetworkEpochScenarioSwitchIntent else {
            return
        }
        finishAutomaticScenarioSwitchIntent(
            intent,
            outcome: .invalidated
        )
        scenarioSwitchGeneration += 1
        scenarioSwitchTargetID = nil
        scenarioSwitchTargetProfileID = nil
        pendingSwitchMode = .select
        if scenarioSwitchInFlight?.automaticIntent == intent,
           !scenarioSwitchCancellationRequested {
            scenarioSwitchCancellationRequested = true
            engine.cancelScenarioSwitch(reason: .sleep)
        }
    }

    private func resumeAutomaticScenarioSwitchAfterWake() -> Bool {
        let suspendedScenarioID = suspendedAutomaticScenarioIDForWake
        suspendedAutomaticScenarioIDForWake = nil
        guard AutomaticScenarioSwitchWakePolicy.shouldResume(
            suspendedScenarioID: suspendedScenarioID,
            currentDesiredScenarioID: connectionDesired.scenarioID,
            committedScenarioID:
                engine.connectionReport?.scenario.id ?? ""
        ), let suspendedScenarioID,
           profile.scenarios.contains(where: {
               $0.id == suspendedScenarioID
           }), let token = networkEpochSwitchCoordinator
            .observeSSIDSettling(
                currentDesiredScenarioID: suspendedScenarioID,
                forceNewEpoch: true
            ) else {
            return false
        }
        appLog(
            "system wake resuming automatic Scenario decision "
                + suspendedScenarioID
        )
        resumingAutomaticScenarioIDAfterWake = suspendedScenarioID
        scheduleNetworkEpochSettlement(token)
        return true
    }

    private func supersedeAutomaticScenarioSwitchForNewEpoch(reason: ScenarioSwitchCancellationReason) {
        guard let intent = activeNetworkEpochScenarioSwitchIntent else {
            return
        }
        let sourceScenarioID = scenarioSwitchInFlight?.sourceScenarioID
            ?? engine.connectionReport?.scenario.id
            ?? profile.activeScenarioID
        finishAutomaticScenarioSwitchIntent(
            intent,
            outcome: .invalidated
        )
        scenarioSwitchGeneration += 1
        scenarioSwitchTargetID = nil
        scenarioSwitchTargetProfileID = nil
        pendingSwitchMode = .select
        if !sourceScenarioID.isEmpty {
            connectionDesired.userRequestedConnection(
                scenarioID: sourceScenarioID
            )
        }
        if scenarioSwitchInFlight?.automaticIntent == intent,
           !scenarioSwitchCancellationRequested {
            scenarioSwitchCancellationRequested = true
            engine.cancelScenarioSwitch(reason: reason)
        }
    }

    private var automaticScenarioChangeKeepsConnection: Bool {
        if case .disconnected(explicit: true) = connectionDesired.value {
            return false
        }
        return connectionDesired.wantsConnection
            || AutomaticConnectionPolicy.holdsConnectionIntent(
                runtimeStatus: engine.status
            )
    }

    private static func normalizedSSID(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Intents（UI 与 DebugServer 共用的唯一入口）
    //
    // DebugServer 绝不能自己改 profile —— 那会绕开这里的门禁与 dirty 置位，
    // 让调试验收给出"看起来生效了"的假象。

    /// 激活场景。UI 的场景 Picker、设置窗口的激活按钮、DebugServer 的 select-scenario
    /// 全部走这一条路径。
    @discardableResult
    func activateScenario(_ id: String) -> Bool {
        // Settings, the Scenario picker and Debug all express the same user
        // intent. While connected this enters Provider Prepare→Commit; while
        // disconnected the same coordinator persists the selection and starts
        // a normal transaction. No caller may mutate activeScenarioID around
        // the staged Switch gate.
        switchScenario(to: id)
    }

    @discardableResult
    private func persistActiveScenario(_ id: String) -> Bool {
        guard profile.scenarios.contains(where: { $0.id == id }) else {
            return false
        }
        let changed = profile.activeScenarioID != id
        profile.activeScenarioID = id
        if blockedConnectionScenarioID != id { blockedConnectionScenarioID = nil }
        save()
        guard profilePersistenceError == nil else { return false }
        if changed { ConnectionNotice.scenario.post(scenarioName: activeScenario?.name ?? "") }
        return true
    }

    /// 兼容既有 UI / Debug intent；实际执行统一进入完整安装事务。
    func setupHelper(thenConnect: Bool = false) {
        installation.retry()
        guard thenConnect else { return }
        Task { [weak self] in
            for _ in 0..<180 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                if self.installation.isReady {
                    self.connect()
                    return
                }
                if self.installation.report.state == .failed {
                    return
                }
            }
        }
    }

    @discardableResult
    func requireInstallationReady() -> Bool {
        guard dataUseNoticeAccepted else {
            presentDataUseNotice()
            return false
        }
        guard installation.isReady else {
            installation.start()
            installation.present()
            return false
        }
        return true
    }

    // MARK: - Persistence

    /// 落盘 profile。
    ///
    /// - Parameter markDirty: 是否重新比较当前有效运行指纹。默认 true；未被当前事务
    ///   引用的资源、SSID、显示名称和视觉排序会由 Go 投影排除，不会误报。只有两类
    ///   内部写入传 false：连接前的落盘（马上就下发了），以及 verified 这类纯展示
    ///   标记的回写（不影响数据面行为）。
    func save(markDirty: Bool = true) {
        guard !isLayoutPreview else { return }
        for index in profileLibrary.profiles.indices {
            if profileLibrary.profiles[index].profile.lines.contains(where: { $0.type == "tailscale" }),
               profileLibrary.profiles[index].profile.tailscale.hostname.isEmpty {
                profileLibrary.profiles[index].profile.tailscale.hostname = Self.newTailscaleHostname()
            }
        }
        var normalized = profile
        // 先把所有 ASCII 字段做一次全角→半角清洗（兜底）
        for i in normalized.lines.indices {
            normalized.lines[i].vpnServer = normalized.lines[i].vpnServer.normalizedASCII()
            normalized.lines[i].trojanServer = normalized.lines[i].trojanServer.normalizedASCII()
            normalized.lines[i].trojanSNI = normalized.lines[i].trojanSNI.normalizedASCII()
            normalized.lines[i].ssServer = normalized.lines[i].ssServer.normalizedASCII()
            normalized.lines[i].ssMethod = normalized.lines[i].ssMethod.normalizedASCII()
            normalized.lines[i].vmessServer = normalized.lines[i].vmessServer.normalizedASCII()
            normalized.lines[i].vmessUUID = normalized.lines[i].vmessUUID.normalizedASCII()
            normalized.lines[i].anytlsServer = normalized.lines[i].anytlsServer.normalizedASCII()
            normalized.lines[i].anytlsSNI = normalized.lines[i].anytlsSNI.normalizedASCII()
        }
        for i in normalized.ruleSets.indices {
            normalized.ruleSets[i].url = normalized.ruleSets[i].url.normalizedASCII()
        }
        // 直连恒为已验证
        for i in normalized.lines.indices where normalized.lines[i].type == "direct" {
            normalized.lines[i].verified = true
        }

        profileLibrary.applyDraft(normalized, editingProfileID: profileLibrary.editingProfileID)
        profile = profileLibrary.snapshot()
        guard persistProfileLibrary() else { return }

        configurationChanges.recordSave(
            runtimeConfigurationSignature(),
            markDirty: markDirty,
            engineHoldsSnapshot: engineHoldsSnapshot
        )
        configDirtyFlag = configurationChanges.isDirty
        synchronizeLineObservations(
            status: engine.status,
            report: engine.connectionReport
        )
        endParkedRecoveryIfTargetScenarioRemoved()
    }

    /// Visual order shares the encrypted library's atomic writer.
    func saveVisualOrderAsync() { save(markDirty: false) }

    private func loadSaved() {
        loadProfileLibrary()
    }

    private static func newTailscaleHostname() -> String {
        "xdial-" + String(UUID().uuidString.lowercased().prefix(8))
    }

    private func runtimeConfigurationSignature(
        profileJSON: String? = nil
    ) -> RuntimeConfigurationSignature {
        let json = profileJSON ?? buildProfileJSON()
        switch engine.runtimeConfigurationFingerprint(profileJSON: json) {
        case let .success(fingerprint):
            return .valid(fingerprint)
        case .failure:
            // An invalid currently-selected configuration differs from the
            // valid snapshot still held by a running transaction. Planning
            // will surface the exact error if the user chooses to apply it.
            return .invalid
        }
    }

    private func synchronizeAppliedConfiguration(
        status: String,
        report: ConnectionReport?
    ) {
        guard AutomaticConnectionPolicy.holdsConnectionIntent(
            runtimeStatus: status
        ),
        let fingerprint = report?.configurationFingerprint,
        !fingerprint.isEmpty else {
            return
        }
        configurationChanges.adoptApplied(.valid(fingerprint))
        configDirtyFlag = configurationChanges.isDirty
    }

    // MARK: - Legacy 命名 key 迁移（比喻命名 → 正式命名）
    //
    // 只做「精确 key 匹配」的重写，绝不做字符串子串替换 —— 否则会误伤 trojan_port、
    // default_subscription_id、vpn_server 这类含 "port"/"cargo"/"cruise" 子串的合法字段。

    /// 判断字典里是否存在任一比喻命名时代的顶层/内嵌 key（用于决定是否需要重写）。
    private static func hasLegacyMetaphorKeys(_ dict: [String: Any]) -> Bool {
        if dict["ports"] != nil || dict["cargoes"] != nil || dict["cruises"] != nil
            || dict["active_cruise_id"] != nil {
            return true
        }
        // 内嵌：cruises[].bindings[].{cargo_id,port_id}、cruises[].default_port_id、
        // subscriptions[].ports。逐层精确探测。
        if let cruises = dict["cruises"] as? [[String: Any]] {
            for c in cruises {
                if c["default_port_id"] != nil { return true }
                if let bs = c["bindings"] as? [[String: Any]] {
                    for b in bs where b["cargo_id"] != nil || b["port_id"] != nil { return true }
                }
            }
        }
        if let subs = dict["subscriptions"] as? [[String: Any]] {
            for s in subs where s["ports"] != nil { return true }
        }
        return false
    }

    /// 把一份比喻命名的 profile 字典按对照表精确重写成正式命名字典。
    /// 顶层：ports→lines、cargoes→rule_sets、cruises→scenarios、active_cruise_id→active_scenario_id。
    /// scenario 内嵌：default_port_id→default_line_id；binding 内嵌：cargo_id→rule_set_id、port_id→line_id。
    /// subscription 内嵌：ports→lines（其内部 Line 字段如 trojan_port 保持不变）。
    private static func rewriteLegacyMetaphorKeys(_ dict: [String: Any]) -> [String: Any] {
        var out = dict

        // 顶层 lines
        if let v = out.removeValue(forKey: "ports") { out["lines"] = v }
        // 顶层 rule_sets
        if let v = out.removeValue(forKey: "cargoes") { out["rule_sets"] = v }
        // 顶层 active_scenario_id
        if let v = out.removeValue(forKey: "active_cruise_id") { out["active_scenario_id"] = v }

        // 顶层 scenarios（含其内嵌 bindings / default_port_id 重写）
        if let cruises = out.removeValue(forKey: "cruises") as? [[String: Any]] {
            out["scenarios"] = cruises.map { rewriteLegacyScenario($0) }
        } else if let cruises = out["cruises"] {
            // 类型不是 [[String:Any]]（异常数据）也搬过去，避免丢数据
            out.removeValue(forKey: "cruises")
            out["scenarios"] = cruises
        }

        // subscriptions 内嵌 ports → lines
        if let subs = out["subscriptions"] as? [[String: Any]] {
            out["subscriptions"] = subs.map { sub -> [String: Any] in
                var ns = sub
                if let v = ns.removeValue(forKey: "ports") { ns["lines"] = v }
                return ns
            }
        }

        return out
    }

    /// 重写单个 scenario 字典：default_port_id → default_line_id，bindings 逐条重写。
    private static func rewriteLegacyScenario(_ dict: [String: Any]) -> [String: Any] {
        var m = dict
        if let v = m.removeValue(forKey: "default_port_id") { m["default_line_id"] = v }
        if let bindings = m["bindings"] as? [[String: Any]] {
            m["bindings"] = bindings.map { b -> [String: Any] in
                var nb = b
                if let v = nb.removeValue(forKey: "cargo_id") { nb["rule_set_id"] = v }
                if let v = nb.removeValue(forKey: "port_id") { nb["line_id"] = v }
                return nb
            }
        }
        return m
    }

    func checkHelper() {
        #if !XDIAL_STORE
        // 旧机制的 LaunchDaemon 与 SMAppService 同 label，旧 job 在位时 status
        // 会误报 enabled。只要旧安装残留还在，就当作未配置，引导走一次性迁移。
        if PrivilegeManager.legacyInstalled {
            helperInstalled = false
            helperNeedsApproval = false
            return
        }
        let st = PrivilegeManager.status
        helperInstalled = (st == .enabled)
        helperNeedsApproval = (st == .requiresApproval)
        #endif
    }

    // MARK: - Subscription Management

    func addSubscription(name: String, url: String, format: String, strategy: String,
                         lines: [Line], proxyGroups: [SubProxyGroup] = [], rules: [SubRule] = []) {
        let sub = Subscription(
            id: "sub-" + String(UUID().uuidString.prefix(8)).lowercased(),
            name: name,
            url: url,
            format: format,
            strategy: strategy,
            lines: lines,
            proxyGroups: proxyGroups,
            rules: rules
        )
        profile.subscriptions.append(sub)
        save()
    }

    func updateSubscription(_ id: String, with result: GoEngine.ParseResult) {
        guard let idx = profile.subscriptions.firstIndex(where: { $0.id == id }) else { return }
        profile.subscriptions[idx].lines = result.lines
        profile.subscriptions[idx].proxyGroups = result.proxyGroups ?? []
        profile.subscriptions[idx].rules = result.rules ?? []
        profile.subscriptions[idx].updatedAt = Int(Date().timeIntervalSince1970)
        save()  // vault 整体覆盖，旧条目自然消失
    }

    func deleteSubscription(_ id: String) {
        profile.subscriptions.removeAll { $0.id == id }
        for i in profile.scenarios.indices {
            profile.scenarios[i].bindings.removeAll { $0.subscriptionID == id }
            if profile.scenarios[i].defaultSubscriptionID == id {
                profile.scenarios[i].defaultSubscriptionID = ""
            }
        }
        save()
    }

    // MARK: - Scenario Management

    /// 新建空白场景并返回其 ID。空白场景只创建领域对象，不替用户作任何流量裁决；
    /// 默认 Line、RuleSet binding 与 SSID 都由用户在展开的卡片中显式配置。
    @discardableResult
    func createBlankScenario() -> String {
        let direct = editingProfile.lines.first(where: { $0.type == "direct" })?.id ?? "direct"
        let baseName = tr("新场景", "New Scenario")
        let existingNames = Set(editingProfile.scenarios.map(\.name))
        var name = baseName
        var suffix = 2
        while existingNames.contains(name) {
            name = "\(baseName) \(suffix)"
            suffix += 1
        }
        let s = Scenario(id: UUID().uuidString, name: name, defaultLineID: direct)
        editingProfile.scenarios.append(s)
        if editingProfile.activeScenarioID.isEmpty {
            editingProfile.activeScenarioID = s.id
        }
        saveEditingProfile()
        return s.id
    }

    func deleteScenario(id: String) {
        guard editingProfile.scenarios.count > 1, !hasPendingScenarioSwitch,
              !(editingActiveProfile && engine.status != "disconnected" && engine.connectionReport?.scenario.id == id),
              !(scenarioSwitchTargetID == id),
              editingProfile.scenarios.contains(where: { $0.id == id }) else {
            return
        }

        // ForEach($collection) 删除后会立刻重建行 Binding。先在值副本中完成
        // 整次变更、再整体赋回 @Published，确保设置窗口、Popover 与 Debug
        // 同时收到同一份场景清单，不能只依赖嵌套数组的 writeback 通知。
        var updated = editingProfile
        updated.scenarios.removeAll { $0.id == id }
        if updated.activeScenarioID == id {
            updated.activeScenarioID = updated.scenarios.first?.id ?? ""
        }
        editingProfile = updated
        saveEditingProfile()
    }

    // MARK: - Build profile JSON

    func buildProfileJSON(
        activeScenarioID: String? = nil,
        sourceProfile: Profile? = nil,
        profileID: String? = nil
    ) -> String {
        var snapshot = sourceProfile ?? profile
        snapshot.profileID = profileID ?? profileLibrary.activeProfileID
        if let activeScenarioID {
            snapshot.activeScenarioID = activeScenarioID
        }
        guard let data = try? JSONEncoder().encode(snapshot) else { return "{}" }
        var error: NSError?
        return LibboxProfileWithTailscaleChannel(String(decoding: data, as: UTF8.self),
            XDialBuildIdentity.tailscaleDeviceChannel, &error)
    }
}

private struct ScenarioSwitchAttempt {
    let targetProfileID: String
    let sourceProfileID: String
    let generation: Int
    let targetScenarioID: String
    let sourceTransactionID: String
    let sourceScenarioID: String
    let automaticIntent: NetworkEpochSwitchCoordinator.Intent?
}
