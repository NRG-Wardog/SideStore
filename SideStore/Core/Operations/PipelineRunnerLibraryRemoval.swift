//
//  PipelineRunnerLibraryRemoval.swift
//  SideStore
//

import CoreData

extension PipelineRunner
{
    // V3_LOCAL_LIBRARY_REMOVAL_BEGIN
    // Forgetting a library entry changes only this app's local data: the two
    // existing removal steps, one durable save and the widget list. Nothing is
    // signed, provisioned or sent to the device, so it takes no account session,
    // Anisette data, certificate or device connection, and it still works after
    // any of those failed. An entry that is already gone is a finished removal.
    func removeFromLibrary(_ objectID: NSManagedObjectID, handler: PipelineExecutionHandler,
                           group: RefreshGroup) async throws {
        // Still serialized with every operation that can touch the same record.
        let ticket = try await V3ProfileTransactionLane.shared.acquire()
        defer { V3ProfileTransactionLane.shared.release(ticket) }
        let dbContext = group.dbContext
        let entry: (app: InstalledApp, bundleIdentifier: String)? = try await dbContext.perform {
            do {
                guard let app = try dbContext.existingObject(with: objectID) as? InstalledApp else {
                    throw OperationError.invalidParameters("The library entry is not an installed app.")
                }
                return (app, app.bundleIdentifier)
            } catch let error as NSError where error.domain == NSCocoaErrorDomain
                        && error.code == NSManagedObjectReferentialIntegrityError {
                return nil
            }
        }
        guard let entry else { return }
        let context = InstallAppOperationContext(
            pipelineSteps: PipelineStepDefinition.steps(for: .removeApp(entry.app)),
            bundleIdentifier: entry.bundleIdentifier, dbBackgroundContext: dbContext,
            sharedContext: group.sharedContext, handler: handler)
        context.installedApp = entry.app
        _ = try await RemoveBackupDataOperation(context: context).execute()
        _ = try await RemoveAppOperation(context: context).execute()
        // The raw store error is kept so the reply carries its domain and code.
        try await dbContext.perform {
            do { try dbContext.save() }
            catch { dbContext.rollback(); throw error }
        }
        await WidgetDataManager.publishCurrentInstalledApps(in: dbContext)
    }
    // V3_LOCAL_LIBRARY_REMOVAL_END
}
