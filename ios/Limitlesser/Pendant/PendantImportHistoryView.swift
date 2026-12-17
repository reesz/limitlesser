import Foundation
import PendantBLE
import SwiftData
import SwiftUI

enum PendantImportHistoryAvailability: Equatable {
    case linked(recordingID: String)
    case pending
    case deleted
}

struct PendantImportHistoryRecording: Identifiable, Equatable {
    let sourceKey: String
    let ordinal: Int
    let recordedAt: Date?
    let duration: TimeInterval?
    let title: String
    let availability: PendantImportHistoryAvailability
    var id: String {
        sourceKey
    }
}

struct PendantImportHistorySnapshot: Identifiable, Equatable {
    let captureID: String
    let importedAt: Date
    let rangeFirstPage: Int
    let rangeLastPage: Int?
    let rangeCount: Int
    let diagnosticPageCount: Int
    let diagnosticRecordCount: Int
    let cleanupDisposition: PendantCleanupDisposition
    let cleanupFailureMessage: String?
    let groupingRepairState: PendantGroupingReconciliationState?
    let groupingRepairFailureMessage: String?
    let originalRecordingCount: Int
    let recordings: [PendantImportHistoryRecording]
    let uploadSummary: String

    var id: String {
        captureID
    }

    @MainActor
    static func make(
        receipt: PendantImportReceiptEntity,
        sources: [PendantSourceEntity],
        recordings: [RecordingEntity],
        locale: Locale = .autoupdatingCurrent
    ) -> Self {
        var sourcesByKey: [String: PendantSourceEntity] = [:]
        for source in sources where sourcesByKey[source.sourceKey] == nil {
            sourcesByKey[source.sourceKey] = source
        }
        var recordingsByID: [String: RecordingEntity] = [:]
        for recording in recordings where recordingsByID[recording.id] == nil {
            recordingsByID[recording.id] = recording
        }

        let usesCorrectedOverlay =
            receipt.reconciliationVersion == 1
                && !receipt.correctedSourceKeys.isEmpty
        let projectedSourceKeys =
            usesCorrectedOverlay
                ? receipt.correctedSourceKeys
                : receipt.orderedSourceKeys
        let projectedRecordedAtMilliseconds =
            usesCorrectedOverlay
                && receipt.correctedRecordedAtMilliseconds.count == projectedSourceKeys.count
                ? receipt.correctedRecordedAtMilliseconds
                : usesCorrectedOverlay ? [] : receipt.recordingRecordedAtMilliseconds
        let projectedDurationMilliseconds =
            usesCorrectedOverlay
                && receipt.correctedDurationMilliseconds.count == projectedSourceKeys.count
                ? receipt.correctedDurationMilliseconds
                : usesCorrectedOverlay ? [] : receipt.recordingDurationMilliseconds
        let isActiveGroupingRepair =
            receipt.reconciliationVersion == 1
                && receipt.reconciliationState != .completed
        var linkedRecordings: [RecordingEntity] = []
        var hasPending = receipt.submissionCompletedAt == nil && projectedSourceKeys.isEmpty
        var hasUnavailableOutcome = false
        let deletedSourceKeys = Set(receipt.deletedSourceKeys)
        let historyRecordings = projectedSourceKeys.enumerated().map { index, sourceKey in
            let ordinal = index + 1
            let recordedAt = projectedRecordedAtMilliseconds[safe: index].map {
                Date(timeIntervalSince1970: Double($0) / 1000)
            }
            let duration = projectedDurationMilliseconds[safe: index].map {
                TimeInterval($0) / 1000
            }
            let liveRecording = sourcesByKey[sourceKey].flatMap {
                recordingsByID[$0.recordingID]
            }
            let availability: PendantImportHistoryAvailability
            if let liveRecording {
                linkedRecordings.append(liveRecording)
                availability = .linked(recordingID: liveRecording.id)
            } else if isActiveGroupingRepair {
                hasPending = true
                availability = .pending
            } else if deletedSourceKeys.contains(sourceKey) {
                availability = .deleted
            } else if receipt.submissionCompletedAt == nil,
                      !receipt.hasPostAcceptanceCleanupEvidence {
                hasPending = true
                availability = .pending
            } else {
                hasUnavailableOutcome = !receipt.hasPostAcceptanceCleanupEvidence
                availability = .deleted
            }
            return PendantImportHistoryRecording(
                sourceKey: sourceKey,
                ordinal: ordinal,
                recordedAt: recordedAt,
                duration: duration,
                title: liveRecording?.title
                    ?? String(
                        localized: "Recording \(ordinal)",
                        locale: locale
                    ),
                availability: availability
            )
        }

        let uploadSummary =
            if receipt.reconciliationState == .failed {
                String(localized: "Grouping repair failed", locale: locale)
            } else if hasPending {
                String(localized: "Pending", locale: locale)
            } else if isActiveGroupingRepair {
                String(localized: "In progress", locale: locale)
            } else if linkedRecordings.contains(where: {
                $0.status == "upload_error" || $0.lastUploadError != nil
            }) {
                String(localized: "Upload failed", locale: locale)
            } else if linkedRecordings.contains(where: { $0.status != "ready" }) {
                String(localized: "In progress", locale: locale)
            } else if hasUnavailableOutcome {
                String(localized: "Outcome unavailable", locale: locale)
            } else {
                String(localized: "Complete", locale: locale)
            }

        return Self(
            captureID: receipt.captureID,
            importedAt: receipt.createdAt,
            rangeFirstPage: receipt.rangeFirstPage,
            rangeLastPage: receipt.rangeLastPage,
            rangeCount: receipt.rangeCount,
            diagnosticPageCount: receipt.diagnosticPageCount,
            diagnosticRecordCount: receipt.diagnosticRecordCount,
            cleanupDisposition: receipt.cleanupDisposition,
            cleanupFailureMessage: receipt.cleanupFailureMessage,
            groupingRepairState: receipt.reconciliationState,
            groupingRepairFailureMessage: receipt.reconciliationFailureMessage,
            originalRecordingCount: receipt.orderedSourceKeys.count,
            recordings: historyRecordings,
            uploadSummary: uploadSummary
        )
    }

