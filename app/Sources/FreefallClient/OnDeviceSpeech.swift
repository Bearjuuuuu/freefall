import AVFoundation
import Foundation
import Speech

/// On-device speech recognition for local-only mode.
///
/// macOS 26 and later prefer `SpeechAnalyzer` / `SpeechTranscriber` when this
/// build's SDK declares them and the locale's model is already installed.
/// Otherwise, and on macOS 14 and 15, this uses `SFSpeechRecognizer` with
/// `requiresOnDeviceRecognition = true`. Nothing here downloads a model or
/// sends audio to a server: a missing on-device model fails with a plain message.
public protocol OnDeviceRecognizer: AnyObject {
    var onPartial: (String) -> Void { get set }
    var onFinal: (String) -> Void { get set }
    var onError: (String) -> Void { get set }
    func append(_ buffer: AVAudioPCMBuffer)
    func finish()
    func cancel()
}

public enum OnDeviceSpeechError: LocalizedError {
    case permissionDenied
    case unavailable(String)
    case modelMissing(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Speech recognition is off for Freefall. Turn it on in System Settings > Privacy & Security > Speech Recognition. Local-only mode will not send your voice to a server."
        case .unavailable(let locale):
            return "On-device speech recognition is not available for \(locale). Local-only mode will not send your voice to a server."
        case .modelMissing(let locale):
            return "The on-device speech model for \(locale) is not installed, so Local-only mode will not send your voice anywhere. Download that language in System Settings > Keyboard > Dictation, then try again."
        }
    }
}

public enum OnDeviceSpeech {
    /// Shows the system prompt when the user has not answered yet.
    public static func requestAccess() async -> Bool {
        let status = await withCheckedContinuation { (cont: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
        }
        return status == .authorized
    }

    /// A recognizer that keeps audio on this Mac, or an error the UI can show.
    public static func make(locale: Locale = .current) async throws -> OnDeviceRecognizer {
        guard await requestAccess() else { throw OnDeviceSpeechError.permissionDenied }
        #if FREEFALL_SPEECH_ANALYZER
        if #available(macOS 26, *) {
            if let analyzer = await AnalyzerRecognizer.make(locale: locale) {
                return analyzer
            }
        }
        #endif
        return try BufferRecognizer(locale: locale)
    }
}

// MARK: - SFSpeechRecognizer (macOS 14+)

final class BufferRecognizer: OnDeviceRecognizer {
    var onPartial: (String) -> Void = { _ in }
    var onFinal: (String) -> Void = { _ in }
    var onError: (String) -> Void = { _ in }

    private let request = SFSpeechAudioBufferRecognitionRequest()
    private let localeName: String
    private var task: SFSpeechRecognitionTask?
    private var finished = false
    private var cancelled = false

    init(locale: Locale) throws {
        localeName = locale.identifier(.bcp47)
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw OnDeviceSpeechError.unavailable(localeName)
        }
        guard recognizer.supportsOnDeviceRecognition else {
            throw OnDeviceSpeechError.modelMissing(localeName)
        }
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            self?.handle(result, error)
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard !finished, !cancelled else { return }
        request.append(buffer)
    }

    func finish() {
        guard !finished, !cancelled else { return }
        finished = true
        request.endAudio()
    }

    func cancel() {
        cancelled = true
        task?.cancel()
        request.endAudio()
    }

    private func handle(_ result: SFSpeechRecognitionResult?, _ error: Error?) {
        if let result {
            let text = result.bestTranscription.formattedString
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.cancelled else { return }
                if result.isFinal { self.onFinal(text) } else { self.onPartial(text) }
            }
        }
        guard let error, !cancelled else { return }
        let ns = error as NSError
        // Cancellation and the "no speech" end of a request are not failures.
        if ns.code == 216 || ns.code == 301 || ns.code == 1110
            || ns.localizedDescription.localizedCaseInsensitiveContains("cancel") {
            return
        }
        let missing = ns.localizedDescription.localizedCaseInsensitiveContains("on-device")
            || ns.localizedDescription.localizedCaseInsensitiveContains("not available")
            || ns.localizedDescription.localizedCaseInsensitiveContains("asset")
            || ns.code == 1107
        let message = missing
            ? (OnDeviceSpeechError.modelMissing(localeName).errorDescription ?? ns.localizedDescription)
            : ns.localizedDescription
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.cancelled else { return }
            self.onError(message)
        }
    }
}

// MARK: - SpeechAnalyzer (macOS 26 SDK and runtime)

#if FREEFALL_SPEECH_ANALYZER
/// APIs follow Apple's SpeechAnalyzer documentation (macOS 26): a
/// `SpeechTranscriber` module, `AnalyzerInput` from `AnalyzerInputConverter`,
/// and results from `transcriber.results`. Models are not downloaded here.
@available(macOS 26, *)
final class AnalyzerRecognizer: OnDeviceRecognizer {
    var onPartial: (String) -> Void = { _ in }
    var onFinal: (String) -> Void = { _ in }
    var onError: (String) -> Void = { _ in }

    private let transcriber: SpeechTranscriber
    private let analyzer: SpeechAnalyzer
    private let converter: AnalyzerInputConverter
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private var analyzeTask: Task<Void, Never>?
    private var resultsTask: Task<Void, Never>?
    private var finished = false
    private let localeName: String

    static func make(locale: Locale) async -> AnalyzerRecognizer? {
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { return nil }
        let installed = await SpeechTranscriber.installedLocales
        let wanted = supported.identifier(.bcp47)
        guard installed.contains(where: { $0.identifier(.bcp47) == wanted }) else { return nil }
        let transcriber = SpeechTranscriber(locale: supported, preset: .transcription)
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        return AnalyzerRecognizer(transcriber: transcriber, format: format, localeName: wanted)
    }

    private init(transcriber: SpeechTranscriber, format: AVAudioFormat, localeName: String) {
        self.transcriber = transcriber
        self.localeName = localeName
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        self.continuation = continuation
        analyzer = SpeechAnalyzer(modules: [transcriber])
        converter = AnalyzerInputConverter(analyzerFormat: format)
        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    let text = String(result.text.characters)
                    let final = result.isFinal
                    await MainActor.run {
                        guard let self else { return }
                        if final { self.onFinal(text) } else { self.onPartial(text) }
                    }
                }
            } catch {
                await MainActor.run { self?.onError(error.localizedDescription) }
            }
        }
        analyzeTask = Task { [analyzer] in
            do {
                let last = try await analyzer.analyzeSequence(stream)
                if let last {
                    try await analyzer.finalizeAndFinish(through: last)
                } else {
                    try await analyzer.cancelAndFinishNow()
                }
            } catch {
                await MainActor.run { [weak self] in self?.onError(error.localizedDescription) }
            }
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard !finished else { return }
        do {
            for input in try converter.convert(buffer, at: nil) {
                continuation.yield(input)
            }
        } catch {
            DispatchQueue.main.async { [weak self] in self?.onError(error.localizedDescription) }
        }
    }

    func finish() {
        guard !finished else { return }
        finished = true
        if let tail = try? converter.flush() {
            for input in tail { continuation.yield(input) }
        }
        continuation.finish()
    }

    func cancel() {
        finished = true
        continuation.finish()
        analyzeTask?.cancel()
        resultsTask?.cancel()
        let analyzer = analyzer
        Task { try? await analyzer.cancelAndFinishNow() }
    }
}
#endif
