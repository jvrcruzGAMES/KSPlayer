//
//  AISubtitleGenerator.swift
//  KSPlayer
//
//  LGPL extension for on-device speech-to-subtitle generation using Apple's Speech framework.
//

import AVFoundation
import Foundation
#if canImport(Speech)
import Speech
#endif

public enum AISubtitleGeneratorError: LocalizedError, Sendable {
    case speechRecognitionUnavailable
    case notAuthorized
    case recognizerUnavailable(localeIdentifier: String)
    case audioExportFailed(String)
    case recognitionFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .speechRecognitionUnavailable:
            return "On-device speech recognition is not available on this platform."
        case .notAuthorized:
            return "Speech recognition authorization was denied."
        case let .recognizerUnavailable(localeIdentifier):
            return "Speech recognizer is unavailable for locale '\(localeIdentifier)'."
        case let .audioExportFailed(reason):
            return "Failed to extract audio for transcription: \(reason)"
        case let .recognitionFailed(reason):
            return "Speech transcription failed: \(reason)"
        case .cancelled:
            return "Subtitle generation was cancelled."
        }
    }
}

private final class OnceResumeState: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func tryClaim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if resumed { return false }
        resumed = true
        return true
    }
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, *)
@MainActor
public final class AISubtitleGenerator: ObservableObject {
    @Published public private(set) var isGenerating: Bool = false
    @Published public private(set) var progress: Double = 0
    @Published public private(set) var generatedParts: [SubtitlePart] = []
    @Published public private(set) var lastError: Error?

    private var activeTask: Task<[SubtitlePart], Error>?
    #if canImport(Speech)
    private var recognitionTask: SFSpeechRecognitionTask?
    #endif

    public init() {}

    /// Requests user authorization for Speech Recognition. Always returns `false` on platforms without `Speech` (e.g. tvOS).
    public func requestAuthorization() async -> Bool {
        #if canImport(Speech)
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
        #else
        return false
        #endif
    }

    /// Generates timed `SubtitlePart` entries from the audio track of `url` using on-device speech recognition.
    @discardableResult
    public func generateSubtitles(
        from url: URL,
        locale: Locale = Locale(identifier: "pt-BR")
    ) async throws -> [SubtitlePart] {
        cancel()

        #if canImport(Speech)
        isGenerating = true
        progress = 0
        generatedParts = []
        lastError = nil

        let task = Task<[SubtitlePart], Error> { [weak self] in
            let authorized = await self?.requestAuthorization() ?? false
            guard authorized else {
                throw AISubtitleGeneratorError.notAuthorized
            }

            guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
                throw AISubtitleGeneratorError.recognizerUnavailable(localeIdentifier: locale.identifier)
            }

            await self?.updateProgress(0.1)

            let (audioURL, isTemporary) = try await Self.prepareAudioURL(from: url)
            defer {
                if isTemporary {
                    try? FileManager.default.removeItem(at: audioURL)
                }
            }

            await self?.updateProgress(0.35)
            try Task.checkCancellation()

            let parts = try await self?.transcribe(
                audioURL: audioURL,
                with: recognizer
            ) ?? []

            await self?.updateProgress(1.0)
            return parts
        }

        activeTask = task

