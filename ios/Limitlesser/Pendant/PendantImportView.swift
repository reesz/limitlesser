import Foundation
import SwiftData
import SwiftUI

struct PendantPipelinePresentation: Equatable {
    enum CleanupAction: Equatable {
        case cleanup
        case checkStatus
    }

    let copyTitle: String
    let copyDetail: String?
    let copySymbolName: String
    let copyHasFailure: Bool
    let uploadRetryRecordingIDs: [String]
    let uploadTechnicalError: String?
    let storageTitle: String
    let storageDetail: String?
    let storageTechnicalError: String?
    let cleanupAction: CleanupAction?
    let cleanupActionTitle: String?
    let cleanupActionEnabled: Bool
    let showsCopySummary: Bool

    static func make(
        snapshot: PendantImportPipelineSnapshot,
        automaticCleanupEnabled: Bool,
        locale: Locale = .autoupdatingCurrent
    ) -> Self {
        let copyTitle = String(
            localized: "Copied \(snapshot.copiedRecordingCount) recordings to this iPhone",
            locale: locale
        )
        let counts = [
            nonzero(snapshot.waitingCount, key: "waiting", locale: locale),
            nonzero(snapshot.uploadingCount, key: "uploading", locale: locale),
            nonzero(snapshot.processingCount, key: "processing", locale: locale),
            nonzero(snapshot.processingFailedCount, key: "processing failed", locale: locale),
            nonzero(snapshot.readyCount, key: "ready", locale: locale),
            nonzero(snapshot.uploadFailedCount, key: "upload failed", locale: locale),
        ].compactMap(\.self)
        let copyHasFailure =
            snapshot.processingFailedCount > 0
                || snapshot.uploadFailedCount > 0
        let range = pageRange(snapshot, locale: locale)

        let storageTitle: String
        let storageDetail: String?
        let cleanupAction: CleanupAction?
        let cleanupActionTitle: String?
        let cleanupActionEnabled: Bool
        switch snapshot.cleanupDisposition {
        case .retained:
            if snapshot.copiedRecordingCount == 0 {
                storageTitle = String(
                    localized: "Diagnostic pages remain on Pendant", locale: locale
                )
                storageDetail = String(localized: "No recordings need uploading.", locale: locale)
                cleanupAction = nil
                cleanupActionTitle = nil
                cleanupActionEnabled = false
            } else if automaticCleanupEnabled {
                storageTitle = String(localized: "Copied pages remain on Pendant", locale: locale)
                storageDetail = String(
                    localized: "Automatic cleanup will free \(range) after upload.",
                    locale: locale
                )
                cleanupAction = nil
                cleanupActionTitle = nil
                cleanupActionEnabled = false
            } else {
                storageTitle = String(localized: "Copied pages remain on Pendant", locale: locale)
                storageDetail = String(localized: "Available after upload", locale: locale)
                cleanupAction = .cleanup
                cleanupActionTitle = String(
                    localized: "Free copied space on Pendant", locale: locale
                )
                cleanupActionEnabled = false
            }
        case .eligible:
            if snapshot.copiedRecordingCount == 0 {
                let diagnosticPages = Self.diagnosticPages(snapshot, locale: locale)
                storageTitle = String(
                    localized: "Diagnostic pages remain on Pendant", locale: locale
                )
                if automaticCleanupEnabled {
                    storageDetail = String(
                        localized: "Automatic cleanup will immediately free \(diagnosticPages).",
                        locale: locale
                    )
                    cleanupAction = nil
                    cleanupActionTitle = nil
                    cleanupActionEnabled = false
                } else {
                    storageDetail = String(
                        localized: "Ready to free \(diagnosticPages).", locale: locale
                    )
                    cleanupAction = .cleanup
                    cleanupActionTitle = String(
                        localized: "Free \(diagnosticPages) on Pendant",
                        locale: locale
                    )
                    cleanupActionEnabled = true
                }
            } else {
                storageTitle = String(localized: "Copied pages remain on Pendant", locale: locale)
                if automaticCleanupEnabled {
                    storageDetail = String(
                        localized: "Automatic cleanup is ready to free \(range).",
                        locale: locale
                    )
                    cleanupAction = nil
                    cleanupActionTitle = nil
                    cleanupActionEnabled = false
                } else {
                    storageDetail = String(localized: "Ready to free \(range).", locale: locale)
                    cleanupAction = .cleanup
                    cleanupActionTitle = String(
                        localized: "Free copied space on Pendant",
                        locale: locale
                    )
                    cleanupActionEnabled = true
                }
            }
        case .sending:
            storageTitle = String(localized: "Freeing copied space on Pendant…", locale: locale)
            storageDetail = String(localized: "Keep the Pendant nearby.", locale: locale)
            cleanupAction = nil
            cleanupActionTitle = nil
            cleanupActionEnabled = false
        case .awaitingConfirmation:
            storageTitle = String(localized: "Waiting to confirm Pendant cleanup", locale: locale)
            storageDetail = String(
                localized: "Reconnect the Pendant to confirm copied space was freed.",
                locale: locale
            )
            cleanupAction = .checkStatus
            cleanupActionTitle = String(localized: "Check cleanup status", locale: locale)
            cleanupActionEnabled = true
        case .cleaned:
            storageTitle = String(localized: "Copied space freed on Pendant", locale: locale)
            storageDetail = String(localized: "Freed copied \(range).", locale: locale)
            cleanupAction = nil
            cleanupActionTitle = nil
            cleanupActionEnabled = false
        case .failed:
            let diagnosticPages = Self.diagnosticPages(snapshot, locale: locale)
            storageTitle =
                snapshot.copiedRecordingCount == 0
                    ? String(localized: "Could not free diagnostic pages on Pendant", locale: locale)
                    : String(localized: "Could not free copied space on Pendant", locale: locale)
            storageDetail =
                snapshot.copiedRecordingCount == 0
                    ? String(
                        localized: "The diagnostic capture remains safe on this iPhone.",
                        locale: locale
                    )
                    : String(
                        localized: "The copied recordings remain safe on this iPhone.",
                        locale: locale
                    )
            cleanupAction = .cleanup
            cleanupActionTitle =
                automaticCleanupEnabled
                    ? String(localized: "Try cleanup again", locale: locale)
                    : snapshot.copiedRecordingCount == 0
                    ? String(localized: "Free \(diagnosticPages) on Pendant", locale: locale)
                    : String(localized: "Free copied space on Pendant", locale: locale)
            cleanupActionEnabled = true
        case .outcomeUncertain:
            storageTitle = String(localized: "Pendant cleanup needs confirmation", locale: locale)
            storageDetail = String(
                localized: "Check the Pendant before trying to free space again.",
                locale: locale
            )
            cleanupAction = .checkStatus
            cleanupActionTitle = String(localized: "Check cleanup status", locale: locale)
            cleanupActionEnabled = true
        }

        return Self(
            copyTitle: copyTitle,
            copyDetail: counts.isEmpty ? nil : counts.joined(separator: " · "),
            copySymbolName: copyHasFailure ? "xmark.circle.fill" : "arrow.up.circle",
            copyHasFailure: copyHasFailure,
            uploadRetryRecordingIDs: snapshot.failedRecordingIDs,
            uploadTechnicalError: snapshot.firstTechnicalError,
            storageTitle: storageTitle,
            storageDetail: storageDetail,
            storageTechnicalError: snapshot.cleanupFailureMessage,
            cleanupAction: cleanupAction,
            cleanupActionTitle: cleanupActionTitle,
            cleanupActionEnabled: cleanupActionEnabled,
            showsCopySummary: snapshot.hasUnfinishedCopyWork
        )
    }

