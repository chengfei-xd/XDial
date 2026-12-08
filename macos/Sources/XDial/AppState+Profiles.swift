import Foundation
import Libbox
import SwiftUI

extension AppState {
    var editingRecord: ProfileRecord {
        profileLibrary.profiles.first { $0.id == profileLibrary.editingProfileID }!
    }

    var editingProfile: Profile {
        get {
            configurationCatalog.profile
        }
        set {
            profileLibrary.applyDraft(newValue, editingProfileID: profileLibrary.editingProfileID)
        }
    }

    var browsingRecord: ProfileRecord {
        profileLibrary.runtimeRecord
    }

    var configurationCatalog: ConfigurationCatalog {
        if let cached = configurationCatalogCache { return cached }
        let catalog = ConfigurationCatalog(profileLibrary)
        configurationCatalogCache = catalog
        return catalog
    }

    // Resolve IDs again on write: filtering, reordering, or a subscription refresh
    // can change array offsets while SwiftUI still holds a row's binding.
    func editingLineBinding(_ line: Line) -> Binding<Line> {
        Binding(get: { self.configurationCatalog.line(line.id) ?? line }, set: { value in
            guard let index = self.configurationCatalog.lineIndices[line.id] else { return }
            self.editingProfile.lines[index] = value
        })
    }

    func editingRuleBinding(_ rule: RuleSet) -> Binding<RuleSet> {
        Binding(get: { self.configurationCatalog.rule(rule.id) ?? rule }, set: { value in
            guard let index = self.configurationCatalog.ruleIndices[rule.id] else { return }
            self.editingProfile.ruleSets[index] = value
        })
    }

    var editingActiveProfile: Bool { true }

    func selectEditingProfile(_ id: String) {
        guard profileLibrary.profiles.contains(where: { $0.id == id }) else { return }
        profileLibrary.editingProfileID = id
        editorPosition.showProfileSection()
        persistProfileLibrary(recordUserModification: false)
    }

    func saveEditingProfile() {
        profileOperationError = nil
        editingProfile.reconcileMatchingReferences()
        profile = profileLibrary.snapshot()
        save()
    }

    func saveEditingVisualOrder() { saveEditingProfile() }

    @discardableResult
    func persistProfileLibrary(recordUserModification: Bool = true) -> Bool {
        guard profileLibraryLoaded else { return false }
        do {
            try writeProfileLibrary(profileLibrary, recordUserModification: recordUserModification)
            return true
        } catch {
            profilePersistenceError = error.localizedDescription
            return false
        }
    }

    private func writeProfileLibrary(_ library: ProfileLibrary, recordUserModification: Bool) throws {
        let saved = try profileLibraryStore.saveTrackingCloudModification(
            library, previousDigest: lastPersistedCanonicalCloudDigest,
            recordUserModification: recordUserModification && !isApplyingCloudConfiguration, defaults: xdialDefaults
        )
        lastPersistedCanonicalCloudDigest = saved.digest
        profilePersistenceError = nil
        if saved.userModification { cloudSync.scheduleSync() }
    }

    func loadProfileLibrary() {
        var seed: SeedProfile?
        do { seed = try SeedProfile.load() }
        catch { profileOperationError = "预置配置无效：\(error.localizedDescription)" }
        bundledSeedProfile = seed
        var seeded: ProfileLibrary?
        do {
            let loaded = try profileLibraryStore.loadOrCreate {
                if let migrated = try ProfileLibraryMigration.initialLibrary(convertProfile: {
                    try ProfileDocumentService.convertLegacyProfile($0, id: $1)
                }) { return migrated }
                seeded = try ProfileLibraryMigration.seedLibrary(seed) {
                    try ProfileDocumentService.importDocument($0, profileID: $1)
                }
                return try seeded ?? ProfileLibraryMigration.starterLibrary()
            }
            profileLibrary = loaded
            profile = loaded.snapshot()
            browsedProfileID = loaded.activeProfileID
            profileLibraryLoaded = true
            profilePersistenceError = nil
            lastPersistedCanonicalCloudDigest = try? loaded.canonicalCloudDigest()
            // Another version may have created the library first; only ours already contains the seed.
            if let seed { applySeedProfile(seed, createdProfileID: seeded == loaded ? loaded.profiles.first?.id : nil) }
        } catch {
            profilePersistenceError = "无法读取配置库：\(error.localizedDescription)"
            profileLibraryLoaded = false
        }
    }

