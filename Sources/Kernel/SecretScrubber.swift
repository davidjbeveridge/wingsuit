import Foundation

/// Scrubs credentials, bearer tokens, emails, raw URLs, OTPs, and long secrets from untrusted screen strings
/// before they ever enter Layer 3 model prompts or offline trace fixtures.
public enum SecretScrubber {
    private static let patterns: [(NSRegularExpression, String)] = {
        let specs: [(String, String)] = [
            (#"\b(?:sk-[A-Za-z0-9_-]{8,}|gh[pousr]_[A-Za-z0-9]{8,}|xox[baprs]-[A-Za-z0-9-]{8,}|AIza[0-9A-Za-z_-]{12,})\b"#, "[redacted-key]"),
            (#"(?i)\bbearer\s+[A-Za-z0-9._-]{6,}"#, "Bearer [redacted]"),
            (#"(?i)\b(?:password|passcode|secret|token|api[ _-]?key|verification code|otp)\b[:=\s]*[^\s]{0,48}"#, "[redacted-secret]"),
            (#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, "[redacted-email]"),
            (#"(?i)(?:https?://|www\.)[^\s]+"#, "[redacted-url]"),
            (#"\b[A-Za-z0-9_-]{26,}\b"#, "[redacted-token]"),
            (#"\b(?:\d[ -]?){6,}\b"#, "[redacted-code]")
        ]
        return specs.compactMap { pattern, replacement in
            (try? NSRegularExpression(pattern: pattern)).map { ($0, replacement) }
        }
    }()

    public static func scrub(_ raw: String?, maxLength: Int = 96) -> String {
        guard let raw else { return "" }
        let strippedControl = raw.unicodeScalars.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar) || scalar == " "
        }
        var current = String(String.UnicodeScalarView(strippedControl))
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !current.isEmpty else { return "" }

        for (regex, replacement) in patterns {
            let range = NSRange(current.startIndex..<current.endIndex, in: current)
            current = regex.stringByReplacingMatches(in: current, range: range, withTemplate: replacement)
        }

        current = current
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if current.count > maxLength {
            return String(current.prefix(maxLength))
        }
        return current
    }
}