    private static func nonzero(_ count: Int, key: String, locale: Locale) -> String? {
        guard count != 0 else { return nil }
        switch key {
        case "waiting":
            return String(localized: "\(count) waiting", locale: locale)
        case "uploading":
            return String(localized: "\(count) uploading", locale: locale)
        case "processing":
            return String(localized: "\(count) processing", locale: locale)
        case "processing failed":
            return String(localized: "\(count) processing failed", locale: locale)
        case "ready":
            return String(localized: "\(count) ready", locale: locale)
        case "upload failed":
            return String(localized: "\(count) upload failed", locale: locale)
        default:
            return "\(count) \(key)"
        }
    }

    private static func pageRange(_ snapshot: PendantImportPipelineSnapshot, locale: Locale)
        -> String {
        guard let last = snapshot.rangeLastPage else {
            return String(localized: "\(snapshot.rangeCount) copied pages", locale: locale)
        }
        if snapshot.rangeFirstPage == last {
            return String(localized: "page \(last)", locale: locale)
        }
        return String(localized: "pages \(snapshot.rangeFirstPage)–\(last)", locale: locale)
    }

    private static func diagnosticPages(_ snapshot: PendantImportPipelineSnapshot, locale: Locale)
        -> String {
        String(localized: "\(snapshot.rangeCount) diagnostic pages", locale: locale)
    }
}