    func restoreDefaultConfiguration() {
        guard engine.status == "disconnected", !isBusy, profileLibraryLoaded else { return }
        do {
            let seed = try SeedProfile.load()
            bundledSeedProfile = seed
            let ledger = try SeedProfileLedger.load()
            let id = seed.flatMap { ledger.entries[$0.name]?.profileID } ?? UUID().uuidString.lowercased()
            let fresh = try ProfileLibraryMigration.seedLibrary(seed, id: id) {
                try ProfileDocumentService.importDocument($0, profileID: $1)
            } ?? ProfileLibraryMigration.starterLibrary()
            try writeProfileLibrary(fresh, recordUserModification: true)
            profileLibrary = fresh
            profile = fresh.snapshot()
            browsedProfileID = fresh.activeProfileID
            profileOperationError = nil
            regionScenarioTargets = [:]
            if let seed { applySeedProfile(seed, createdProfileID: id) }
            automaticScenario = true
            refreshAutomaticScenario()
        } catch { profileOperationError = error.localizedDescription }
    }

    /// The seed joins the shared library once and later builds overwrite what it owns.
    /// A seed Profile the user deleted is not added again.
    private func applySeedProfile(_ seed: SeedProfile, createdProfileID: String?) {
        let ledger: SeedProfileLedger
        do { ledger = try SeedProfileLedger.load() }
        catch { profileOperationError = "无法读取预置配置记录：\(error.localizedDescription)"; return }
        let entry = ledger.entries[seed.name]
        let original = profileLibrary
        let result = ProfileLibraryMigration.applying(seed, createdProfileID: createdProfileID, entry: entry, to: original,
                                                      currentRegionTargets: regionScenarioTargets) {
            try ProfileDocumentService.importDocument($0, profileID: $1)
        }
        if let targets = result.regionTargets { regionScenarioTargets = targets }
        if !seed.regions.isEmpty {
            let resolution = seed.resolveRegionTargets(in: result.library ?? original, preferredTargets: regionScenarioTargets)
            appLog(RegionSelectionDiagnostics.targetsAlignedLog(resolution))
        }
        if let failure = result.failure {
            profileOperationError = (entry == nil ? "未能加入预置配置「\(seed.name)」：" : "未能更新「\(seed.name)」：")
                + failure.localizedDescription
            return
        }
        if let library = result.library {
            profileLibrary = library
            guard persistProfileLibrary(recordUserModification: false) else { profileLibrary = original; return }
            profile = profileLibrary.snapshot()
        }
        guard let applied = result.entry else { return }
        var updated = ledger
        updated.entries[seed.name] = applied
        do { try updated.save() }
        catch { profileOperationError = "无法保存预置配置记录：\(error.localizedDescription)" }
    }

    @discardableResult
    func insertProfile(_ record: ProfileRecord) -> Bool {
        let original = profileLibrary
        do { try profileLibrary.insert(record) }
        catch { profileOperationError = error.localizedDescription; return false }
        guard persistProfileLibrary() else { profileLibrary = original; return false }
        editorPosition.showProfileSection()
        profile = profileLibrary.snapshot()
        save()
        return true
    }

