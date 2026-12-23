import AVFoundation
import Foundation
import FreefallCore

/// Hands-free voice chat that stays on this Mac: on-device speech in, a local
/// brain (the caller sends the text), the Mac voice out.
///
/// The caller speaks replies and cancels the running task. Esc twice is the
/// caller's stop, not this object's. Barge-in stops the voice and asks the
/// caller to cancel the turn, then listens again. Call `start` and `stop`
/// from the main queue; the microphone tap may call in from the audio thread.
public final class LocalVoiceChat {
    public var onUtterance: (String) -> Void = { _ in }
    public var onPartial: (String) -> Void = { _ in }
    public var onError: (String) -> Void = { _ in }
    /// "listening", "thinking" or "speaking".
    public var onPhase: (String) -> Void = { _ in }
    public var stopSpeaking: () -> Void = {}
    public var cancelTurn: () -> Void = {}
    public var isSpeaking: () -> Bool = { false }

    public private(set) var running = false
    private let mic: MicStreamer
    private let lock = NSLock()
    private var recognizer: OnDeviceRecognizer?
    private var gate = VoiceTurnGate()
    private var started = Date()
    private var poll: Timer?
    private var ending = false
    private var wasSpeaking = false

    public init(mic: MicStreamer) {
        self.mic = mic
    }

    public func start() {
        guard !running else { return }
        running = true
        started = Date()
        mic.onLevel = { [weak self] level in
            DispatchQueue.main.async { self?.level(level) }
        }
        mic.onBuffer = { [weak self] buffer in
            self?.append(buffer)
        }
        do {
            try mic.start(echoCancellation: true)
        } catch {
            running = false
            onError("Microphone unavailable")
            return
        }
        Task { await self.listen() }
        poll = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    public func stop() {
        guard running else { return }
        running = false
        poll?.invalidate()
        poll = nil
        takeRecognizer()?.cancel()
        mic.onBuffer = nil
        mic.onLevel = nil
        mic.stop()
        stopSpeaking()
    }

    /// A `say` line was queued. The gate treats the stretch that follows as speech.
    public func agentSpoke() {
        guard running else { return }
        gate.speechStarted(at: now)
        wasSpeaking = true
        publish()
    }

    /// The brain finished the task. Listening resumes once the voice is quiet.
    public func taskFinished() {
        guard running else { return }
        gate.taskEnded(stillSpeaking: isSpeaking())
        if gate.phase == .listening { Task { await self.listen() } }
        publish()
    }

    private func listen() async {
        guard running, gate.phase == .listening, !hasRecognizer else { return }
        do {
            let rec = try await OnDeviceSpeech.make()
            guard running, gate.phase == .listening else { rec.cancel(); return }
            rec.onPartial = { [weak self] text in DispatchQueue.main.async { self?.partial(text) } }
            rec.onFinal = { [weak self] text in DispatchQueue.main.async { self?.final(text) } }
            rec.onError = { [weak self] text in DispatchQueue.main.async { self?.failed(text) } }
            setRecognizer(rec)
            publish()
        } catch {
            onError(error.localizedDescription)
        }
    }

    private func partial(_ text: String) {
        guard running else { return }
        onPartial(text)
        if let said = gate.partial(text, at: now) { commit(said) }
    }

    private func final(_ text: String) {
        guard running else { return }
        if let said = gate.final(text) {
            commit(said)
        } else if gate.phase == .listening, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            takeRecognizer()
            Task { await listen() }
        }
    }

    private func commit(_ text: String) {
        takeRecognizer()?.finish()
        ending = false
        publish()
        onUtterance(text)
    }

    private func failed(_ text: String) {
        guard running else { return }
        takeRecognizer()
        onError(text)
    }

    private func level(_ value: Double) {
        guard running else { return }
        let t = now
        if gate.phase == .listening {
            if gate.endpoint(level: value, at: t), !ending {
                ending = true
                finishRecognizer()
            }
        } else if gate.barge(level: value, at: t) {
            barge()
        }
    }

    private func barge() {
        stopSpeaking()
        cancelTurn()
        takeRecognizer()?.cancel()
        ending = false
        wasSpeaking = false
        publish()
        Task { await listen() }
    }

    private func tick() {
        guard running else { return }
        let speaking = isSpeaking()
        if speaking && !wasSpeaking { gate.speechStarted(at: now) }
        if wasSpeaking && !speaking {
            gate.speechEnded()
            if gate.phase == .listening {
                takeRecognizer()
                Task { await listen() }
            }
        }
        wasSpeaking = speaking
    }

    private func publish() { onPhase(gate.phase.rawValue) }

    private var now: TimeInterval { Date().timeIntervalSince(started) }

    private var hasRecognizer: Bool {
        lock.lock()
        defer { lock.unlock() }
        return recognizer != nil
    }

    private func finishRecognizer() {
        lock.lock()
        let rec = recognizer
        lock.unlock()
        rec?.finish()
    }

    private func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let rec = recognizer
        lock.unlock()
        rec?.append(buffer)
    }

    private func setRecognizer(_ rec: OnDeviceRecognizer) {
        lock.lock()
        recognizer = rec
        lock.unlock()
    }

    @discardableResult
    private func takeRecognizer() -> OnDeviceRecognizer? {
        lock.lock()
        let rec = recognizer
        recognizer = nil
        lock.unlock()
        return rec
    }
}