    func pageRange(locale: Locale) -> String {
        guard let rangeLastPage else {
            return String(localized: "\(rangeCount) copied pages", locale: locale)
        }
        return rangeFirstPage == rangeLastPage
            ? String(localized: "Page \(rangeFirstPage)", locale: locale)
            : String(localized: "Pages \(rangeFirstPage)–\(rangeLastPage)", locale: locale)
    }

    var pageRange: String {
        pageRange(locale: .autoupdatingCurrent)
    }

    func cleanupSummary(locale: Locale) -> String {
        switch cleanupDisposition {
        case .retained: String(localized: "Copied pages retained", locale: locale)
        case .eligible: String(localized: "Ready to free copied pages", locale: locale)
        case .sending: String(localized: "Cleanup in progress", locale: locale)
        case .awaitingConfirmation:
            String(localized: "Waiting for cleanup confirmation", locale: locale)
        case .cleaned: String(localized: "Copied pages freed", locale: locale)
        case .failed: String(localized: "Cleanup failed", locale: locale)
        case .outcomeUncertain:
            String(localized: "Cleanup needs confirmation", locale: locale)
        }
    }

    var cleanupSummary: String {
        cleanupSummary(locale: .autoupdatingCurrent)
    }

    func groupingRepairSummary(locale: Locale) -> String? {
        switch groupingRepairState {
        case .registering: String(localized: "Preparing corrected recordings", locale: locale)
        case .awaitingAcceptance: String(localized: "Waiting for corrected uploads", locale: locale)
        case .retiringSuperseded: String(localized: "Removing split recordings", locale: locale)
        case .completed: String(localized: "Grouping repair complete", locale: locale)
        case .failed: String(localized: "Grouping repair failed", locale: locale)
        case nil: nil
        }
    }

    var groupingRepairSummary: String? {
        groupingRepairSummary(locale: .autoupdatingCurrent)
    }
}

struct PendantImportFailureHistorySnapshot: Identifiable, Equatable, Sendable {
    let captureID: String
    let importedAt: Date
    let stage: PendantImportFinalizationStage?
    let friendlyMessage: String
    let technicalDetails: String
    let bundleURL: URL?
    private let attemptIdentity: String

    init(
        entry: PendantImportFailureHistoryEntry,
        bundleURL: URL? = nil,
        locale: Locale = .autoupdatingCurrent
    ) {
        captureID = entry.captureID.uuidString.lowercased()
        importedAt = entry.timestamp
        stage = entry.stage
        friendlyMessage = Self.friendlyMessage(for: entry.stage, locale: locale)
        technicalDetails = [
            entry.typeName,
            "\(entry.domain) (\(entry.code))",
            entry.localizedMessage,
            entry.reflectedMessage,
        ].joined(separator: "\n")
        self.bundleURL = bundleURL
        let milliseconds = Int64((entry.timestamp.timeIntervalSince1970 * 1000).rounded())
        attemptIdentity = [
            captureID,
            entry.bundleName,
            String(milliseconds),
            entry.stage?.rawValue ?? "",
            entry.typeName,
            entry.domain,
            String(entry.code),
            entry.localizedMessage,
            entry.reflectedMessage,
        ].joined(separator: "\u{1F}")
    }

