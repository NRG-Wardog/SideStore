//
//  DatabaseManager.swift
//  AltStore
//
//  Created by Riley Testut on 5/20/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

import CoreData

import SideSign

extension CFNotificationName
{
    fileprivate static let willMigrateDatabase = CFNotificationName("com.rileytestut.AltStore.WillMigrateDatabase" as CFString)
}

private let ReceivedWillMigrateDatabaseNotification: @convention(c) (CFNotificationCenter?, UnsafeMutableRawPointer?, CFNotificationName?, UnsafeRawPointer?, CFDictionary?) -> Void = { (center, observer, name, object, userInfo) in
    DatabaseManager.shared.receivedWillMigrateDatabaseNotification()
}

// V3_DATABASE_STARTUP_OUTCOME_V1: finite process-local diagnostics only.
// This reports the end of an attempt, not permanent database corruption.
// No Error, path, account, store URL, or error description is retained.
enum V3DatabaseStartupFailure: String, Error, Sendable, CaseIterable {
    case databaseLayoutBlocked, databaseLayoutConflict, databaseAppGroupUnavailable
    case databasePersistenceFailed, databaseStartupFailed
    case databaseHostBundleUnavailable, databaseHostProfileUnavailable, databaseModelUnrecognized
    case databaseMigrationPathUnavailable, databaseMigrationFailed, databaseSaveFailed
}

// Preserve existing local DatabaseError codes/reasons for callers, but only
// the typed cause is retained by the startup outcome or sent to the host.
struct V3DatabaseStartupGuardFailure: Error, CustomNSError, LocalizedError, Sendable {
    let cause: V3DatabaseStartupFailure
    let underlying: DatabaseError
    static var errorDomain: String { DatabaseError.errorDomain }
    var errorCode: Int { underlying.errorCode }
    var errorDescription: String? { underlying.errorDescription }
    var failureReason: String? { underlying.failureReason }
}

// V3_DATABASE_OBSERVED_FAILURE_V1: a local error wrapper; only its finite cause
// crosses the startup diagnostic boundary. Original errors remain local.
struct V3DatabaseStartupObservedFailure: Error, Sendable {
    let cause: V3DatabaseStartupFailure
    let underlying: any Error

    static func observing<T>(_ cause: V3DatabaseStartupFailure,
                             operation: () throws -> T) throws -> T {
        do { return try operation() }
        catch {
            if error is CancellationError { throw error }
            throw Self(cause: cause, underlying: error)
        }
    }
}
// V3_DATABASE_OBSERVED_FAILURE_END

struct V3DatabaseStartupOutcome: Sendable {
    enum Phase: String, Sendable { case waiting, selectingStore, loadingStore, preparingDatabase, ready, failed }
    private(set) var phase: Phase = .waiting
    private(set) var failure: V3DatabaseStartupFailure?
    private(set) var events: [String] = ["database_startup=waiting"]

    mutating func transition(_ next: Phase) {
        phase = next
        if next != .failed { failure = nil }
        events.append("database_startup=\(next.rawValue)")
        if events.count > 16 { events.removeFirst(events.count - 16) }
    }

    mutating func fail(_ cause: V3DatabaseStartupFailure) {
        failure = cause
        transition(.failed)
        events.append("database_startup_cause=\(cause.rawValue)")
        if events.count > 16 { events.removeFirst(events.count - 16) }
    }

    var logTail: String { events.joined(separator: "\n") }
}
// V3_DATABASE_STARTUP_OUTCOME_END

public class DatabaseManager: @unchecked Sendable
{
    public static private(set) var shared = DatabaseManager()
    
    public let persistentContainer: PersistentContainer
    
    private let lock = NSLock()
    private var _isStarted = false
    private var _startupOutcome = V3DatabaseStartupOutcome()
    var startupOutcome: V3DatabaseStartupOutcome { self.lock.withLock { self._startupOutcome } }
    public var isStarted: Bool {
        self.lock.withLock { self._isStarted }
    }
    
    private var startTask: Task<Void, Error>?
    
    private let coordinator = NSFileCoordinator()
    private let coordinatorQueue = OperationQueue()
    
