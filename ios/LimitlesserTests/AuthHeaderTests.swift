@testable import Limitlesser
import XCTest

final class AuthHeaderTests: XCTestCase {
    func testAuthorizedRequestCarriesBearer() throws {
        var request = try URLRequest(url: XCTUnwrap(URL(string: "http://example.local:8420/v1/recordings")))
        request.authorize()
        let header = request.value(forHTTPHeaderField: "Authorization")
        XCTAssertEqual(header, "Bearer \(AccountKey.token)")
    }
}
