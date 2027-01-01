//
//  LiveStreamRecorder.swift
//  KSPlayer
//
//  LGPL extension for live stream recording and sliding DVR seek window tracking.
//

import Foundation

public enum LiveStreamRecorderError: LocalizedError, Sendable {
    case invalidResponse
    case httpError(statusCode: Int)
    case fileCreationFailed(URL)

    public var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "Invalid HTTP response while recording live stream."
        case let .httpError(statusCode):
            return "HTTP error \(statusCode) while recording live stream."
        case let .fileCreationFailed(url):
            return "Failed to create recording file at \(url.path)."
        }
    }
}

private final class RecordingFileWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.ksplayer.liverecorder.io", qos: .utility)
    private let fileURL: URL
    private var handle: FileHandle?

    init(fileURL: URL) throws {
        self.fileURL = fileURL
        let parent = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
        guard FileManager.default.createFile(atPath: fileURL.path, contents: nil) else {
            throw LiveStreamRecorderError.fileCreationFailed(fileURL)
        }
        self.handle = try FileHandle(forWritingTo: fileURL)
    }

    func append(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [weak self] in
                guard let self, let handle = self.handle else {
                    continuation.resume()
                    return
                }
                do {
                    if #available(iOS 13.4, macOS 10.15.4, tvOS 13.4, *) {
                        try handle.write(contentsOf: data)
                    } else {
                        handle.write(data)
                    }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func close() {
        queue.sync {
            try? handle?.synchronize()
            try? handle?.close()
            handle = nil
        }
    }
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, *)
@MainActor
public final class LiveStreamRecorder: ObservableObject {
    @Published public private(set) var isRecording: Bool = false
    @Published public private(set) var recordedBytes: Int64 = 0
    @Published public private(set) var recordedDuration: TimeInterval = 0
    @Published public private(set) var activeFileURL: URL?
    @Published public private(set) var lastError: Error?

    /// Length of the sliding DVR seek window in seconds. Defaults to 300s (5 minutes).
    public var dvrWindowDuration: TimeInterval = 300

    private var recordingTask: Task<Void, Never>?
    private var durationTask: Task<Void, Never>?
    private var writer: RecordingFileWriter?
    private var startDate: Date?
    private let session: URLSession

    public init(dvrWindowDuration: TimeInterval = 300, session: URLSession = .shared) {
        self.dvrWindowDuration = max(1, dvrWindowDuration)
        self.session = session
    }

    deinit {
        recordingTask?.cancel()
        durationTask?.cancel()
        writer?.close()
    }

    /// Starts recording a live stream URL to `outputURL` (or an auto-generated file in `Caches/KSPlayerRecordings`).
    public func startRecording(
        url: URL,
        outputURL: URL? = nil,
        headers: [String: String] = [:]
    ) {
        stopRecording()

        let destinationURL = outputURL ?? Self.defaultRecordingURL(for: url)
        let fileWriter: RecordingFileWriter
        do {
            fileWriter = try RecordingFileWriter(fileURL: destinationURL)
        } catch {
            lastError = error
            return
        }

        writer = fileWriter
        activeFileURL = destinationURL
        recordedBytes = 0
        recordedDuration = 0
        lastError = nil
        startDate = Date()
        isRecording = true

        let session = self.session
        durationTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { break }
                guard let self, let startDate = self.startDate, self.isRecording else { break }
                self.recordedDuration = max(0, Date().timeIntervalSince(startDate))
            }
        }

        recordingTask = Task { [weak self] in
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            for (field, value) in headers {
                request.setValue(value, forHTTPHeaderField: field)
            }

            do {
                let (bytes, response) = try await session.bytes(for: request)
                guard let httpResponse = response as? HTTPURLResponse else {
                    throw LiveStreamRecorderError.invalidResponse
                }
                guard (200 ... 299).contains(httpResponse.statusCode) else {
                    throw LiveStreamRecorderError.httpError(statusCode: httpResponse.statusCode)
                }

                let flushSize = 64 * 1024
                var buffer = Data()
                buffer.reserveCapacity(flushSize)
                var totalWritten: Int64 = 0

                for try await byte in bytes {
                    try Task.checkCancellation()
                    buffer.append(byte)

                    if buffer.count >= flushSize {
                        let chunk = buffer
                        buffer.removeAll(keepingCapacity: true)
                        try await fileWriter.append(chunk)
                        totalWritten += Int64(chunk.count)
                        await self?.updateRecordedBytes(totalWritten)
                    }
                }

                if !buffer.isEmpty {
                    let chunk = buffer
                    try await fileWriter.append(chunk)
                    totalWritten += Int64(chunk.count)
                    await self?.updateRecordedBytes(totalWritten)
                }

                await self?.finishRecording(error: nil)
            } catch is CancellationError {
                await self?.finishRecording(error: nil)
            } catch {
                await self?.finishRecording(error: error)
            }
        }
    }

    /// Stops any active recording and flushes the output file.
    public func stopRecording() {
        recordingTask?.cancel()
        recordingTask = nil
        durationTask?.cancel()
        durationTask = nil

        if let startDate {
            recordedDuration = max(recordedDuration, Date().timeIntervalSince(startDate))
        }
        startDate = nil

        writer?.close()
        writer = nil
        isRecording = false
    }

    /// Returns the currently available sliding DVR seek range in seconds.
    public func dvrSeekRange() -> ClosedRange<TimeInterval> {
        let end = max(0, recordedDuration)
        let start = max(0, end - dvrWindowDuration)
        return start ... end
    }

    // MARK: - Private Helpers

    private func updateRecordedBytes(_ bytes: Int64) {
        recordedBytes = bytes
    }

    private func finishRecording(error: Error?) {
        durationTask?.cancel()
        durationTask = nil
        recordingTask = nil

        if let startDate {
            recordedDuration = max(recordedDuration, Date().timeIntervalSince(startDate))
        }
        startDate = nil

        writer?.close()
        writer = nil
        isRecording = false
        if let error {
            lastError = error
        }
    }

    private static func defaultRecordingURL(for sourceURL: URL) -> URL {
        let baseDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let recordingsDir = baseDir.appendingPathComponent("KSPlayerRecordings", isDirectory: true)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate]
        let timestamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let ext = sourceURL.pathExtension.isEmpty ? "ts" : sourceURL.pathExtension
        return recordingsDir.appendingPathComponent("recording-\(timestamp).\(ext)")
    }
}
