import CryptoKit
import XCTest
@testable import OpenScribe

final class MeetingSharingTests: XCTestCase {
    private var record: MeetingRecord {
        var meeting = MeetingRecord(title: "Design review", settings: AppSettings())
        meeting.editedSummary = "Publish on Friday."
        meeting.agentSummary = "Old summary"
        meeting.userNotes = "Personal comments"
        meeting.segments = [
            MeetingSegment(id: "mic.wav", track: "microphone", start: 3, duration: 4,
                           text: "Edited passage", rawText: "Original speech", edited: true),
            MeetingSegment(id: "deleted.wav", track: "system", start: 7, duration: 2,
                           text: "", rawText: "Deleted speech", edited: true)
        ]
        return meeting
    }

    func testOnlySelectedSectionsAndEditedTextLeaveTheRecord() throws {
        let summary = MeetingShare(record, selection: .init())
        XCTAssertEqual(summary.summary, record.editedSummary)
        XCTAssertNil(summary.notes)
        XCTAssertNil(summary.transcript)
        let all = MeetingShare(record, selection: .init(notes: true, transcript: true))
        XCTAssertTrue(all.markdown.contains("Personal comments"))
        XCTAssertTrue(all.markdown.contains("Edited passage"))
        let json = String(decoding: try JSONEncoder().encode(all), as: UTF8.self)
        for secret in ["Original speech", "Deleted speech", ".wav", "Old summary"] {
            XCTAssertFalse(json.contains(secret))
        }
        var cleared = record
        cleared.editedSummary = ""
        XCTAssertTrue(MeetingShare(cleared, selection: .init()).isEmpty)
    }

    func testLinkUsesNewKeyEveryTimeAndAuthenticatesContent() throws {
        let share = MeetingShare(record, selection: .init(transcript: true))
        let first = try share.seal()
        let second = try share.seal()
        XCTAssertNotEqual(first.fragment, second.fragment)
        XCTAssertNotEqual(first.body, second.body)
        XCTAssertEqual(first.fragment.count, 43)
        let key = try XCTUnwrap(Data(base64Encoded: first.fragment.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + "="))
        let box = try AES.GCM.SealedBox(combined: XCTUnwrap(Data(base64Encoded: first.body)))
        let plain = try AES.GCM.open(box, using: SymmetricKey(data: key))
        XCTAssertEqual(try JSONDecoder().decode(MeetingShare.self, from: plain), share)
        XCTAssertThrowsError(try AES.GCM.open(box, using: SymmetricKey(size: .bits256)))
    }
}
