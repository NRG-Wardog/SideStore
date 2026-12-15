//
//  FetchProvisioningProfilesOperation.swift
//  AltStore
//
//  Created by Riley Testut on 2/27/20.
//  Copyright © 2020 Riley Testut. All rights reserved.
//

import Foundation
import SideSign
import CoreData

// Rebase only the leading parent component; the rest is the extension's
// identity, even if it contains another copy of the original parent.
enum V3ExtensionIdentifier {
    static func rebase(_ identifier: String, from parent: String, to target: String) -> String? {
        let prefix = parent + "."
        guard !parent.isEmpty, !target.isEmpty, identifier.hasPrefix(prefix),
              identifier.count > prefix.count else { return nil }
        return target + identifier.dropFirst(parent.count)
    }
}

class FetchProvisioningProfilesOperation: BasePipelineOperation<InstallAppOperationContext, [String: ALTProvisioningProfile]>, @unchecked Sendable {
    
    override func execute(parentProgress: Progress?) async throws -> [String: ALTProvisioningProfile] {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[FetchProvisioningProfilesOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[FetchProvisioningProfilesOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        if let error = self.context.error {
            self.debugLog("[FetchProvisioningProfiles] Context has a pre-existing error.")
            throw error
        }

        // V3_PRESERVATION_REFRESH_FETCH_V1: observe first, then renew the
        // EXISTING portal identity. Never register/reconfigure an identity or
        // change its App Groups/capabilities to repair missing legacy evidence.
        if context.isPreservationRefresh {
            return try await fetchPreservingInstalledAuthorization()
        }

        guard let targetAppBundle = self.context.targetAppBundle else {
            self.debugLog("[FetchProvisioningProfiles] Target app bundle missing in context.")
            throw OperationError.invalidParameters("FetchProvisioningProfilesOperation: context.targetAppBundle is nil")
        }

        try await self.context.validateLegacyReplacementAdmission()
        try self.context.validateLegacyReplacementBundle(targetAppBundle, signed: false)
        let effectiveBundleId = self.context.targetBundleIdentifier

        let appExtensions = targetAppBundle.appExtensions
        if self.context.validatedReuseMain &&
            (targetAppBundle.isAltStoreApp || targetAppBundle.bundleIdentifier == Bundle.Info.activeBundleIdentifier ||
             self.context.bundleIdentifier == StoreApp.altstoreAppID) {
            throw OperationError.invalidParameters("Experimental ReuseMain is not available for host self-install or self-refresh. Keep the existing signing strategy for the host.")
        }
        self.context.validateExtensionSigningCapabilities = self.context.validatedReuseMain || self.context.legacyReplacementBinding != nil
        self.context.originalExtensionBundleIdentifiers = [:]
        self.context.previouslyReusedExtensionIdentifiers = []

        if let overrideProfile = self.context.overrideProvisioningProfile {
            self.debugLog("[FetchProvisioningProfiles] Using override provisioning profile.")
            if self.context.validatedReuseMain {
                let reasons = try await reuseMainRejectionReasons(app: targetAppBundle, profile: overrideProfile)
                guard reasons.isEmpty else {
                    throw OperationError.invalidParameters("The override profile cannot safely use ReuseMain: " + reasons.joined(separator: ", ") + ". Select separate provisioning profiles instead.")
                }
            }
            var profiles = [effectiveBundleId: overrideProfile]
            if !self.context.useMainProfile, !appExtensions.isEmpty {
                for appExtension in appExtensions {
                    let updatedExtensionBundleId: String
                    if self.context.legacyReplacementBinding != nil {
                        updatedExtensionBundleId = try self.context.legacyReplacementProfileKey(originalID: appExtension.bundleIdentifier)
                    } else {
                        guard let key = V3ExtensionIdentifier.rebase(appExtension.bundleIdentifier,
                            from: targetAppBundle.bundleIdentifier, to: effectiveBundleId) else {
                            throw OperationError.invalidApp(reason: "Extension bundle ID does not start with its parent bundle ID.")
                        }
                        updatedExtensionBundleId = key
                    }
                    profiles[updatedExtensionBundleId] = overrideProfile
                }
            }
            self.setProgress(100)
            self.debugLog("[FetchProvisioningProfiles] Total override profiles prepared: \(profiles.count)")
            try self.context.validateLegacyReplacementProfiles(profiles)
            return profiles
        }

        let team = try await AuthManager.shared.getAuthenticatedTeam()
        try await self.context.validateLegacyReplacementAdmission()
        // App ID capacity is a provisioning prerequisite. Check the main
        // identifier before the first mutation; extension identifiers are
        // checked again once ReuseMain has been decided. An unknown limit is
        // never a stop: Apple's addAppID response stays authoritative.
        try await self.preflightAppIDCapacity(for: targetAppBundle, team: team)
        if let binding = self.context.legacyReplacementBinding {
            guard team.identifier == binding.teamID else {
                throw OperationError.invalidParameters("The replacement team changed.")
            }
            try await self.context.validateLegacyReplacementAdmission()
            let appIDs = try await DeveloperPortalProxy.shared.fetchAppIDs(for: team)
            try await self.context.validateLegacyReplacementAdmission()
            let desired = Set([binding.resignedBundleID] + Array(binding.extensionIdentities.values))
            let missing = desired.subtracting(Set(appIDs.map { $0.bundleIdentifier }))
            guard team.type != .free || missing.count <= max(0, Team.maximumFreeAppIDs - appIDs.count) else {
                throw OperationError.invalidParameters("Separate replacement profiles exceed the available App ID quota.")
            }
        }
        self.debugLog("[FetchProvisioningProfiles] Executing profile preparation; useMainProfile: \(self.context.useMainProfile)")
        
        self.setProgress(10)

        self.debugLog("[FetchProvisioningProfiles] Preparing main provisioning profile...")
        let profile = try await self.provisionAndFetchProfile(for: targetAppBundle, parentAppBundle: nil, team: team)
        self.debugLog("[FetchProvisioningProfiles] Main profile prepared successfully.")
        
        var profiles = [effectiveBundleId: profile]

        if self.context.validatedReuseMain, !appExtensions.isEmpty {
            let reasons = try await reuseMainRejectionReasons(app: targetAppBundle, profile: profile)
            if !reasons.isEmpty {
                // Decide before registering extension App IDs. A fallback keeps
                // all extensions and never silently drops their capabilities.
                guard try await self.context.handler.extensionRemovalHandler.confirmSeparateExtensionProvisioning(
                    reasonCodes: reasons, extensionReasonCodes: reuseMainRejectionDetails, extensionCount: appExtensions.count) else {
                    throw OperationError.cancelled
                }
                try Task.checkCancellation()
                self.context.useMainProfile = false
            }
        }

        guard !self.context.useMainProfile, !appExtensions.isEmpty else {
            self.setProgress(100)
            self.debugLog("[FetchProvisioningProfiles] Total profiles prepared: \(profiles.count)")
            try self.context.validateLegacyReplacementProfiles(profiles)
            return profiles
        }
        
        self.setProgress(50)
        // Revalidate with the exact extension identifiers before the task
        // group registers any of them. Separate profiles need one App ID per
        // extension in addition to the main identifier.
        let extensionBundleIdentifiers = try await self.extensionAppIDBundleIdentifiers(
            for: targetAppBundle, team: team)
        try await self.preflightAppIDCapacity(for: targetAppBundle, team: team,
            extensionBundleIdentifiers: extensionBundleIdentifiers)
        self.debugLog("[FetchProvisioningProfiles] Preparing profiles for \(appExtensions.count) app extensions...")
        try await withThrowingTaskGroup(of: (String, ALTProvisioningProfile).self) { group in
            for appExtension in appExtensions {
                group.addTask {
                    self.verboseLog("[FetchProvisioningProfiles] Preparing extension profile...")
                    let extProfile = try await self.provisionAndFetchProfile(for: appExtension, parentAppBundle: targetAppBundle, team: team)
                    // Use customized bundle ID if applicable
                    let updatedExtensionBundleId: String
                    if self.context.legacyReplacementBinding != nil {
                        updatedExtensionBundleId = try self.context.legacyReplacementProfileKey(originalID: appExtension.bundleIdentifier)
                    } else {
                        guard let key = V3ExtensionIdentifier.rebase(appExtension.bundleIdentifier,
                            from: targetAppBundle.bundleIdentifier, to: effectiveBundleId) else {
                            throw OperationError.invalidApp(reason: "Extension bundle ID does not start with its parent bundle ID.")
                        }
                        updatedExtensionBundleId = key
                    }
                    self.verboseLog("[FetchProvisioningProfiles] Extension profile prepared.")
                    return (updatedExtensionBundleId, extProfile)
                }
            }
            
            var completedCount = 0
            let totalExtensions = appExtensions.count
            let startProgress = self.progress.completedUnitCount
            let endProgress: Int64 = 100
            let range = endProgress - startProgress
            
            for try await (bundleId, extProfile) in group {
                profiles[bundleId] = extProfile
                self.debugLog("[FetchProvisioningProfiles] Added extension profile.")
                completedCount += 1
                if range > 0 {
                    let percent = startProgress + Int64(Double(completedCount) / Double(totalExtensions) * Double(range))
                    self.setProgress(percent)
                }
            }
        }
        
        self.debugLog("[FetchProvisioningProfiles] Total profiles prepared: \(profiles.count)")
        try await self.context.validateLegacyReplacementAdmission()
        try self.context.validateLegacyReplacementProfiles(profiles)
        return profiles
    }


    // Explanation metadata only; the existing aggregate rejection and group
    // fallback decisions remain unchanged.
    private var reuseMainRejectionDetails: [String: [String]] = [:]

    private func fetchPreservingInstalledAuthorization() async throws -> [String: ALTProvisioningProfile] {
        try context.profileMutationAdmission?()
        guard !context.isCellularRefreshGroup, context.legacyReplacementBinding == nil,
              let certificate = context.verifiedRefreshCertificate, !certificate.data.isEmpty,
              let read = context.readInstalledProvisioningProfiles else {
            throw V3PreservationRefreshState.failure(.preservationEvidenceUnavailable)
        }
        // The database serial stores only an override certificate; ordinary
        // active-certificate installs legitimately leave it nil. Reconcile any
        // recorded value, but derive complete DER authorization from readback.
        let identity = try await context.dbBackgroundContext.perform { () throws -> (resigned: String, team: String?) in
            guard let app = self.context.installedApp, app.useMainProfile,
                  app.bundleIdentifier == self.context.bundleIdentifier,
                  app.bundleIdentifier != StoreApp.altstoreAppID,
                  !app.resignedBundleIdentifier.isEmpty,
                  !certificate.serial.isEmpty,
                  (app.certificateSerialNumber == nil || app.certificateSerialNumber == certificate.serial) else {
                throw V3PreservationRefreshState.failure(.preservationIdentityUnavailable)
            }
            return (app.resignedBundleIdentifier, app.team?.identifier)
        }
        try context.profileMutationAdmission?()
        let bytes: [Data]
        do { bytes = try await read() }
        catch {
            if error is CancellationError { throw error }
            throw V3PreservationRefreshState.failure(.preservationEvidenceUnavailable)
        }
        try context.profileMutationAdmission?()
        let team = try await AuthManager.shared.getAuthenticatedTeam()
        try context.profileMutationAdmission?()
        guard identity.team == nil || identity.team == team.identifier else {
            throw V3PreservationRefreshState.failure(.preservationIdentityUnavailable)
        }
        if let history = context.acknowledgedReuseMainIdentity {
            guard history.original == context.bundleIdentifier, history.resigned == identity.resigned,
                  history.teamID == team.identifier, history.certificateDER == certificate.data else {
                throw V3PreservationRefreshState.failure(.preservationIdentityUnavailable)
            }
        }
        // Historical device profiles are restrictive observations only. Prepare
        // all constraints before portal work; never list/download their old UUIDs.
        let admission = context.profileMutationAdmission
        let prepared: V3PreservationRefreshState.Prepared
        do {
            prepared = try V3PreservationRefreshState.prepare(resignedBundleID: identity.resigned,
                teamID: team.identifier, signerDER: certificate.data,
                certificateExpiration: certificate.expiry, inventory: bytes, now: Date(),
                admission: admission)
        } catch is CancellationError { throw CancellationError() }
        catch { throw V3PreservationRefreshState.map(error) }

        var originOperation: AppleProfileOperation?
        var retainedByState = false
        defer { if !retainedByState { originOperation?.invalidate() } }
        let candidate: ALTProvisioningProfile
        let candidateEvidence: AppleProfileEvidence
        if let supplied = context.overrideProvisioningProfile {
            // An override never authorizes generation or inherits old signer trust.
            // Independently corroborate ONLY its exact candidate bytes, or stop.
            guard prepared.historical.profilesByUUID[supplied.uuid] == nil else {
                throw V3PreservationRefreshState.map(PreservedProfilePolicy.Failure.duplicateUUIDConflict)
            }
            try V3PreservationRefreshState.checkInventoryBounds([supplied.data])
            do {
                let operation = try await DeveloperPortalProxy.shared.makePreservationProfileOperation(
                    team: team, bundleIdentifier: identity.resigned, admission: { try admission?() })
                originOperation = operation
                try admission?()
                candidateEvidence = try await operation.corroborateExisting(installedCMS: supplied.data,
                    uuid: supplied.uuid, bundleIdentifier: identity.resigned)
                try admission?()
                candidate = candidateEvidence.profile
            } catch is CancellationError { throw CancellationError() }
            catch { throw V3PreservationRefreshState.originFailure(error) }
        } else {
            // Lookup only the existing App ID. No app/certificate/group/feature
            // registration, removal, re-sign or alternate install path exists here.
            let appIDs = try await DeveloperPortalProxy.shared.fetchAppIDs(for: team)
            try admission?()
            let matching = appIDs.filter { $0.bundleIdentifier == identity.resigned }
            guard matching.count == 1, let existing = matching.first else {
                throw V3PreservationRefreshState.failure(.preservationPortalIdentityUnavailable)
            }
            do {
                let operation = try await DeveloperPortalProxy.shared.makePreservationProfileOperation(
                    team: team, bundleIdentifier: identity.resigned, admission: { try admission?() })
                originOperation = operation
                try admission?()
                candidateEvidence = try await operation.generateCandidate(for: existing,
                    deviceType: DeveloperPortalProxy.currentDeviceType)
                try admission?()
                candidate = candidateEvidence.profile
            } catch is CancellationError { throw CancellationError() }
            catch { throw V3PreservationRefreshState.originFailure(error) }
        }
        try admission?()
        guard let operation = originOperation else {
            throw V3PreservationRefreshState.failure(.preservationEvidenceUnavailable)
        }
        do {
            context.preservationRefreshState = try V3PreservationRefreshState.finish(prepared: prepared,
                candidateData: candidate.data, now: Date(), admission: admission,
                origin: V3AppleProfileOriginEvidence(operation: operation, candidate: candidateEvidence))
        } catch is CancellationError { throw CancellationError() }
        catch { throw V3PreservationRefreshState.map(error) }
        retainedByState = true
        self.setProgress(100)
        return [context.targetBundleIdentifier: candidate]
    }

    // LC_PROVISIONING_PARENT_ID_UPSTREAM_V1: one resolution shared by the
    // provisioning call and the capacity preflight so the two cannot disagree.
    private func parentBundleIdentifier(preferredBundleID: String?, team: ALTTeam) -> String {
        if let preferredBundleID { return preferredBundleID }
        if self.context.appendTeamID { return "\(self.context.targetBundleIdentifier).\(team.identifier)" }
        return self.context.targetBundleIdentifier
    }

    private func parentBundleIdentifier(for targetAppBundle: ALTApplication, team: ALTTeam) async -> String {
        let preferred = await self.getPreferredBundleID(for: targetAppBundle, team: team)
        return parentBundleIdentifier(preferredBundleID: preferred, team: team)
    }

    private func capacityAccountType(_ team: ALTTeam) -> AppIDCapacityAccountType {
        switch team.type {
        case .free: return .free
        case .individual: return .individual
        case .organization: return .organization
        case .unknown: return .unknown
        @unknown default: return .unknown
        }
    }

    private func appIDInventory(team: ALTTeam) async throws -> [ALTAppID] {
        try await V3RemoteRequestLeases.coalesce(key: "fetch_app_ids_\(team.identifier)") {
            if let cachedAppIDs = self.context.sharedContext.appIDs {
                self.debugLog("[FetchProvisioningProfiles] Using cached App IDs from shared context.")
                return cachedAppIDs
            }
            self.debugLog("[FetchProvisioningProfiles] Fetching existing App IDs from Apple...")
            try await self.context.validateLegacyReplacementAdmission()
            let fetchedAppIDs = try await DeveloperPortalProxy.shared.fetchAppIDs(for: team)
            self.context.sharedContext.appIDs = fetchedAppIDs
            self.verboseLog("[FetchProvisioningProfiles] Found \(fetchedAppIDs.count) existing App IDs on portal.")
            return fetchedAppIDs
        }
    }

    private func extensionAppIDBundleIdentifiers(for targetAppBundle: ALTApplication,
                                                 team: ALTTeam) async throws -> [String] {
        guard !self.context.useMainProfile else { return [] }
        var identifiers: [String] = []
        let extensions = targetAppBundle.appExtensions.sorted {
            $0.bundleIdentifier.localizedCaseInsensitiveCompare($1.bundleIdentifier) == .orderedAscending
        }
        for appExtension in extensions {
            let preferred = await self.getPreferredBundleID(for: appExtension, team: team)
            let parentID = parentBundleIdentifier(preferredBundleID: preferred, team: team)
            guard let identifier = V3ExtensionIdentifier.rebase(appExtension.bundleIdentifier,
                from: targetAppBundle.bundleIdentifier, to: parentID) else {
                throw OperationError.invalidApp(reason: "Extension bundle ID does not start with its parent bundle ID.")
            }
            identifiers.append(identifier)
        }
        return identifiers
    }

    // A definitive stop only when the requirement exceeds the visible upper
    // bound. A paid/unknown limit, or a requirement that fits the upper bound,
    // proceeds: Apple's registration response remains the authority.
    private func preflightAppIDCapacity(for targetAppBundle: ALTApplication, team: ALTTeam,
                                        extensionBundleIdentifiers: [String] = []) async throws {
        guard self.context.overrideProvisioningProfile == nil,
              self.context.legacyReplacementBinding == nil else { return }
        let mainIdentifier = await parentBundleIdentifier(for: targetAppBundle, team: team)
        let inventory = try await appIDInventory(team: team)
        let accountType = capacityAccountType(team)
        let now = Date()
        let expired = Set(inventory.filter {
            guard let date = $0.expirationDate else { return false }
            return date.timeIntervalSince1970.isFinite && date <= now
        }.map { $0.bundleIdentifier.lowercased() })
        let availability = AppIDCapacityPolicy.availability(
            registeredCount: inventory.count, expiredCount: expired.count,
            applicableLimit: AppIDCapacityPolicy.applicableLimit(for: accountType))
        let plan = AppIDRequirementPlan.make(
            requirement: AppIDRequirement(mainBundleIdentifier: mainIdentifier,
                                          extensionBundleIdentifiers: extensionBundleIdentifiers),
            registeredBundleIdentifiers: inventory.map { $0.bundleIdentifier },
            expiredBundleIdentifiers: expired,
            availability: availability)
        self.debugLog("[FetchProvisioningProfiles] App ID preflight: registered=\(inventory.count) required=\(plan.required.count) reusable=\(plan.reusable.count) missing=\(plan.missing.count) extensions=\(plan.requiredExtensions)")
        guard case .insufficient(let required, let available) = plan.decision else { return }
        throw DeveloperPortalError.maximumAppIDLimitReached(cause:
            "The team already has \(inventory.count) registered App IDs. This installation needs \(required) new App ID(s) and at most \(available) can be available.")
    }

    private func reuseMainRejectionReasons(app: ALTApplication, profile: ALTProvisioningProfile) async throws -> [String] {
        reuseMainRejectionDetails = [:]
        func rejectAll(_ reason: String) -> [String] {
            for ext in app.appExtensions { reuseMainRejectionDetails[ext.bundleIdentifier] = [reason] }
            return [reason]
        }
        guard profile.expirationDate > Date() else { return rejectAll("mainProfileExpired") }
        guard self.context.customEntitlementsByBundleID.isEmpty else { return rejectAll("customEntitlementOverridesRequireSeparateProfiles") }
        let mainEntitlements = try ALTSigner.signingEntitlements(profile: profile, applicationEntitlements: app.entitlements)
        let hasPersistedAssociation = await self.context.dbBackgroundContext.perform {
            guard let installed = self.context.installedApp else { return false }
            return installed.useMainProfile && installed.bundleIdentifier == self.context.bundleIdentifier &&
                installed.resignedBundleIdentifier == app.bundleIdentifier &&
                installed.resignedBundleIdentifier == profile.bundleIdentifier
        }
        var reasons = Set<String>()
        for ext in app.appExtensions {
            guard ext.bundleIdentifier.hasPrefix(app.bundleIdentifier + ".") else {
                reuseMainRejectionDetails[ext.bundleIdentifier] = ["extensionIdentifierOutsideContainer"]
                reasons.insert("extensionIdentifierOutsideContainer")
                continue
            }
            let signedExtensionID = profile.bundleIdentifier + ext.bundleIdentifier.dropFirst(app.bundleIdentifier.count)
            self.context.originalExtensionBundleIdentifiers[signedExtensionID] = ext.bundleIdentifier
            let previousProfileMatches = hasPersistedAssociation && app.provisioningProfile != nil &&
                ext.provisioningProfile?.data == app.provisioningProfile?.data
            if previousProfileMatches { self.context.previouslyReusedExtensionIdentifiers.insert(signedExtensionID) }
            let decision = ExtensionSigningPolicy.evaluate(strategy: .reuseMainWhenCompatible,
                mainBundleIdentifier: profile.bundleIdentifier,
                extensionBundleIdentifier: signedExtensionID,
                mainEntitlements: mainEntitlements, extensionEntitlements: ext.entitlements,
                originalExtensionBundleIdentifier: ext.bundleIdentifier,
                allowPreviouslyReusedMainIdentity: previousProfileMatches)
            if !decision.reuseMain {
                reuseMainRejectionDetails[ext.bundleIdentifier] = decision.reasons
                reasons.formUnion(decision.reasons)
            }
        }
        return reasons.sorted()
    }

    private func getPreferredBundleID(for targetAppBundle: ALTApplication, team: ALTTeam) async -> String? {
        await DatabaseManager.shared.persistentContainer.performBackgroundTask { [weak self] (context) -> String? in
            guard let self else { return nil }
            let target = self.context.targetBundleIdentifier
            let predicate = NSPredicate(
                format: "(%K == %@) OR (%K == %@)",
                #keyPath(InstalledApp.customBundleIdentifier), target,
                #keyPath(InstalledApp.resignedBundleIdentifier), target
            )
            guard let installedApp = InstalledApp.first(satisfying: predicate, in: context) else {
                self.verboseLog("[FetchProvisioningProfiles] No existing InstalledApp found for target.")
                return nil
            }
            
            // Teams match if installedApp.team has same identifier as team (or team is nil)
            // AND installedApp.resignedBundleIdentifier actually contains the team's identifier.
            let teamsMatch = (installedApp.team?.identifier == team.identifier || installedApp.team == nil)
                             && installedApp.resignedBundleIdentifier.contains(team.identifier)
            
            self.verboseLog("[FetchProvisioningProfiles] Preferred bundle ID checked; teamsMatch=\(teamsMatch)")

            // TODO: @mahee96: Try to keep the debug build and release build operations similar, refactor later with proper reasoning
            //                 for now, restricted it to debug on simulator only
            #if DEBUG && targetEnvironment(simulator)

            let result = teamsMatch ? installedApp.resignedBundleIdentifier : nil
            self.debugLog("[FetchProvisioningProfiles] Preferred bundle ID resolved (DEBUG simulator): \(result != nil)")
            return result

            #else
            
            let result = teamsMatch ? installedApp.resignedBundleIdentifier : nil
            self.debugLog("[FetchProvisioningProfiles] Preferred bundle ID resolved: \(result != nil)")
            return result
            
            #endif
        }
    }
    
    private func provisionAndFetchProfile(for targetAppBundle: ALTApplication,
                                          parentAppBundle: ALTApplication?,
                                          team: ALTTeam) async throws -> ALTProvisioningProfile {
        // LC_PROVISIONING_PARENT_ID_UPSTREAM_V1
        let preferredBundleID = await self.getPreferredBundleID(for: targetAppBundle, team: team)
        let parentID = self.parentBundleIdentifier(preferredBundleID: preferredBundleID, team: team)

        let bundleID: String
        if let binding = self.context.legacyReplacementBinding {
            try await self.context.validateLegacyReplacementAdmission()
            guard team.identifier == binding.teamID,
                  let exactID = parentAppBundle == nil ? (targetAppBundle.bundleIdentifier == binding.originalBundleID ? binding.resignedBundleID : nil) : binding.extensionIdentities[targetAppBundle.bundleIdentifier] else {
                throw OperationError.invalidParameters("The replacement profile identity is not in the confirmed selection.")
            }
            bundleID = exactID
        } else if let parentAppBundle {
            guard let extensionID = V3ExtensionIdentifier.rebase(targetAppBundle.bundleIdentifier,
                from: parentAppBundle.bundleIdentifier, to: parentID) else {
                throw OperationError.invalidApp(reason: "Extension bundle ID does not start with its parent bundle ID.")
            }
            bundleID = extensionID
        } else {
            bundleID = parentID
        }

        return try await lcProvisioningBundleRequest(
            role: parentAppBundle == nil ? "main" : "extension",
            originalBundleID: targetAppBundle.bundleIdentifier,
            preferredParentMatch: preferredBundleID != nil
        ) {
        let preferredName: String
        
        if let parentAppBundle = parentAppBundle {
            preferredName = parentAppBundle.name + " " + targetAppBundle.name
        } else {
            preferredName = targetAppBundle.name
        }
        
        self.debugLog("[FetchProvisioningProfiles] Registering App ID...")
        let appID = try await self.registerAppID(for: targetAppBundle, name: preferredName, bundleIdentifier: bundleID, team: team)
        try await self.context.validateLegacyReplacementAdmission()
        if self.context.legacyReplacementBinding != nil, appID.bundleIdentifier != bundleID {
            throw OperationError.invalidParameters("The replacement portal identity changed.")
        }
        self.debugLog("[FetchProvisioningProfiles] App ID registered successfully.")
        
        self.debugLog("[FetchProvisioningProfiles] Updating App ID features...")
        let updatedAppID = try await self.updateFeatures(for: appID, targetAppBundle: targetAppBundle, team: team)
        try await self.context.validateLegacyReplacementAdmission()
        if self.context.legacyReplacementBinding != nil, updatedAppID.bundleIdentifier != bundleID {
            throw OperationError.invalidParameters("The replacement portal identity changed.")
        }
        
        self.debugLog("[FetchProvisioningProfiles] Updating App ID groups...")
        let groupAppID = try await self.updateAppGroups(for: updatedAppID, targetAppBundle: targetAppBundle, team: team)
        try await self.context.validateLegacyReplacementAdmission()
        if self.context.legacyReplacementBinding != nil, groupAppID.bundleIdentifier != bundleID {
            throw OperationError.invalidParameters("The replacement portal identity changed.")
        }
        
        self.debugLog("[FetchProvisioningProfiles] Fetching provisioning profile from Apple...")
        try await self.context.validateLegacyReplacementAdmission()
        let profile = try await DeveloperPortalProxy.shared.downloadProvisioningProfile(for: groupAppID, deviceType: DeveloperPortalProxy.currentDeviceType, team: team)
        self.debugLog("[FetchProvisioningProfiles] Provisioning profile fetched.")
        try await self.context.validateLegacyReplacementAdmission()
        if let binding = self.context.legacyReplacementBinding {
            guard profile.bundleIdentifier == bundleID, profile.teamIdentifier == binding.teamID,
                  profile.certificates.contains(where: { $0.serialNumber == binding.certificateSerial && $0.data == binding.certificateDER }),
                  profile.expirationDate > Date() else {
                throw OperationError.invalidParameters("The returned replacement profile changed identity.")
            }
        }
        return profile
        }
    }
}


private extension FetchProvisioningProfilesOperation{
        
    func registerAppID(for targetAppBundle: ALTApplication,
                               name: String,
                               bundleIdentifier: String,
                               team: ALTTeam) async throws -> ALTAppID {
        let appIDs = try await self.appIDInventory(team: team)
        
        if let appID = appIDs.first(where: { $0.bundleIdentifier.lowercased() == bundleIdentifier.lowercased() }) {
            self.debugLog("[FetchProvisioningProfiles] Found existing App ID on portal.")
            return appID
        } else {
            // Revalidate immediately before the mutation. The shared context
            // sees IDs registered by parallel extension tasks; a local array
            // copy would not.
            let observedCount = self.context.sharedContext.appIDs?.count ?? appIDs.count
            let accountType = self.capacityAccountType(team)
            if let limit = AppIDCapacityPolicy.applicableLimit(for: accountType),
               observedCount >= limit {
                throw DeveloperPortalError.maximumAppIDLimitReached(cause:
                    "The team already has \(observedCount) registered App IDs.")
            }
            let requiredAppIDs = 1 + targetAppBundle.appExtensions.count
            let availableAppIDs = AppIDCapacityPolicy.applicableLimit(for: accountType)
                .map { max(0, $0 - observedCount) }
            self.verboseLog("[FetchProvisioningProfiles] App ID not found on portal. Required: \(requiredAppIDs), Available: \(availableAppIDs.map(String.init) ?? "unknown")")
            
            let appIDName = self.sanitizeAppIDName(name: name, bundleIdentifier: bundleIdentifier)
            
            self.debugLog("[FetchProvisioningProfiles] Requesting new App ID registration...")
            try await self.context.validateLegacyReplacementAdmission()
            let appID = try await DeveloperPortalProxy.shared.addAppID(name: appIDName, bundleIdentifier: bundleIdentifier, team: team)
            self.context.sharedContext.appendAppID(appID)
            self.debugLog("[FetchProvisioningProfiles] Successfully registered new App ID on Apple portal.")
            return appID
        }
    }
    
    func updateFeatures(for appID: ALTAppID, targetAppBundle: ALTApplication, team: ALTTeam) async throws -> ALTAppID {
        let bundleID = targetAppBundle.bundleIdentifier
        var entitlements = self.context.customEntitlementsByBundleID[bundleID]
            ?? targetAppBundle.entitlements
        for (key, value) in context.additionalEntitlements {
            entitlements[key] = value
        }
        
        guard let allowedFeatures = team.type.allowedFeatures else {
            throw OperationError.invalidParameters("Cannot update features for unknown team type.")
        }
        
        var targetFeatures: [ALTFeature: String] = [:]
        var droppedFeatures: Set<ALTFeature> = []
        
        // Filter applicable features
        for (key, value) in entitlements {
            guard let feature = ALTFeature(entitlement: ALTEntitlement(rawValue: key)) else { 
                continue 
            }
            let isEnabled = (value as? [Any])?.isEmpty == false || (value as? Bool) ?? true
            
            if allowedFeatures.contains(feature) {
                targetFeatures[feature] = isEnabled ? "true" : "false"
            } else {
                droppedFeatures.insert(feature)
            }
        }
        
        // Force apply mandatory features
        for feature in AppConstants.mandatoryFeatures {
            if allowedFeatures.contains(feature) {
                targetFeatures[feature] = "true"
            } else {
                droppedFeatures.insert(feature)
            }
        }
        
        if !droppedFeatures.isEmpty {
            self.debugLog("[FetchProvisioningProfiles] Dropped \(droppedFeatures.count) non-applicable features.")
        }
        
        // check if we really need to make a update on portal
        let currentFeatures = appID.features
        let needsUpdate = targetFeatures.contains { feature, targetValue in
            // if not available yet assume feature = off
            let currentValue = currentFeatures[feature] ?? "false"
            return currentValue != targetValue
        }
        guard needsUpdate else { 
            self.debugLog("[FetchProvisioningProfiles] App ID features are already satisfied. Skipping portal update.")
            return appID 
        }
        
        // set for requesting and send request
        var appID = appID
        appID.features = targetFeatures
        
        do {
            try await self.context.validateLegacyReplacementAdmission()
            let updated = try await DeveloperPortalProxy.shared.updateAppID(appID, team: team)
            self.verboseLog("[FetchProvisioningProfiles] Updated App ID features.")
            return updated
        } catch {
            self.debugLog("[FetchProvisioningProfiles] Failed to update App ID features.")
            throw error
        }
    }
    
    func updateAppGroups(for appID: ALTAppID, targetAppBundle: ALTApplication, team: ALTTeam) async throws -> ALTAppID {
        let bundleID = targetAppBundle.bundleIdentifier
        var entitlements = self.context.customEntitlementsByBundleID[bundleID]
            ?? targetAppBundle.entitlements
        for (key, value) in self.context.additionalEntitlements {
            entitlements[key] = value
        }
                
        guard var applicationGroups = entitlements[ALTEntitlement.appGroups.rawValue] as? [String], !applicationGroups.isEmpty else {
            verboseLog("[FetchProvisioningProfiles] App ID has no app groups, skipping assignment.")
            // Assigning an App ID to an empty app group array fails,
            // so just do nothing if there are no app groups.
            return appID
        }
        
        for group in applicationGroups {
            if group.contains("$(APP_GROUP_IDENTIFIER)") {
                self.debugLog("[FetchProvisioningProfiles] Error: Application group contains an unresolved placeholder.")
                throw OperationError.invalidParameters("Application group '\(group)' contains raw placeholder '$(APP_GROUP_IDENTIFIER)'.")
            }
        }
        
        if targetAppBundle.isAltStoreApp {
            verboseLog("[FetchProvisioningProfiles] Application group count before modifying for SideStore: \(applicationGroups.count)")
            
            // Remove app groups that contain AltStore since they can be problematic (cause SideStore to expire early)
            for (index, group) in applicationGroups.enumerated() {
                if group.contains("AltStore") {
                    verboseLog("[FetchProvisioningProfiles] Removing application group.")
                    applicationGroups.remove(at: index)
                }
            }
            
            // Make sure we add .AltWidget for the widget
            var altStoreAppGroupID = Bundle.baseAltStoreAppGroupID
            for (_, group) in applicationGroups.enumerated() {
                if group.contains("AltWidget") {
                    altStoreAppGroupID += ".AltWidget"
                    break
                }
            }
            
            // Potentially updating app groups for this specific AltStore.
            // Find the (unique) AltStore app group, then replace it
            // with the correct "base" app group ID.
            // Otherwise, we may append a duplicate team identifier to the end.
            if let index = applicationGroups.firstIndex(where: { $0.contains(Bundle.baseAltStoreAppGroupID) }) {
                applicationGroups[index] = altStoreAppGroupID
            } else {
                applicationGroups.append(altStoreAppGroupID)
            }
        }
        verboseLog("[FetchProvisioningProfiles] Application group count: \(applicationGroups.count)")
        
        var seenGroupIDs = Set<String>()
        
        do {
            let appGroups = try await V3RemoteRequestLeases.coalesce(key: "fetch_app_groups_\(team.identifier)") {
                if let cachedGroups = self.context.sharedContext.appGroups {
                    self.debugLog("[FetchProvisioningProfiles] Using cached App Groups from shared context.")
                    return cachedGroups
                }
                self.debugLog("[FetchProvisioningProfiles] Fetching existing App Groups from Apple...")
                try await self.context.validateLegacyReplacementAdmission()
                let fetched = try await DeveloperPortalProxy.shared.fetchAppGroups(for: team)
                self.context.sharedContext.appGroups = fetched
                self.verboseLog("[FetchProvisioningProfiles] Found \(fetched.count) existing App Groups on portal.")
                return fetched
            }
            self.verboseLog("[FetchProvisioningProfiles] Active App Group count: \(appGroups.count)")
            
            var groups = [ALTAppGroup]()
            
            for groupIdentifier in applicationGroups {
                let adjustedGroupIdentifier = try await self.adjustedGroupIdentifier(for: groupIdentifier, appID: appID, targetAppBundle: targetAppBundle, team: team)
                guard seenGroupIDs.insert(adjustedGroupIdentifier).inserted else { continue }
                
                let group: ALTAppGroup
                if let existing = self.context.sharedContext.appGroups?.first(where: { $0.groupIdentifier == adjustedGroupIdentifier }) {
                    group = existing
                } else {
                    // Not all characters are allowed in group names, so we replace periods with spaces (like Apple does).
                    let name = "SideStore " + groupIdentifier.replacingOccurrences(of: ".", with: " ")
                    do {
                        group = try await V3RemoteRequestLeases.coalesce(key: "add_app_group_\(adjustedGroupIdentifier)") {
                            // skip add if already added into shared by other tasks
                            if let existing = self.context.sharedContext.appGroups?.first(where: { $0.groupIdentifier == adjustedGroupIdentifier }) {
                                return existing
                            }
                            try await self.context.validateLegacyReplacementAdmission()
                            let newGroup = try await DeveloperPortalProxy.shared.addAppGroup(name: name, groupIdentifier: adjustedGroupIdentifier, team: team)
                            self.context.sharedContext.appendAppGroup(newGroup)
                            self.verboseLog("[FetchProvisioningProfiles] Created new App Group.")
                            return newGroup
                        }
                    } catch {
                        self.debugLog("[FetchProvisioningProfiles] Failed to create new App Group.")
                        throw error
                    }
                }
                groups.append(group)
            }
            
            try await self.context.validateLegacyReplacementAdmission()
            try await DeveloperPortalProxy.shared.assignAppID(appID, to: Array(groups), team: team)
            let groupIDs = groups.map { $0.groupIdentifier }
            self.debugLog("[FetchProvisioningProfiles] Assigned App ID to \(groupIDs.count) App Groups.")
            
            return appID
        } catch {
            let groupIDs = Array(seenGroupIDs.isEmpty ? Set(applicationGroups.map { $0 + "." + team.identifier }) : seenGroupIDs)
            self.debugLog("[FetchProvisioningProfiles] Failed to assign or create App Groups.")
            throw error
        }
    }

    func adjustedGroupIdentifier(for groupIdentifier: String, appID: ALTAppID, targetAppBundle: ALTApplication, team: ALTTeam) async throws -> String {
        // Currently Build.xconfig for debug appends suffix as TEAMID already
        #if DEBUG
        if groupIdentifier.contains(Bundle.baseAltStoreAppGroupID) && groupIdentifier.contains(team.identifier) {
            return groupIdentifier
        }
        #endif

        let rawGroupID = groupIdentifier.hasPrefix("group.") ? String(groupIdentifier.dropFirst("group.".count)) : groupIdentifier
        let targetBundleID = targetAppBundle.bundleIdentifier
        let contextTargetBundleID = self.context.targetBundleIdentifier
        
        let matchesBundleID = rawGroupID.caseInsensitiveCompare(targetBundleID) == .orderedSame ||
                              rawGroupID.caseInsensitiveCompare(contextTargetBundleID) == .orderedSame
        let isExactCaseMatch = rawGroupID == targetBundleID || rawGroupID == contextTargetBundleID

        if matchesBundleID && !isExactCaseMatch {
            let correctedGroup = "group." + appID.bundleIdentifier
            let originalGroupWithTeam = groupIdentifier + "." + team.identifier
            
            if UserDefaults.standard.autoFixAppGroupIDs {
                return correctedGroup
            } else {
                let decision = try await self.context.handler.userCustomizationHandler.resolveAppGroupMismatch(
                    originalGroup: originalGroupWithTeam,
                    correctedGroup: correctedGroup
                )
                switch decision {
                case .correctAndProceed(let group):
                    return group
                case .keepOriginal(let group):
                    return group
                }
            }
        }

        return groupIdentifier + "." + team.identifier
    }
}

private extension FetchProvisioningProfilesOperation {
    func sanitizeAppIDName(name: String, bundleIdentifier: String) -> String {
        let sanitizedName = self.sanitizeToAscii(name)
        if !sanitizedName.isEmpty {
            return sanitizedName
        }

        return self.sanitizeToAscii(bundleIdentifier)
    }

    func sanitizeToAscii(_ string: String) -> String {
        let romanized = string.applyingTransform(.toLatin, reverse: false) ?? string

        let asciiConverted: String
        if let icuTransliterated = romanized.applyingTransform(StringTransform("Latin-ASCII"), reverse: false) {
            asciiConverted = icuTransliterated
        } else if let lossyData = romanized.data(using: .ascii, allowLossyConversion: true),
                  let lossyString = String(data: lossyData, encoding: .ascii) {
            asciiConverted = lossyString
        } else {
            asciiConverted = romanized
        }

        var result = ""
        result.reserveCapacity(min(asciiConverted.utf8.count, 50))
        var lastWasSpace = true

        for scalar in asciiConverted.unicodeScalars {
            if result.count >= 50 { break }

            if (scalar.value >= 0x30 && scalar.value <= 0x39) ||
               (scalar.value >= 0x41 && scalar.value <= 0x5A) ||
               (scalar.value >= 0x61 && scalar.value <= 0x7A) {
                result.unicodeScalars.append(scalar)
                lastWasSpace = false
            } else if !lastWasSpace {
                result.append(" ")
                lastWasSpace = true
            }
        }

        if lastWasSpace, !result.isEmpty {
            result.removeLast()
        }

        return result
    }
}
