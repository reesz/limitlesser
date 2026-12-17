import Foundation
import PendantCapture
import XCTest

final class CheckpointReceiptTests: XCTestCase {
    func testReceiptBindsLowercaseCaptureIDAndEverySortedFixedFileFact() throws {
        let fingerprint = CaptureCheckpointFingerprint(files: Dictionary(
            uniqueKeysWithValues: CaptureBundleFile.allCases.map { file in
                let bytes = Data(file.rawValue.utf8)
                return (
                    file,
                    CaptureCheckpointFileFingerprint(
                        byteCount: UInt64(bytes.count),
                        sha256: Digest.sha256(bytes)
                    )
                )
            }
        ))

        let receipt = try CaptureCheckpointReceipt(
            captureID: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
            fingerprint: fingerprint
        )

        XCTAssertEqual(
            receipt.rawValue,
            "pcv1-8fee5abdb781f35eff3a6ef0ef7b3501ab3472444639cff779d681bb6dcc0073"
        )
    }

    func testReceiptRefusesAnIncompleteFixedFileFingerprint() {
        let fingerprint = CaptureCheckpointFingerprint(files: [
            .manifest: CaptureCheckpointFileFingerprint(
                byteCount: 0,
                sha256: Digest.sha256(Data())
            ),
        ])

        XCTAssertThrowsError(try CaptureCheckpointReceipt(
            captureID: UUID(),
            fingerprint: fingerprint
        ))
    }

    func testVisibleReceiptParserRejectsUppercaseTruncatedAndWrongPrefixValues() {
        let valid = "pcv1-8fee5abdb781f35eff3a6ef0ef7b3501ab3472444639cff779d681bb6dcc0073"

        XCTAssertEqual(CaptureCheckpointReceipt(rawValue: valid)?.rawValue, valid)
        XCTAssertNil(CaptureCheckpointReceipt(rawValue: valid.uppercased()))
        XCTAssertNil(CaptureCheckpointReceipt(rawValue: String(valid.dropLast())))
        XCTAssertNil(CaptureCheckpointReceipt(rawValue: "pcv2-" + valid.dropFirst(5)))
    }
}
