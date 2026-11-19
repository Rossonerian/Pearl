import Foundation
import XCTest
@testable import PearlTools

final class ComputerUseKeyShortcutTests: XCTestCase {

    func testParsesLetterWithModifiers() {
        let chord = KeyShortcutParser.parse("cmd+shift+n")
        XCTAssertEqual(chord?.keyCode, 0x2D)
        XCTAssertEqual(chord?.modifiers, [.command, .shift])
    }

    func testParsingIsCaseAndWhitespaceInsensitive() {
        XCTAssertEqual(KeyShortcutParser.parse("CMD + Q"), KeyShortcutParser.parse("cmd+q"))
        XCTAssertEqual(KeyShortcutParser.parse("Command+Shift+Z")?.modifiers, [.command, .shift])
    }

    func testModifierAliases() {
        XCTAssertEqual(KeyShortcutParser.parse("option+a")?.modifiers, [.option])
        XCTAssertEqual(KeyShortcutParser.parse("alt+a")?.modifiers, [.option])
        XCTAssertEqual(KeyShortcutParser.parse("control+a")?.modifiers, [.control])
        XCTAssertEqual(KeyShortcutParser.parse("fn+f1")?.modifiers, [.function])
    }

    func testNamedKeys() {
        XCTAssertEqual(KeyShortcutParser.parse("return")?.keyCode, 0x24)
        XCTAssertEqual(KeyShortcutParser.parse("enter")?.keyCode, 0x24)
        XCTAssertEqual(KeyShortcutParser.parse("cmd+delete")?.keyCode, 0x33)
        XCTAssertEqual(KeyShortcutParser.parse("cmd+opt+esc")?.keyCode, 0x35)
        XCTAssertEqual(KeyShortcutParser.parse("left")?.keyCode, 0x7B)
        XCTAssertEqual(KeyShortcutParser.parse("f5")?.keyCode, 0x60)
        XCTAssertEqual(KeyShortcutParser.parse("space")?.keyCode, 0x31)
    }

    func testPunctuationKeys() {
        XCTAssertEqual(KeyShortcutParser.parse("cmd+=")?.keyCode, 0x18)
        XCTAssertEqual(KeyShortcutParser.parse("cmd+-")?.keyCode, 0x1B)
        XCTAssertEqual(KeyShortcutParser.parse("cmd+,")?.keyCode, 0x2B)
    }

    func testRejectsInvalidInput() {
        XCTAssertNil(KeyShortcutParser.parse(""))
        XCTAssertNil(KeyShortcutParser.parse("cmd+"))
        XCTAssertNil(KeyShortcutParser.parse("cmd+unknownkey"))
        XCTAssertNil(KeyShortcutParser.parse("hyper+a"))
        XCTAssertNil(KeyShortcutParser.parse("cmd+ab"))
    }

    func testCanonicalFormRoundTrips() {
        XCTAssertEqual(KeyShortcutParser.parse("shift+cmd+n")?.canonical, "cmd+shift+n")
        XCTAssertEqual(KeyShortcutParser.parse("cmd+opt+esc")?.canonical, "cmd+opt+esc")
        XCTAssertEqual(KeyShortcutParser.parse("return")?.canonical, "return")
        if let chord = KeyShortcutParser.parse("ctrl+opt+left") {
            XCTAssertEqual(KeyShortcutParser.parse(chord.canonical), chord)
        } else {
            XCTFail("ctrl+opt+left should parse")
        }
    }
}
