import AppKit
import AtlasControlKit
@testable import BlockViews
import Foundation
import SwiftUI
import XCTest

/// A to-do page as Control sends it (`AtlasControl.Pages`, `todo_blocks/4`): a stack of
/// simple blocks — its header, why, each step as an `instruction` shown in full, its
/// answers — then the details. No step is tracked: there is no current step, no progress
/// and no key that moves between steps; the answers are the page's actions on their keys.
@MainActor
final class TodoPageTests: XCTestCase {
    private static let doneCall: [String: Any] =
        ["endpoint": "answer", "params": ["kind": "chore", "key": "TD-12", "answer": "done"]]

    private static func step(_ n: Int, _ lines: [[String: Any]]) -> [String: Any] {
        ["id": "step-\(n)", "type": "instruction", "props": ["n": n, "lines": lines]]
    }

    private static let blocks: [[String: Any]] = [
        ["id": "header", "type": "header", "props": ["eyebrow": "TO DO FOR YOU", "key": "TD-12", "title": "Rotate the key"]],
        ["id": "why", "type": "text", "props": ["text": "the old key leaked.", "since": "2026-11-26T09:00:00Z"]],
        step(1, [["kind": "text", "text": "Make a new key."]]),
        step(2, [["kind": "text", "text": "Drop the old tags.\nBoth of them."],
                 ["kind": "route", "parts": ["Terminal", "New Window"]],
                 ["kind": "command", "text": "git tag -d v12"],
                 ["kind": "command", "text": "git tag -d v13"]]),
        step(3, [["kind": "route", "parts": ["Finder", "Home", "old.key > backup"]],
                 ["kind": "command", "text": "rm old.key"]]),
        ["id": "answers", "type": "answers", "props": ["answers": [
            ["label": "Done", "key": "x", "to": "/k/chore/TD-12/answer/x", "submit_to": doneCall, "weight": "main"],
            ["label": "Won't do", "key": "n", "to": "/k/chore/TD-12/answer/n", "note": true, "weight": "no"],
        ]]],
        ["id": "actions", "type": "actions", "props": ["actions": [
            ["label": "Update chore", "key": "u", "to": "/k/chore/TD-12/edit", "icon": "edit"],
        ]]],
        ["id": "item", "type": "item", "props": ["title": "Chore TD-12", "fields": [["label": "Id", "value": "TD-12"]],
                                                 "actions": []]],
    ]

    private static func page(_ blocks: [[String: Any]] = blocks) throws -> PageMessage {
        let object: [String: Any] = [
            "op": "page", "reason": "open", "path": "/k/chore/TD-12", "title": "Chore TD-12",
            "at": "12:00:00", "position": 1, "blocks": blocks,
            "markup": [["kind": "part", "start": "item", "end": "item", "props": ["role": "details", "title": "Details"]]],
        ]
        let line = try JSONSerialization.data(withJSONObject: object)
        guard case .pageOpen(let page) = try WireLine.decode(ControlMessage.self, from: line) else {
            return try XCTUnwrap(nil, "not a page")
        }
        return page
    }

    private static func instructions(_ page: PageMessage) -> [InstructionBlock] {
        PagePresentation(page).entries.compactMap { if case .instruction(let block) = $0.item { block } else { nil } }
    }

    func testEveryStepIsAnEntryOfItsOwnWithAllItsLinesInOrder() throws {
        let presentation = PagePresentation(try Self.page())

        XCTAssertEqual(presentation.groups.map(\.id),
                       ["block:header", "block:why", "block:step-1", "block:step-2", "block:step-3", "block:answers",
                        "block:actions"])
        XCTAssertEqual(presentation.details?.title, "Details")
        XCTAssertTrue(presentation.hasHeader, "the header block names the page in place of its title")
        XCTAssertFalse(presentation.hasPanel)

        let steps = Self.instructions(try Self.page())
        XCTAssertEqual(steps.map(\.n), [1, 2, 3])
        XCTAssertEqual(steps[1].lines?.map(\.kind), ["text", "route", "command", "command"])
        XCTAssertEqual(steps[1].lines?.map(Instruction.shown),
                       ["Drop the old tags.\nBoth of them.", "Terminal › New Window", "git tag -d v12", "git tag -d v13"])
        XCTAssertEqual(steps[2].lines?.map(Instruction.shown), ["Finder › Home › old.key > backup", "rm old.key"])
    }

