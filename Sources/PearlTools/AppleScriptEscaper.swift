import Foundation

/// Turns arbitrary text into one safe AppleScript string literal.
///
/// Every user, model or screen-derived value that is placed in AppleScript source must go through
/// `quote(_:)`. The result is always a single double-quoted literal: backslashes and double quotes are
/// escaped, line breaks and tabs become `linefeed`, `return` and `tab` concatenations that we emit
/// ourselves, and other control characters are dropped. Text can therefore never end the literal
/// and start new script code.
public enum AppleScriptEscaper {
    public static func quote(_ text: String) -> String {
        var literal = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\":
                literal += "\\\\"
            case "\"":
                literal += "\\\""
            case "\n":
                literal += "\" & linefeed & \""
            case "\r":
                literal += "\" & return & \""
            case "\t":
                literal += "\" & tab & \""
            default:
                // Other control characters have no use in a spoken or written value, so they are dropped.
                if scalar.value < 0x20 || scalar.value == 0x7F { continue }
                literal.unicodeScalars.append(scalar)
            }
        }
        literal += "\""
        return literal
    }
}
