//
//  VideoPrecacheManager.swift
//  KSPlayer
//
//  LGPL extension for disk-backed HTTP Range video precaching with LRU eviction.
//

import CryptoKit
import Foundation

public enum VideoPrecacheError: LocalizedError, Sendable {
    case invalidResponse
    case httpError(statusCode: Int)
    case emptyResponse
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "Invalid HTTP response while precaching video."
        case let .httpError(statusCode):
            return "HTTP error \(statusCode) while precaching video."
        case .emptyResponse:
            return "Server returned an empty response while precaching video."
        case .cancelled:
            return "Video precache task was cancelled."
        }
    }
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, *)
public actor VideoPrecacheManager {
    public static let shared = VideoPrecacheManager()

    /// Maximum total size of the precache directory in bytes. Defaults to 512 MiB.
    public private(set) var maxCacheBytes: Int64 = 512 * 1024 * 1024

    private let cacheDirectory: URL
    private let fileManager = FileManager.default
    private let session: URLSession
    private var inFlightTasks: [URL: Task<URL, Error>] = [:]

    public init(
        directoryName: String = "KSPlayerPrecache",
        maxCacheBytes: Int64 = 512 * 1024 * 1024,
        session: URLSession = .shared
    ) {
        self.maxCacheBytes = max(0, maxCacheBytes)
        self.session = session

        let baseDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.cacheDirectory = baseDir.appendingPathComponent(directoryName, isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    /// Updates the maximum cache size and triggers LRU eviction if needed.
    public func setMaxCacheBytes(_ bytes: Int64) {
        maxCacheBytes = max(0, bytes)
        evictIfNeeded()
    }

    /// Precaches up to `maxBytes` of `url` into the local disk cache using an HTTP `Range` request.
    /// Returns the local cached file URL on success.
    @discardableResult
    public func precache(
        url: URL,
        maxBytes: Int = 16 * 1024 * 1024,
        headers: [String: String] = [:]
    ) async throws -> URL {
        try ensureCacheDirectory()

        if let existing = cachedFileURL(for: url) {
            return existing
        }

        if let existingTask = inFlightTasks[url] {
            return try await existingTask.value
        }

        let destinationURL = cacheURL(for: url)
        let partURL = destinationURL.appendingPathExtension("part")
        let byteLimit = max(0, maxBytes)
        let session = self.session

        let task = Task<URL, Error> {
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            if byteLimit > 0 {
                request.setValue("bytes=0-\(byteLimit - 1)", forHTTPHeaderField: "Range")
            }
            for (field, value) in headers {
                request.setValue(value, forHTTPHeaderField: field)
            }

            let (bytes, response) = try await session.bytes(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw VideoPrecacheError.invalidResponse
            }
            guard (200 ... 299).contains(httpResponse.statusCode) else {
                throw VideoPrecacheError.httpError(statusCode: httpResponse.statusCode)
            }

            try? FileManager.default.removeItem(at: partURL)
            FileManager.default.createFile(atPath: partURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: partURL)
            defer {
                try? handle.close()
            }

            var totalWritten = 0
            var buffer = Data()
            buffer.reserveCapacity(min(byteLimit > 0 ? byteLimit : 64 * 1024, 64 * 1024))
            let flushThreshold = 64 * 1024

            do {
                for try await byte in bytes {
                    try Task.checkCancellation()
                    buffer.append(byte)
                    totalWritten += 1

                    if buffer.count >= flushThreshold {
                        try handle.write(contentsOf: buffer)
                        buffer.removeAll(keepingCapacity: true)
                    }

                    if byteLimit > 0, totalWritten >= byteLimit {
                        break
                    }
                }

                if !buffer.isEmpty {
                    try handle.write(contentsOf: buffer)
                }
            } catch {
                try? FileManager.default.removeItem(at: partURL)
                throw error
            }

            guard totalWritten > 0 else {
                try? FileManager.default.removeItem(at: partURL)
                throw VideoPrecacheError.emptyResponse
            }

            try? FileManager.default.removeItem(at: destinationURL)
            try FileManager.default.moveItem(at: partURL, to: destinationURL)
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: destinationURL.path)
            return destinationURL
        }

        inFlightTasks[url] = task

        do {
            let result = try await task.value
            inFlightTasks[url] = nil
            evictIfNeeded()
            return result
        } catch {
            inFlightTasks[url] = nil
            try? fileManager.removeItem(at: partURL)
            if error is CancellationError {
                throw VideoPrecacheError.cancelled
            }
            throw error
        }
    }

    /// Returns the local cached file URL for `url` if present and non-empty, updating its LRU timestamp.
    public func cachedFileURL(for url: URL) -> URL? {
        let candidate = cacheURL(for: url)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else {
            return nil
        }

        if let attributes = try? fileManager.attributesOfItem(atPath: candidate.path),
           let size = (attributes[.size] as? NSNumber)?.int64Value,
           size > 0
        {
            try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: candidate.path)
            return candidate
        }
        return nil
    }

    /// Total disk usage in bytes of all completed cached entries.
    public func cachedSizeBytes() -> Int64 {
        let entries = cacheEntries()
        return entries.reduce(0) { $0 + $1.size }
    }

    /// Cancels all in-flight precache tasks and removes all cached files.
    public func clearCache() {
        for (_, task) in inFlightTasks {
            task.cancel()
        }
        inFlightTasks.removeAll()

        try? fileManager.removeItem(at: cacheDirectory)
        try? fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    /// Cancels an in-flight precache task for the given `url`, if any.
    public func cancel(url: URL) {
        inFlightTasks[url]?.cancel()
        inFlightTasks[url] = nil
        let partURL = cacheURL(for: url).appendingPathExtension("part")
        try? fileManager.removeItem(at: partURL)
    }

    // MARK: - Private Helpers

    private struct CacheEntry {
        let url: URL
        let size: Int64
        let modified: Date
    }

    private func ensureCacheDirectory() throws {
        if !fileManager.fileExists(atPath: cacheDirectory.path) {
            try fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        }
    }

    private func cacheURL(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let hashString = digest.map { String(format: "%02x", $0) }.joined()
        let pathExt = url.pathExtension
        let fileName = pathExt.isEmpty ? hashString : "\(hashString).\(pathExt)"
        return cacheDirectory.appendingPathComponent(fileName)
    }

    private func cacheEntries() -> [CacheEntry] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? fileManager.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return urls.compactMap { fileURL in
            guard fileURL.pathExtension != "part" else { return nil }
            guard let values = try? fileURL.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true
            else {
                return nil
            }
            let size = Int64(values.fileSize ?? 0)
            let modified = values.contentModificationDate ?? .distantPast
            return CacheEntry(url: fileURL, size: size, modified: modified)
        }
    }

    private func evictIfNeeded() {
        var entries = cacheEntries()
        var totalSize = entries.reduce(0) { $0 + $1.size }
        guard totalSize > maxCacheBytes else { return }

        // Oldest modification date evicted first (LRU).
        entries.sort { $0.modified < $1.modified }
        for entry in entries {
            guard totalSize > maxCacheBytes else { break }
            try? fileManager.removeItem(at: entry.url)
            totalSize -= entry.size
        }
    }
}
