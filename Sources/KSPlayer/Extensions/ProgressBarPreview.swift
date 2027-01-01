//
//  ProgressBarPreview.swift
//  KSPlayer
//
//  LGPL extension for scrub-bar thumbnail generation (AVFoundation + FFmpegKit fallback)
//  and a cross-platform SwiftUI preview card.
//

import AVFoundation
import CoreMedia
import Foundation
import SwiftUI

#if canImport(UIKit)
import UIKit
public typealias PreviewPlatformImage = UIImage
#elseif canImport(AppKit)
import AppKit
public typealias PreviewPlatformImage = NSImage
#endif

private final class PreviewImageBox: NSObject {
    let image: PreviewPlatformImage

    init(_ image: PreviewPlatformImage) {
        self.image = image
    }
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, *)
@MainActor
public final class ProgressBarPreviewProvider: ObservableObject {
    @Published public private(set) var currentImage: PreviewPlatformImage?
    @Published public private(set) var currentTime: TimeInterval = 0
    @Published public private(set) var isLoading: Bool = false

    /// Width of each quantized cache bucket in seconds.
    public var bucketSeconds: TimeInterval = 2.0

    /// Maximum pixel dimensions of generated preview thumbnails.
    public var maximumSize: CGSize = CGSize(width: 240, height: 135)

    /// Number of fallback thumbnails requested from FFmpegKit when AVFoundation fails.
    public var ffmpegThumbnailCount: Int = 60

    private let cache = NSCache<NSNumber, PreviewImageBox>()
    private var currentURL: URL?
    private var imageGenerator: AVAssetImageGenerator?
    private var useFFmpegFallback = false
    private var ffmpegTask: Task<Void, Never>?
    private var activeRequestTask: Task<PreviewPlatformImage?, Never>?

    public init(cacheCountLimit: Int = 120) {
        cache.countLimit = cacheCountLimit
    }

    /// Configures the provider for a new media URL, clearing any previous thumbnails.
    public func configure(url: URL) {
        if currentURL == url { return }
        cancel()
        clearCache()
        currentURL = url
        useFFmpegFallback = false

        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = maximumSize
        generator.requestedTimeToleranceBefore = CMTime(seconds: 1.0, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1.0, preferredTimescale: 600)
        imageGenerator = generator
    }

    /// Fetches or generates a preview thumbnail for the given playback timestamp.
    @discardableResult
    public func preview(for time: TimeInterval, url: URL? = nil) async -> PreviewPlatformImage? {
        if let url {
            configure(url: url)
        }
        guard let targetURL = currentURL else { return nil }

        let safeTime = max(0, time)
        currentTime = safeTime

        let bucketKey = bucketKey(for: safeTime)
        if let cached = cache.object(forKey: bucketKey)?.image {
            currentImage = cached
            isLoading = false
            return cached
        }

        isLoading = true
        defer { isLoading = false }

        if !useFFmpegFallback, let avImage = await generateAVFoundationThumbnail(at: safeTime) {
            cache.setObject(PreviewImageBox(avImage), forKey: bucketKey)
            currentImage = avImage
            return avImage
        }

        useFFmpegFallback = true
        await ensureFFmpegThumbnails(for: targetURL)

        if let cached = cache.object(forKey: bucketKey)?.image {
            currentImage = cached
            return cached
        }
        return currentImage
    }

    /// Cancels in-flight thumbnail generation requests.
    public func cancel() {
        imageGenerator?.cancelAllCGImageGeneration()
        ffmpegTask?.cancel()
        ffmpegTask = nil
        activeRequestTask?.cancel()
        activeRequestTask = nil
        isLoading = false
    }

    /// Clears all cached preview thumbnails.
    public func clearCache() {
        cache.removeAllObjects()
        currentImage = nil
    }

    // MARK: - Private Helpers

    private func bucketKey(for time: TimeInterval) -> NSNumber {
        let step = max(0.5, bucketSeconds)
        let bucket = Int(floor(time / step))
        return NSNumber(value: bucket)
    }

    private func generateAVFoundationThumbnail(at time: TimeInterval) async -> PreviewPlatformImage? {
        guard let generator = imageGenerator else { return nil }
        generator.maximumSize = maximumSize
        let cmTime = CMTime(seconds: time, preferredTimescale: 600)

        return await withCheckedContinuation { continuation in
            generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: cmTime)]) { _, cgImage, _, result, _ in
                if result == .succeeded, let cgImage {
                    #if canImport(UIKit)
                    continuation.resume(returning: UIImage(cgImage: cgImage))
                    #elseif canImport(AppKit)
                    let size = NSSize(width: cgImage.width, height: cgImage.height)
                    continuation.resume(returning: NSImage(cgImage: cgImage, size: size))
                    #endif
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func ensureFFmpegThumbnails(for url: URL) async {
        if let existing = ffmpegTask {
            await existing.value
            return
        }

        let count = max(10, ffmpegThumbnailCount)
        let thumbWidth = Int32(max(120, min(480, maximumSize.width)))

        let task = Task { [weak self] in
            let controller = ThumbnailController(thumbnailCount: count)
            guard let thumbnails = try? await controller.generateThumbnail(for: url, thumbWidth: thumbWidth) else {
                return
            }
            guard let self, !Task.isCancelled else { return }
            for thumbnail in thumbnails {
                let key = self.bucketKey(for: thumbnail.time)
                self.cache.setObject(PreviewImageBox(thumbnail.image), forKey: key)
            }
        }
        ffmpegTask = task
        await task.value
    }
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, *)
public struct ProgressBarPreviewView: View {
    public let image: PreviewPlatformImage?
    public let time: TimeInterval
    public var size: CGSize
    public var isLoading: Bool

    public init(
        image: PreviewPlatformImage?,
        time: TimeInterval,
        size: CGSize = CGSize(width: 160, height: 90),
        isLoading: Bool = false
    ) {
        self.image = image
        self.time = time
        self.size = size
        self.isLoading = isLoading
    }

    public var body: some View {
        VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.black.opacity(0.65))
                    .frame(width: size.width, height: size.height)

                if let image {
                    platformImage(image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: size.width, height: size.height)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else if isLoading {
                    ProgressView()
                        .tint(.white)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.white.opacity(0.22), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.45), radius: 8, x: 0, y: 4)

            Text(Self.formatTimestamp(time))
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.ultraThinMaterial, in: Capsule())
                .environment(\.colorScheme, .dark)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Self.formatTimestamp(time))
    }

    @ViewBuilder
    private func platformImage(_ image: PreviewPlatformImage) -> Image {
        #if canImport(UIKit)
        Image(uiImage: image)
        #elseif canImport(AppKit)
        Image(nsImage: image)
        #endif
    }

    public static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.isFinite ? seconds : 0))
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }
}