    @discardableResult
    func updateProfileMetadata(_ id: String, name: String, source: ProfileSource?) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = profileLibrary.profiles.firstIndex(where: { $0.id == id }) else { return false }
        let original = profileLibrary
        profileLibrary.profiles[index].name = trimmed
        profileLibrary.profiles[index].source = source
        guard persistProfileLibrary() else { profileLibrary = original; return false }
        return true
    }

    func canDeleteProfile(_ id: String) -> Bool {
        profileLibrary.profiles.contains(where: { $0.id == id }) &&
        !hasPendingScenarioSwitch && (try? profileLibrary.removingProfile(id)) != nil
    }

    @discardableResult
    func deleteProfile(_ id: String) -> Bool {
        guard !hasPendingScenarioSwitch else { return false }
        let original = profileLibrary
        do { profileLibrary = try profileLibrary.removingProfile(id) }
        catch { profileOperationError = error.localizedDescription; return false }
        guard persistProfileLibrary() else { profileLibrary = original; return false }
        if original.editingProfileID != profileLibrary.editingProfileID {
            editorPosition.showProfileSection()
        }
        profile = profileLibrary.snapshot()
        save()
        return true
    }

    func importSourceTemplates(_ id: String, replacing: Bool = false) {
        let original = profileLibrary
        do {
            try profileLibrary.importTemplates(profileID: id, replacing: replacing)
            guard persistProfileLibrary() else { profileLibrary = original; return }
            profile = profileLibrary.snapshot()
            save()
        } catch { profileOperationError = error.localizedDescription }
    }

    func setGroupFollowsSource(_ id: String, enabled: Bool) {
        let original = profileLibrary
        do {
            try profileLibrary.setGroupFollowsSource(id, enabled: enabled)
            guard persistProfileLibrary() else { profileLibrary = original; return }
            profile = profileLibrary.snapshot()
            save()
        } catch { profileOperationError = error.localizedDescription }
    }

    func lineSourceName(_ id: String) -> String {
        configurationCatalog.lineSources[id] ?? tr("全局", "Global")
    }

    func ruleSourceName(_ id: String) -> String {
        configurationCatalog.ruleSources[id] ?? ""
    }

    func copyEditingScenario(_ id: String) {
        guard var scenario = editingProfile.scenarios.first(where: { $0.id == id }) else { return }
        scenario.id = UUID().uuidString
        scenario.name += tr(" 副本", " Copy")
        scenario.matchSSIDs = []
        editingProfile.scenarios.append(scenario)
        editorPosition.expandedScenarioID = scenario.id
        saveEditingProfile()
    }

    func copyEditingLine(_ id: String) {
        guard editingRecord.profile.lines.contains(where: { $0.id == id }) else { return }
        var draft = editingProfile
        guard let copyID = draft.copyLine(id, suffix: tr(" 副本", " Copy")) else { return }
        editingProfile = draft
        editorPosition.expandedLineIDs.insert(copyID)
        saveEditingProfile()
    }

    func copyEditingRule(_ id: String) {
        guard editingRecord.profile.ruleSets.contains(where: { $0.id == id }) else { return }
        var draft = editingProfile
        guard let copyID = draft.copyRule(id, suffix: tr(" 副本", " Copy")) else { return }
        editingProfile = draft
        editorPosition.expandedRuleIDs.insert(copyID)
        saveEditingProfile()
    }

    func buildEditingProfileJSON() -> String {
        var snapshot = editingRecord.profile
        snapshot.profileID = editingRecord.id
        guard let data = try? JSONEncoder().encode(snapshot) else { return "{}" }
        var error: NSError?
        return LibboxProfileWithTailscaleChannel(String(decoding: data, as: UTF8.self),
            XDialBuildIdentity.tailscaleDeviceChannel, &error)
    }
}

extension AppState {
    var isDefaultOnlyConfiguration: Bool {
        guard profileLibraryLoaded, profilePersistenceError == nil else { return false }
        return (try? profileLibrary.isDefaultCloudLibrary(seedLedger: SeedProfileLedger.load())) ?? false
    }

