import AtlasControlKit
@testable import ControlSession
import XCTest

@MainActor
final class InboxVisibilityTests: XCTestCase {
    func testOnlyActualSubjectPagesQualify() throws {
        func page(_ path: String, blocks: [[String: Any]]) throws -> PageMessage {
            try JSONDecoder().decode(PageMessage.self, from: Lines.page(path, blocks: blocks))
        }
        let header: [String: Any] = ["id": "header", "type": "header",
                                     "props": ["key": "D-1", "title": "Decision"]]
        let subject = try page("/k/decision/D-1", blocks: [header])
        XCTAssertEqual(InboxVisibility.subject(for: subject),
                       InboxVisibility.Subject(kind: "decision", key: "D-1"))
        XCTAssertNil(InboxVisibility.subject(for: try page("/k/decision/D-1/edit", blocks: [header])))
        XCTAssertNil(InboxVisibility.subject(for: try page("/k/decision/D-1", blocks: [Lines.list([])])))
        XCTAssertNil(InboxVisibility.subject(for: try page("/k/_/D-1", blocks: [header])))
    }

    func testOnlyContinuousVisibilityMarksCapturedOccurrences() {
        let clock = FakeClock()
        var requests: [String] = []
        var marks: [(InboxVisibility.Subject, [String])] = []
        let tracker = InboxVisibility(clock: clock, request: { requests.append($0) },
                                      mark: { marks.append(($0, $1)) })
        let first = InboxVisibility.Subject(kind: "decision", key: "D-1")
        let second = InboxVisibility.Subject(kind: "todo", key: "TD-2")
        tracker.show(first)
        let old = requests.last!
        clock.advance(by: 1.999)
        tracker.receive(old, occurrences: ["one"])
        XCTAssertTrue(marks.isEmpty)
        tracker.show(second)
        let current = requests.last!
        tracker.receive(old, occurrences: ["late"])
        clock.advance(by: 2)
        XCTAssertTrue(marks.isEmpty)
        tracker.receive(current, occurrences: ["two", "three"])
        clock.advance(by: 1.999)
        XCTAssertTrue(marks.isEmpty)
        clock.advance(by: 0.001)
        XCTAssertEqual(marks.count, 1)
        XCTAssertEqual(marks.first?.0, second)
        XCTAssertEqual(marks.first?.1, ["two", "three"])
        tracker.receive(current, occurrences: ["again"])
        XCTAssertEqual(marks.count, 1)
    }

    func testUnavailableAndEmptySnapshotsNeverMark() {
        let clock = FakeClock()
        var requests: [String] = []
        var marks = 0
        let tracker = InboxVisibility(clock: clock, request: { requests.append($0) },
                                      mark: { _, _ in marks += 1 })
        let subject = InboxVisibility.Subject(kind: "decision", key: "D-1")
        tracker.show(subject)
        tracker.receive(requests.last!, occurrences: nil)
        clock.advance(by: 3)
        tracker.show(subject)
        tracker.receive(requests.last!, occurrences: [])
        clock.advance(by: 3)
        XCTAssertEqual(marks, 0)
    }

    func testSessionIgnoresLateSnapshotsAcrossNavigation() {
        let h = Harness(settings: SessionSettings(env: "test", host: "127.0.0.1", port: 7001, reconcileSeconds: 100))
        h.connect()
        let path = "/k/decision/D-1"
        let header: [String: Any] = ["id": "header", "type": "header",
                                     "props": ["key": "D-1", "title": "Decision"]]
        h.session.open(path)
        h.connection.receive(Lines.page(path, blocks: [header]))
        _ = h.connection.take()
        h.session.subjectVisible(h.state.opened)
        guard case .some(.inboxEntries(let first)) = h.connection.take().first else {
            return XCTFail("expected inbox snapshot request")
        }
        h.session.selectTab("parts")
        h.connection.receive(Lines.page("/k/part"))
        h.session.open(path)
        h.connection.receive(Lines.page(path, blocks: [header]))
        _ = h.connection.take()
        h.session.subjectVisible(h.state.opened)
        guard case .some(.inboxEntries(let second)) = h.connection.take().first else {
            return XCTFail("expected a fresh snapshot request")
        }
        let entry: [String: Any] = ["key": "IO-1", "subject_kind": "decision",
                                    "subject_key": "D-1", "scope": "assigned", "read": false]
        h.connection.receive(Lines.json(["op": "inbox_entries", "id": first.id, "entries": [entry]]))
        h.clock.advance(by: 2)
        XCTAssertTrue(h.connection.take().isEmpty)
        h.connection.receive(Lines.json(["op": "inbox_entries", "id": second.id, "entries": [
            entry, ["key": "IO-other", "subject_kind": "decision", "subject_key": "D-2",
                    "scope": "assigned", "read": false],
            ["key": "IO-read", "subject_kind": "decision", "subject_key": "D-1",
             "scope": "open", "read": true]
        ]]))
        h.clock.advance(by: 1.999)
        XCTAssertTrue(h.connection.take().isEmpty)
        h.clock.advance(by: 0.001)
        XCTAssertEqual(h.connection.take(), [.inboxViewed(InboxViewedRequest(
            key: "D-1", kind: "decision", occurrences: ["IO-1"]))])
    }

    func testHidingCancelsAndReopeningStartsFresh() {
        let clock = FakeClock()
        var requests: [String] = []
        var marks: [[String]] = []
        let tracker = InboxVisibility(clock: clock, request: { requests.append($0) },
                                      mark: { _, occurrences in marks.append(occurrences) })
        let subject = InboxVisibility.Subject(kind: "issue", key: "IS-1")
        tracker.show(subject)
        tracker.receive(requests.last!, occurrences: ["old"])
        clock.advance(by: 1)
        tracker.show(nil)
        clock.advance(by: 2)
        XCTAssertTrue(marks.isEmpty)
        tracker.show(subject)
        tracker.receive(requests.last!, occurrences: ["new"])
        clock.advance(by: 1.999)
        XCTAssertTrue(marks.isEmpty)
        clock.advance(by: 0.001)
        XCTAssertEqual(marks, [["new"]])
    }
}