    func testTheAnswersAreThePageActionsOnTheirKeysAndNoKeyMovesBetweenSteps() throws {
        let page = try Self.page()

        XCTAssertEqual(PageActions.all(page).map(\.key), ["x", "n", "u"])
        let done = try XCTUnwrap(PageActions.action(key: "x", on: [page]))
        XCTAssertEqual(done.submitTo, CallModel(endpoint: "answer", params: ["kind": "chore", "key": "TD-12", "answer": "done"]))
        let wont = try XCTUnwrap(PageActions.action(key: "n", on: [page]))
        XCTAssertNil(wont.submitTo, "a no opens its note form")
        XCTAssertEqual(wont.to, "/k/chore/TD-12/answer/n")
        XCTAssertEqual(PageActions.action(key: "u", on: [page])?.to, "/k/chore/TD-12/edit", "an other action keeps its key")
        for key in ["Enter", "Up", "Down"] {
            XCTAssertNil(PageActions.action(key: key, on: [page]), "\(key) moves no step")
        }
        XCTAssertEqual(PageActions.label(of: try XCTUnwrap(done.submitTo), on: [page]), "Done")
    }

    func testTheAnswersAreNotInThePageHeaderAgain() throws {
        var blocks = Self.blocks
        blocks[blocks.count - 1] = ["id": "item", "type": "item", "props": ["title": "Chore TD-12", "fields": [], "actions": [
            ["label": "Done", "key": "x", "to": "/k/chore/TD-12/answer/x", "submit_to": Self.doneCall, "page": true],
            ["label": "Hand over", "key": "h", "to": "/k/chore/TD-12/hand_over", "page": true],
        ]]]

        XCTAssertEqual(PageActions.ofPage(try Self.page(blocks)).map(\.key), ["h"])
        XCTAssertEqual(PageActions.ofPage(try Self.page()), [])
    }

    /// Melle: a to-do's bottom keeps only Done and Won't do; Update, Hand to and Delete are
    /// in the window's toolbar, Update and Delete as their icons alone, Hand to with its label.
    func testTheBottomKeepsDoneAndWontDoAndTheToolbarHasUpdateHandToAndDelete() throws {
        var blocks = Self.blocks
        let actions = try XCTUnwrap(blocks.firstIndex { $0["id"] as? String == "actions" })
        blocks[actions] = ["id": "actions", "type": "actions", "props": ["actions": [
            ["label": "Update chore", "key": "u", "to": "/k/chore/TD-12/edit", "icon": "edit", "button": "Update"],
            ["label": "Delete chore", "key": "d", "to": "/k/chore/TD-12/delete", "icon": "delete", "button": "Delete"],
            ["label": "Hand to…", "key": "t", "to": "/k/chore/TD-12/links/assigned_to", "icon": "hand_over", "button": "Hand to"],
        ]]]
        let page = try Self.page(blocks)
        let answers = try XCTUnwrap(PagePresentation(page).entries.lazy.compactMap { entry -> AnswersBlock? in
            if case .answers(let block) = entry.item { block } else { nil }
        }.first)

        XCTAssertEqual(AnswersView.shown(answers, toolbar: true).map(\.label), ["Done", "Won't do"])
        let toolbar = PageActions.toolbar(page)
        XCTAssertEqual(toolbar.map(\.key), ["u", "t", "d"])
    }

    func testATextSaysItsLabelAndHowLongAgoOrOnlyItsText() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-26T12:05:00Z"))

