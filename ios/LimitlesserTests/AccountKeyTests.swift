@testable import Limitlesser
import XCTest

final class AccountKeyTests: XCTestCase {
    func testGenerateFormat() {
        let token = AccountKey.generate()
        XCTAssertTrue(token.hasPrefix("llk_"))
        let body = String(token.dropFirst(4))
        XCTAssertEqual(body.count, 43) // 32 bytes, base64url, no padding
        XCTAssertNil(body.rangeOfCharacter(from: CharacterSet(charactersIn: "+/=")))
        XCTAssertNotEqual(token, AccountKey.generate())
    }

    func testTokenIsStableAcrossReads() {
        let first = AccountKey.token
        XCTAssertTrue(first.hasPrefix("llk_"))
        XCTAssertEqual(AccountKey.token, first)
    }
}