struct PendantCleanupSettingsPresentation: Equatable {
    let toggleTitle: String
    let policyExplanation: String
    let lastCleanupResult: String
    let technicalError: String?

    static func make(
        snapshot: PendantImportPipelineSnapshot?,
        locale: Locale = .autoupdatingCurrent
    ) -> Self {
        let result =
            if let snapshot {
                switch snapshot.cleanupDisposition {
                case .retained, .eligible:
                    String(localized: "Not run yet", locale: locale)
                case .sending:
                    String(localized: "In progress", locale: locale)
                case .awaitingConfirmation:
                    String(localized: "Waiting for confirmation", locale: locale)
                case .cleaned:
                    String(
                        localized: "Freed copied \(pageRange(snapshot, locale: locale))",
                        locale: locale
                    )
                case .failed:
                    String(localized: "Failed", locale: locale)
                case .outcomeUncertain:
                    String(localized: "Needs confirmation", locale: locale)
                }
            } else {
                String(localized: "Not yet", locale: locale)
            }
        return Self(
            toggleTitle: String(
                localized: "Automatically free Pendant storage after upload",
                locale: locale
            ),
            policyExplanation: String(
                localized:
                "When enabled, Limitlesser immediately frees diagnostic-only page ranges and frees recording page ranges after every recording in that range has finished uploading to your Mac. Turning it off leaves future copied pages on the Pendant.",
                locale: locale
            ),
            lastCleanupResult: result,
            technicalError: snapshot?.cleanupFailureMessage
        )
    }

    private static func pageRange(_ snapshot: PendantImportPipelineSnapshot, locale: Locale)
        -> String {
        guard let last = snapshot.rangeLastPage else {
            return String(localized: "\(snapshot.rangeCount) copied pages", locale: locale)
        }
        if snapshot.rangeFirstPage == last {
            return String(localized: "page \(last)", locale: locale)
        }
        return String(localized: "pages \(snapshot.rangeFirstPage)–\(last)", locale: locale)
    }
}

struct PendantImportPresentation: Equatable {
    struct Progress: Equatable {
        let completed: Int
        let total: Int
    }

    enum Action: Equatable {
        case importRecordings
        case cancel
    }

    enum Tone: Equatable {
        case neutral
        case active
        case success
        case warning
    }

    let statusText: String
    let detailText: String?
    let progress: Progress?
    let symbolName: String
    let tone: Tone
    let showsActivity: Bool
    let primaryAction: Action?
    let primaryActionTitle: String?
    let canStartFreshCopy: Bool