        do {
            let parts = try await task.value
            generatedParts = parts
            isGenerating = false
            activeTask = nil
            return parts
        } catch {
            isGenerating = false
            activeTask = nil
            if error is CancellationError {
                lastError = AISubtitleGeneratorError.cancelled
                throw AISubtitleGeneratorError.cancelled
            }
            lastError = error
            throw error
        }
        #else
        let error = AISubtitleGeneratorError.speechRecognitionUnavailable
        lastError = error
        throw error
        #endif
    }

    /// Cancels any ongoing audio extraction or speech transcription task.
    public func cancel() {
        #if canImport(Speech)
        recognitionTask?.cancel()
        recognitionTask = nil
        #endif
        activeTask?.cancel()
        activeTask = nil
        isGenerating = false
    }

    // MARK: - Private Helpers

    private func updateProgress(_ value: Double) {
        progress = max(0, min(1, value))
    }

    #if canImport(Speech)
    private func transcribe(
        audioURL: URL,
        with recognizer: SFSpeechRecognizer
    ) async throws -> [SubtitlePart] {
        let request = SFSpeechURLRecognitionRequest(url: audioURL)
        request.shouldReportPartialResults = false
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        if #available(iOS 16.0, macOS 13.0, *) {
            request.addsPunctuation = true
        }

        let once = OnceResumeState()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                    if let error {
                        if once.tryClaim() {
                            continuation.resume(
                                throwing: AISubtitleGeneratorError.recognitionFailed(error.localizedDescription)
                            )
                        }
                        return
                    }

                    guard let result, result.isFinal else { return }
                    let parts = Self.buildSubtitleParts(from: result.bestTranscription.segments)
                    Task { @MainActor [weak self] in
                        self?.updateProgress(0.95)
                    }
                    if once.tryClaim() {
                        continuation.resume(returning: parts)
                    }
                }
                Task { @MainActor [weak self] in
                    self?.recognitionTask = task
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.recognitionTask?.cancel()
                self?.recognitionTask = nil
            }
        }
    }

    private static func buildSubtitleParts(from segments: [SFTranscriptionSegment]) -> [SubtitlePart] {
        guard !segments.isEmpty else { return [] }

        var parts: [SubtitlePart] = []
        var buffer: [SFTranscriptionSegment] = []

        let pauseThreshold: TimeInterval = 0.7
        let maxCueDuration: TimeInterval = 4.5
        let maxWordsPerCue = 10

        func flushBuffer() {
            guard let first = buffer.first, let last = buffer.last else { return }
            let text = buffer.map(\.substring).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                let start = first.timestamp
                let end = max(start + 0.4, last.timestamp + last.duration)
                parts.append(SubtitlePart(start, end, text))
            }
            buffer.removeAll(keepingCapacity: true)
        }

        for segment in segments {
            if let previous = buffer.last {
                let gap = segment.timestamp - (previous.timestamp + previous.duration)
                let cueDuration = (segment.timestamp + segment.duration) - (buffer.first?.timestamp ?? segment.timestamp)
                let endsWithSentencePunctuation = previous.substring.last.map { ".!?".contains($0) } ?? false

                if gap >= pauseThreshold
                    || cueDuration >= maxCueDuration
                    || buffer.count >= maxWordsPerCue
                    || endsWithSentencePunctuation
                {
                    flushBuffer()
                }
            }
            buffer.append(segment)
        }

        flushBuffer()
        return parts
    }
    #endif

    private static func prepareAudioURL(from url: URL) async throws -> (URL, Bool) {
        let directAudioExtensions: Set<String> = ["m4a", "wav", "caf", "mp3", "aac", "aiff"]
        if url.isFileURL, directAudioExtensions.contains(url.pathExtension.lowercased()) {
            return (url, false)
        }

        let asset = AVURLAsset(url: url)
        guard let exportSession = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw AISubtitleGeneratorError.audioExportFailed("Could not initialize AVAssetExportSession.")
        }

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ksplayer-ai-sub-\(UUID().uuidString)")
            .appendingPathExtension("m4a")

        try? FileManager.default.removeItem(at: outputURL)
        exportSession.outputURL = outputURL
        exportSession.outputFileType = .m4a

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            exportSession.exportAsynchronously {
                continuation.resume()
            }
        }

        switch exportSession.status {
        case .completed:
            return (outputURL, true)
        case .cancelled:
            try? FileManager.default.removeItem(at: outputURL)
            throw AISubtitleGeneratorError.cancelled
        default:
            try? FileManager.default.removeItem(at: outputURL)
            let message = exportSession.error?.localizedDescription ?? "Export ended with status \(exportSession.status.rawValue)."
            throw AISubtitleGeneratorError.audioExportFailed(message)
        }
    }
}
