import Foundation
import Testing
@testable import FreefallCore

@Suite struct LocalOnlyTests {
    @Test func configTextOptsInOnlyAtTheTopLevel() {
        #expect(LocalOnly.requestsLocalOnly(configText: "local_only = true\nprovider = \"ollama:q\"\n"))
        #expect(LocalOnly.requestsLocalOnly(configText: "local_only = \"yes\"\n"))
        #expect(!LocalOnly.requestsLocalOnly(configText: "local_only = false\n"))
        #expect(!LocalOnly.requestsLocalOnly(configText: "[other]\nlocal_only = true\n"))
        #expect(!LocalOnly.requestsLocalOnly(configText: "# local_only = true\n"))
    }

    @Test func brainURLMustBeLoopback() {
        #expect(LocalOnly.isLocal(URL(string: "ws://127.0.0.1:8765/v1/session")!))
        #expect(LocalOnly.isLocal(URL(string: "ws://localhost:8765/v1/session")!))
        #expect(LocalOnly.isLocal(URL(string: "ws://[::1]:8765/v1/session")!))
        #expect(!LocalOnly.isLocal(URL(string: "wss://brain.example.com/v1/session")!))
        #expect(LocalOnly.refusedBrain.contains("127.0.0.1"))
    }
}

@Suite struct VoiceTurnTests {
    @Test func stablePartialAndFinalCommitOneTurn() {
        var gate = VoiceTurnGate()
        #expect(gate.partial("open", at: 0) == nil)
        #expect(gate.partial("open maps", at: 0.2) == nil)
        #expect(gate.partial("open maps", at: 1.2) == "open maps")
        #expect(gate.phase == .thinking)
        #expect(gate.final("open maps") == nil)
    }

    @Test func quietAfterSpeechEndsTheListen() {
        var gate = VoiceTurnGate()
        #expect(!gate.endpoint(level: 0.05, at: 0))
        #expect(!gate.endpoint(level: 0.4, at: 0.1))
        #expect(!gate.endpoint(level: 0.05, at: 0.3))
        #expect(gate.endpoint(level: 0.05, at: 1.3))
    }

    @Test func bargeInCancelsSpeechAfterTheGracePeriod() {
        var gate = VoiceTurnGate()
        gate.speechStarted(at: 5)
        #expect(gate.phase == .speaking)
        #expect(!gate.barge(level: 0.9, at: 5.1))  // the voice's own onset
        #expect(!gate.barge(level: 0.9, at: 5.5))  // not held long enough yet
        #expect(gate.barge(level: 0.9, at: 5.9))
        #expect(gate.phase == .listening)
    }

    @Test func taskEndWaitsForTheVoice() {
        var gate = VoiceTurnGate()
        _ = gate.final("scroll down")
        gate.taskEnded(stillSpeaking: true)
        #expect(gate.phase == .speaking)
        gate.speechEnded()
        #expect(gate.phase == .listening)
    }
}