    var id: String {
        "failure:\(attemptIdentity)"
    }

    func stageDescription(locale: Locale) -> String {
        switch stage {
        case .stoppingTransport:
            String(localized: "Stopping Pendant connection", locale: locale)
        case .sealingCapture:
            String(localized: "Sealing local copy", locale: locale)
        case nil:
            String(localized: "Not recorded", locale: locale)
        }
    }

    var stageDescription: String {
        stageDescription(locale: .autoupdatingCurrent)
    }

    fileprivate var deduplicationKey: String {
        attemptIdentity
    }

    private static func friendlyMessage(
        for stage: PendantImportFinalizationStage?,
        locale: Locale
    ) -> String {
        switch stage {
        case .stoppingTransport:
            String(
                localized:
                "Limitlesser could not finish stopping the Pendant connection. The downloaded copy was preserved; try again.",
                locale: locale
            )
        case .sealingCapture:
            String(
                localized:
                "Limitlesser could not finish sealing the local copy. The downloaded copy was preserved; try again.",
                locale: locale
            )
        case nil:
            String(
                localized:
                "Limitlesser could not finish adding the copied recordings. Please try again.",
                locale: locale
            )
        }
    }
}

enum PendantImportHistoryRow: Identifiable, Equatable {
    case receipt(PendantImportHistorySnapshot)
    case failure(PendantImportFailureHistorySnapshot)

    var id: String {
        switch self {
        case let .receipt(snapshot): "receipt:\(snapshot.id.lowercased())"
        case let .failure(snapshot): snapshot.id
        }
    }

    var captureID: String {
        switch self {
        case let .receipt(snapshot): snapshot.captureID.lowercased()
        case let .failure(snapshot): snapshot.captureID
        }
    }

    private var timestamp: Date {
        switch self {
        case let .receipt(snapshot): snapshot.importedAt
        case let .failure(snapshot): snapshot.importedAt
        }
    }

    static func make(
        receipts: [PendantImportHistorySnapshot],
        failures: [PendantImportFailureHistorySnapshot]
    ) -> [Self] {
        let receiptCaptureIDs = Set(receipts.map { $0.captureID.lowercased() })
        var seenFailures: Set<String> = []
        let rows =
            receipts.map(Self.receipt)
                + failures.compactMap { failure in
                    guard !receiptCaptureIDs.contains(failure.captureID),
                          seenFailures.insert(failure.deduplicationKey).inserted
                    else {
                        return nil
                    }
                    return .failure(failure)
                }
        return rows.sorted { $0.timestamp > $1.timestamp }
    }
}