    static func make(
        state: PendantImportState,
        hasResumableImport: Bool,
        isAvailable: Bool,
        unavailableReason: String?,
        isBusy: Bool,
        completedCaptureBundleURL _: URL? = nil,
        locale: Locale = .autoupdatingCurrent
    ) -> Self {
        guard isAvailable else {
            return Self(
                statusText: String(localized: "Pendant import unavailable", locale: locale),
                detailText: unavailableReason.map {
                    String(localized: String.LocalizationValue($0), locale: locale)
                },
                progress: nil,
                symbolName: "exclamationmark.circle",
                tone: .warning,
                showsActivity: false,
                primaryAction: nil,
                primaryActionTitle: nil,
                canStartFreshCopy: false
            )
        }

        let statusText: String
        let detailText: String?
        let progress: Progress?
        let symbolName: String
        let tone: Tone

        switch state {
        case .idle:
            statusText = String(localized: "Ready to copy stored recordings.", locale: locale)
            detailText = nil
            progress = nil
            symbolName = "externaldrive.badge.plus"
            tone = .neutral
        case .connecting:
            statusText = String(localized: "Looking for Pendant…", locale: locale)
            detailText = String(
                localized: "Keep the Pendant nearby and make sure it is charged.",
                locale: locale
            )
            progress = nil
            symbolName = "antenna.radiowaves.left.and.right"
            tone = .active
        case .checking:
            statusText = String(localized: "Checking stored recordings…", locale: locale)
            detailText = nil
            progress = nil
            symbolName = "externaldrive.badge.questionmark"
            tone = .active
        case let .downloading(completed, total):
            statusText = String(localized: "Copying \(completed) of \(total)…", locale: locale)
            detailText = nil
            progress = Progress(completed: completed, total: total)
            symbolName = "arrow.down.circle"
            tone = .active
        case .restoring:
            statusText = String(
                localized: "Finishing the copy and returning the Pendant to storage mode…",
                locale: locale
            )
            detailText = nil
            progress = nil
            symbolName = "arrow.trianglehead.2.clockwise.rotate.90"
            tone = .active
        case .verifying:
            statusText = String(localized: "Checking copied recordings…", locale: locale)
            detailText = nil
            progress = nil
            symbolName = "checkmark.shield"
            tone = .active
        case let .submitting(completed, total, imported, alreadyImported):
            statusText = String(localized: "Adding \(completed) of \(total)…", locale: locale)
            detailText = String(
                localized: "\(imported) new, \(alreadyImported) already in Library",
                locale: locale
            )
            progress = Progress(completed: completed, total: total)
            symbolName = "square.and.arrow.down"
            tone = .active
        case let .completed(imported, alreadyImported, opaqueDiagnostics):
            if imported == 0, alreadyImported == 0 {
                statusText = String(localized: "No recordings found.", locale: locale)
            } else {
                let assembledCount = imported + alreadyImported
                statusText = String(
                    localized: "Found \(assembledCount) assembled recordings.",
                    locale: locale
                )
            }
            if opaqueDiagnostics == .empty {
                detailText = nil
            } else {
                let diagnosticRecord = String(
                    localized: "\(opaqueDiagnostics.recordCount) device diagnostic records",
                    locale: locale
                )
                let diagnosticPage = String(
                    localized: "\(opaqueDiagnostics.pageCount) pages",
                    locale: locale
                )
                detailText = String(
                    localized: "Saved \(diagnosticRecord) across \(diagnosticPage) for inspection.",
                    locale: locale
                )
            }
            progress = nil
            symbolName = "checkmark.circle.fill"
            tone = .success
        case let .failed(message, _, _):
            statusText = String(localized: "Import stopped", locale: locale)
            detailText = String(
                localized: String.LocalizationValue(message),
                locale: locale
            )
            progress = nil
            symbolName = "exclamationmark.triangle.fill"
            tone = .warning
        }

        let primaryAction: Action?
        let primaryActionTitle: String?
        if isBusy {
            primaryAction = .cancel
            primaryActionTitle = String(localized: "Cancel", locale: locale)
        } else {
            switch state {
            case let .failed(_, canResume, _):
                primaryAction = canResume ? .importRecordings : nil
                primaryActionTitle =
                    canResume
                        ? String(localized: "Try again", locale: locale)
                        : nil
            case .idle:
                primaryAction = .importRecordings
                primaryActionTitle =
                    hasResumableImport
                        ? String(localized: "Resume Pendant import", locale: locale)
                        : String(localized: "Import recordings", locale: locale)
            case let .completed(imported, alreadyImported, _):
                primaryAction = .importRecordings
                primaryActionTitle =
                    hasResumableImport
                        ? String(localized: "Resume Pendant import", locale: locale)
                        : (imported == 0 && alreadyImported == 0
                            ? String(localized: "Check for new recordings", locale: locale)
                            : String(localized: "Import recordings", locale: locale))
            default:
                primaryAction = nil
                primaryActionTitle = nil
            }
        }

        let canStartFreshCopy: Bool =
            if case let .failed(_, _, canStartFresh) = state {
                !isBusy && canStartFresh
            } else {
                false
            }

        return Self(
            statusText: statusText,
            detailText: detailText,
            progress: progress,
            symbolName: symbolName,
            tone: tone,
            showsActivity: isBusy,
            primaryAction: primaryAction,
            primaryActionTitle: primaryActionTitle,
            canStartFreshCopy: canStartFreshCopy
        )
    }
}

struct PendantButtonEvidenceSharePresentation: Equatable {
    let reportURL: URL?
    let blocker: String?

    static func make(
        reportURL: URL?,
        hasVerifiedEvidence: Bool,
        automaticCleanupEnabled: Bool,
        locale: Locale = .autoupdatingCurrent
    ) -> Self {
        guard hasVerifiedEvidence else {
            return Self(reportURL: nil, blocker: nil)
        }
        if automaticCleanupEnabled {
            return Self(
                reportURL: nil,
                blocker: String(
                    localized:
                    "Turn off Automatic cleanup in Settings > Pendant storage before exporting button evidence.",
                    locale: locale
                )
            )
        }
        return Self(reportURL: reportURL, blocker: nil)
    }
}

struct PendantButtonEvidenceExportInputs: Hashable {
    let captureID: String?
    let automaticCleanupEnabled: Bool
}

