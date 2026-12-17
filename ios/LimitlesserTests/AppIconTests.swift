import LimitlesserIcons
import XCTest

final class AppIconTests: XCTestCase {
    func testAppRegistersAllIconsForPhoneAndPad() throws {
        for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            let icons = try XCTUnwrap(Bundle.main.infoDictionary?[key] as? [String: Any], key)
            let primary = try XCTUnwrap(icons["CFBundlePrimaryIcon"] as? [String: Any])
            XCTAssertEqual(primary["CFBundleIconName"] as? String, AppIcon.spool.rawValue)
            let alternates = try XCTUnwrap(icons["CFBundleAlternateIcons"] as? [String: Any])
            XCTAssertEqual(Set(alternates.keys), Set(AppIcon.allCases.compactMap(\.alternateName)))
        }
    }
}