struct PendantImportHistoryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.locale) private var locale
    @Query(sort: \PendantImportReceiptEntity.createdAt, order: .reverse)
    private var receipts: [PendantImportReceiptEntity]
    @Query private var sources: [PendantSourceEntity]
    @Query private var recordings: [RecordingEntity]
    @State private var failureHistory: [PendantImportFailureHistorySnapshot] = []
    @State private var showsClearHistoryConfirmation = false

    private var history: [PendantImportHistoryRow] {
        let clearedBefore = model.pendantPreferences.importHistoryClearedBefore
        let receiptHistory = receipts.filter {
            guard let clearedBefore else { return true }
            return $0.createdAt > clearedBefore
        }.map {
            PendantImportHistorySnapshot.make(
                receipt: $0,
                sources: sources,
                recordings: recordings,
                locale: locale
            )
        }
        let visibleFailures = failureHistory.filter {
            guard let clearedBefore else { return true }
            return $0.importedAt > clearedBefore
        }
        return PendantImportHistoryRow.make(
            receipts: receiptHistory,
            failures: visibleFailures
        )
    }

    var body: some View {
        List {
            if history.isEmpty {
                ContentUnavailableView(
                    "No Pendant imports",
                    systemImage: "externaldrive",
                    description: Text("Completed and interrupted imports will appear here.")
                )
            } else {
                ForEach(history) { row in
                    switch row {
                    case let .receipt(snapshot):
                        NavigationLink {
                            PendantImportHistoryDetailView(snapshot: snapshot)
                        } label: {
                            PendantImportHistorySummaryRow(snapshot: snapshot)
                        }
                    case let .failure(snapshot):
                        NavigationLink {
                            PendantImportFailureHistoryDetailView(snapshot: snapshot)
                        } label: {
                            PendantImportFailureHistorySummaryRow(snapshot: snapshot)
                        }
                    }
                }
            }
        }
        .navigationTitle("Pendant import history")
        .toolbar {
            if !history.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button(role: .destructive) {
                        showsClearHistoryConfirmation = true
                    } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(.red)
                    }
                    .accessibilityLabel("Clear history")
                    .accessibilityIdentifier("pendantImport.clearHistory")
                }
            }
        }
        .task(id: locale.identifier) {
            await model.pendantImportReceipts.backfillHistoryEvidence()
            await loadFailureHistory()
        }
        .refreshable { await loadFailureHistory() }
        .confirmationDialog(
            "Clear Pendant import history?",
            isPresented: $showsClearHistoryConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear history", role: .destructive) {
                model.pendantPreferences.clearImportHistory()
            }
        } message: {
            Text(
                "This clears the history list. It does not delete recordings, retained diagnostics, or cleanup safety data."
            )
        }
    }

    private func loadFailureHistory() async {
        async let archived = model.pendantImportFailureHistory.historyEntries()
        async let active = model.pendantActiveImportSidecar.failureHistoryEntry()
        var entries = await archived
        if let active = await active {
            entries.append(active)
        }
        var snapshots: [PendantImportFailureHistorySnapshot] = []
        for entry in entries {
            let bundleURL = await model.pendantImportFailureHistory.retainedBundleURL(for: entry)
            snapshots.append(
                PendantImportFailureHistorySnapshot(
                    entry: entry,
                    bundleURL: bundleURL,
                    locale: locale
                )
            )
        }
        failureHistory = snapshots
    }
}