struct PendantButtonEvidenceShareAction: View {
    @Environment(AppModel.self) private var model
    @Environment(\.locale) private var locale
    let captureID: String?
    let automaticCleanupEnabled: Bool
    @State private var reportURL: URL?
    @State private var hasVerifiedEvidence = false

    var body: some View {
        let presentation = PendantButtonEvidenceSharePresentation.make(
            reportURL: reportURL,
            hasVerifiedEvidence: hasVerifiedEvidence,
            automaticCleanupEnabled: automaticCleanupEnabled,
            locale: locale
        )
        Group {
            if let blocker = presentation.blocker {
                Text(blocker)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("pendantImport.buttonEvidenceCleanupBlocker")
            } else if let reportURL = presentation.reportURL {
                VStack(alignment: .leading, spacing: 5) {
                    ShareLink(item: reportURL) {
                        Label("Share button evidence", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("pendantImport.shareButtonEvidence")
                    Text("The shared report contains verified, bounded button-envelope evidence only.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .task(id: PendantButtonEvidenceExportInputs(
            captureID: captureID,
            automaticCleanupEnabled: automaticCleanupEnabled
        )) {
            reportURL = nil
            hasVerifiedEvidence = false
            guard let captureID,
                  let bundleURL = try? model.pendantImportReceipts.resolvedBundleURL(
                      captureID: captureID
                  ) else {
                return
            }
            let report = await Task.detached(priority: .userInitiated) {
                try? PendantButtonEvidenceReportExporter.verifiedReport(from: bundleURL)
            }.value
            guard !Task.isCancelled else { return }
            hasVerifiedEvidence = report != nil
            guard !automaticCleanupEnabled, let report else { return }
            let exportedURL = await Task.detached(priority: .userInitiated) {
                try? PendantButtonEvidenceReportExporter.export(report)
            }.value
            guard !Task.isCancelled else { return }
            reportURL = exportedURL
        }
    }
}

struct PendantCurrentButtonEvidenceSection: View {
    let captureID: String?
    let automaticCleanupEnabled: Bool

    var body: some View {
        PendantButtonEvidenceShareAction(
            captureID: captureID,
            automaticCleanupEnabled: automaticCleanupEnabled
        )
    }
}

struct PendantPipelineSummaryView: View {
    let presentation: PendantPipelinePresentation
    let retryUploads: () -> Void
    let performCleanup: (PendantPipelinePresentation.CleanupAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if presentation.showsCopySummary {
                summary(
                    title: presentation.copyTitle,
                    detail: presentation.copyDetail,
                    systemImage: presentation.copySymbolName,
                    isFailure: presentation.copyHasFailure,
                    identifier: "pendantImport.copyPipeline"
                )

                if !presentation.uploadRetryRecordingIDs.isEmpty {
                    Button("Retry failed uploads", action: retryUploads)
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("pendantImport.retryUploads")
                }
                if let technicalError = presentation.uploadTechnicalError {
                    technicalDetail(
                        technicalError,
                        identifier: "pendantImport.uploadTechnicalError"
                    )
                }

                Divider()
            }

            summary(
                title: presentation.storageTitle,
                detail: presentation.storageDetail,
                systemImage: "externaldrive",
                isFailure: false,
                identifier: "pendantImport.storagePipeline"
            )

            if let action = presentation.cleanupAction,
               let title = presentation.cleanupActionTitle {
                Button(title) { performCleanup(action) }
                    .buttonStyle(.bordered)
                    .disabled(!presentation.cleanupActionEnabled)
                    .accessibilityIdentifier("pendantImport.cleanupAction")
            }
            if let technicalError = presentation.storageTechnicalError {
                technicalDetail(
                    technicalError,
                    identifier: "pendantImport.cleanupTechnicalError"
                )
            }
        }
    }

    private func summary(
        title: String,
        detail: String?,
        systemImage: String,
        isFailure: Bool,
        identifier: String
    ) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: systemImage)
                .font(.system(size: 17))
                .foregroundStyle(isFailure ? Color.red : Color.secondary)
                .frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }

    private func technicalDetail(_ detail: String, identifier: String) -> some View {
        Text(detail)
            .font(.caption2.monospaced())
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .accessibilityIdentifier(identifier)
    }
}

private struct PendantDeviceStatusRow: View {
    @Environment(\.locale) private var locale
    let presentation: PendantDeviceStatusPresentation
    let check: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 10) {
                batteryMetadata
                    .layoutPriority(3)
                lastCheckedMetadata
                    .layoutPriority(1)
                pageCountMetadata
                    .layoutPriority(2)
                fallbackMetadata
                Spacer(minLength: 2)
                checkButton
            }
            if let detail = presentation.technicalDetail {
                Text(detail)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pendantImport.deviceStatus")
    }

