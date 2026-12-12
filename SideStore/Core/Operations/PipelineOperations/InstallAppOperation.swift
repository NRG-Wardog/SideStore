//
//  InstallAppOperation.swift
//  AltStore
//
//  Created by Riley Testut on 6/19/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

import UserNotifications
import UIKit
import Foundation
import Network
import CoreData
import SideSign

final class InstallAppOperation: BasePipelineOperation<InstallAppOperationContext, InstalledApp>, @unchecked Sendable {
    let storeApp: StoreApp?
    
    init(context: InstallAppOperationContext, app: any AppProtocol) throws {
        self.storeApp = app as? StoreApp
        try super.init(context: context)
        self.progress.totalUnitCount = 100
    }
    
    override func execute(parentProgress: Progress?) async throws -> InstalledApp {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[InstallAppOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[InstallAppOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        try await context.validateLegacyReplacementAdmission()
        if let signed = context.resignedAppBundle { try context.validateLegacyReplacementBundle(signed, signed: true) }

        
        defer {
            self.removeRefreshedIPA()
        }
        
        guard
            let certificate = context.targetSigningCertificate,
            let resignedAppBundle = context.resignedAppBundle,
            let provisioningProfiles = context.provisioningProfiles
        else {
            throw OperationError.invalidParameters(
                "InstallAppOperation.execute: self.context.targetSigningCertificate or self.context.resignedAppBundle or self.context.provisioningProfiles is nil"
            )
        }

        #if !targetEnvironment(simulator)
        guard resignedAppBundle.provisioningProfile != nil else {
            throw OperationError.missingProvisioningProfile(reason: "Resigned app bundle '\(resignedAppBundle.bundleIdentifier)' is missing its embedded provisioning profile.")
        }
        #endif

        @Managed var appVersion = context.appVersion
        let storeBuildVersion = $appVersion.buildVersion
        
        let backgroundContext = self.context.dbBackgroundContext
        
        self.setProgress(10)
        let authTeam = try await AuthManager.shared.getAuthenticatedTeam()
        try await context.validateLegacyReplacementAdmission()
        if let binding = context.legacyReplacementBinding, authTeam.identifier != binding.teamID {
            throw OperationError.invalidParameters("The replacement installation team changed.")
        }
        do {
            let installedApp = try await installApp(
                in: backgroundContext,
                certificate: certificate,
                resignedAppBundle: resignedAppBundle,
                provisioningProfiles: provisioningProfiles,
                storeBuildVersion: storeBuildVersion,
                authTeam: authTeam
            )
            self.context.installedApp = installedApp
            await CellularRefreshManager.shared.turnOnDataIfNeeded()
            return installedApp
        } catch {
            await CellularRefreshManager.shared.turnOnDataIfNeeded()
            throw error
        }
    }
    
    private func removeRefreshedIPA() {
        guard let fileURL = self.context.installedApp?.refreshedIPAURL else { return }
        
        if FileManager.default.fileExists(atPath: fileURL.path) {
            do {
                try FileManager.default.removeItem(at: fileURL)
                debugLog("[InstallAppOperation] Removed refreshed IPA")
            } catch {
                debugLog("[InstallAppOperation] Failed to remove refreshed IPA.")
            }
        }
    }
    
    private func installApp(in backgroundContext: NSManagedObjectContext,
                            certificate: ALTCertificate,
                            resignedAppBundle: ALTApplication,
                            provisioningProfiles: [String: ALTProvisioningProfile],
                            storeBuildVersion: String?,
                            authTeam: ALTTeam) async throws -> InstalledApp
    {
        let (installedApp, isDifferentSideStore, bundleID, isSelfReinstall, isSideBackup) = try await backgroundContext.perform {
            let utis = resignedAppBundle.infoPlist[Bundle.Info.exportedUTIs] as? [[String: Any]]
            let isSideBackup = utis?.first?["UTTypeDescription"] as? String == "SideStore Backup App"
            
            if isSideBackup {
                let installedApp = try self.context.installedApp.flatMap { app in
                    backgroundContext.object(with: app.objectID) as? InstalledApp
                } ?? self.fetchOrCreateApp(
                    in: backgroundContext,
                    certificate: certificate,
                    resignedAppBundle: resignedAppBundle,
                    storeBuildVersion: storeBuildVersion,
                    authTeam: authTeam
                )
                return (installedApp, false, self.context.targetBundleIdentifier, false, true)
            }

            /* App */
            let installedApp = try self.fetchOrCreateApp(
                in: backgroundContext,
                certificate: certificate,
                resignedAppBundle: resignedAppBundle,
                storeBuildVersion: storeBuildVersion,
                authTeam: authTeam
            )
            
            let isDifferentSideStore = Self.isDifferentSideStoreContainer(installedApp, resignedAppBundle)
            if isDifferentSideStore {
                self.debugLog("[InstallAppOperation] Skipped current database update for a different SideStore container.")
            } else {
                /* App Extensions */
                let installedExtensions = try self.fetchOrCreateExtensions(
                    for: resignedAppBundle,
                    installedApp: installedApp,
                    in: backgroundContext
                )
                installedApp.appExtensions = installedExtensions
                self.context.beginInstallationHandler?(installedApp)
                self.updateActiveAppsStatus(
                    for: installedApp,
                    provisioningProfiles: provisioningProfiles,
                    in: backgroundContext
                )
            }
            
            // This preserves our data in a serilized format that will be restored at boot onyl if installtion actually completed indicated by embedded provision uuid being different.
            let isSelfReinstall = !isDifferentSideStore &&
                                   installedApp.storeApp?.bundleIdentifier.range(of: Bundle.Info.appbundleIdentifier) != nil
            if isSelfReinstall {
                if let _ = provisioningProfiles[self.context.targetBundleIdentifier],
                   let appGroup = Bundle.main.altstoreAppGroup,
                   let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) 
                {
                    let jsonURL = containerURL.appendingPathComponent("StagedSelfReinstall.json")
                    
                    // Update refreshedDate inside the transient model context
                    installedApp.refreshedDate = Date()
                    
                    // Serialize the entire InstalledApp entity with all its composition relations
                    if let stagedData = installedApp.serialize(format: .json),
                       var dict = (try? JSONSerialization.jsonObject(with: stagedData, options: [])) as? [String: Any] {
                        dict["lastBundlePath"] = Bundle.main.bundlePath
                        
                        if let finalData = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) {
                            try? finalData.write(to: jsonURL)
                            self.debugLog("[InstallAppOperation] Wrote recursively serialized staged self-reinstall metadata to JSON.")
                        }
                    }
                }
            }
            
            return (installedApp, isDifferentSideStore, self.context.targetBundleIdentifier, isSelfReinstall, false)
        }
        
        self.setProgress(30)
        
        // Read-only baseline on the same owned batch. It cannot make installation
        // retryable and an unavailable baseline never fabricates renewed lifetime.
        let beforeProfiles = isSelfReinstall || isSideBackup ? nil :
            await V3RefreshVerification.readProfiles(context.readInstalledProvisioningProfiles)
        let expectedProfiles = resignedAppBundle.allAppBundles.compactMap { $0.provisioningProfile }

        // Self-reinstall background suspension
        if isSelfReinstall {
            self.handleSelfReinstallation(for: installedApp)
        }
        
        // The new read-only baseline may suspend or be cancelled. Recheck the
        // owned request immediately before the first installation dispatch.
        try Task.checkCancellation()
        try context.profileMutationAdmission?()
        try await context.validateLegacyReplacementAdmission()
        try context.validateLegacyReplacementBundle(resignedAppBundle, signed: true)
        let admissionDate = Date()
        guard certificate.x509.expiryDate > admissionDate,
              expectedProfiles.allSatisfy({ $0.expirationDate > admissionDate }) else {
            throw OperationError.invalidParameters("The selected signing lifetime expired before installation began.")
        }
        let dispatched = V3RefreshVerification(installAcknowledged: false)
        context.refreshVerification = dispatched
        context.recordRefreshVerification?(dispatched)
        // Phase 2: App installation
        if UserDefaults.standard.preferResignedIPA {
            try await installIPA(bundleID)
        } else {
            try await installAppBundle(bundleID, appName: resignedAppBundle.fileURL.lastPathComponent)
        }
        
        // Native install acknowledged. Preserve this independently of subsequent
        // readback or bookkeeping. Self replacement may exit before observation;
        // only the nonself path below can compare profile-store lifetime here.
        let acknowledged = V3RefreshVerification()
        context.refreshVerification = acknowledged
        context.recordRefreshVerification?(acknowledged)

        if !isSelfReinstall && !isSideBackup {
            let afterProfiles = await V3RefreshVerification.readProfiles(context.readInstalledProvisioningProfiles)
            if expectedProfiles.count == resignedAppBundle.allAppBundles.count,
               let certificateData = certificate.x509.data, !certificateData.isEmpty {
                let verified = V3RefreshVerification.evaluate(expected: expectedProfiles,
                    before: beforeProfiles, after: afterProfiles,
                    certificateSerial: certificate.x509.serialNumber,
                    certificateExpiry: certificate.x509.expiryDate, certificateData: certificateData)
                context.refreshVerification = verified
                context.recordRefreshVerification?(verified)
            }
        }

        if !isDifferentSideStore && !isSelfReinstall && !isSideBackup {
            // Capture what the signer actually installed, separately from the
            // original source payload. Never write a generation into source cache.
            let identity = await backgroundContext.perform {
                self.acknowledgedReuseMainIdentity(for: installedApp, signedBundle: resignedAppBundle,
                                                  certificate: certificate)
            }
            V3ValidatedReuseMainRegistry.didAcknowledgeInstall(identity,
                original: context.bundleIdentifier, resigned: resignedAppBundle.bundleIdentifier)
        }

        self.setProgress(90)
        
        // Phase 3: Post-install CoreData write — update refreshedDate
        if !isDifferentSideStore && !isSelfReinstall && !isSideBackup {
            await backgroundContext.perform {
                installedApp.refreshedDate = Date()
            }
        }
        
        // V3_LEGACY_REPLACEMENT_POST_ACK_SAVE_V1: later cache/cleanup steps may
        // observe cancellation. Commit the already acknowledged replacement now;
        // no admission check may abandon this owned accounting after dispatch.
        if context.legacyReplacementBinding != nil {
            do {
                try await backgroundContext.perform {
                    try V3MutationPersistencePolicy.persistResult(hasChanges: backgroundContext.hasChanges) {
                        try backgroundContext.save()
                    }
                }
            } catch {
                // The device mutation already happened; a failed durable write is
                // a persistence outcome, never another installation request.
                throw V3RefreshFailureBoundary.refreshRecordUpdate.preserving(error)
            }
        }

        self.setProgress(100)
        return installedApp
    }
    