private struct PendantImportHistorySummaryRow: View {
    @Environment(\.locale) private var locale
    let snapshot: PendantImportHistorySnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(snapshot.importedAt, format: .dateTime.year().month().day().hour().minute())
                .font(.headline)
            Text(
                String(
                    localized:
                    "\(snapshot.recordings.count) recognized · \(snapshot.uploadSummary)",
                    locale: locale
                )
            )
            .font(.subheadline)
            Text(diagnosticSummary)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(snapshot.cleanupSummary(locale: locale))
                .font(.caption)
                .foregroundStyle(.secondary)
            if let groupingRepairSummary = snapshot.groupingRepairSummary(locale: locale) {
                Text(groupingRepairSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var diagnosticSummary: String {
        let pageRange = snapshot.pageRange(locale: locale)
        let diagnosticRecords = String(
            localized: "\(snapshot.diagnosticRecordCount) device diagnostic records",
            locale: locale
        )
        let diagnosticPages = String(
            localized: "\(snapshot.diagnosticPageCount) pages",
            locale: locale
        )
        return String(
            localized: "\(pageRange) · \(diagnosticRecords) across \(diagnosticPages)",
            locale: locale
        )
    }
}

private struct PendantImportFailureHistorySummaryRow: View {
    let snapshot: PendantImportFailureHistorySnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(snapshot.importedAt, format: .dateTime.year().month().day().hour().minute())
                .font(.headline)
            Text("Import interrupted")
                .font(.subheadline)
            Text(snapshot.friendlyMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct PendantImportFailureHistoryDetailView: View {
    @Environment(\.locale) private var locale
    let snapshot: PendantImportFailureHistorySnapshot

    var body: some View {
        List {
            Section("Import") {
                LabeledContent("Date") {
                    Text(
                        snapshot.importedAt,
                        format: .dateTime.year().month().day().hour().minute().second()
                            .locale(locale)
                    )
                    .multilineTextAlignment(.trailing)
                }
                LabeledContent("Stage", value: snapshot.stageDescription(locale: locale))
                Text(snapshot.friendlyMessage)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Technical details") {
                Text(snapshot.technicalDetails)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if let bundleURL = snapshot.bundleURL {
                Section {
                    ShareLink(item: bundleURL) {
                        Label("Share diagnostic capture", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.bordered)
                    Text("The shared capture can contain raw Pendant data and audio.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .navigationTitle("Interrupted import")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct PendantImportHistoryDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.locale) private var locale
    let snapshot: PendantImportHistorySnapshot
    @State private var repairPreview: PendantGroupingRepairPreview?
    @State private var showsRepairConfirmation = false

    var body: some View {
        List {
            Section("Import") {
                LabeledContent("Date") {
                    Text(
                        snapshot.importedAt,
                        format: .dateTime.year().month().day().hour().minute().second()
                    )
                    .multilineTextAlignment(.trailing)
                }
                LabeledContent("Page range", value: snapshot.pageRange(locale: locale))
                LabeledContent(
                    "Diagnostic pages",
                    value: snapshot.diagnosticPageCount.formatted(.number.locale(locale))
                )
                LabeledContent(
                    "Diagnostic records",
                    value: snapshot.diagnosticRecordCount.formatted(.number.locale(locale))
                )
            }

            Section("Pendant cleanup") {
                LabeledContent("Status", value: snapshot.cleanupSummary(locale: locale))
                if let cleanupFailureMessage = snapshot.cleanupFailureMessage {
                    Text(cleanupFailureMessage)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }

            Section {
                PendantHistoryButtonEvidenceSection(
                    captureID: snapshot.captureID,
                    automaticCleanupEnabled: model.pendantPreferences.automaticCleanupEnabled
                )
            }

            if let groupingRepairSummary = snapshot.groupingRepairSummary(locale: locale) {
                Section("Grouping repair") {
                    LabeledContent("Status", value: groupingRepairSummary)
                    if let failure = snapshot.groupingRepairFailureMessage {
                        Text(failure)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        Button("Retry") {
                            Task {
                                await model.pendantReconciliation.repair(
                                    captureID: snapshot.captureID
                                )
                            }
                        }
                    }
                }
            } else if let repairPreview {
                Section {
                    Button(
                        String(
                            localized:
                            "Repair grouping (\(repairPreview.originalCount) → \(repairPreview.correctedCount))",
                            locale: locale
                        )
                    ) {
                        showsRepairConfirmation = true
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            Section("Recordings") {
                ForEach(snapshot.recordings) { recording in
                    switch recording.availability {
                    case let .linked(recordingID):
                        NavigationLink {
                            SessionView(recordingID: recordingID)
                        } label: {
                            recordingRow(recording, systemImage: "waveform")
                        }
                    case .pending:
                        recordingRow(recording, systemImage: "clock")
                    case .deleted:
                        recordingRow(recording, systemImage: "trash")
                    }
                }
            }
        }
        .navigationTitle("Pendant Recording Import")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: snapshot.captureID) {
            repairPreview = await model.pendantReconciliation.preview(captureID: snapshot.captureID)
        }
        .confirmationDialog(
            "Repair grouping?",
            isPresented: $showsRepairConfirmation,
            titleVisibility: .visible
        ) {
            Button("Repair grouping") {
                Task { await model.pendantReconciliation.repair(captureID: snapshot.captureID) }
            }
        } message: {
            Text("Corrected recordings upload first. Split rows are removed only afterward.")
        }
    }

    private func recordingRow(
        _ recording: PendantImportHistoryRecording,
        systemImage: String
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(recording.title)
                    .font(.body)
                Text(recordingDetail(recording))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                switch recording.availability {
                case .linked:
                    EmptyView()
                case .pending:
                    Text("Pending")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .deleted:
                    Text("Deleted")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func recordingDetail(_ recording: PendantImportHistoryRecording) -> String {
        var parts = [String(localized: "Recording \(recording.ordinal)", locale: locale)]
        if let recordedAt = recording.recordedAt {
            parts.append(
                recordedAt.formatted(.dateTime.year().month().day().hour().minute().locale(locale))
            )
        }
        if let duration = recording.duration {
            parts.append(durationText(duration))
        }
        return parts.joined(separator: " · ")
    }

    private func durationText(_ duration: TimeInterval) -> String {
        let seconds = max(Int(duration.rounded()), 0)
        let minutes = seconds / 60
        let remainder = seconds % 60
        if minutes >= 60 {
            return String(
                format: "%d:%02d:%02d",
                locale: locale,
                minutes / 60,
                minutes % 60,
                remainder
            )
        }
        return String(format: "%d:%02d", locale: locale, minutes, remainder)
    }
}

struct PendantHistoryButtonEvidenceSection: View {
    let captureID: String?
    let automaticCleanupEnabled: Bool

    var body: some View {
        PendantButtonEvidenceShareAction(
            captureID: captureID,
            automaticCleanupEnabled: automaticCleanupEnabled
        )
    }
}

private extension Array {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
