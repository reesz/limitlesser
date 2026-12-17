@testable import Limitlesser
import SwiftData
import SwiftUI
import UIKit
import XCTest

final class TimelineModelTests: XCTestCase {
    private func loadTimeline() throws -> TimelineDTO {
        let bundle = Bundle(for: TimelineModelTests.self)
        guard let url = bundle.url(forResource: "timeline", withExtension: "json") else {
            throw XCTSkip("timeline fixture missing")
        }
        return try JSONDecoder().decode(TimelineDTO.self, from: Data(contentsOf: url))
    }

    /// Assertions on user-facing strings pin an English locale — the
    /// injectable locale exists precisely so tests don't depend on the
    /// machine language.
    private let english = Locale(identifier: "en_US")

    func testStageRowsAndCompletion() throws {
        let model = try TimelineModel(timeline: loadTimeline(), locale: english)
        XCTAssertTrue(model.allDone)
        XCTAssertFalse(model.hasBlockedOrFailed)
        XCTAssertTrue(model.isFinalSummary)
        XCTAssertEqual(model.stageRows.count, 8)
        XCTAssertTrue(model.stageRows.contains { $0.stage == "Full transcription" })
    }

    func testBlockForMergedSegmentCarriesLabelsForReassignment() throws {
        let timeline = try loadTimeline()
        let model = TimelineModel(timeline: timeline, locale: english)
        guard let segment = timeline.mergedSegments.first else {
            throw XCTSkip("timeline fixture has no merged segments")
        }
        let block = model.block(for: segment)
        XCTAssertEqual(block.id, segment.id)
        XCTAssertEqual(block.t0, segment.t0)
        XCTAssertEqual(block.t1, segment.t1)
        XCTAssertEqual(block.text, segment.text)
        XCTAssertEqual(block.speakerRawLabel, segment.speaker)
        XCTAssertEqual(block.speakerOriginalLabel, segment.originalSpeaker)
        XCTAssertEqual(block.speakerName, model.speakerLabel(segment.speaker))
        XCTAssertEqual(model.voiceSamples(for: [segment.speaker], count: 6).count <= 6, true)
    }

    func testVoiceSamplesSkipFragmentsAndNoiseParagraphsHaveNoName() throws {
        var timeline = try loadTimeline()
        let fragment = MergedSegmentDTO(
            id: "ms-0001", t0: 10, t1: 16, speaker: "SPEAKER_07", originalSpeaker: nil,
            text: "um", originalText: nil
        )
        let sentence = MergedSegmentDTO(
            id: "ms-0002", t0: 30, t1: 33, speaker: "SPEAKER_07", originalSpeaker: nil,
            text: "we should ship the plan player first", originalText: nil
        )
        let silence = MergedSegmentDTO(
            id: "ms-0003", t0: 40, t1: 41, speaker: "noise", originalSpeaker: "SPEAKER_07",
            text: "so", originalText: nil
        )
        timeline.mergedSegments = [fragment, sentence, silence]
        timeline.speakers = [
            SpeakerAssignmentDTO(
                label: "SPEAKER_07", speakerId: nil, name: nil, similarity: nil, durationS: 30,
                color: nil, state: "unassigned", paragraphs: 51, wordsPerSecond: 1.5,
                fragmentShare: 0.69, suspectNoise: true
            ),
        ]
        let model = TimelineModel(timeline: timeline, locale: english)
        XCTAssertFalse(TimelineModel.isSpeechSample(fragment))
        XCTAssertTrue(TimelineModel.isSpeechSample(sentence))
        XCTAssertEqual(model.voiceSamples(for: ["SPEAKER_07"], count: 6).map(\.id), ["ms-0002"])
        // Only fragments left: fall back to them rather than showing nothing.
        timeline.mergedSegments = [fragment]
        XCTAssertEqual(
            TimelineModel(timeline: timeline, locale: english).voiceSamples(for: ["SPEAKER_07"]).map(\.id),
            ["ms-0001"]
        )
        let block = model.block(for: silence)
        XCTAssertNil(block.speakerName)
        XCTAssertEqual(block.speakerRawLabel, "noise")
        XCTAssertEqual(block.speakerOriginalLabel, "SPEAKER_07")
        XCTAssertEqual(model.speakerLabel("noise"), "Silence")
        XCTAssertTrue(model.speakerGroups[0].suspectNoise)
        XCTAssertTrue(model.speakerGroups[0].representative.suspectNoise == true)
    }

    func testNoiseVoicesKeepTheirStateInGroups() throws {
        var timeline = try loadTimeline()
        timeline.speakers = [
            SpeakerAssignmentDTO(
                label: "SPEAKER_07", speakerId: nil, name: nil, similarity: nil, durationS: 30,
                color: nil, origin: "noise", state: "noise"
            ),
        ]
        let model = TimelineModel(timeline: timeline, locale: english)
        XCTAssertTrue(model.speakerGroups[0].isNoise)
        XCTAssertTrue(model.speakerGroups[0].representative.isNoise)
    }

