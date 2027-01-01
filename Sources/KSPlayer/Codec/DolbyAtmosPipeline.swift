//
//  DolbyAtmosPipeline.swift
//  KSPlayer
//
//  Detects E-AC-3 JOC and TrueHD Atmos audio streams via FFmpegKit,
//  configures AVAudioSession for movie/spatial playback on iOS/tvOS,
//  and routes TrueHD Atmos to FFmpeg PCM/downmix fallback.
//

import AVFoundation
import Foundation
import FFmpegKit
import Libavcodec
import Libavformat
import Libavutil

/// Identifies the underlying Dolby Atmos bitstream codec.
public enum AtmosCodecKind: String, Sendable {
    case eac3JOC
    case trueHDAtmos
    case none
}

/// Metadata and routing decision for an inspected audio stream.
public struct DolbyAtmosInfo: Sendable, Equatable {
    public let isAtmos: Bool
    public let codec: AtmosCodecKind
    public let channelCount: Int
    public let sampleRate: Int
    public let supportsNativeSpatialAudio: Bool
    public let recommendedStrategy: DolbyAtmosPipeline.Strategy

    public init(
        isAtmos: Bool,
        codec: AtmosCodecKind,
        channelCount: Int,
        sampleRate: Int,
        supportsNativeSpatialAudio: Bool,
        recommendedStrategy: DolbyAtmosPipeline.Strategy
    ) {
        self.isAtmos = isAtmos
        self.codec = codec
        self.channelCount = channelCount
        self.sampleRate = sampleRate
        self.supportsNativeSpatialAudio = supportsNativeSpatialAudio
        self.recommendedStrategy = recommendedStrategy
    }
}

/// Dolby Atmos detection, routing, and audio session configuration utilities.
public enum DolbyAtmosPipeline {
    /// Playback routing strategy for the inspected audio track.
    public enum Strategy: String, Sendable {
        case nativeAVFoundationPassthrough
        case ffmpegDownmixOrPCM
        case standardAudio
    }

    /// Inspects an FFmpeg `AVStream` for Dolby Atmos (E-AC-3 JOC or TrueHD Atmos).
    public static func inspect(stream: UnsafeMutablePointer<AVStream>) -> DolbyAtmosInfo? {
        guard let codecpar = stream.pointee.codecpar else {
            return nil
        }
        let metadata = toDictionary(stream.pointee.metadata)
        let profile = Int(codecpar.pointee.profile)
        return inspect(codecParameters: codecpar, streamMetadata: metadata, profile: profile)
    }

    /// Inspects `AVCodecParameters` and optional stream metadata for Dolby Atmos signals.
    public static func inspect(
        codecParameters: UnsafePointer<AVCodecParameters>,
        streamMetadata: [String: String] = [:],
        profile: Int = Int(FF_PROFILE_UNKNOWN)
    ) -> DolbyAtmosInfo {
        let codecID = codecParameters.pointee.codec_id
        let channels = max(0, Int(codecParameters.pointee.ch_layout.nb_channels))
        let sampleRate = max(0, Int(codecParameters.pointee.sample_rate))

        let metadataHintsAtmos = streamMetadata.values.contains { value in
            let normalized = value.lowercased()
            return normalized.contains("atmos") || normalized.contains("joc")
        }

        if codecID == AV_CODEC_ID_EAC3 {
            let isJOC = profile == Int(FF_PROFILE_EAC3_DDP_ATMOS) || metadataHintsAtmos || channels >= 8
            if isJOC {
                let supportsSpatial = currentOutputSupportsSpatialAudio()
                return DolbyAtmosInfo(
                    isAtmos: true,
                    codec: .eac3JOC,
                    channelCount: channels,
                    sampleRate: sampleRate,
                    supportsNativeSpatialAudio: supportsSpatial,
                    recommendedStrategy: .nativeAVFoundationPassthrough
                )
            }
            return DolbyAtmosInfo(
                isAtmos: false,
                codec: .none,
                channelCount: channels,
                sampleRate: sampleRate,
                supportsNativeSpatialAudio: currentOutputSupportsSpatialAudio(),
                recommendedStrategy: .nativeAVFoundationPassthrough
            )
        }

        if codecID == AV_CODEC_ID_TRUEHD {
            let isTrueHDAtmos = profile == Int(FF_PROFILE_TRUEHD_ATMOS) || metadataHintsAtmos || channels >= 8
            return DolbyAtmosInfo(
                isAtmos: isTrueHDAtmos,
                codec: isTrueHDAtmos ? .trueHDAtmos : .none,
                channelCount: channels,
                sampleRate: sampleRate,
                supportsNativeSpatialAudio: false,
                // AVFoundation does not natively decode TrueHD Atmos; always route through FFmpeg.
                recommendedStrategy: .ffmpegDownmixOrPCM
            )
        }

        return DolbyAtmosInfo(
            isAtmos: false,
            codec: .none,
            channelCount: channels,
            sampleRate: sampleRate,
            supportsNativeSpatialAudio: false,
            recommendedStrategy: .standardAudio
        )
    }

    /// Configures `AVAudioSession` on iOS/tvOS for `.moviePlayback` mode with
    /// spatial/multichannel route awareness.
    @discardableResult
    public static func configureAudioSessionForAtmos() -> Bool {
        #if os(iOS) || os(tvOS)
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
            if #available(iOS 15.0, tvOS 15.0, *) {
                let maxChannels = session.maximumOutputNumberOfChannels
                if maxChannels > 2 {
                    try? session.setPreferredOutputNumberOfChannels(maxChannels)
                }
            }
            try session.setActive(true)
            return true
        } catch {
            KSLog("[audio] Failed to configure AVAudioSession for Atmos: \(error.localizedDescription)")
            return false
        }
        #else
        return true
        #endif
    }

    /// Checks whether the active audio route appears capable of multichannel/spatial Atmos playback.
    public static func currentOutputSupportsSpatialAudio() -> Bool {
        #if os(iOS) || os(tvOS)
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs
        if #available(iOS 15.0, tvOS 15.0, *) {
            if outputs.contains(where: { $0.isSpatialAudioEnabled }) {
                return true
            }
        }
        return session.maximumOutputNumberOfChannels >= 6
        #else
        return false
        #endif
    }
}
