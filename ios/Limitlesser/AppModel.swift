import Foundation
import Observation
import SwiftData

/// Root composition: owns configuration, networking, and sync machinery.
@Observable @MainActor
final class AppModel {
    let appLanguage: AppLanguagePreferences
    let serverConfig: ServerConfig
    let api: APIClient
    let discovery: Discovery
    let sync: SyncEngine
    let permissions: PermissionsManager
    let pendantPreferences: PendantPreferences
    let pendantDeviceStatus: PendantDeviceStatus
    let pendantImportReceipts: PendantImportReceiptStore
    let pendantActiveImportSidecar: PendantActiveImportSidecarStore
    let pendantImportFailureHistory: PendantImportFailureHistoryStore
    let pendantCleanup: PendantCleanupCoordinator
    let pendantHighlightBackfill: PendantHighlightBackfillCoordinator
    let pendantImport: PendantImportCoordinator
    let pendantReconciliation: PendantImportReconciliationCoordinator
    let persistentStoreAvailable: Bool
    /// Local-only speaker profile pictures (never uploaded).
    let avatars = SpeakerAvatarStore()
    /// Lives at app level so a recording keeps running when the record view
    /// is minimized to the home-screen mini bar.
    let processingActivities: ProcessingActivityController
    let recorder: RecordingCoordinator
    /// One container for the whole app: SwiftUI @Query views and the sync
    /// engine share it, so saves surface in the UI immediately.
    let container: ModelContainer

    init(
        defaults: UserDefaults = .standard,
        persistentContainerFactory: () throws -> ModelContainer = {
            try StoreSupport.container()
        },
        fallbackContainerFactory: () throws -> ModelContainer = {
            try StoreSupport.container(inMemory: true)
        },
        pendantCaptureRoot: URL? = nil,
        pendantApplicationSupportDirectory: URL? = nil
    ) {
        appLanguage = AppLanguagePreferences(defaults: defaults)
        let config = ServerConfig(defaults: defaults)
        serverConfig = config
        api = APIClient(config: config)
        discovery = Discovery()
        sync = SyncEngine(api: api)
        permissions = PermissionsManager()
        recorder = RecordingCoordinator(api: api, sync: sync, config: config)
        let activities = ProcessingActivityController(api: api)
        processingActivities = activities
        recorder.processingActivities = activities
        sync.processingActivityRefresh = { [weak activities] in await activities?.refresh() }
        Task { await activities.refresh() }
        let persistentContainer: ModelContainer?
        do {
            persistentContainer = try persistentContainerFactory()
        } catch {
            persistentContainer = nil
        }
        persistentStoreAvailable = persistentContainer != nil
        container = persistentContainer
            ?? ((try? fallbackContainerFactory())
                ?? (try? StoreSupport.container(inMemory: true)))!

        let preferences = PendantPreferences(defaults: defaults)
        pendantPreferences = preferences
        let receiptStore = PendantImportReceiptStore(
            container: container,
            applicationSupportDirectory: pendantApplicationSupportDirectory
                ?? StoreSupport.applicationSupportDirectory()
        )
        pendantImportReceipts = receiptStore
        let captureRoot = pendantCaptureRoot ?? PendantCaptureSession.defaultRootDirectory()
        let sidecarStore = PendantActiveImportSidecarStore(rootDirectory: captureRoot)
        pendantActiveImportSidecar = sidecarStore
        let failureHistoryStore = PendantImportFailureHistoryStore(rootDirectory: captureRoot)
        pendantImportFailureHistory = failureHistoryStore
        let pendantOperationGate = PendantBLEOperationGate()
        let pendantStatus = PendantDeviceStatus(
            preferences: preferences,
            operationGate: pendantOperationGate
        )
        pendantDeviceStatus = pendantStatus
        let cleanup = PendantCleanupCoordinator(
            receiptStore: receiptStore,
            preferences: preferences,
            operationGate: pendantOperationGate,
            deviceSnapshotHandler: { [weak pendantStatus] snapshot in
                pendantStatus?.observeActiveOperation(snapshot)
            },
            confirmedStorageStatusHandler: { [weak pendantStatus] storageState, identifier in
                pendantStatus?.observeConfirmedCleanupStorage(
                    storageState,
                    peripheralIdentifier: identifier
                )
            }
        )
        pendantCleanup = cleanup
        let reconciliation = PendantImportReconciliationCoordinator(
            receiptStore: receiptStore,
            sync: sync
        )
        pendantReconciliation = reconciliation
        let highlightBackfill = PendantHighlightBackfillCoordinator(
            receiptStore: receiptStore,
            sync: sync,
            activeImportStore: sidecarStore
        )
        pendantHighlightBackfill = highlightBackfill
        let session: PendantCaptureSession? = if persistentStoreAvailable {
            PendantCaptureSession(
                rootDirectory: captureRoot,
                preferences: preferences,
                sidecarStore: sidecarStore,
                failureHistoryStore: failureHistoryStore,
                operationGate: pendantOperationGate,
                deviceSnapshotHandler: { [weak pendantStatus] snapshot in
                    pendantStatus?.observeActiveOperation(snapshot)
                }
            )
        } else {
            nil
        }
        pendantImport = PendantImportCoordinator(
            session: session,
            registrar: sync,
            preferences: preferences,
            receiptStore: receiptStore,
            highlightBackfillTrigger: { [weak highlightBackfill] in
                await highlightBackfill?.resumePendingBackfills()
            },
            automaticCleanupTrigger: { [weak cleanup] in
                Task { @MainActor in
                    await cleanup?.startEligibleAutomaticCleanups()
                }
            },
            isAvailable: persistentStoreAvailable,
            unavailableReason: persistentStoreAvailable
                ? nil
                : String(
                    localized: "Pendant import needs durable local storage. Restart Limitlesser after the local database is available."
                )
        )
        sync.pendantCleanupEligibilityHandler = { [weak cleanup] in
            Task { @MainActor in
                await cleanup?.startEligibleAutomaticCleanups()
            }
        }
        sync.pendantGroupingReconciliationHandler = { [weak reconciliation] in
            Task { @MainActor in
                await reconciliation?.resumePendingRepairs()
            }
        }
        preferences.automaticCleanupEnabledHandler = { [weak cleanup] in
            Task { @MainActor in
                await cleanup?.startEligibleAutomaticCleanups()
            }
        }
    }

    func start() async {
        discovery.start()
        permissions.refresh()
        await sync.start(container: container)
        await pendantHighlightBackfill.resumePendingBackfills()
        await pendantImport.prepareForLaunch()
        await pendantHighlightBackfill.resumePendingBackfills()
        await pendantReconciliation.resumePendingRepairs()
        await pendantCleanup.resumePendingCleanups()
        await pendantCleanup.startEligibleAutomaticCleanups()
    }
}
