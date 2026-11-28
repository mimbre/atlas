import AtlasControlKit
@testable import BlockViews
import Foundation
import XCTest

final class GeneratedFixturesTests: XCTestCase {
    private func generated(_ name: String) throws -> [String: Any] {
        let platform = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let path = platform.appendingPathComponent("atlas_control/backend/targets/fixtures/\(name).json")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        return try XCTUnwrap(root[name] as? [String: Any])
    }

    private func fixtures() throws -> [String: Any] {
        try generated("fixtures")
    }

    func testGeneratedBlocksDecodeWithoutFallback() throws {
        let fixtures = try fixtures()
        let blocks = try XCTUnwrap(fixtures["blocks"] as? [[String: Any]])
        for block in blocks {
            let name = try XCTUnwrap(block["name"] as? String)
            for variant in try XCTUnwrap(block["variants"] as? [[String: Any]]) {
                let sample = try XCTUnwrap(variant["sample"] as? [String: Any])
                let encoded = try JSONSerialization.data(withJSONObject: sample)
                let decoded = try JSONDecoder().decode(Block.self, from: encoded)
                if case .fallback(let reason) = decoded.content {
                    XCTFail("\(name) \(variant["case"] ?? "?"): \(reason)")
                }
            }
            let variants = try XCTUnwrap(block["variants"] as? [[String: Any]])
            let required = try XCTUnwrap(variants.first { $0["case"] as? String == "required" }?["sample"] as? [String: Any])
            let full = try XCTUnwrap(variants.first { $0["case"] as? String == "full" }?["sample"] as? [String: Any])
            let requiredProps = try XCTUnwrap(required["props"] as? [String: Any])
            let fullProps = try XCTUnwrap(full["props"] as? [String: Any])
            let optional = try XCTUnwrap(block["optional"] as? [String])
            for mask in 0..<(1 << optional.count) {
                var sample = required
                var props = requiredProps
                for (index, field) in optional.enumerated() where mask & (1 << index) != 0 {
                    props[field] = try XCTUnwrap(fullProps[field])
                }
                sample["props"] = props
                let decoded = try JSONDecoder().decode(Block.self, from: JSONSerialization.data(withJSONObject: sample))
                if case .fallback(let reason) = decoded.content {
                    XCTFail("\(name) mask \(mask): \(reason)")
                }
            }
        }
    }

    func testGeneratedMarkupDecodesWithoutFallback() throws {
        let markup = try XCTUnwrap(fixtures()["markup"] as? [[String: Any]])
        for entry in markup {
            let name = try XCTUnwrap(entry["name"] as? String)
            for variant in try XCTUnwrap(entry["variants"] as? [[String: Any]]) {
                let sample = try XCTUnwrap(variant["sample"] as? [String: Any])
                let data = try JSONSerialization.data(withJSONObject: sample)
                let decoded = try JSONDecoder().decode(MarkupEntry.self, from: data)
                if case .fallback(let reason) = decoded.content {
                    XCTFail("\(name) \(variant["case"] ?? "?"): \(reason)")
                }
            }
        }
    }

    func testGeneratedNestedCoverageDecodesWithoutFallback() throws {
        let coverage = try generated("coverage")
        for key in ["blocks", "markup"] {
            let entries = try XCTUnwrap(coverage[key] as? [[String: Any]])
            XCTAssertFalse(entries.isEmpty, "no \(key) coverage")
            for entry in entries {
                let name = try XCTUnwrap(entry["name"] as? String)
                let samples = try XCTUnwrap(entry["samples"] as? [[String: Any]])
                XCTAssertFalse(samples.isEmpty, "no samples for \(name)")
                for (index, sample) in samples.enumerated() {
                    let data = try JSONSerialization.data(withJSONObject: sample)
                    if key == "blocks" {
                        let block = try JSONDecoder().decode(Block.self, from: data)
                        if case .fallback(let reason) = block.content {
                            XCTFail("\(name) sample \(index): \(reason)")
                        }
                    } else {
                        let markup = try JSONDecoder().decode(MarkupEntry.self, from: data)
                        if case .fallback(let reason) = markup.content {
                            XCTFail("\(name) sample \(index): \(reason)")
                        }
                    }
                }
            }
        }
    }

    func testGeneratedWireSamplesDecode() throws {
        let channels = try XCTUnwrap(fixtures()["channels"] as? [[String: Any]])
        for channel in channels {
            let name = try XCTUnwrap(channel["channel"] as? String)
            for direction in ["requests", "messages"] {
                for entry in try XCTUnwrap(channel[direction] as? [[String: Any]]) {
                    let sample = try XCTUnwrap(entry["sample"] as? [String: Any])
                    let data = try JSONSerialization.data(withJSONObject: sample)
                    switch (name, direction) {
                    case ("control", "requests"):
                        _ = try JSONDecoder().decode(ControlRequest.self, from: data)
                    case ("steer", "requests"):
                        _ = try JSONDecoder().decode(SteerRequest.self, from: data)
                    case ("control", "messages"):
                        let message = try JSONDecoder().decode(ControlMessage.self, from: data)
                        if case .unknown = message { XCTFail("unknown control message: \(sample)") }
                        if case .undecodable(_, let reason) = message { XCTFail("control message: \(reason)") }
                    case ("steer", "messages"):
                        let message = try JSONDecoder().decode(SteerMessage.self, from: data)
                        if case .unknown = message { XCTFail("unknown steer message: \(sample)") }
                        if case .undecodable(_, let reason) = message { XCTFail("steer message: \(reason)") }
                    default:
                        XCTFail("no Swift decoder for \(name) \(direction)")
                    }
                }
            }
        }
    }

    func testGeneratedTextUsesMacSyntaxRendering() throws {
        let fixtures = try fixtures()
        let blocks = try XCTUnwrap(fixtures["blocks"] as? [[String: Any]])
        let text = try XCTUnwrap(blocks.first { $0["name"] as? String == "text" })
        let variants = try XCTUnwrap(text["variants"] as? [[String: Any]])
        for (name, markdown) in [("value:syntax:plain", false), ("value:syntax:markdown", true)] {
            let variant = try XCTUnwrap(variants.first { $0["case"] as? String == name })
            let sample = try XCTUnwrap(variant["sample"] as? [String: Any])
            let props = try XCTUnwrap(sample["props"] as? [String: Any])
            let block = try JSONDecoder().decode(TextBlock.self, from: JSONSerialization.data(withJSONObject: props))
            XCTAssertEqual(TextLine.isMarkdown(block), markdown)
            XCTAssertFalse(TextLine.line(block, now: Date()).isEmpty)
        }
    }
}
