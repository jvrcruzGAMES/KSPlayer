//
//  CustomPiPController.swift
//  KSPlayer
//
//  LGPL extension wrapping AVPictureInPictureController for custom sample-buffer playback.
//

import AVFoundation
import CoreMedia
import Foundation
#if canImport(AVKit)
import AVKit
#endif

@available(iOS 15.0, macOS 12.0, tvOS 15.0, *)
@MainActor
public final class CustomPiPController: NSObject, ObservableObject {
    @Published public private(set) var isPiPActive: Bool = false
    @Published public private(set) var isPiPPossible: Bool = false
    @Published public private(set) var renderSize: CGSize = .zero

    public var onPlayPause: ((Bool) -> Void)?
    public var onSkip: ((TimeInterval) -> Void)?
    public var timeRangeProvider: (() -> CMTimeRange)?
    public var isPausedProvider: (() -> Bool)?

    #if canImport(AVKit)
    private var pipController: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    #endif

    public init(displayLayer: AVSampleBufferDisplayLayer? = nil) {
        super.init()
        if let displayLayer {
            configure(displayLayer: displayLayer)
        }
    }

    deinit {
        #if canImport(AVKit)
        possibleObservation?.invalidate()
        #endif
    }

    /// Configures or reconfigures PiP using an `AVSampleBufferDisplayLayer` content source.
    public func configure(displayLayer: AVSampleBufferDisplayLayer) {
        #if canImport(AVKit)
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            isPiPPossible = false
            return
        }

        possibleObservation?.invalidate()
        pipController?.delegate = nil
        pipController = nil

        let contentSource = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: contentSource)
        controller.delegate = self
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] controller, _ in
            let possible = controller.isPictureInPicturePossible
            Task { @MainActor [weak self] in
                self?.isPiPPossible = possible
            }
        }
        pipController = controller
        #else
        isPiPPossible = false
        #endif
    }

    /// Starts Picture-in-Picture if supported and currently possible.
    public func startPiP() {
        #if canImport(AVKit)
        guard let pipController, pipController.isPictureInPicturePossible else { return }
        pipController.startPictureInPicture()
        #endif
    }

    /// Stops Picture-in-Picture if currently active.
    public func stopPiP() {
        #if canImport(AVKit)
        guard let pipController, pipController.isPictureInPictureActive else { return }
        pipController.stopPictureInPicture()
        #endif
    }

    /// Notifies AVKit that playback state (paused, time range, duration) changed.
    public func invalidatePlaybackState() {
        #if canImport(AVKit)
        pipController?.invalidatePlaybackState()
        #endif
    }
}

#if canImport(AVKit)
@available(iOS 15.0, macOS 12.0, tvOS 15.0, *)
extension CustomPiPController: AVPictureInPictureControllerDelegate {
    public nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _: AVPictureInPictureController
    ) {
        Task { @MainActor [weak self] in
            self?.isPiPActive = true
        }
    }

    public nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _: AVPictureInPictureController
    ) {
        Task { @MainActor [weak self] in
            self?.isPiPActive = false
        }
    }

    public nonisolated func pictureInPictureController(
        _: AVPictureInPictureController,
        failedToStartPictureInPictureWithError _: Error
    ) {
        Task { @MainActor [weak self] in
            self?.isPiPActive = false
        }
    }
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, *)
extension CustomPiPController: AVPictureInPictureSampleBufferPlaybackDelegate {
    public nonisolated func pictureInPictureController(
        _: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        Task { @MainActor [weak self] in
            self?.onPlayPause?(playing)
            self?.invalidatePlaybackState()
        }
    }

    public nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _: AVPictureInPictureController
    ) -> CMTimeRange {
        if Thread.isMainThread {
            return MainActor.assumeIsolated {
                self.timeRangeProvider?() ?? CMTimeRange(start: .zero, duration: .invalid)
            }
        }
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                self.timeRangeProvider?() ?? CMTimeRange(start: .zero, duration: .invalid)
            }
        }
    }

    public nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _: AVPictureInPictureController
    ) -> Bool {
        if Thread.isMainThread {
            return MainActor.assumeIsolated {
                self.isPausedProvider?() ?? false
            }
        }
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                self.isPausedProvider?() ?? false
            }
        }
    }

    public nonisolated func pictureInPictureController(
        _: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        let size = CGSize(width: CGFloat(newRenderSize.width), height: CGFloat(newRenderSize.height))
        Task { @MainActor [weak self] in
            self?.renderSize = size
        }
    }

    public nonisolated func pictureInPictureController(
        _: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        let seconds = skipInterval.seconds
        Task { @MainActor [weak self] in
            if seconds.isFinite {
                self?.onSkip?(seconds)
            }
            self?.invalidatePlaybackState()
            completionHandler()
        }
    }
}
#endif
