import Foundation

/// Turn-taking for on-device voice chat. Pure timing: the app feeds levels and
/// transcripts, and this says when a turn ends or the user barges in.
///
/// Listening ends after the transcript has sat still, or after speech then
/// quiet. While the agent is thinking or speaking, a loud stretch is a
/// barge-in. A short grace period after speech starts ignores the voice's
/// own onset.
public struct VoiceTurnGate: Equatable, Sendable {
    public enum Phase: String, Equatable, Sendable {
        case listening, thinking, speaking
    }

    public var phase: Phase = .listening
    /// How long a partial transcript must sit still before it is a turn.
    public var silence: TimeInterval = 0.9
    /// Mic level (0...1) that counts as speech while listening.
    public var speechLevel: Double = 0.18
    /// Mic level that counts as the user talking over the agent.
    public var bargeLevel: Double = 0.55
    public var bargeHold: TimeInterval = 0.28
    public var bargeGrace: TimeInterval = 0.35

    private var partial = ""
    private var partialAt: TimeInterval = 0
    private var spoke = false
    private var quietSince: TimeInterval?
    private var loudSince: TimeInterval?
    private var spokeAt: TimeInterval?

    public init() {}

    /// A new partial. Returns text when it has been stable for `silence`.
    public mutating func partial(_ text: String, at t: TimeInterval) -> String? {
        guard phase == .listening else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != partial {
            partial = trimmed
            partialAt = t
            return nil
        }
        guard !trimmed.isEmpty, t - partialAt >= silence else { return nil }
        return commit(trimmed)
    }

    /// The recognizer's final transcript. Ignored once a turn was committed.
    public mutating func final(_ text: String) -> String? {
        guard phase == .listening else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return commit(trimmed)
    }

    /// True when the user spoke and then went quiet long enough to end the turn.
    /// The caller then asks the recognizer for its final transcript.
    public mutating func endpoint(level: Double, at t: TimeInterval) -> Bool {
        guard phase == .listening else { return false }
        if level >= speechLevel {
            spoke = true
            quietSince = nil
            return false
        }
        guard spoke else { return false }
        if quietSince == nil { quietSince = t }
        guard let quietSince, t - quietSince >= silence else { return false }
        spoke = false
        self.quietSince = nil
        return true
    }

    public mutating func speechStarted(at t: TimeInterval) {
        phase = .speaking
        spokeAt = t
        loudSince = nil
    }

    /// True when the user talks over the agent. The caller stops speech and
    /// cancels the turn; this gate is listening again.
    public mutating func barge(level: Double, at t: TimeInterval) -> Bool {
        guard phase == .speaking || phase == .thinking else {
            loudSince = nil
            return false
        }
        if let spokeAt, t - spokeAt < bargeGrace { return false }
        if level < bargeLevel {
            loudSince = nil
            return false
        }
        if loudSince == nil { loudSince = t }
        guard let loudSince, t - loudSince >= bargeHold else { return false }
        phase = .listening
        partial = ""
        spoke = false
        quietSince = nil
        self.loudSince = nil
        return true
    }

    /// The task ended. If the voice is still going, stay in `speaking` until
    /// `speechEnded`.
    public mutating func taskEnded(stillSpeaking: Bool) {
        if stillSpeaking {
            if phase != .speaking { phase = .speaking }
            return
        }
        listen()
    }

    public mutating func speechEnded() {
        guard phase == .speaking else { return }
        listen()
    }

    private mutating func commit(_ text: String) -> String {
        phase = .thinking
        partial = ""
        spoke = false
        quietSince = nil
        return text
    }

    private mutating func listen() {
        phase = .listening
        partial = ""
        spoke = false
        quietSince = nil
        loudSince = nil
        spokeAt = nil
    }
}
