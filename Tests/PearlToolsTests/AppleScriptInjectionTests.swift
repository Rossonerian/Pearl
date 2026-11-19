import AppKit
import Foundation
import XCTest
@testable import PearlTools

/// Proves that text passed through `AppleScriptEscaper.quote` stays a string and never becomes code.
final class AppleScriptInjectionTests: XCTestCase {

    /// Runs `return <literal>` in-process. Plain string returns need no Apple Events permission.
    private func evaluate(literal: String) -> (value: String?, error: String?) {
        guard let script = NSAppleScript(source: "return \(literal)") else {
            return (nil, "script did not compile")
        }
        var errorInfo: NSDictionary?
        let result = script.executeAndReturnError(&errorInfo)
        if let errorInfo {
            return (nil, (errorInfo[NSAppleScript.errorMessage] as? String) ?? "unknown")
        }
        return (result.stringValue, nil)
    }

    func testEscapedPayloadRoundTripsAsPlainText() {
        let payloads = [
            "plain text",
            "quote \" and backslash \\ together",
            "trailing backslash \\",
            "line one\nline two",
            "carriage\rreturn and\ttab",
            "unicode café 日本語 🙂"
        ]
        for payload in payloads {
            let result = evaluate(literal: AppleScriptEscaper.quote(payload))
            XCTAssertNil(result.error, "payload \(payload.debugDescription) failed: \(result.error ?? "")")
            XCTAssertEqual(result.value, payload, "payload \(payload.debugDescription) changed in transit")
        }
    }

    func testClassicInjectionPayloadStaysInsideTheLiteral() {
        let payload = "\" & (do shell script \"id\") & \""
        let result = evaluate(literal: AppleScriptEscaper.quote(payload))
        XCTAssertNil(result.error)
        XCTAssertEqual(result.value, payload, "the payload must come back as text, not as the output of id")
    }

    func testEndOfLiteralAndNewStatementPayloadIsNeutralized() {
        let payload = "x\" & return & \"y\"\ndo shell script \"touch /tmp/pwned\""
        let literal = AppleScriptEscaper.quote(payload)
        // Two quotes close and reopen the literal around the one line break we emit as `" & linefeed & "`.
        // The payload's own quotes are all escaped, so no other unescaped quote may appear.
        XCTAssertEqual(unescapedQuoteCount(in: literal), 4, "literal was \(literal)")
        let result = evaluate(literal: literal)
        XCTAssertNil(result.error)
        XCTAssertEqual(result.value, payload)
    }

    func testControlCharactersOtherThanLineBreaksAndTabsAreDropped() {
        let result = evaluate(literal: AppleScriptEscaper.quote("a\u{0}b\u{7}c\u{1B}d\u{7F}e"))
        XCTAssertEqual(result.value, "abcde")
    }

    func testEmptyStringIsAnEmptyLiteral() {
        XCTAssertEqual(AppleScriptEscaper.quote(""), "\"\"")
        XCTAssertEqual(evaluate(literal: AppleScriptEscaper.quote("")).value, "")
    }

    func testWebLookupEncodesEveryCharacterOutsideUnreservedSet() throws {
        let query = "\" & (do shell script \"id\") & \" #1 /?=%\n\t\\ café"
        let url = try AppSkills.webSearchURL(query: query)
        XCTAssertTrue(url.hasPrefix("https://duckduckgo.com/?q="))
        let encoded = String(url.dropFirst("https://duckduckgo.com/?q=".count))
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~%")
        XCTAssertTrue(encoded.unicodeScalars.allSatisfy { allowed.contains($0) }, "unsafe character in \(encoded)")
        XCTAssertFalse(encoded.contains("&"))
        XCTAssertFalse(encoded.contains("\""))
        XCTAssertFalse(encoded.contains(" "))
    }

    func testWebLookupIsAlwaysHTTPS() throws {
        let url = try AppSkills.webSearchURL(query: "http://evil.example/?x=1")
        XCTAssertTrue(url.hasPrefix("https://"))
        XCTAssertFalse(url.dropFirst("https://".count).hasPrefix("evil"))
    }

    /// Counts `"` characters that are not preceded by an escaping backslash.
    private func unescapedQuoteCount(in literal: String) -> Int {
        var count = 0
        var escaped = false
        for character in literal {
            if escaped {
                escaped = false
                continue
            }
            if character == "\\" {
                escaped = true
            } else if character == "\"" {
                count += 1
            }
        }
        return count
    }
}