    // Run on the InstalledApp managed-object queue, only after native ACK.
    // This records local installation history; it does not read the live device.
    private func acknowledgedReuseMainIdentity(for app: InstalledApp, signedBundle: ALTApplication,
                                               certificate: ALTCertificate) -> V3ValidatedReuseMainRegistry.AcknowledgedIdentity? {
        guard context.validatedReuseMain, context.useMainProfile,
              app.bundleIdentifier == context.bundleIdentifier,
              app.resignedBundleIdentifier == signedBundle.bundleIdentifier,
              let fingerprint = app.appBundleFingerprint, !fingerprint.isEmpty,
              fingerprint == context.appBundleFingerprint,
              AppBundleFingerprint.computeOriginalCacheKey(for: app.fileURL) == fingerprint,
              let sourceDigest = AppBundleFingerprint.compute(for: app.fileURL),
              let profile = signedBundle.provisioningProfile,
              let generation = signedBundle.infoPlist[V3ValidatedReuseMainRegistry.generationKey] as? String,
              let certificateDER = certificate.x509.data, !certificateDER.isEmpty,
              profile.certificates.contains(where: { $0.data == certificateDER }),
              let mainApplicationID = signedBundle.entitlements[ALTEntitlement.applicationIdentifier] as? String,
              mainApplicationID == profile.entitlements[ALTEntitlement.applicationIdentifier] as? String,
              app.team?.identifier == profile.teamIdentifier else { return nil }
        var extensionIdentities: [String: String] = [:]
        for ext in app.appExtensions {
            guard extensionIdentities.updateValue(ext.resignedBundleIdentifier, forKey: ext.bundleIdentifier) == nil else { return nil }
        }
        guard Set(extensionIdentities.values) == Set(signedBundle.appExtensions.map { $0.bundleIdentifier }),
              extensionIdentities.count == signedBundle.appExtensions.count else { return nil }
        var reused = Set<String>()
        for ext in signedBundle.appExtensions {
            guard ext.provisioningProfile?.data == profile.data,
                  ext.entitlements[ALTEntitlement.applicationIdentifier] as? String == mainApplicationID,
                  ext.entitlements[ALTEntitlement(rawValue: "com.apple.developer.team-identifier")] as? String == profile.teamIdentifier else { return nil }
            reused.insert(ext.bundleIdentifier)
        }
        let identity = V3ValidatedReuseMainRegistry.AcknowledgedIdentity(
            original: app.bundleIdentifier, resigned: app.resignedBundleIdentifier,
            sourceFingerprint: fingerprint, sourceDigest: sourceDigest,
            profileUUID: profile.uuid, generation: generation, teamID: profile.teamIdentifier,
            certificateDER: certificateDER, extensionIdentities: extensionIdentities,
            reusedExtensionIdentifiers: reused)
        return identity.isWellFormed ? identity : nil
    }