    private var ignoreWillMigrateDatabaseNotification = false

    private init()
    {
        self.persistentContainer = PersistentContainer(name: AppConstants.Database.name, bundle: Bundle(for: DatabaseManager.self))
        self.persistentContainer.preferredMergePolicy = MergePolicy()
        
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), observer, ReceivedWillMigrateDatabaseNotification, CFNotificationName.willMigrateDatabase.rawValue, nil, .deliverImmediately)
    }
    
    public class func deleteDatabase() -> Bool
    {
        return MaintenanceManager.shared.performDatabaseResetIfSafe {
            // delete existing database and start fresh if required
            do {
                let container = Self.shared.persistentContainer
            
                var databaseStore = container.persistentStoreCoordinator.persistentStores.first
                let databaseStoreURL = databaseStore?.url ?? container.persistentStoreDescriptions.first?.url ?? PersistentContainer.defaultDirectoryURL().appendingPathComponent(AppConstants.Database.fileName)
            
                // Reset the managed object context
                Self.shared.persistentContainer.viewContext.reset()

                // Remove all existing persistent stores
                for store in Self.shared.persistentContainer.persistentStoreCoordinator.persistentStores {
                    try? Self.shared.persistentContainer.persistentStoreCoordinator.remove(store)
                }

                // Now destroy the persistent store
                if FileManager.default.fileExists(atPath: databaseStoreURL.path) {
                    try Self.shared.persistentContainer.persistentStoreCoordinator.destroyPersistentStore(
                        at: databaseStoreURL,
                        ofType: NSSQLiteStoreType,
                        options: nil
                    )
                    try? FileManager.default.removeItem(at: databaseStoreURL)
                }
                
                debugLog("\nDatabase Delete: SUCCEEDED\n")
                return true
            } catch {
                debugLog("\nDatabase Delete request FAILED: \(error)\n")
                return false
            }
        }
    }
    
    public class func recreateDatabase() {
        guard Self.deleteDatabase() else { return }
        Self.shared = DatabaseManager()
    }

    public func start() async throws
    {
        if self.isStarted { return }
        
        let task = self.lock.withLock {
            if let startTask { return startTask }
            self._startupOutcome.transition(.selectingStore)
            let task = Task<Void, Error>.detached(priority: .userInitiated) {
                do {
                    try await self.performStart()
                    self.lock.withLock {
                        self._isStarted = true
                        self._startupOutcome.transition(.ready)
                    }
                } catch {
                    self.lock.withLock {
                        let cause = (error as? V3DatabaseStartupObservedFailure)?.cause ??
                            (error as? V3DatabaseStartupGuardFailure)?.cause ??
                            (self._startupOutcome.phase == .loadingStore ? .databasePersistenceFailed : .databaseStartupFailed)
                        self._startupOutcome.fail(cause)
                        // Only the owning task clears itself. Awaiters of an old
                        // failed attempt must not clear a newer explicit retry.
                        self.startTask = nil
                    }
                    // Local launch callers still receive the original typed
                    // DatabaseError and retain their existing safe UI handling.
                    if let observed = error as? V3DatabaseStartupObservedFailure {
                        throw observed.underlying
                    }
                    if let guarded = error as? V3DatabaseStartupGuardFailure {
                        throw guarded.underlying
                    }
                    throw error
                }
            }
            self.startTask = task
            return task
        }
        
        try await task.value
    }


    private func performStart() async throws
    {
        // Resolve existing storage before Core Data can create or migrate it.
        if self.persistentContainer.persistentStoreCoordinator.persistentStores.isEmpty {
            try MaintenanceManager.shared.preparePersistentStoreURLs(in: self.persistentContainer)
        }
        self.lock.withLock { self._startupOutcome.transition(.loadingStore) }
        if self.persistentContainer.isMigrationRequired
        {
            // Quit any other running AltStore processes to prevent concurrent database access during and after migration.
            self.ignoreWillMigrateDatabaseNotification = true
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), .willMigrateDatabase, nil, nil, true)
        }

        // EMBEDDED_SIDESTORE_STARTUP_FIX_V1: retry preparation without reattaching SQLite.
        if self.persistentContainer.persistentStoreCoordinator.persistentStores.isEmpty {
            try await self.persistentContainer.loadPersistentStores()
        } else {
            debugLog("[SIDESTORE_STARTUP] reusing_attached_persistent_store_after_startup_failure")
        }
        self.lock.withLock { self._startupOutcome.transition(.preparingDatabase) }
        try await self.prepareDatabase()
    }

    public func purgeLoggedErrors(before date: Date? = nil) async throws
    {
        try await self.persistentContainer.performBackgroundTask { context in
            let predicate = date.map { NSPredicate(format: "%K <= %@", #keyPath(LoggedError.date), $0 as NSDate) }
            let loggedErrors = LoggedError.all(satisfying: predicate, in: context, requestProperties: [\.returnsObjectsAsFaults: true])
            loggedErrors.forEach { context.delete($0) }
            try context.save()
        }
    }

    
    public func updateFeaturedSortIDs() async
    {
        let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy // DON'T use our custom merge policy, because that one ignores changes to featuredSortID.
        await context.performAsync {
            do
            {
                // Randomize source order
                let fetchRequest = Source.fetchRequest()
                let sources = try context.fetch(fetchRequest)
                
                for source in sources
                {
                    source.featuredSortID = UUID().uuidString
                }
                
                try context.save()
            }
            catch
            {
                debugLog("Failed to update source order. \(error.localizedDescription)")
            }
            
            do
            {
                // Randomize app order
                let fetchRequest = StoreApp.fetchRequest()
                let apps = try context.fetch(fetchRequest)
                
                for app in apps
                {
                    app.featuredSortID = UUID().uuidString
                }
                
                try context.save()
            }
            catch
            {
                debugLog("Failed to update app order. \(error.localizedDescription)")
            }
        }
    }


    public var viewContext: NSManagedObjectContext {
        return self.persistentContainer.viewContext
    }
    
    public func activeAccount(in context: NSManagedObjectContext = DatabaseManager.shared.viewContext) -> Account?
    {
        let predicate = NSPredicate(format: "%K == YES", #keyPath(Account.isActiveAccount))
        
        let activeAccount = Account.first(satisfying: predicate, in: context)
        return activeAccount
    }
    
    public func activeTeam(in context: NSManagedObjectContext = DatabaseManager.shared.viewContext) -> Team?
    {
        let predicate = NSPredicate(format: "%K == YES", #keyPath(Team.isActiveTeam))
        
        let activeTeam = Team.first(satisfying: predicate, in: context)
        return activeTeam
    }

    private func prepareDatabase() async throws
    {
        guard !Bundle.isAppExtension() else { return }
        
        let context = self.persistentContainer.newBackgroundContext()
        try await context.perform {
            guard let localAppBundle = ALTApplication(fileURL: Bundle.Info.activeBundleURL) else {
                throw V3DatabaseStartupObservedFailure(cause: .databaseHostBundleUnavailable,
                    underlying: ALTError.invalidApp(reason: "Unable to read the active LiveContainer application bundle."))
            }
            
            #if !targetEnvironment(simulator)
            guard localAppBundle.provisioningProfile != nil else {
                throw V3DatabaseStartupObservedFailure(cause: .databaseHostProfileUnavailable,
                    underlying: ALTError.invalidApp(reason: "The active LiveContainer bundle has no readable provisioning profile."))
            }
            #endif
            
            let altStoreSource: Source
            
            if let source = Source.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(Source.identifier), Source.altStoreIdentifier), in: context)
            {
                altStoreSource = source
            }
            else
            {
                altStoreSource = Source.makeAltStoreSource(in: context)
            }
            
            // Make sure to always update source URL to be current.
            try! altStoreSource.setSourceURL(Source.altStoreSourceURL)
            
            let storeApp: StoreApp
            
            if let app = StoreApp.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(StoreApp.bundleIdentifier), StoreApp.altstoreAppID), in: context)
            {
                storeApp = app
            }
            else
            {
                storeApp = StoreApp.makeAltStoreApp(version: localAppBundle.version, buildVersion: nil, in: context)
                storeApp.source = altStoreSource
            }
                        
            let serialNumber = CertificateManager.shared.getSigningCertificate(at: Bundle.Info.activeBundleURL)?.serialNumber
            
            let installedApp: InstalledApp
            
            if let app = storeApp.installedApp
            {
                installedApp = app
            }
            else
            {
                //TODO: Support build versions.
                // For backwards compatibility reasons, we cannot use localApp's buildVersion as storeBuildVersion,
                // or else the latest update will _always_ be considered new because we don't use buildVersions in our source (yet).
                installedApp = try InstalledApp(
                    resignedAppBundle: localAppBundle,
                    originalBundleIdentifier: StoreApp.altstoreAppID,
                    certificateSerialNumber: serialNumber,
                    storeBuildVersion: nil,
                    context: context
                )
                
                // figure out if the current AltStoreApp is signed with "Use Main Profie" option
                // by checking if the first extension's entitlement's application-identifier matches current one
                repeat {
                    guard let pluginURL = Bundle.main.builtInPlugInsURL else {
                        installedApp.useMainProfile = true
                        break
                    }
                    guard let pluginFolders = try? FileManager.default.contentsOfDirectory(at: pluginURL, includingPropertiesForKeys: nil) else {
                        installedApp.useMainProfile = true
                        break
                    }
                    
                    guard let pluginFolder = pluginFolders.first, let altPluginAppBundle = ALTApplication(fileURL: pluginFolder) else {
                        installedApp.useMainProfile = true
                        break
                    }
                    
                    let entitlements = altPluginAppBundle.entitlements
                    guard let appId = entitlements[ALTEntitlement.applicationIdentifier] as? String else {
                        installedApp.useMainProfile = false
                        debugLog("no ALTEntitlementApplicationIdentifier???")
                        break
                    }
                    
                    if appId.hasSuffix(Bundle.Info.activeBundleIdentifier) {
                        installedApp.useMainProfile = true
                    } else {
                        installedApp.useMainProfile = false
                    }
                    
                    
                } while(false)
                
                installedApp.storeApp = storeApp
                // Persist the release track for newly created self-app entries
                if installedApp.releaseTrack == nil,
                   let trackEntity = storeApp.latestSupportedVersion?.releaseTrack {
                    installedApp.releaseTrack = trackEntity
                }
            }
            
            /* App Extensions */
            var installedExtensions = Set<InstalledExtension>()
            
            for appExtension in localAppBundle.appExtensions
            {
                let resignedBundleID = appExtension.bundleIdentifier
                // Rebase only the leading host component; an extension suffix that
                // repeats the host ID is part of the extension's own identity.
                let originalBundleID = V3ExtensionIdentifier.rebase(resignedBundleID, from: localAppBundle.bundleIdentifier, to: StoreApp.altstoreAppID) ?? resignedBundleID
                
                let installedExtension: InstalledExtension
                
                if let appExtension = installedApp.appExtensions.first(where: { $0.bundleIdentifier == originalBundleID })
                {
                    installedExtension = appExtension
                }
                else
                {
                    installedExtension = try InstalledExtension(resignedAppExtensionBundle: appExtension, originalBundleIdentifier: originalBundleID, context: context)
                }
                
                installedExtension.update(resignedAppExtensionBundle: appExtension)
                
                installedExtensions.insert(installedExtension)
            }
            
            installedApp.appExtensions = installedExtensions
            
            let bundleURL = Bundle.Info.activeBundleURL
            let altstoreAppID = StoreApp.altstoreAppID
            let extensionBundleIDMap = installedExtensions.reduce(into: [String: String]()) { dict, ext in
                dict[ext.resignedBundleIdentifier] = ext.bundleIdentifier
            }
            
            FileManager.default.prepareTemporaryURL { temporaryFileURL in
                do {
                    try FileManager.default.copyItem(at: bundleURL, to: temporaryFileURL)
                    
                    guard let tempAppBundle = ALTApplication(fileURL: temporaryFileURL) else { throw ALTError(.invalidApp) }
                    try tempAppBundle.updateInfoPlist(with: [kCFBundleIdentifierKey as String: altstoreAppID])
                    
                    for appExtension in tempAppBundle.appExtensions {
                        guard let originalBundleID = extensionBundleIDMap[appExtension.bundleIdentifier] else { throw ALTError(.invalidApp) }
                        try appExtension.updateInfoPlist(with: [kCFBundleIdentifierKey as String: originalBundleID])
                    }
                    
                    let (signature, _) = try CacheAppOperation.cachePayload(for: temporaryFileURL)
                    installedApp.appBundleFingerprint = signature
                } catch {
                    debugLog("SideStore payload cache verification failed; details omitted.")
                }
            }
            
            let cachedRefreshedDate = installedApp.refreshedDate
                        
            // Must go after comparing versions to see if we need to update our cached AltStore app bundle.
            self.reconcileSelfFromSelfBinary(installedApp: installedApp, localAppBundle: localAppBundle, serialNumber: serialNumber)
            
            if installedApp.refreshedDate < cachedRefreshedDate
            {
                // The running binary may predate the last recorded refresh, so
                // keep the newer informational refresh date. Never restore a
                // cached expiration: the embedded profile is the only authority
                // for this installed binary's lifetime, and a cached date must
                // not extend an already expired observation.
                installedApp.refreshedDate = cachedRefreshedDate
            }
            
            try V3DatabaseStartupObservedFailure.observing(.databaseSaveFailed) {
                try context.save()
            }
        }
        
        // V3_HEADLESS_FEATURED_SORT_SKIP_V1: this embedded process has no Featured UI consumer.
    }
    
    private func reconcileSelfFromSelfBinary(installedApp: InstalledApp, localAppBundle: ALTApplication, serialNumber: String?) {
        debugLog("[DatabaseManager] reconcileSelfFromSelfBinary: Started for '\(localAppBundle.name)' (\(localAppBundle.bundleIdentifier)).")
        var binaryCertSerial: String? = nil
        defer {
            debugLog("""
            [DatabaseManager] reconcileSelfFromSelfBinary: Completed
              • name: '\(installedApp.name)'
              • bundleID: '\(installedApp.bundleIdentifier)'
              • version: '\(installedApp.version)'
              • buildVersion: '\(installedApp.buildVersion)'
              • refreshedDate: \(installedApp.refreshedDate)
              • expirationDate: \(installedApp.expirationDate)
              • installCertSerial: '\(installedApp.certificateSerialNumber ?? "nil")'
              • binaryCertSerial: '\(binaryCertSerial ?? "nil")'
              • binaryCertStatus: \(installedApp.certificateStatus)
            
            """)
        }
        
        installedApp.name = localAppBundle.name
        installedApp.resignedBundleIdentifier = localAppBundle.bundleIdentifier
        installedApp.version = localAppBundle.version
        installedApp.buildVersion = localAppBundle.buildVersion
        
        var status: CertificateStatus = .valid(isCrossSigned: false)
        if let binaryCert = CertificateManager.shared.getSigningCertificate(at: localAppBundle.fileURL) {
            binaryCertSerial = binaryCert.serialNumber
            CertificateManager.shared.saveX509Certificate(binaryCert)
            if binaryCert.expiryDate <= Date() {
                status = .expired
            }
        }
        
        let effectiveSerial = binaryCertSerial ?? serialNumber
        installedApp.certificateSerialNumber = effectiveSerial
        
        let activeKeychainSerial = CertificateManager.shared.activeCertificate?.serialNumber
        let isCross = (activeKeychainSerial != nil && !activeKeychainSerial!.isEmpty && effectiveSerial != nil && effectiveSerial != activeKeychainSerial)
        if case .valid = status {
            status = .valid(isCrossSigned: isCross)
        }
        installedApp.certificateStatus = status
        
        if let provisioningProfile = localAppBundle.provisioningProfile {
            installedApp.refreshedDate = provisioningProfile.creationDate
            installedApp.expirationDate = provisioningProfile.expirationDate
        }
    }
    
    fileprivate func receivedWillMigrateDatabaseNotification()
    {
        defer { self.ignoreWillMigrateDatabaseNotification = false }

        // Ignore notifications sent by the current process.
        guard !self.ignoreWillMigrateDatabaseNotification else { return }

        exit(104)
    }
}
