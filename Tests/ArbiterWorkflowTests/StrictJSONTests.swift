import Foundation
import XCTest
@testable import ArbiterWorkflow

final class StrictJSONTests: XCTestCase {
    func testRejectsDuplicateKeysAcrossEscapesAtAnyDepth() {
        let cases = [
            #"{"a":1,"a":2}"#,
            #"[{"outer":{"a":1,"\u0061":2}}]"#,
            #"{"a\"b":1,"a\u0022b":2}"#,
            #"{"😀":1,"\uD83D\uDE00":2}"#,
            #"{"a/b":1,"a\/b":2}"#
        ]
        for input in cases {
            XCTAssertThrowsError(try StrictJSON.decode([String: Int].self, from: Data(input.utf8))) { error in
                guard case .duplicateMember = error as? StrictJSON.Issue else {
                    return XCTFail("Expected a duplicate key for \(input), received \(error).")
                }
            }
        }
    }

    func testSeparateObjectsCanReuseKeysAndStringsMayContainPunctuation() throws {
        let input = #"[{"key":"{\"a\":1,\"a\":2}"},{"key":"\uD83D\uDE00"}]"#
        XCTAssertEqual(
            try StrictJSON.decode([[String: String]].self, from: Data(input.utf8)),
            [["key": #"{"a":1,"a":2}"#], ["key": "😀"]]
        )
        XCTAssertEqual(try StrictJSON.decode([Double].self, from: Data("[0,-0,0.2,1.3e+2,-5E-1]".utf8)),
                       [0, 0, 0.2, 130, -0.5])
    }

    func testRejectsInvalidUTF8AndMalformedTokens() {
        XCTAssertThrowsError(try StrictJSON.decode(String.self, from: Data([34, 0xC0, 0xAf, 34]))) {
            XCTAssertEqual($0 as? StrictJSON.Issue, .invalidUTF8)
        }
        let cases = [
            "", "{", "[", "[1,]", "01", "true false", "1e", "1.", "-",
            #"{"a":true,}"#, #"{"a":"\uD800"}"#, #"{"a":"\uDC00"}"#,
            #"{"a":"\z"}"#, #"{"a":"\uZZZZ"}"#, "\"a\n\""
        ]
        for input in cases {
            XCTAssertThrowsError(try StrictJSON.decode(String.self, from: Data(input.utf8)), input) { error in
                guard case .syntax = error as? StrictJSON.Issue else {
                    return XCTFail("Expected a syntax error for \(input), received \(error).")
                }
            }
        }
    }

    func testExcessiveDepthIsRejectedBeforeDecoding() {
        let depth = StrictJSON.maximumDepth + 1
        let input = String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
        XCTAssertThrowsError(try StrictJSON.decode([Int].self, from: Data(input.utf8))) {
            XCTAssertEqual($0 as? StrictJSON.Issue, .nestingLimit)
        }
    }
}