    var localConfigurationModifiedAt: Date? {
        let recorded = xdialDefaults.double(forKey: ProfileLibraryStore.localProfileModifiedAtKey)
        if recorded > 0 { return Date(timeIntervalSince1970: recorded) }
        guard !isDefaultOnlyConfiguration else { return nil }
        return profileLibraryStore.lastModifiedAt
    }

    func cloudConfiguration() throws -> CloudConfiguration {
        guard profileLibraryLoaded, profilePersistenceError == nil, profile == profileLibrary.snapshot(),
              profileLibrary == (try profileLibraryStore.load(readOnly: true)) else {
            throw CloudSyncIssue(.needsLocalRecovery)
        }
        let (snapshot, data) = try profileLibrary.portableCloudPayload()
        return CloudConfiguration(profile: snapshot, library: data, settings: cloudPreferences())
    }

    func validateCloudConfiguration(_ archive: CloudConfiguration) throws {
        _ = try profileLibrary.applyingCloudProfile(archive.profile, library: archive.library).validated()
    }

    func applyCloudConfiguration(_ archive: CloudConfiguration) throws {
        guard !isBusy, engine.status == "disconnected" else { throw CloudSyncIssue(.deferredUntilDisconnect) }
        let previousAutomaticScenario = automaticScenario
        let library = try cloudLibraryToApply(archive)
        try writeProfileLibrary(library, recordUserModification: false)
        isApplyingCloudConfiguration = true
        defer { isApplyingCloudConfiguration = false }
        profileLibrary = library
        profile = library.snapshot()
        browsedProfileID = library.activeProfileID
        reconcileRegionScenarioTargets(for: library)
        applyCloudPreferences(archive.settings)
        reconcileAutomaticScenarioAfterCloudSync(previousAutomaticScenario: previousAutomaticScenario)
    }

    private func reconcileRegionScenarioTargets(for library: ProfileLibrary) {
        guard let seed = bundledSeedProfile, !seed.regions.isEmpty else { return }
        let resolution = seed.resolveRegionTargets(in: library, preferredTargets: regionScenarioTargets)
        regionScenarioTargets = resolution.targets
        appLog(RegionSelectionDiagnostics.targetsAlignedLog(resolution))
        guard resolution.matchedCount > 0 else { return }
        do {
            var ledger = try SeedProfileLedger.load()
            if var entry = ledger.entries[seed.name], entry.regionTargets != resolution.targets {
                entry.regionTargets = resolution.targets
                ledger.entries[seed.name] = entry
                try ledger.save()
            }
        } catch {
            appLog("region scenario targets ledger update skipped: \(error.localizedDescription)")
        }
    }

    func prepareMergedCloudUpload(_ archive: CloudConfiguration) throws -> CloudConfiguration {
        guard !isBusy, engine.status == "disconnected" else { throw CloudSyncIssue(.deferredUntilDisconnect) }
        let (_, data) = try cloudLibraryToApply(archive).portableCloudPayload()
        var upload = archive
        upload.library = data
        return upload
    }

    private func cloudLibraryToApply(_ archive: CloudConfiguration) throws -> ProfileLibrary {
        let wasDefaultOnly = isDefaultOnlyConfiguration
        let previousActiveScenarioID = profileLibrary.activeScenarioID
        var library = try profileLibrary.applyingCloudProfile(archive.profile, library: archive.library)
        for index in library.profiles.indices {
            let previous = profileLibrary.profiles.first { $0.id == library.profiles[index].id }
            library.profiles[index].profile = library.profiles[index].profile.restoringDeviceState(from: previous?.profile)
        }
        if !wasDefaultOnly,
           !previousActiveScenarioID.isEmpty,
           library.scenarios.contains(where: { $0.id == previousActiveScenarioID }) {
            library.activeScenarioID = previousActiveScenarioID
        }
        return try library.validated()
    }
}