        XCTAssertEqual(TextLine.line(TextBlock(text: "the old key leaked.", since: "2026-11-26T09:00:00Z"), now: now),
                       "the old key leaked. · 3h ago", "an intro paragraph: no label")
        XCTAssertEqual(TextLine.line(TextBlock(text: "Fresh.", since: "2026-11-26T12:04:30Z"), now: now), "Fresh. · just now")
        XCTAssertEqual(TextLine.line(TextBlock(text: "Plain."), now: now), "Plain.")
        XCTAssertEqual(TextLine.line(TextBlock(text: "Odd.", since: "not a time"), now: now), "Odd.")
    }

    func testGenericItemPresentationFieldsDecodeAndRender() throws {
        let blocks: [[String: Any]] = [
            ["id": "header", "type": "header", "props": [
                "title": "Widget", "detail": "Refine", "since": "2026-11-24T09:00:00Z"]],
            ["id": "list", "type": "list", "props": [
                "title": "Parts", "aside": "2 of 3 done", "rows": []]],
        ]
        let entries = PagePresentation(try Self.page(blocks)).entries
        guard case .header(let header) = entries[0].item,
              case .list(let list) = entries[1].item else { return XCTFail("missing blocks") }
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-27T12:00:00Z"))
        XCTAssertEqual(HeaderState.line(header, now: now), "Refine · 3d")
        XCTAssertEqual(HeaderState.line(HeaderBlock(detail: "Refine"), now: now), "Refine")
        XCTAssertEqual(HeaderState.line(HeaderBlock(since: "2026-11-24T09:00:00Z"), now: now), "3d")
        XCTAssertNil(HeaderState.line(HeaderBlock(since: "not a time"), now: now))
        XCTAssertEqual(list.aside, "2 of 3 done")
    }

    func testCopyPutsExactlyThatCommandOnThePasteboard() throws {
        let command = try XCTUnwrap(Self.instructions(try Self.page())[1].lines?[3].text)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        Clipboard.copy(command, to: pasteboard)
        XCTAssertEqual(pasteboard.string(forType: .string), "git tag -d v13")
    }

    /// A link line opens its address when it is http or https; any other is shown as text.
    func testALinkLineOpensOnlyAnHttpAddressAndIsOtherwiseText() throws {
        let blocks = [Self.step(1, [["kind": "text", "text": "Open the billing page."],
                                    ["kind": "link", "text": "https://example.com/billing?tab=invoices"],
                                    ["kind": "link", "text": "file:///etc/passwd"],
                                    ["kind": "link", "text": "https://"]])]
        let lines = try XCTUnwrap(Self.instructions(try Self.page(blocks)).first?.lines)
        XCTAssertEqual(lines.map(\.kind), ["text", "link", "link", "link"])
        XCTAssertEqual(lines.map(Instruction.link), [nil, URL(string: "https://example.com/billing?tab=invoices"), nil, nil])
        XCTAssertEqual(lines.map(Instruction.shown),
                       ["Open the billing page.", "https://example.com/billing?tab=invoices", "file:///etc/passwd", "https://"])
        XCTAssertNil(Instruction.link(InstructionLineModel(kind: "text", text: "https://example.com")))
    }

    /// A link is laid out as a command is: the same inset box with an icon after it (its open
    /// icon, a command's copy icon); one that is not http or https is plain text. With
    /// ATLAS_RENDER_DIR set, a step with a link is written there as `todo-link-step.png`.
    func testALinkLineIsACommandsBoxWithAnOpenIcon() throws {
        let url = "https://example.com/billing"
        func step(_ lines: [[String: Any]]) throws -> InstructionBlock {
            try XCTUnwrap(Self.instructions(try Self.page([Self.step(1, lines)])).first)
        }
        func size(_ block: InstructionBlock) -> CGSize {
            NSHostingView(rootView: InstructionView(block: block).frame(width: 420)).fittingSize
        }
        let link = size(try step([["kind": "link", "text": url]]))
        XCTAssertEqual(link, size(try step([["kind": "command", "text": url]])))
        XCTAssertEqual(size(try step([["kind": "link", "text": "ftp://example.com/billing"]])),
                       size(try step([["kind": "text", "text": "ftp://example.com/billing"]])))
        XCTAssertNotEqual(link, size(try step([["kind": "text", "text": url]])))

        if let dir = ProcessInfo.processInfo.environment["ATLAS_RENDER_DIR"] {
            let block = try step([["kind": "text", "text": "Open the billing page."], ["kind": "link", "text": url],
                                  ["kind": "command", "text": "open ~/Downloads"]])
            let renderer = ImageRenderer(content: InstructionView(block: block).frame(width: 420).padding())
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.nsImage?.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            try XCTUnwrap(image.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("todo-link-step.png"))
        }
    }
}
