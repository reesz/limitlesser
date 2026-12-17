import XCTest

@testable import MenuBarCore

final class IngestFlowTests: XCTestCase {
    func testAudioFilesFiltersByExtension() {
        let urls = [
            URL(fileURLWithPath: "/tmp/talk.m4a"),
            URL(fileURLWithPath: "/tmp/notes.txt"),
            URL(fileURLWithPath: "/tmp/REC.WAV"),
            URL(fileURLWithPath: "/tmp/image.png"),
            URL(fileURLWithPath: "/tmp/podcast.mp3"),
        ]
        let files = IngestFlowModel.audioFiles(from: urls)
        XCTAssertEqual(files.map(\.name), ["talk.m4a", "REC.WAV", "podcast.mp3"])
    }

    @MainActor
    func testUploadPublishesPerFileProgressAndEndsInTracking() async {
        let model = IngestFlowModel()
        var observed: [IngestFlow] = []
        let sub = model.$flow.sink { observed.append($0) }
        defer { sub.cancel() }

        model.uploader = { file, userID, language in
            XCTAssertEqual(userID, 7)
            XCTAssertEqual(language, "en")
            return .init(
                fileName: file.name, ok: file.name != "bad.mp3", detail: "uploaded",
                recordingID: file.name == "bad.mp3" ? nil : "rec-\(file.name)")
        }
        let files = [
            IngestFile(name: "a.wav", url: URL(fileURLWithPath: "/tmp/a.wav")),
            IngestFile(name: "bad.mp3", url: URL(fileURLWithPath: "/tmp/bad.mp3")),
        ]
        await model.upload(files: files, userID: 7, languageHint: "en")

        guard case .tracking(let items) = model.flow else {
            return XCTFail("expected tracking, got \(model.flow)")
        }
        XCTAssertEqual(items[0].state, .done(recordingID: "rec-a.wav"))
        XCTAssertEqual(items[1].state, .failed("uploaded"))
        XCTAssertEqual(IngestFlowModel.recordingIDs(of: items), ["rec-a.wav"])
        // the second file visibly went through waiting -> uploading
        let uploadingSnapshots = observed.filter {
            if case .uploading = $0 { return true }
            return false
        }
        XCTAssertGreaterThanOrEqual(uploadingSnapshots.count, 4)
        model.cancel()
        XCTAssertEqual(model.flow, .idle)
    }

    @MainActor
    func testPresentAndCancel() {
        let model = IngestFlowModel()
        model.present(
            files: [IngestFile(name: "a.wav", url: URL(fileURLWithPath: "/tmp/a.wav"))],
            users: [])
        guard case .choosing(let files, _) = model.flow else {
            return XCTFail("expected choosing, got \(model.flow)")
        }
        XCTAssertEqual(files.map(\.name), ["a.wav"])
        model.cancel()
        XCTAssertEqual(model.flow, .idle)
    }
}
