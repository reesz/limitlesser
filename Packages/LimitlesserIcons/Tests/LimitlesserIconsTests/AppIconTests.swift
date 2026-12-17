import SwiftUI
import XCTest
@testable import LimitlesserIcons

final class AppIconTests: XCTestCase {
    func testIconNamesRoundTrip() {
        XCTAssertNil(AppIcon.spool.alternateName)
        XCTAssertEqual(AppIcon(alternateName: "Retired"), .spool)
        for icon in AppIcon.allCases {
            XCTAssertEqual(AppIcon(alternateName: icon.alternateName), icon)
        }
    }

    #if os(macOS)
    @MainActor
    func testEveryIconHasBothPreviewsAndAMenuBarImage() throws {
        for icon in AppIcon.allCases {
            for scheme in [ColorScheme.light, .dark] {
                let preview = AppIconPreview(icon)
                    .frame(width: 64, height: 64)
                    .environment(\.colorScheme, scheme)
                let rendered = try XCTUnwrap(ImageRenderer(content: preview).cgImage, icon.rawValue)
                let center = NSBitmapImageRep(cgImage: rendered).colorAt(x: 32, y: 32)
                XCTAssertEqual(try XCTUnwrap(center).alphaComponent, 1, icon.rawValue)
            }
            let image = try XCTUnwrap(icon.menuBarImage())
            XCTAssertTrue(image.isTemplate)
            XCTAssertEqual(max(image.size.width, image.size.height), 18, accuracy: 0.01)
            XCTAssertGreaterThan(min(image.size.width, image.size.height), 14)
        }
    }
    #endif
}