    func testEmptyAndParagraphlessVoicesAreHiddenAndNoiseVoicesLoseTheirName() throws {
        var timeline = try loadTimeline()
        timeline.mergedSegments = [
            MergedSegmentDTO(
                id: "ms-0001", t0: 1, t1: 4, speaker: "SPEAKER_01", originalSpeaker: nil,
                text: "we should ship the plan player first", originalText: nil
            ),
            MergedSegmentDTO(
                id: "ms-0002", t0: 5, t1: 8, speaker: "SPEAKER_07", originalSpeaker: nil,
                text: "true or false okay", originalText: nil
            ),
        ]
        timeline.speakers = [
            SpeakerAssignmentDTO(
                label: "SPEAKER_01",
                speakerId: nil,
                name: nil,
                similarity: nil,
                durationS: 30,
                color: nil,
                state: "unassigned"
            ),
            SpeakerAssignmentDTO(
                label: "SPEAKER_07",
                speakerId: nil,
                name: nil,
                similarity: nil,
                durationS: 30,
                color: nil,
                origin: "noise",
                state: "noise"
            ),
            SpeakerAssignmentDTO(
                label: "SPEAKER_10",
                speakerId: nil,
                name: nil,
                similarity: nil,
                durationS: 20,
                color: nil,
                state: "empty"
            ),
            SpeakerAssignmentDTO(
                label: "SPEAKER_11",
                speakerId: nil,
                name: nil,
                similarity: nil,
                durationS: 20,
                color: nil,
                state: "unassigned"
            ),
        ]
        let model = TimelineModel(timeline: timeline, locale: english)
        // The server decides "empty"; the app hides it and nothing else.
        XCTAssertEqual(
            model.speakerGroups.map(\.primaryLabel), ["SPEAKER_01", "SPEAKER_07", "SPEAKER_11"]
        )
        XCTAssertNil(model.block(for: timeline.mergedSegments[1]).speakerName)
        XCTAssertEqual(model.block(for: timeline.mergedSegments[0]).speakerName, "Speaker 1")
    }

    func testSuggestedVoicesAreNotGroupedWithLinkedOnes() throws {
        var timeline = try loadTimeline()
        timeline.speakers = [
            SpeakerAssignmentDTO(
                label: "SPEAKER_01", speakerId: "sp-pat", name: "Pat", similarity: 0.9,
                durationS: 60, color: nil, suggestedSpeakerId: nil, suggestedName: nil,
                suggestedSimilarity: nil, agreement: 0.9, origin: "auto", state: "linked"
            ),
            SpeakerAssignmentDTO(
                label: "SPEAKER_02", speakerId: nil, name: nil, similarity: nil,
                durationS: 30, color: nil, suggestedSpeakerId: "sp-pat", suggestedName: "Pat",
                suggestedSimilarity: 0.78, agreement: 0.4, origin: nil, state: "suggested"
            ),
        ]
        let model = TimelineModel(timeline: timeline, locale: english)
        XCTAssertEqual(model.speakerGroups.count, 2)
        XCTAssertEqual(model.speakerGroups[1].suggestedName, "Pat")
        XCTAssertTrue(model.speakerGroups[1].representative.isSuggested)
        XCTAssertFalse(model.speakerGroups[0].representative.isSuggested)
    }