    private var checkButton: some View {
        Button(action: check) {
            HStack(spacing: 5) {
                Group {
                    if isChecking {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "web.camera.fill")
                    }
                }
                .frame(width: 14, height: 14)
                Text("Check")
                    .lineLimit(1)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(!presentation.canCheck)
        .accessibilityLabel(
            isChecking ? Text("Checking Pendant") : Text("Check Pendant")
        )
        .accessibilityIdentifier("pendantImport.checkPendant")
    }

    private var isChecking: Bool {
        switch presentation.state {
        case .checking: true
        case .unidentified, .idle, .connected, .reachable, .failed: false
        }
    }

    @ViewBuilder private var batteryMetadata: some View {
        if let level = presentation.batteryLevel {
            metadata(
                systemImage: batterySymbolName,
                text: PendantDeviceStatusPresentation.batteryLevelText(level, locale: locale),
                color: batteryColor
            )
            .accessibilityLabel(
                String(localized: "Battery \(level) percent", locale: locale)
            )
        }
    }

    @ViewBuilder private var lastCheckedMetadata: some View {
        if let sampledAt = presentation.sampledAt {
            let day = sampledAt.formatted(
                .dateTime.day().month(.abbreviated).locale(locale)
            )
            let time = sampledAt.formatted(.dateTime.hour().minute().locale(locale))
            metadata(
                systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90",
                text: String(localized: "\(day), \(time)", locale: locale)
            )
        }
    }

    @ViewBuilder private var fallbackMetadata: some View {
        if presentation.batteryLevel == nil,
           presentation.sampledAt == nil,
           presentation.pageCount == nil {
            switch presentation.state {
            case .unidentified:
                metadata(
                    systemImage: "questionmark.circle",
                    text: String(localized: "Identify Pendant", locale: locale)
                )
            case .idle, .reachable:
                metadata(
                    systemImage: "antenna.radiowaves.left.and.right.slash",
                    text: String(localized: "Not checked", locale: locale)
                )
            case .failed:
                metadata(
                    systemImage: "exclamationmark.triangle.fill",
                    text: String(localized: "Unavailable", locale: locale),
                    color: .orange
                )
            case .checking, .connected:
                EmptyView()
            }
        }
    }

    @ViewBuilder private var pageCountMetadata: some View {
        if let pageCount = presentation.pageCount {
            metadata(systemImage: "doc.on.doc", text: pageCountText(pageCount))
        } else if presentation.state == .reachable,
                  presentation.technicalDetail != nil {
            metadata(systemImage: "doc.on.doc", text: "—")
                .accessibilityLabel("Page count unavailable")
        }
    }

    private func metadata(
        systemImage: String,
        text: String,
        color: Color = .secondary
    ) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
            Text(text)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .allowsTightening(true)
        }
        .font(.caption2)
        .foregroundStyle(color)
    }

    private func pageCountText(_ count: PendantStatusPageCount) -> String {
        guard count.total > 0 else { return "0" }
        guard let new = count.new, new != count.total else {
            return count.total.formatted(.number.locale(locale))
        }
        return String(localized: "\(new) new · \(count.total) total", locale: locale)
    }

    private var batterySymbolName: String {
        guard let level = presentation.batteryLevel else { return "battery.0percent" }
        return switch level {
        case ...12: "battery.0percent"
        case ...37: "battery.25percent"
        case ...62: "battery.50percent"
        case ...87: "battery.75percent"
        default: "battery.100percent"
        }
    }

    private var batteryColor: Color {
        guard let level = presentation.batteryLevel else { return .gray }
        return switch level {
        case ...20: .red
        case ...49: .orange
        default: .green
        }
    }
}

