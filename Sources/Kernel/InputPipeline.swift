import Foundation
import WingsuitCore

/// Layer 1: Normalizes human input signals (`Voice`, `Text`, `Slash`, `AppIntent`) without knowing UI or tools.
public enum InputPipeline {
    private static let followUpPatterns: [NSRegularExpression] = {
        let leadIn = #"(?:(?:wait|hold on|sorry|actually|um|uh|no|ok|okay|hey)[, ]+)*"#
        let raw = [
            "^\(leadIn)" + #"(?:what|which (?:one|option|name)) did (?:i|you|we) (?:just |originally )?(?:say|ask|mean|mention|choose|pick|recommend|call|decide|discuss)\b"#,
            "^\(leadIn)" + #"what (?:was|were) (?:my|your|our) (?:last|previous|original|first) (?:answer|question|message|choice)\b"#,
            "^\(leadIn)" + #"(?:what were we (?:talking about|discussing)|do you remember what (?:i|we) (?:said|asked|discussed))\b"#,
            "^\(leadIn)" + #"(?:can you )?(?:repeat|rephrase|explain|summarize) (?:that answer|that|your (?:last |previous )?(?:answer|reply)|our conversation)\b"#,
            "^\(leadIn)" + #"(?:i (?:meant|was (?:asking|talking) about|had that backwards)|that(?:'s| is) not what i (?:meant|asked)|you misunderstood (?:me|my question))\b"#,
            "^\(leadIn)" + #"why (?:did you |do you (?:keep )?)(?:misunderstand|misread) (?:me|my question)\b"#
        ]
        return raw.compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    }()

    private static let visualCueRegex = try? NSRegularExpression(
        pattern: #"\b(?:screen|screenshot|display|visible|selected|highlighted|window|tab|page|link|button|dialog|menu|field|panel|cursor|icon|sidebar|error|heading|document|image|calendar|meeting|appointment)\b"#,
        options: [.caseInsensitive]
    )

    private static let actionVerbRegex = try? NSRegularExpression(
        pattern: #"\b(?:click|press|select|open|close|launch|switch|scroll|type|copy|paste|move|drag|search|show|point|read|send|save|delete|run|play|join|do it|do that|try again|go to|bring up|navigate|take me|fill in)\b"#,
        options: [.caseInsensitive]
    )

    /// Detects explicit conversational clarification/follow-up so engines skip distracting screen snapshots.
    public static func isPureConversationalFollowUp(_ text: String, hasHistory: Bool) -> Bool {
        guard hasHistory else { return false }
        let normalized = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        guard !normalized.isEmpty else { return false }

        let nsRange = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        if let visual = visualCueRegex, visual.firstMatch(in: normalized, range: nsRange) != nil {
            return false
        }
        if let action = actionVerbRegex, action.firstMatch(in: normalized, range: nsRange) != nil {
            return false
        }
        return followUpPatterns.contains { $0.firstMatch(in: normalized, range: nsRange) != nil }
    }

    public static func normalize(
        source: InputSource,
        channel: AudioChannel = .mic,
        transcript: String,
        rawAudioPCM: Data? = nil,
        delimiterKind: UtteranceKind = .command,
        conversationHistory: [UtteranceRecord] = [],
        metadata: [String: JSONValue] = [:]
    ) -> InputPacket {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let followUp = source != .voicePartial && isPureConversationalFollowUp(trimmed, hasHistory: !conversationHistory.isEmpty)
        return InputPacket(
            source: trimmed.hasPrefix("/") ? .slashCommand : source,
            channel: channel,
            transcript: trimmed,
            rawAudioPCM: rawAudioPCM,
            delimiterKind: delimiterKind,
            isConversationalFollowUp: followUp,
            metadata: metadata
        )
    }
}