    private static func isDifferentSideStoreContainer(_ installedApp: InstalledApp, _ resignedAppBundle: ALTApplication) -> Bool {
        return ((installedApp.bundleIdentifier == StoreApp.altstoreAppID) || resignedAppBundle.isAltStoreApp) &&
                (resignedAppBundle.bundleIdentifier != installedApp.resignedBundleIdentifier)
    }

    private func fetchOrCreateApp(in backgroundContext: NSManagedObjectContext,
                                  certificate: ALTCertificate,
                                  resignedAppBundle: ALTApplication,
                                  storeBuildVersion: String?,
                                  authTeam: ALTTeam) throws -> InstalledApp
    {
        guard let appBundleFingerprint = self.context.appBundleFingerprint else {
            throw OperationError.invalidParameters("InstallAppOperation: context.appBundleFingerprint is nil. CacheAppOperation must guarantee a fingerprint reference.")
        }
        
        let target = self.context.targetBundleIdentifier
        let predicate = NSPredicate(
            format: "(%K == %@) OR (%K == %@)",
            #keyPath(InstalledApp.customBundleIdentifier), target,
            #keyPath(InstalledApp.resignedBundleIdentifier), resignedAppBundle.bundleIdentifier
        )
        let customCertSerial = self.context.overrideSigningCertificate?.serialNumber
        let installedApp = try InstalledApp.first(
                                satisfying: predicate,
                                in: backgroundContext
                            ) ?? InstalledApp(
                                resignedAppBundle: resignedAppBundle,
                                originalBundleIdentifier: self.context.bundleIdentifier,
                                certificateSerialNumber: customCertSerial,
                                storeBuildVersion: storeBuildVersion,
                                context: backgroundContext
                            )
        if !Self.isDifferentSideStoreContainer(installedApp, resignedAppBundle) {
            installedApp.update(
                resignedAppBundle: resignedAppBundle,
                certificateSerialNumber: customCertSerial,
                storeBuildVersion: storeBuildVersion
            )
            installedApp.certificateStatus = self.context.targetCertStatus ?? installedApp.certificateStatus
            installedApp.customBundleIdentifier = context.customBundleIdentifier
            installedApp.useMainProfile = context.useMainProfile
            installedApp.appBundleFingerprint = appBundleFingerprint
            let teamPredicate = NSPredicate(format: "%K == %@", #keyPath(Team.identifier), authTeam.identifier)
            if let team = Team.first(satisfying: teamPredicate, in: backgroundContext) {
                installedApp.team = team
            }
            if let storeApp {
                let storeAppInContext = backgroundContext.object(with: storeApp.objectID) as? StoreApp
                installedApp.storeApp = storeAppInContext
                
                if let contextTrack = self.context.releaseTrack {
                    // 1. If we downloaded a version with a known release track, overwrite the track record
                    installedApp.releaseTrack = contextTrack
                } else if installedApp.releaseTrack == nil {
                    // 2. Backward compatibility: if track was empty, initialize it with the store's active track
                    if let trackEntity = storeAppInContext?.latestSupportedVersion?.releaseTrack {
                        installedApp.releaseTrack = trackEntity
                    }
                }
            }
            // update alternate icon
            switch context.alternateIconMode {
                case .set(let alternateIconURL):
                    guard FileManager.default.fileExists(atPath: alternateIconURL.path) else { break }
                    installedApp.hasAlternateIcon = true
                    guard alternateIconURL != installedApp.alternateIconURL else { break }
                    do {
                        try FileManager.default.copyItem(
                            at: alternateIconURL,
                            to: installedApp.alternateIconURL,
                            shouldReplace: true
                        )
                        self.debugLog("[InstallAppOperation] Copied alternate icon.")
                    } catch {
                        self.debugLog("[InstallAppOperation] Failed to copy alternate icon.")
                    }
                case .remove:
                    try? FileManager.default.removeItem(at: installedApp.alternateIconURL)
                    installedApp.hasAlternateIcon = false
                case .preserve:
                    break
            }

            if let overrideProfile = self.context.overrideProvisioningProfile {
                ProfileManager.shared.assignProfile(uuid: overrideProfile.uuid, for: installedApp.bundleIdentifier)
                self.debugLog("[InstallAppOperation] Assigned provisioning profile to installed app.")
            }
        }

        return installedApp
    }

    private func fetchOrCreateExtensions(for resignedAppBundle: ALTApplication,
                                         installedApp: InstalledApp,
                                         in backgroundContext: NSManagedObjectContext) throws -> Set<InstalledExtension>
    {
        guard let targetAppBundle = self.context.targetAppBundle else {
            throw OperationError.invalidParameters("InstallAppOperation: targetAppBundle is missing in context.")
        }

        let originalExtensionsByFilename = Dictionary(
            targetAppBundle.appExtensions.map { ($0.fileURL.lastPathComponent, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var installedExtensions = Set<InstalledExtension>()
        
        for resignedAppExtensionBundle in resignedAppBundle.appExtensions {
            let filename = resignedAppExtensionBundle.fileURL.lastPathComponent
            guard let originalExtension = originalExtensionsByFilename[filename] else {
                throw OperationError.invalidParameters("InstallAppOperation: extension '\(filename)' not found in targetAppBundle.")
            }
            
            let targetParentBundleID = context.targetBundleIdentifier
            let resignedParentBundleID = resignedAppBundle.bundleIdentifier
            
            let originalAppExBundleID = originalExtension.bundleIdentifier
            let resignedBundleID = resignedAppExtensionBundle.bundleIdentifier
            var customAppExBundleID: String? = nil
            if context.customBundleIdentifier != nil {
                // V3_CLONE_EXTENSION_IDENTITY_V1: rebase only the leading parent
                // component. A global replacement also rewrites a suffix that
                // repeats the parent identifier, installing the extension under
                // the wrong identity. Fail closed when the appex is not a child.
                guard let rebased = V3ExtensionIdentifier.rebase(resignedBundleID,
                    from: resignedParentBundleID, to: targetParentBundleID) else {
                    throw OperationError.invalidApp(
                        reason: "The signed extension identity does not start with its parent bundle identifier.")
                }
                customAppExBundleID = rebased
            }
            
            self.debugLog("[InstallAppOperation] Extension bundle mapping resolved.")
            
            let installedExtension = try installedApp.appExtensions
                                            .first(where: { $0.resignedBundleIdentifier == resignedBundleID })
                                        ?? InstalledExtension(
                                            resignedAppExtensionBundle: resignedAppExtensionBundle,
                                            originalBundleIdentifier: originalAppExBundleID,
                                            context: backgroundContext
                                        )
            installedExtension.customBundleIdentifier = customAppExBundleID
            installedExtension.update(resignedAppExtensionBundle: resignedAppExtensionBundle)
            installedExtensions.insert(installedExtension)
        }

        return installedExtensions
    }

    private func updateActiveAppsStatus(for installedApp: InstalledApp,
                                        provisioningProfiles: [String: ALTProvisioningProfile],
                                        in backgroundContext: NSManagedObjectContext
    ){
        if let sideloadedAppsLimit = UserDefaults.standard.activeAppsLimit,
               provisioningProfiles.contains(where: { $1.isFreeProvisioningProfile == true })
        {
            // When installing these new profiles, AltServer will remove all non-active profiles to ensure we remain under limit.
            let fetchRequest = InstalledApp.activeAppsFetchRequest()
            fetchRequest.includesPendingChanges = false
            
            // Only free-cert-signed apps count against the free limit
            var activeApps = InstalledApp.fetch(fetchRequest, in: backgroundContext)
                                         .filter { ($0.team?.type ?? .unknown) == .free }
            
            if !activeApps.contains(installedApp) {
                let activeAppsCount = activeApps.map { $0.requiredActiveSlots }.reduce(0, +)
                
                let availableActiveApps = max(sideloadedAppsLimit - activeAppsCount, 0)
                if installedApp.requiredActiveSlots <= availableActiveApps {
                    // This app has not been explicitly activated, but there are enough slots available,
                    // so implicitly activate it.
                    installedApp.isActive = true
                    activeApps.append(installedApp)
                } else {
                    installedApp.isActive = false
                }
            }
        } else {
            installedApp.isActive = true
        }
    }
        
    private func suspendToHomeScreen() async {
        let handler = self.context.handler.installAppHandler
        await handler.suspendToHomeScreen()
    }

    private func handleSelfReinstallation(for installedApp: InstalledApp) {
        // Stop keepalive background services unconditionally so the process can suspend cleanly
        BackgroundServiceManager.stop()

        // Reinstalling ourself will hang until we leave the app, so we need to exit it without force closing
        Task.detached {
            let bgTaskID = await MainActor.run {
                UIApplication.shared.beginBackgroundTask(withName: "SelfReinstall", expirationHandler: nil)
            }
            defer {
                if bgTaskID != .invalid {
                    Task { @MainActor in UIApplication.shared.endBackgroundTask(bgTaskID) }
                }
            }

            try? await Task.sleep(nanoseconds: AppConstants.Installation.selfInstallSuspendDelayNs)

            let handler = self.context.handler.installAppHandler
            guard await handler.isAppInForeground() else {
                self.debugLog("[InstallAppOperation] We are not in the foreground, let's not do anything")
                return
            }
            
            let delaySeconds = AppConstants.Installation.selfInstallSuspendDelayNs / 1_000_000_000
            self.debugLog("[InstallAppOperation] We are still installing after \(delaySeconds) seconds")
            
            await self.suspendToHomeScreen()

            // #if !os(tvOS)
            // let settings = await UNUserNotificationCenter.current().notificationSettings()
            // switch settings.authorizationStatus {
            //     case .authorized, .ephemeral, .provisional:
            //         self.verboseLog("[InstallAppOperation] Notifications are enabled")
            //
            //         let content = UNMutableNotificationContent()
            //         content.title = "Refreshing..."
            //         content.body = "SideStore will automatically move to the homescreen to finish refreshing!"
            //         let notification = UNNotificationRequest(identifier: Bundle.Info.appbundleIdentifier + ".FinishRefreshNotification", content: content, trigger: UNTimeIntervalNotificationTrigger(timeInterval: 2, repeats: false))
            //         try? await UNUserNotificationCenter.current().add(notification)
            //         
            //         await self.suspendToHomeScreen()
            //
            //     default:
            //         self.verboseLog("[InstallAppOperation] Notifications are not enabled")
            //
            //         await withTaskGroup(of: Void.self) { group in
            //             group.addTask { await handler.requestBackgroundSuspension() }
            //             group.addTask { try? await Task.sleep(nanoseconds: 5_000_000_000) }
            //             _ = await group.next()
            //             group.cancelAll()
            //         }
            //         await self.suspendToHomeScreen()
            //     }
            // #else
            // NotificationCenter.default.post(name: NSNotification.Name("TVTopShelfItemsDidChangeNotification"), object: nil)
            // await handler.requestBackgroundSuspension()
            // await self.suspendToHomeScreen()
            // #endif
        }
    }
    

}