struct PendantImportView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.locale) private var locale
    @Query(sort: \PendantImportReceiptEntity.createdAt, order: .reverse)
    private var receipts: [PendantImportReceiptEntity]
    @Query private var pendantSources: [PendantSourceEntity]
    @Query private var recordings: [RecordingEntity]

    private var coordinator: PendantImportCoordinator {
        model.pendantImport
    }

    private var presentation: PendantImportPresentation {
        PendantImportPresentation.make(
            state: coordinator.state,
            hasResumableImport: coordinator.hasResumableImport,
            isAvailable: coordinator.isAvailable,
            unavailableReason: coordinator.unavailableReason,
            isBusy: coordinator.isBusy,
            completedCaptureBundleURL: coordinator.lastCompletedCaptureBundleURL,
            locale: locale
        )
    }

    private var pipelineSnapshot: PendantImportPipelineSnapshot? {
        PendantImportPipelineSnapshot.currentCard(
            receipts: receipts,
            sources: pendantSources,
            recordings: recordings,
            sessionCaptureID: coordinator.lastCompletedCaptureID,
            sessionStartedAt: coordinator.sessionStartedAt
        )
    }

    private var deviceStatusPresentation: PendantDeviceStatusPresentation {
        PendantDeviceStatusPresentation.make(
            status: model.pendantDeviceStatus.snapshot,
            knownPeripheralIdentifier: model.pendantPreferences.knownPeripheralIdentifier,
            locale: locale
        )
    }

    private var showsCurrentImportStatus: Bool {
        if coordinator.isAvailable, case .idle = coordinator.state {
            return false
        }
        guard pipelineSnapshot != nil else { return true }
        if coordinator.isBusy {
            return true
        }
        if case .failed = coordinator.state {
            return true
        }
        if case let .completed(imported, alreadyImported, _) = coordinator.state,
           imported == 0, alreadyImported == 0 {
            return true
        }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label("Pendant Recording Import", systemImage: "externaldrive")
                    .font(.headline)
                Spacer(minLength: 0)
            }

            PendantDeviceStatusRow(
                presentation: deviceStatusPresentation,
                check: {
                    Task { await model.pendantDeviceStatus.check() }
                }
            )

            VStack(alignment: .leading, spacing: 10) {
                if showsCurrentImportStatus {
                    status
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if showsCurrentImportStatus, pipelineSnapshot != nil {
                    Divider()
                }
                if let snapshot = pipelineSnapshot {
                    if snapshot.copiedRecordingCount == 0,
                       !showsCurrentImportStatus {
                        Label("No recordings found.", systemImage: "checkmark.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.green)
                            .accessibilityIdentifier("pendantImport.emptyResult")
                    }
                    let pipeline = PendantPipelinePresentation.make(
                        snapshot: snapshot,
                        automaticCleanupEnabled: model.pendantPreferences
                            .automaticCleanupEnabled,
                        locale: locale
                    )
                    PendantPipelineSummaryView(
                        presentation: pipeline,
                        retryUploads: {
                            retryUploads(pipeline.uploadRetryRecordingIDs)
                        },
                        performCleanup: { action in
                            performCleanup(action, captureID: snapshot.captureID)
                        }
                    )
                    if !showsCurrentImportStatus,
                       case .completed = coordinator.state,
                       let diagnosticDetail = presentation.detailText {
                        Text(diagnosticDetail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                primaryAction
                PendantCurrentButtonEvidenceSection(
                    captureID: coordinator.lastCompletedCaptureID?.uuidString,
                    automaticCleanupEnabled: model.pendantPreferences.automaticCleanupEnabled
                )
            }

            if presentation.canStartFreshCopy {
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    Button("Make a fresh copy") {
                        Task { await coordinator.startFreshCopy() }
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("pendantImport.freshCopy")
                    Text(
                        "The earlier downloaded copy is preserved; this starts a separate copy from the Pendant."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18)
                .stroke(Color.secondary.opacity(0.2), lineWidth: 0.5)
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pendantImport.previewCard")
    }

    private var statusColor: Color {
        switch presentation.tone {
        case .neutral: .secondary
        case .active: .accentColor
        case .success: .green
        case .warning: .orange
        }
    }

    private var statusAccessibilityLabel: String {
        [presentation.statusText, presentation.detailText]
            .compactMap(\.self)
            .joined(separator: ". ")
    }

    private var status: some View {
        HStack(alignment: .top, spacing: 9) {
            Group {
                if presentation.showsActivity {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: presentation.symbolName)
                        .font(.system(size: 17))
                        .foregroundStyle(statusColor)
                }
            }
            .frame(width: 20, height: 20)

            VStack(alignment: .leading, spacing: 4) {
                Text(presentation.statusText)
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = presentation.detailText {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let progress = presentation.progress {
                    ProgressView(
                        value: Double(progress.completed),
                        total: Double(max(progress.total, 1))
                    )
                    .accessibilityLabel("Pendant import progress")
                    .accessibilityValue(
                        String(
                            localized: "\(progress.completed) of \(progress.total)",
                            locale: locale
                        )
                    )
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(statusAccessibilityLabel)
        .accessibilityIdentifier("pendantImport.status")
    }

    @ViewBuilder private var primaryAction: some View {
        if let action = presentation.primaryAction,
           let title = presentation.primaryActionTitle {
            let displayedTitle =
                if action == .importRecordings,
                pipelineSnapshot?.copiedRecordingCount == 0 {
                    String(localized: "Check for new recordings", locale: locale)
                } else {
                    title
                }
            if action == .cancel {
                Button(role: .destructive) {
                    perform(action)
                } label: {
                    Label(displayedTitle, systemImage: "xmark.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("pendantImport.primaryAction")
            } else {
                Button(
                    action: { perform(action) },
                    label: {
                        HStack(spacing: 10) {
                            Image(systemName: "square.and.arrow.down.on.square.fill")
                                .font(.body.weight(.semibold))
                            Text(displayedTitle)
                        }
                        .frame(maxWidth: .infinity)
                    }
                )
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("pendantImport.primaryAction")
            }
        }
    }

    private func perform(_ action: PendantImportPresentation.Action) {
        switch action {
        case .importRecordings:
            Task { await coordinator.importRecordings() }
        case .cancel:
            coordinator.cancel()
        }
    }

    private func retryUploads(_ recordingIDs: [String]) {
        Task {
            await model.sync.retryUploads(recordingIDs: recordingIDs)
        }
    }

    private func performCleanup(
        _ action: PendantPipelinePresentation.CleanupAction,
        captureID: UUID
    ) {
        Task {
            switch action {
            case .cleanup:
                await model.pendantCleanup.cleanup(receiptID: captureID)
            case .checkStatus:
                await model.pendantCleanup.checkCleanupStatus(receiptID: captureID)
            }
        }
    }
}

struct PendantImportSettingsSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.locale) private var locale
    @Query(sort: \PendantImportReceiptEntity.updatedAt, order: .reverse)
    private var receipts: [PendantImportReceiptEntity]
    @Query private var pendantSources: [PendantSourceEntity]
    @Query private var recordings: [RecordingEntity]

    private var latestSnapshot: PendantImportPipelineSnapshot? {
        PendantImportPipelineSnapshot.latestCleanup(
            receipts: receipts,
            sources: pendantSources,
            recordings: recordings
        )
    }

    private var settingsPresentation: PendantCleanupSettingsPresentation {
        PendantCleanupSettingsPresentation.make(snapshot: latestSnapshot, locale: locale)
    }

    var body: some View {
        Section {
            Toggle(
                settingsPresentation.toggleTitle,
                isOn: Binding(
                    get: { model.pendantPreferences.automaticCleanupEnabled },
                    set: { model.pendantPreferences.setAutomaticCleanupEnabled($0) }
                )
            )
            .accessibilityIdentifier("pendantImport.automaticCleanup")

            if latestSnapshot != nil {
                LabeledContent("Last cleanup") {
                    Text(settingsPresentation.lastCleanupResult)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let technicalError = settingsPresentation.technicalError {
                    Text(technicalError)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("pendantImport.settingsCleanupTechnicalError")
                }
            } else {
                LabeledContent("Last cleanup", value: "Not yet")
            }

            if let date = model.pendantPreferences.lastSuccessfulImportAt {
                LabeledContent("Last successful copy") {
                    Text(date, format: .dateTime.year().month().day().hour().minute())
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("Last copy") {
                    let imported = model.pendantPreferences.lastImportedCount
                    let existing = model.pendantPreferences.lastAlreadyImportedCount
                    Text(
                        String(
                            localized: "\(imported) new · \(existing) already in Library",
                            locale: locale
                        )
                    )
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                LabeledContent("Last successful copy", value: "Not yet")
            }

            NavigationLink("Pendant import history") {
                PendantImportHistoryView()
            }
        } header: {
            HStack(spacing: 7) {
                Text("Pendant storage")
                PendantPreviewBadge()
            }
        } footer: {
            Text(settingsPresentation.policyExplanation)
                .accessibilityIdentifier("pendantImport.cleanupPolicyExplanation")
        }
    }
}

private struct PendantPreviewBadge: View {
    var body: some View {
        Text("Preview")
            .font(.caption2.weight(.semibold))
            .textCase(.uppercase)
            .foregroundStyle(.tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.accentColor.opacity(0.12), in: Capsule())
            .accessibilityLabel("Preview")
    }
}
