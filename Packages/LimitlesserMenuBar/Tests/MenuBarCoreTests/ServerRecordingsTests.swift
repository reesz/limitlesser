import XCTest

@testable import MenuBarCore

final class ServerRecordingsTests: XCTestCase {
    func testDecodesAndGroupsByOwner() throws {
        let json = """
            {
              "recordings": [
                {"id": "20260830-120000-cccccc", "title": "Solo note", "created_at": "2026-08-30T12:00:00", "status": "ready", "duration_s": 61.5, "user_id": 2, "user_name": "Pat"},
                {"id": "20260829-090000-bbbbbb", "title": "Standup", "created_at": "2026-08-29T09:00:00", "status": "processing", "duration_s": null, "user_id": 1, "user_name": null},
                {"id": "20260828-080000-aaaaaa", "title": "Legacy", "created_at": "2026-08-28T08:00:00", "status": "ready", "duration_s": 5.0, "user_id": null, "user_name": null},
                {"id": "20260827-070000-dddddd", "title": "Older", "created_at": "2026-08-27T07:00:00", "status": "ready", "duration_s": 9.0, "user_id": 2, "user_name": "Pat"}
              ]
            }
            """
        let list = try ServerRecordings.decode(Data(json.utf8))
        XCTAssertEqual(list.recordings.count, 4)
        XCTAssertEqual(list.recordings[0].title, "Solo note")
        XCTAssertEqual(list.recordings[0].durationS, 61.5)
        XCTAssertNil(list.recordings[1].durationS)

        let groups = list.grouped()
        XCTAssertEqual(groups.map(\.label), ["Pat", "User 1", "Unassigned"])
        // server order (newest first) is kept inside a group
        XCTAssertEqual(groups[0].recordings.map(\.id),
                       ["20260830-120000-cccccc", "20260827-070000-dddddd"])
        XCTAssertEqual(groups[2].recordings.map(\.title), ["Legacy"])
    }

    func testDuplicateOwnerNamesGetIdSuffixes() throws {
        let json = """
            {
              "recordings": [
                {"id": "a", "title": "A", "created_at": "2026-08-31T10:00:00", "status": "ready", "duration_s": 1, "user_id": 4, "user_name": "Pat"},
                {"id": "b", "title": "B", "created_at": "2026-08-30T10:00:00", "status": "ready", "duration_s": 1, "user_id": 33, "user_name": "Pat"}
              ]
            }
            """
        let groups = try ServerRecordings.decode(Data(json.utf8)).grouped()
        XCTAssertEqual(groups.map(\.label), ["Pat #4", "Pat #33"])
    }

    func testDecodesUsersPayload() throws {
        let json = """
            {"users": [
              {"id": 1, "display_name": "", "is_admin": 0, "recordings": 3},
              {"id": 2, "display_name": "Pat", "is_admin": 1, "recordings": 7}
            ]}
            """
        let users = try ServerUsers.decode(Data(json.utf8)).users
        XCTAssertEqual(users.map(\.label), ["User 1", "Pat"])
        XCTAssertEqual(users.map(\.id), [1, 2])
        XCTAssertEqual(users[1].recordings, 7)
    }
}

final class FormBodyTests: XCTestCase {
    func testFormBodyEncodesAndSortsFields() {
        let body = ServerMonitor.formBody(["name": "Pat Zwei & Co", "user_id": "33"])
        XCTAssertEqual(
            String(decoding: body, as: UTF8.self),
            "name=Pat%20Zwei%20%26%20Co&user_id=33")
    }
}