    func testSpeakerAssignmentDecodesV2AndLegacyFields() throws {
        let json = #"""
        {"label":"SPEAKER_02","speaker_id":null,"name":null,"similarity":null,"duration_s":30,
         "suggested_speaker_id":"sp-pat","suggested_name":"Pat","suggested_similarity":0.78,
         "agreement":0.4,"origin":null,"state":"suggested"}
        """#
        let dto = try JSONDecoder().decode(SpeakerAssignmentDTO.self, from: Data(json.utf8))
        XCTAssertEqual(dto.suggestedName, "Pat")
        XCTAssertTrue(dto.isSuggested)
        let legacy = #"{"label":"SPEAKER_01","speaker_id":"sp-pat","name":"Pat","similarity":1.0}"#
        let old = try JSONDecoder().decode(SpeakerAssignmentDTO.self, from: Data(legacy.utf8))
        XCTAssertFalse(old.isSuggested)
        XCTAssertNil(old.state)
    }

    func testSuccessfulDiarizationWithoutSpeakersIsPresentedAsWarning() throws {
        var timeline = try loadTimeline()
        timeline.speakers = []
        let model = TimelineModel(timeline: timeline, locale: english)

        XCTAssertTrue(model.allDone)
        XCTAssertTrue(model.hasSpeakerDetectionWarning)
        XCTAssertTrue(model.stageRows.contains {
            $0.stage == "Speaker detection"
                && $0.state == "warning"
                && $0.detail == "No speakers detected"
        })
    }

    func testMissingTimelineExplainsQueuedRecordingInsteadOfShowingGenericLoading() {
        let presentation = SessionPlaceholderPresentation.make(
            recordingStatus: "awaiting_upload",
            pipelineStatus: "On this iPhone",
            technicalDetail: nil,
            locale: english
        )

        XCTAssertEqual(presentation.title, "On this iPhone")
        XCTAssertEqual(
            presentation.message,
            "Waiting to upload before processing can begin."
        )
        XCTAssertEqual(presentation.kind, .pending)
    }

    func testCacheRecoveryPromotesValidCachedTimelineWhenVisibleTimelineIsNil() throws {
        let cachedJSON = try JSONEncoder().encode(loadTimeline())

        let adopted = SessionTimelineRecovery.adopt(
            cachedJSON: cachedJSON,
            preserving: nil
        )

        XCTAssertEqual(adopted?.recording.id, "20260809-145005-feabcd")
        XCTAssertEqual(adopted?.recording.title, "Testtitel")
    }

    func testCacheRecoveryPreservesVisibleTimelineWhenCacheIsInvalid() throws {
        let visible = try loadTimeline()

        let adopted = SessionTimelineRecovery.adopt(
            cachedJSON: Data("not timeline JSON".utf8),
            preserving: visible
        )

        XCTAssertEqual(adopted?.recording.id, "20260809-145005-feabcd")
        XCTAssertEqual(adopted?.recording.title, "Testtitel")
    }

    func testTimelineRecoveryRefreshesForProcessingProgressOnlyWhenDetailsAreMissing() throws {
        let processing = SessionTimelineRecovery.Progress(
            status: "processing", jobsDone: 3, jobsTotal: 10
        )
        let progressed = SessionTimelineRecovery.Progress(
            status: "processing", jobsDone: 4, jobsTotal: 10
        )
        let visibleTimeline = try loadTimeline()

        XCTAssertTrue(SessionTimelineRecovery.shouldRefresh(
            visibleTimeline: nil,
            previousProgress: processing,
            currentProgress: progressed
        ))
        XCTAssertFalse(SessionTimelineRecovery.shouldRefresh(
            visibleTimeline: visibleTimeline,
            previousProgress: processing,
            currentProgress: progressed
        ))
        XCTAssertFalse(SessionTimelineRecovery.shouldRefresh(
            visibleTimeline: nil,
            previousProgress: processing,
            currentProgress: processing
        ))
    }

    func testTimelineRecoveryRefreshesWhenProcessingBecomesReady() {
        XCTAssertTrue(SessionTimelineRecovery.shouldRefresh(
            visibleTimeline: nil,
            previousProgress: .init(status: "processing", jobsDone: 9, jobsTotal: 10),
            currentProgress: .init(status: "ready", jobsDone: 10, jobsTotal: 10)
        ))
    }

    func testLibrarySelectionAndDetailIdentityAreServerScoped() {
        let firstScope = LibrarySelectionScope(
            serverKey: "first.local:8420",
            recordingIDs: ["first-only", "shared-id"]
        )
        let secondScope = LibrarySelectionScope(
            serverKey: "second.local:8420",
            recordingIDs: ["second-only", "shared-id"]
        )

        XCTAssertNil(secondScope.retaining(selection: "first-only"))
        XCTAssertEqual(secondScope.retaining(selection: "shared-id"), "shared-id")
        XCTAssertNotEqual(
            firstScope.detailIdentity(recordingID: "shared-id"),
            secondScope.detailIdentity(recordingID: "shared-id")
        )
        XCTAssertFalse(RecordingServerScope.includes(
            recordingServerKey: "first.local:8420",
            isLocalOnly: false,
            activeServerKey: "second.local:8420"
        ))
    }

    @MainActor
    func testRecoveryControllerPromotesOnlyValidCacheRevisions() throws {
        let controller = SessionTimelineRecoveryController()
        let cachedJSON = try JSONEncoder().encode(loadTimeline())

        let adopted = controller.cacheRevisionDidChange(cachedJSON: cachedJSON)
        let unchanged = controller.cacheRevisionDidChange(
            cachedJSON: Data("not timeline JSON".utf8)
        )

        XCTAssertEqual(adopted?.recording.id, "20260809-145005-feabcd")
        XCTAssertEqual(adopted?.recording.title, "Testtitel")
        XCTAssertNil(unchanged)
    }

    @MainActor
    func testRecoveryControllerSerializesProgressRefreshAndCancelsPendingWork() async throws {
        let controller = SessionTimelineRecoveryController()
        let processing = SessionTimelineRecovery.Progress(
            status: "processing", jobsDone: 3, jobsTotal: 10
        )
        let progressed = SessionTimelineRecovery.Progress(
            status: "processing", jobsDone: 4, jobsTotal: 10
        )
        let refreshStarted = expectation(description: "one recovery refresh")
        refreshStarted.assertForOverFulfill = true
        let refreshGate = SessionRecoveryRefreshGate()
        var staleAdoptionCount = 0
        var pendingRefreshCount = 0
        let visibleTimeline = try loadTimeline()

        controller.progressDidChange(
            visibleTimeline: visibleTimeline,
            previousProgress: processing,
            currentProgress: progressed,
            refresh: { XCTFail("Visible details must suppress recovery refreshes") },
            adopt: {
                XCTFail("Visible details must suppress cache adoption")
                return false
            }
        )
        XCTAssertFalse(controller.hasRecoveryInFlight)

        controller.progressDidChange(
            visibleTimeline: nil,
            previousProgress: processing,
            currentProgress: progressed,
            refresh: {
                refreshStarted.fulfill()
                await refreshGate.wait()
            },
            adopt: {
                staleAdoptionCount += 1
                return true
            }
        )
        controller.progressDidChange(
            visibleTimeline: nil,
            previousProgress: progressed,
            currentProgress: .init(status: "processing", jobsDone: 5, jobsTotal: 10),
            refresh: { pendingRefreshCount += 1 },
            adopt: { true }
        )

        await fulfillment(of: [refreshStarted], timeout: 1)
        XCTAssertTrue(controller.hasRecoveryInFlight)
        controller.cancelRecovery()
        XCTAssertFalse(controller.hasRecoveryInFlight)
        refreshGate.release()
        let actorBarrier = expectation(description: "cancelled recovery actor barrier")
        Task { @MainActor in actorBarrier.fulfill() }
        await fulfillment(of: [actorBarrier], timeout: 1)
        XCTAssertEqual(staleAdoptionCount, 0)
        XCTAssertEqual(pendingRefreshCount, 0)
    }

    @MainActor
    func testRecoveryLifecycleRunsLatestReadyEdgeAfterFirstMiss() async throws {
        let lifecycle = SessionTimelineRecoveryLifecycle()
        let cachedTimeline = try loadTimeline()
        let firstRefreshGate = SessionRecoveryRefreshGate()
        let firstRefreshStarted = expectation(description: "first recovery refresh starts")
        let trailingRefreshStarted = expectation(description: "ready edge starts a trailing refresh")
        let trailingTimelineAdopted = expectation(description: "trailing refresh adopts details")
        var cachedJSON: Data?
        var refreshCount = 0

        let callbacks = SessionTimelineRecoveryLifecycle.ProgressCallbacks(
            cachedJSON: { cachedJSON },
            refresh: {
                refreshCount += 1
                if refreshCount == 1 {
                    firstRefreshStarted.fulfill()
                    await firstRefreshGate.wait()
                } else {
                    cachedJSON = try? JSONEncoder().encode(cachedTimeline)
                    trailingRefreshStarted.fulfill()
                }
            },
            adopt: { timeline in
                XCTAssertEqual(timeline.recording.id, cachedTimeline.recording.id)
                trailingTimelineAdopted.fulfill()
            }
        )

        lifecycle.progressDidChange(
            visibleTimeline: nil,
            previousProgress: .init(status: "processing", jobsDone: 8, jobsTotal: 10),
            currentProgress: .init(status: "processing", jobsDone: 9, jobsTotal: 10),
            callbacks: callbacks
        )
        await fulfillment(of: [firstRefreshStarted], timeout: 1)

        lifecycle.progressDidChange(
            visibleTimeline: nil,
            previousProgress: .init(status: "processing", jobsDone: 9, jobsTotal: 10),
            currentProgress: .init(status: "ready", jobsDone: 10, jobsTotal: 10),
            callbacks: callbacks
        )
        firstRefreshGate.release()

        await fulfillment(of: [trailingRefreshStarted, trailingTimelineAdopted], timeout: 1)
        XCTAssertEqual(refreshCount, 2)
    }

    @MainActor
    func testRecoveryLifecycleInvalidRevisionSupersedesQueuedValidAdoption() async throws {
        let lifecycle = SessionTimelineRecoveryLifecycle()
        let cachedJSON = try JSONEncoder().encode(loadTimeline())
        var adoptedRecordingIDs: [String] = []

        lifecycle.cacheRevisionDidChange(cachedJSON: cachedJSON) { timeline in
            adoptedRecordingIDs.append(timeline.recording.id)
        }
        lifecycle.cacheRevisionDidChange(cachedJSON: Data("invalid timeline".utf8)) { timeline in
            adoptedRecordingIDs.append(timeline.recording.id)
        }

        let actorBarrier = expectation(description: "cache adoption actor barrier")
        Task { @MainActor in actorBarrier.fulfill() }
        await fulfillment(of: [actorBarrier], timeout: 1)

        XCTAssertEqual(adoptedRecordingIDs, [])
    }

    @MainActor
    func testSessionViewRecoveryLifecycleForwardsAllSwiftUIHandlers() async throws {
        let lifecycle = SessionTimelineRecoveryLifecycle()
        let cachedJSON = try JSONEncoder().encode(loadTimeline())
        let processing = SessionTimelineRecovery.Progress(
            status: "processing", jobsDone: 3, jobsTotal: 10
        )
        let progressed = SessionTimelineRecovery.Progress(
            status: "processing", jobsDone: 4, jobsTotal: 10
        )

        let cacheAdopted = expectation(description: "cache revision adopts details")
        lifecycle.cacheRevisionDidChange(cachedJSON: cachedJSON) { timeline in
            XCTAssertEqual(timeline.recording.id, "20260809-145005-feabcd")
            cacheAdopted.fulfill()
        }
        await fulfillment(of: [cacheAdopted], timeout: 1)

        let visibleTimeline = try loadTimeline()
        lifecycle.progressDidChange(
            visibleTimeline: visibleTimeline,
            previousProgress: processing,
            currentProgress: progressed,
            callbacks: .init(
                cachedJSON: { cachedJSON },
                refresh: { XCTFail("Visible details must suppress recovery refreshes") },
                adopt: { _ in XCTFail("Visible details must suppress cache adoption") }
            )
        )

        let recoveryRefresh = expectation(description: "one progress recovery refresh")
        recoveryRefresh.assertForOverFulfill = true
        let recoveryAdoption = expectation(description: "recovery adopts refreshed cache")
        lifecycle.progressDidChange(
            visibleTimeline: nil,
            previousProgress: processing,
            currentProgress: progressed,
            callbacks: .init(
                cachedJSON: { cachedJSON },
                refresh: { recoveryRefresh.fulfill() },
                adopt: { timeline in
                    XCTAssertEqual(timeline.recording.id, "20260809-145005-feabcd")
                    recoveryAdoption.fulfill()
                }
            )
        )
        lifecycle.progressDidChange(
            visibleTimeline: nil,
            previousProgress: progressed,
            currentProgress: .init(status: "processing", jobsDone: 5, jobsTotal: 10),
            callbacks: .init(
                cachedJSON: { cachedJSON },
                refresh: { XCTFail("Recovery requests must be coalesced") },
                adopt: { _ in XCTFail("Coalesced recovery must not adopt") }
            )
        )
        await fulfillment(of: [recoveryRefresh, recoveryAdoption], timeout: 1)

        let delayedRefresh = expectation(description: "delayed recovery starts")
        let delayedRefreshCompleted = expectation(description: "cancelled recovery completes")
        let delayedRefreshGate = SessionRecoveryRefreshGate()
        var staleAdoptionCount = 0
        var delayedRefreshWasCancelled = false
        lifecycle.progressDidChange(
            visibleTimeline: nil,
            previousProgress: progressed,
            currentProgress: .init(status: "processing", jobsDone: 5, jobsTotal: 10),
            callbacks: .init(
                cachedJSON: { cachedJSON },
                refresh: {
                    delayedRefresh.fulfill()
                    await delayedRefreshGate.wait()
                    delayedRefreshWasCancelled = Task.isCancelled
                    delayedRefreshCompleted.fulfill()
                },
                adopt: { _ in staleAdoptionCount += 1 }
            )
        )
        await fulfillment(of: [delayedRefresh], timeout: 1)
        lifecycle.disappeared()
        delayedRefreshGate.release()
        await fulfillment(of: [delayedRefreshCompleted], timeout: 1)
        let cancellationBarrier = expectation(description: "cancelled lifecycle actor barrier")
        Task { @MainActor in cancellationBarrier.fulfill() }
        await fulfillment(of: [cancellationBarrier], timeout: 1)
        XCTAssertTrue(delayedRefreshWasCancelled)
        XCTAssertEqual(staleAdoptionCount, 0)
    }

    @MainActor
    func testHostedSessionViewForwardsRecoveryChangesAndDisappearance() async throws {
        let cachedTimeline = try loadTimeline()
        let container = try StoreSupport.container(inMemory: true)
        let suiteName = "session-recovery-view-" + UUID().uuidString
        let defaults = try XCTUnwrap(
            UserDefaults(suiteName: suiteName)
        )
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            defaults: defaults,
            persistentContainerFactory: { container }
        )
        let context = ModelContext(container)
        let visibleRecording = RecordingEntity(
            id: cachedTimeline.recording.id,
            title: "Pending details",
            createdAt: "2026-08-09T14:50:05Z",
            status: "processing"
        )
        context.insert(visibleRecording)
        try context.save()

        let cacheAdopted = expectation(description: "cache revision adopts in SessionView")
        let visibleProgressObserved = expectation(description: "visible progress change observed")
        var visibleRefreshCount = 0
        let visibleHost = HostedSessionView(
            SessionView(
                recordingID: visibleRecording.id,
                recoveryCallbacks: SessionViewRecoveryCallbacks(
                    refresh: { visibleRefreshCount += 1 },
                    adopted: { timeline in
                        XCTAssertEqual(timeline.recording.id, cachedTimeline.recording.id)
                        cacheAdopted.fulfill()
                    },
                    progressObserved: { visibleProgressObserved.fulfill() }
                )
            )
            .environment(model)
            .modelContainer(container)
        )
        await visibleHost.settle()
        visibleRecording.timelineJSON = try JSONEncoder().encode(cachedTimeline)
        visibleRecording.timelineFetchedAt = Date()
        try context.save()
        await fulfillment(of: [cacheAdopted], timeout: 1)

        visibleRecording.jobsDone = 1
        try context.save()
        await fulfillment(of: [visibleProgressObserved], timeout: 1)
        XCTAssertEqual(visibleRefreshCount, 0)
        visibleHost.removeContent()

        let pendingRecording = RecordingEntity(
            id: "recovery-pending",
            title: "Pending recovery",
            createdAt: "2026-08-09T14:50:05Z",
            status: "processing"
        )
        pendingRecording.timelineJSON = try JSONEncoder().encode(cachedTimeline)
        context.insert(pendingRecording)
        try context.save()

        let recoveryRefresh = expectation(description: "one hosted recovery refresh")
        recoveryRefresh.assertForOverFulfill = true
        let refreshCompleted = expectation(description: "hosted recovery refresh completes")
        let refreshGate = SessionRecoveryRefreshGate()
        var refreshWasCancelled = false
        let pendingHost = HostedSessionView(
            SessionView(
                recordingID: pendingRecording.id,
                recoveryCallbacks: SessionViewRecoveryCallbacks(
                    refresh: {
                        recoveryRefresh.fulfill()
                        await refreshGate.wait()
                        refreshWasCancelled = Task.isCancelled
                        refreshCompleted.fulfill()
                    },
                    adopted: { _ in XCTFail("A disappeared view must not adopt recovery data") }
                )
            )
            .environment(model)
            .modelContainer(container)
        )
        await pendingHost.settle()
        pendingRecording.jobsDone = 1
        try context.save()
        await fulfillment(of: [recoveryRefresh], timeout: 1)

        pendingRecording.jobsDone = 2
        try context.save()
        await Task.yield()
        pendingHost.removeContent()
        refreshGate.release()
        await fulfillment(of: [refreshCompleted], timeout: 1)
        XCTAssertTrue(refreshWasCancelled)
    }

    @MainActor
    func testHostedSessionViewPreservesVisibleTimelineAcrossInvalidPullRefresh() async throws {
        let cachedTimeline = try loadTimeline()
        let container = try StoreSupport.container(inMemory: true)
        let suiteName = "session-invalid-cache-view-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            defaults: defaults,
            persistentContainerFactory: { container }
        )
        let context = ModelContext(container)
        let recording = RecordingEntity(
            id: cachedTimeline.recording.id,
            title: "Pending details",
            createdAt: "2026-08-09T14:50:05Z",
            status: "processing"
        )
        context.insert(recording)
        try context.save()

        let validCacheAdopted = expectation(description: "valid cache is visible")
        let pullRefreshCompleted = expectation(description: "pull refresh completes")
        var recoveryRefreshCount = 0
        let host = HostedSessionView(
            SessionView(
                recordingID: recording.id,
                recoveryCallbacks: SessionViewRecoveryCallbacks(
                    refresh: { recoveryRefreshCount += 1 },
                    adopted: { timeline in
                        XCTAssertEqual(timeline.recording.id, recording.id)
                        validCacheAdopted.fulfill()
                    },
                    pullRefreshCompleted: { pullRefreshCompleted.fulfill() }
                )
            )
            .environment(model)
            .modelContainer(container)
        )
        await host.settle()
        recording.timelineJSON = try JSONEncoder().encode(cachedTimeline)
        recording.timelineFetchedAt = Date(timeIntervalSince1970: 1_786_372_001)
        try context.save()
        await fulfillment(of: [validCacheAdopted], timeout: 1)

        recording.timelineJSON = Data("invalid timeline".utf8)
        recording.timelineFetchedAt = Date(timeIntervalSince1970: 1_786_372_002)
        try context.save()
        await host.settle()
        XCTAssertTrue(host.triggerRefresh())
        await fulfillment(of: [pullRefreshCompleted], timeout: 1)

        recording.jobsDone = 1
        try context.save()
        await host.settle()

        XCTAssertEqual(recoveryRefreshCount, 0)
        host.removeContent()
    }

    @MainActor
    func testHostedSessionViewRejectsCacheForAnotherRecording() async throws {
        let wrongTimeline = try loadTimeline()
        let container = try StoreSupport.container(inMemory: true)
        let suiteName = "session-wrong-cache-view-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            defaults: defaults,
            persistentContainerFactory: { container }
        )
        let context = ModelContext(container)
        let recording = RecordingEntity(
            id: "expected-recording",
            title: "Expected recording",
            createdAt: "2026-08-09T14:50:05Z",
            status: "processing"
        )
        context.insert(recording)
        try context.save()
        var adoptedRecordingIDs: [String] = []
        let host = HostedSessionView(
            SessionView(
                recordingID: recording.id,
                recoveryCallbacks: SessionViewRecoveryCallbacks(
                    refresh: {},
                    adopted: { adoptedRecordingIDs.append($0.recording.id) }
                )
            )
            .environment(model)
            .modelContainer(container)
        )
        await host.settle()

        recording.timelineJSON = try JSONEncoder().encode(wrongTimeline)
        recording.timelineFetchedAt = Date(timeIntervalSince1970: 1_786_372_003)
        try context.save()
        await host.settle()

        XCTAssertEqual(adoptedRecordingIDs, [])
        host.removeContent()
    }

    @MainActor
    func testHostedSessionViewRejectsSelectedEntityFromAnotherServer() async throws {
        let cachedTimeline = try loadTimeline()
        let container = try StoreSupport.container(inMemory: true)
        let suiteName = "session-server-scope-view-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            defaults: defaults,
            persistentContainerFactory: { container }
        )
        model.sync.simulateOffline = true
        await model.sync.start(container: container)
        model.sync.stop()
        let context = ModelContext(container)
        let recording = RecordingEntity(
            id: cachedTimeline.recording.id,
            title: "Old-server recording",
            createdAt: "2026-08-09T14:50:05Z",
            status: "processing"
        )
        recording.serverKey = "old-server.local:8420"
        recording.timelineJSON = try JSONEncoder().encode(cachedTimeline)
        recording.timelineFetchedAt = Date(timeIntervalSince1970: 1_786_372_004)
        context.insert(recording)
        try context.save()
        var adoptedRecordingIDs: [String] = []
        let initialCacheAdoptionCompleted = expectation(description: "initial cache adoption completes")
        var initialCacheAdopted: Bool?
        let host = HostedSessionView(
            SessionView(
                recordingID: recording.id,
                recoveryCallbacks: SessionViewRecoveryCallbacks(
                    refresh: {},
                    adopted: { adoptedRecordingIDs.append($0.recording.id) },
                    initialCacheAdoptionCompleted: { adopted in
                        initialCacheAdopted = adopted
                        initialCacheAdoptionCompleted.fulfill()
                    }
                )
            )
            .environment(model)
            .modelContainer(container)
        )
        await fulfillment(of: [initialCacheAdoptionCompleted], timeout: 1)

        XCTAssertEqual(initialCacheAdopted, false)
        XCTAssertEqual(adoptedRecordingIDs, [])
        host.removeContent()
    }

    func testTerminalProcessingFailureCoversEmptyAndRunningTimelines() throws {
        let base = try loadTimeline()
        var failedRecording = base.recording
        failedRecording.status = "error"

        let emptyTimeline = TimelineDTO(
            recording: failedRecording, stages: [], summaryKind: base.summaryKind,
            topics: base.topics, blocks: base.blocks, liveSegments: base.liveSegments,
            mergedSegments: base.mergedSegments, speakers: base.speakers, overview: base.overview,
            highlights: base.highlights
        )
        let runningTimeline = TimelineDTO(
            recording: failedRecording,
            stages: [StageStatusDTO(
                stage: "transcode", state: "running", etaS: 15, error: nil, blockedReason: nil
            )],
            summaryKind: base.summaryKind, topics: base.topics, blocks: base.blocks,
            liveSegments: base.liveSegments, mergedSegments: base.mergedSegments,
            speakers: base.speakers, overview: base.overview, highlights: base.highlights
        )

        XCTAssertTrue(TimelineModel(timeline: emptyTimeline).hasTerminalProcessingFailure)
        XCTAssertTrue(TimelineModel(timeline: runningTimeline).hasTerminalProcessingFailure)
    }

    func testTerminalPlaceholderPreservesTechnicalFailureDetail() {
        let presentation = SessionPlaceholderPresentation.make(
            recordingStatus: "error",
            pipelineStatus: "Processing failed",
            technicalDetail: "server pipeline stage final_asr failed"
        )

        XCTAssertEqual(presentation.kind, .failure)
        XCTAssertEqual(presentation.technicalDetail, "server pipeline stage final_asr failed")
    }

    func testBlockResolutionForChapters() throws {
        let model = try TimelineModel(timeline: loadTimeline())
        let chapter = model.timeline.topics[0].chapters[0]
        let blocks = model.blocks(for: chapter)
        XCTAssertEqual(blocks.count, chapter.blockIDs.count)
        XCTAssertFalse(blocks[0].text.isEmpty)
    }

    func testEtaAndTimeFormatting() {
        XCTAssertEqual(TimelineModel.etaText(45, locale: english), "~45 s")
        XCTAssertEqual(TimelineModel.etaText(150, locale: english), "~3 min")
        XCTAssertEqual(TimelineModel.timeText(65), "1:05")
        XCTAssertEqual(TimelineModel.timeText(0), "0:00")
    }

    /// Hour mode splits a long duration into h:mm:ss; the minutes column
    /// is what's left after whole hours, never the running minute count.
    func testHourTextSplitsHoursMinutesSeconds() {
        XCTAssertEqual(TimelineModel.hourText(137 * 60 + 10), "2:17:10")
        XCTAssertEqual(TimelineModel.hourText(3600), "1:00:00")
        XCTAssertEqual(TimelineModel.hourText(3661), "1:01:01")
        XCTAssertEqual(TimelineModel.hourText(10 * 3600 + 5), "10:00:05")
        // Below an hour there is nothing to split — same as the minute form.
        XCTAssertEqual(TimelineModel.hourText(65), "1:05")
        XCTAssertEqual(TimelineModel.hourText(0), "0:00")
    }

    /// Only recordings of an hour or more offer the hours/minutes toggle.
    func testDurationTextHonoursHourPreference() {
        XCTAssertEqual(TimelineModel.durationText(137 * 60 + 10, inHours: true), "2:17:10")
        XCTAssertEqual(TimelineModel.durationText(137 * 60 + 10, inHours: false), "137:10")
        XCTAssertEqual(TimelineModel.durationText(3599, inHours: true), "59:59")
        XCTAssertEqual(TimelineModel.durationText(3599, inHours: false), "59:59")
        XCTAssertTrue(TimelineModel.durationHasHours(3600))
        XCTAssertFalse(TimelineModel.durationHasHours(3599))
    }

    func testSpeakerLabel() throws {
        let model = try TimelineModel(timeline: loadTimeline())
        XCTAssertEqual(model.speakerLabel("SPEAKER_00"), "Speaker 0")
        XCTAssertEqual(model.speakerLabel("SPEAKER_12"), "Speaker 12")
    }

    func testRecordedAtParserAcceptsOffsetFractionalAndLocalTimestamps() throws {
        let offset = try XCTUnwrap(TimelineModel.recordedAtDate("2026-08-09T18:24:31+02:00"))
        let fractional = try XCTUnwrap(TimelineModel.recordedAtDate("2026-08-09T16:24:31.123Z"))
        XCTAssertEqual(
            fractional.timeIntervalSince1970,
            offset.timeIntervalSince1970 + 0.123,
            accuracy: 0.001
        )
        XCTAssertNotNil(TimelineModel.recordedAtDate("2026-08-09T18:24:31"))
        XCTAssertNil(TimelineModel.recordedAtDate("not-a-date"))
    }

    func testSpeakerGroupsCollapseLinkedLabelsAndSampleEveryMember() throws {
        let base = try loadTimeline()
        let voices = [
            SpeakerAssignmentDTO(
                label: "SPEAKER_01", speakerId: "pat", name: "Pat",
                similarity: 0.9, durationS: 10, color: "#ff0000"
            ),
            SpeakerAssignmentDTO(
                label: "SPEAKER_02", speakerId: "pat", name: "Pat",
                similarity: 0.5, durationS: 2, color: "#ff0000"
            ),
            SpeakerAssignmentDTO(
                label: "SPEAKER_03", speakerId: nil, name: nil,
                similarity: nil, durationS: 3, color: nil
            ),
        ]
        let segments = [
            MergedSegmentDTO(
                id: "one", t0: 0, t1: 2, speaker: "SPEAKER_01", text: "one", originalText: nil
            ),
            MergedSegmentDTO(
                id: "two", t0: 3, t1: 5, speaker: "SPEAKER_02", text: "two", originalText: nil
            ),
        ]
        let timeline = TimelineDTO(
            recording: base.recording, stages: base.stages, summaryKind: base.summaryKind,
            topics: base.topics, blocks: base.blocks, liveSegments: base.liveSegments,
            mergedSegments: segments, speakers: voices, overview: base.overview,
            highlights: base.highlights
        )

        let model = TimelineModel(timeline: timeline)
        XCTAssertEqual(model.speakerGroups.count, 2)
        let pat = try XCTUnwrap(model.speakerGroups.first { $0.speakerId == "pat" })
        XCTAssertEqual(pat.labels, ["SPEAKER_01", "SPEAKER_02"])
        XCTAssertEqual(pat.durationS, 12)
        XCTAssertEqual(pat.similarity ?? 0, (0.9 * 10 + 0.5 * 2) / 12, accuracy: 0.0001)
        XCTAssertEqual(Set(model.voiceSamples(for: pat.labels).map(\.speaker)), Set(pat.labels))
    }

    func testPlayheadSelectionFallsBackToPreviousChapterInGaps() throws {
        let model = try TimelineModel(timeline: loadTimeline())
        let topics = model.timeline.topics
        guard let firstTopic = topics.first, let firstChapter = firstTopic.chapters.first else {
            throw XCTSkip("fixture has no chapters")
        }

        // Inside the first chapter: selected directly.
        let inside = model.selection(at: firstChapter.t0 + 0.1)
        XCTAssertEqual(inside.topicID, firstTopic.id)
        XCTAssertEqual(inside.chapterID, firstChapter.id)

        // In a gap AFTER a chapter ends (before the next starts), the previous
        // chapter stays selected — never "nothing".
        let gap = model.selection(at: firstChapter.t1 + 0.001)
        XCTAssertEqual(gap.chapterID, firstChapter.id)

        // Before everything: first chapter is selected as a sane default.
        let before = model.selection(at: -1)
        XCTAssertEqual(before.topicID, firstTopic.id)
        XCTAssertEqual(before.chapterID, firstChapter.id)

        // Way past the end: last chapter remains selected.
        let last = model.selection(at: 1_000_000)
        XCTAssertEqual(last.topicID, topics.last?.id)
        XCTAssertEqual(last.chapterID, topics.last?.chapters.last?.id)
    }

    // MARK: - Processing segments (Progress | Transcript | Chapters switcher)

    /// Re-decode the fixture with its first stage still running — the DTO's
    /// stage list is immutable, so the tweak happens in JSON.
    private func runningTimeline() throws -> TimelineDTO {
        let bundle = Bundle(for: TimelineModelTests.self)
        guard let url = bundle.url(forResource: "timeline", withExtension: "json") else {
            throw XCTSkip("timeline fixture missing")
        }
        var json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
        var stages = try XCTUnwrap(json["stages"] as? [[String: Any]])
        stages[0]["state"] = "running"
        json["stages"] = stages
        // Distinct id: hosted tests store this next to the done fixture.
        var recording = try XCTUnwrap(json["recording"] as? [String: Any])
        recording["id"] = "running-switcher-probe"
        json["recording"] = recording
        return try JSONDecoder().decode(
            TimelineDTO.self,
            from: JSONSerialization.data(withJSONObject: json)
        )
    }

    @MainActor
    func testHostedSessionViewShowsSwitcherWhileProcessingAndHidesItWhenDone() async throws {
        let container = try StoreSupport.container(inMemory: true)
        let suiteName = "processing-switcher-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            defaults: defaults,
            persistentContainerFactory: { container }
        )
        let context = ModelContext(container)

        /// Adoption goes through the cache-revision observer (deterministic):
        /// host the empty entity first, then land the timeline JSON.
        func host(_ timeline: TimelineDTO, status: String) async throws -> HostedSessionView {
            let entity = RecordingEntity(
                id: timeline.recording.id,
                title: "Switcher probe",
                createdAt: "2026-08-09T14:50:05Z",
                status: status
            )
            context.insert(entity)
            try context.save()
            let adopted = expectation(description: "cached timeline adopted (\(timeline.recording.id))")
            let hosted = HostedSessionView(
                SessionView(
                    recordingID: entity.id,
                    recoveryCallbacks: SessionViewRecoveryCallbacks(
                        refresh: {},
                        adopted: { _ in adopted.fulfill() }
                    )
                )
                .environment(model)
                .modelContainer(container)
            )
            await hosted.settle()
            entity.timelineJSON = try JSONEncoder().encode(timeline)
            entity.timelineFetchedAt = Date()
            try context.save()
            await fulfillment(of: [adopted], timeout: 2)
            await hosted.settle()
            return hosted
        }

        let runningHost = try await host(runningTimeline(), status: "processing")
        XCTAssertTrue(
            runningHost.hasSegmentedControl(),
            "Progress | Transcript | Chapters switcher expected while the pipeline runs"
        )
        runningHost.removeContent()

        let doneHost = try await host(loadTimeline(), status: "ready")
        XCTAssertFalse(
            doneHost.hasSegmentedControl(),
            "the switcher must disappear once processing is done"
        )
        doneHost.removeContent()
    }

    func testProcessingSegmentsHiddenOnceProcessingIsDone() throws {
        let model = try TimelineModel(timeline: loadTimeline(), locale: english)

        XCTAssertTrue(model.allDone)
        XCTAssertEqual(model.processingSegments, [])
    }

    func testProcessingSegmentsOfferAllPreliminaryContentWhileRunning() throws {
        let model = try TimelineModel(timeline: runningTimeline(), locale: english)

        XCTAssertFalse(model.allDone)
        XCTAssertEqual(model.processingSegments, [.progress, .transcript, .chapters])
    }

    func testProcessingSegmentsHiddenWithoutPreliminaryContent() {
        XCTAssertEqual(
            TimelineModel.processingSegments(
                processingDone: false, hasLiveTranscript: false, hasChapters: false
            ),
            []
        )
    }

    func testProcessingSegmentsSkipChaptersUntilTopicsExist() {
        XCTAssertEqual(
            TimelineModel.processingSegments(
                processingDone: false, hasLiveTranscript: true, hasChapters: false
            ),
            [.progress, .transcript]
        )
    }

    func testHighlightItemsExposeClientIDWhileLegacyHighlightsRemainCompatible() throws {
        var timeline = try loadTimeline()
        timeline.highlights = [
            HighlightDTO(id: "server-legacy", t: 10, clientHighlightID: nil),
            HighlightDTO(id: "server-imported", t: 12.345, clientHighlightID: "ph-stable"),
        ]

        let items = TimelineModel(timeline: timeline).highlightItems

        XCTAssertNil(items[0].clientHighlightID)
        XCTAssertEqual(items[1].clientHighlightID, "ph-stable")
    }
}

@MainActor
private final class HostedSessionView {
    private let controller: UIHostingController<AnyView>
    private let retainedContent: Any
    private let window: UIWindow

    init(_ content: some View) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first
        else {
            preconditionFailure("expected an active test window scene")
        }
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        retainedContent = content
        controller = UIHostingController(rootView: AnyView(content))
        window.rootViewController = controller
        window.isHidden = false
        layout()
    }

    func settle() async {
        for _ in 0 ..< 10 {
            layout()
            await Task.yield()
        }
    }

    func removeContent() {
        controller.rootView = AnyView(EmptyView())
        layout()
    }

    func triggerRefresh() -> Bool {
        guard let refreshControl = firstSubview(of: UIRefreshControl.self, in: controller.view) else {
            return false
        }
        refreshControl.beginRefreshing()
        refreshControl.sendActions(for: .valueChanged)
        return true
    }

    func hasSegmentedControl() -> Bool {
        firstSubview(of: UISegmentedControl.self, in: controller.view) != nil
    }

    private func layout() {
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        window.layoutIfNeeded()
    }

    private func firstSubview<T: UIView>(of _: T.Type, in view: UIView) -> T? {
        if let match = view as? T {
            return match
        }
        for subview in view.subviews {
            if let match = firstSubview(of: T.self, in: subview) {
                return match
            }
        }
        return nil
    }
}

@MainActor
private final class SessionRecoveryRefreshGate {
    private var isReleased = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !isReleased else { return }
        await withCheckedContinuation { continuation in
            if isReleased {
                continuation.resume()
            } else {
                self.continuation = continuation
            }
        }
    }

    func release() {
        isReleased = true
        continuation?.resume()
        continuation = nil
    }
}
