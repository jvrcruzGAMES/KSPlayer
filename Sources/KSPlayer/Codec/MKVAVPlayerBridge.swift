//
//  MKVAVPlayerBridge.swift
//  KSPlayer
//
//  Inspects Matroska/MKV containers with FFmpegKit and determines whether
//  streams can be bridged directly to AVSampleBufferDisplayLayer /
//  AVSampleBufferAudioRenderer or should fall back to KSMEPlayer.
//

import AVFoundation
import Foundation
import FFmpegKit
import Libavcodec
import Libavformat
import Libavutil

/// Summary of an inspected container/stream layout produced by ``MKVAVPlayerBridge``.
public struct MKVStreamInspection: Sendable, Equatable {
    /// Recommended playback path for the inspected media.
    public enum PlaybackStrategy: String, Sendable {
        case avPlayerBridge
        case ffmpegMEPlayer
    }

    public let containerFormat: String
    public let duration: TimeInterval
    public let videoCodecIDs: [Int32]
    public let audioCodecIDs: [Int32]
    public let videoCodecNames: [String]
    public let audioCodecNames: [String]
    public let subtitleCodecNames: [String]
    public let isMatroska: Bool
    public let canBridgeToAVFoundation: Bool
    public let recommendedStrategy: PlaybackStrategy

    public init(
        containerFormat: String,
        duration: TimeInterval,
        videoCodecIDs: [Int32],
        audioCodecIDs: [Int32],
        videoCodecNames: [String],
        audioCodecNames: [String],
        subtitleCodecNames: [String],
        isMatroska: Bool,
        canBridgeToAVFoundation: Bool,
        recommendedStrategy: PlaybackStrategy
    ) {
        self.containerFormat = containerFormat
        self.duration = duration
        self.videoCodecIDs = videoCodecIDs
        self.audioCodecNames = audioCodecNames
        self.audioCodecIDs = audioCodecIDs
        self.videoCodecNames = videoCodecNames
        self.subtitleCodecNames = subtitleCodecNames
        self.isMatroska = isMatroska
        self.canBridgeToAVFoundation = canBridgeToAVFoundation
        self.recommendedStrategy = recommendedStrategy
    }
}

/// Errors thrown while inspecting a media container via FFmpegKit.
public enum MKVAVPlayerBridgeError: Error, Sendable {
    case contextAllocationFailed
    case openInputFailed(code: Int32, message: String)
    case findStreamInfoFailed(code: Int32, message: String)
}

/// Complements AVFoundation with FFmpegKit stream inspection for MKV/Matroska
/// containers and provides Annex-B / AVCC / HVCC NAL unit helpers for
/// `AVSampleBuffer` feeding.
public final class MKVAVPlayerBridge: Sendable {
    /// Video codecs natively decodable by AVFoundation / VideoToolbox on Apple platforms.
    public static let avFoundationVideoCodecIDs: Set<Int32> = [
        Int32(AV_CODEC_ID_H264.rawValue),
        Int32(AV_CODEC_ID_HEVC.rawValue),
        Int32(AV_CODEC_ID_MPEG4.rawValue),
        Int32(AV_CODEC_ID_AV1.rawValue),
        Int32(AV_CODEC_ID_VP9.rawValue),
    ]

    /// Audio codecs natively decodable/passthrough-capable via AVFoundation.
    public static let avFoundationAudioCodecIDs: Set<Int32> = [
        Int32(AV_CODEC_ID_AAC.rawValue),
        Int32(AV_CODEC_ID_AC3.rawValue),
        Int32(AV_CODEC_ID_EAC3.rawValue),
        Int32(AV_CODEC_ID_ALAC.rawValue),
        Int32(AV_CODEC_ID_MP3.rawValue),
        Int32(AV_CODEC_ID_FLAC.rawValue),
        Int32(AV_CODEC_ID_OPUS.rawValue),
        Int32(AV_CODEC_ID_PCM_S16LE.rawValue),
        Int32(AV_CODEC_ID_PCM_S24LE.rawValue),
        Int32(AV_CODEC_ID_PCM_F32LE.rawValue),
    ]

    public init() {}

    /// Inspects the container and streams at `url` using FFmpegKit (`avformat_open_input`,
    /// `avformat_find_stream_info`, `avformat_close_input`) and returns a bridge recommendation.
    public func inspect(url: URL, headers: [String: String] = [:]) async throws -> MKVStreamInspection {
        try await Task.detached(priority: .userInitiated) {
            try Self.inspectSynchronously(url: url, headers: headers)
        }.value
    }

    /// Synchronous FFmpegKit inspection helper.
    public static func inspectSynchronously(url: URL, headers: [String: String] = [:]) throws -> MKVStreamInspection {
        avformat_network_init()

        var formatCtx: UnsafeMutablePointer<AVFormatContext>? = avformat_alloc_context()
        guard formatCtx != nil else {
            throw MKVAVPlayerBridgeError.contextAllocationFailed
        }
        defer {
            avformat_close_input(&formatCtx)
        }

        var options: OpaquePointer?
        if !headers.isEmpty {
            let headerString = headers.map { "\($0.key): \($0.value)" }.joined(separator: "\r\n") + "\r\n"
            av_dict_set(&options, "headers", headerString, 0)
        }
        defer {
            av_dict_free(&options)
        }

        let inputPath = url.isFileURL ? url.path : url.absoluteString
        let openResult = avformat_open_input(&formatCtx, inputPath, nil, &options)
        guard openResult == 0, let ctx = formatCtx else {
            throw MKVAVPlayerBridgeError.openInputFailed(code: openResult, message: String(avErrorCode: openResult))
        }

        let infoResult = avformat_find_stream_info(ctx, nil)
        guard infoResult >= 0 else {
            throw MKVAVPlayerBridgeError.findStreamInfoFailed(code: infoResult, message: String(avErrorCode: infoResult))
        }

        let formatName: String
        if let rawName = ctx.pointee.iformat?.pointee.name {
            formatName = String(cString: rawName)
        } else {
            formatName = "unknown"
        }

        let lowerFormat = formatName.lowercased()
        let isMatroska = lowerFormat.contains("matroska") || lowerFormat.contains("webm") || url.pathExtension.lowercased() == "mkv"
        let duration: TimeInterval
        if ctx.pointee.duration > 0 && ctx.pointee.duration != Int64.min {
            duration = TimeInterval(ctx.pointee.duration) / TimeInterval(AV_TIME_BASE)
        } else {
            duration = 0
        }

        var videoCodecIDs: [Int32] = []
        var audioCodecIDs: [Int32] = []
        var videoCodecNames: [String] = []
        var audioCodecNames: [String] = []
        var subtitleCodecNames: [String] = []

        var allVideoCompatible = true
        var allAudioCompatible = true
        var hasDolbyVisionProfile7 = false

        let streamCount = Int(ctx.pointee.nb_streams)
        for index in 0 ..< streamCount {
            guard let stream = ctx.pointee.streams?[index],
                  let codecpar = stream.pointee.codecpar else {
                continue
            }

            let codecID = codecpar.pointee.codec_id
            let codecIDRaw = Int32(codecID.rawValue)
            let codecName = Self.codecDisplayName(for: codecID)

            switch codecpar.pointee.codec_type {
            case AVMEDIA_TYPE_VIDEO:
                // Skip attached cover art pictures.
                if (stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC) != 0 {
                    continue
                }
                videoCodecIDs.append(codecIDRaw)
                videoCodecNames.append(codecName)

                if !Self.isVideoCodecAVFoundationCompatible(codecID) {
                    allVideoCompatible = false
                }
                if let dovi = DolbyVisionPipeline.inspect(stream: stream), dovi.profile == 7 {
                    hasDolbyVisionProfile7 = true
                }

            case AVMEDIA_TYPE_AUDIO:
                audioCodecIDs.append(codecIDRaw)
                audioCodecNames.append(codecName)

                if !Self.isAudioCodecAVFoundationCompatible(codecID) {
                    allAudioCompatible = false
                }

            case AVMEDIA_TYPE_SUBTITLE:
                subtitleCodecNames.append(codecName)

            default:
                break
            }
        }

        let hasPlayableStream = !videoCodecIDs.isEmpty || !audioCodecIDs.isEmpty
        let canBridge = hasPlayableStream && allVideoCompatible && allAudioCompatible && !hasDolbyVisionProfile7
        let strategy: MKVStreamInspection.PlaybackStrategy = canBridge ? .avPlayerBridge : .ffmpegMEPlayer

        return MKVStreamInspection(
            containerFormat: formatName,
            duration: duration,
            videoCodecIDs: videoCodecIDs,
            audioCodecIDs: audioCodecIDs,
            videoCodecNames: videoCodecNames,
            audioCodecNames: audioCodecNames,
            subtitleCodecNames: subtitleCodecNames,
            isMatroska: isMatroska,
            canBridgeToAVFoundation: canBridge,
            recommendedStrategy: strategy
        )
    }

    /// Returns whether the given FFmpeg video codec ID is compatible with AVFoundation hardware decode.
    public static func isVideoCodecAVFoundationCompatible(_ codecID: AVCodecID) -> Bool {
        avFoundationVideoCodecIDs.contains(Int32(codecID.rawValue))
    }

    /// Returns whether the given FFmpeg audio codec ID is natively supported by AVFoundation.
    /// Explicitly excludes TrueHD and DTS families, which require FFmpeg decoding/downmix.
    public static func isAudioCodecAVFoundationCompatible(_ codecID: AVCodecID) -> Bool {
        if codecID == AV_CODEC_ID_TRUEHD || codecID == AV_CODEC_ID_DTS || codecID == AV_CODEC_ID_MLP {
            return false
        }
        return avFoundationAudioCodecIDs.contains(Int32(codecID.rawValue))
    }

    /// Returns a human-readable uppercase codec name for an `AVCodecID`.
    public static func codecDisplayName(for codecID: AVCodecID) -> String {
        switch codecID {
        case AV_CODEC_ID_H264: return "H264"
        case AV_CODEC_ID_HEVC: return "HEVC"
        case AV_CODEC_ID_AV1: return "AV1"
        case AV_CODEC_ID_VP9: return "VP9"
        case AV_CODEC_ID_MPEG4: return "MPEG4"
        case AV_CODEC_ID_AAC: return "AAC"
        case AV_CODEC_ID_AC3: return "AC3"
        case AV_CODEC_ID_EAC3: return "EAC3"
        case AV_CODEC_ID_TRUEHD: return "TRUEHD"
        case AV_CODEC_ID_DTS: return "DTS"
        case AV_CODEC_ID_ALAC: return "ALAC"
        case AV_CODEC_ID_FLAC: return "FLAC"
        case AV_CODEC_ID_OPUS: return "OPUS"
        case AV_CODEC_ID_MP3: return "MP3"
        default:
            if let descriptor = avcodec_descriptor_get(codecID), let rawName = descriptor.pointee.name {
                return String(cString: rawName).uppercased()
            }
            return "UNKNOWN(\(codecID.rawValue))"
        }
    }

    // MARK: - AVSampleBuffer Annex-B / AVCC / HVCC Helpers

    /// Returns `true` when `data` begins with an Annex-B start code (`0x000001` or `0x00000001`).
    public static func isAnnexB(_ data: Data) -> Bool {
        guard data.count >= 3 else { return false }
        return data.withUnsafeBytes { rawBuffer -> Bool in
            guard let bytes = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return false }
            if bytes[0] == 0x00 && bytes[1] == 0x00 && bytes[2] == 0x01 {
                return true
            }
            if data.count >= 4 && bytes[0] == 0x00 && bytes[1] == 0x00 && bytes[2] == 0x00 && bytes[3] == 0x01 {
                return true
            }
            return false
        }
    }

    /// Extracts raw NAL unit payloads (without start codes or length prefixes) from either
    /// Annex-B byte streams or length-prefixed AVCC/HVCC buffers.
    public static func extractNALUnits(from data: Data, lengthFieldSize: Int = 4) -> [Data] {
        guard !data.isEmpty else { return [] }
        if isAnnexB(data) {
            return extractAnnexBNALUnits(from: data)
        }
        return extractLengthPrefixedNALUnits(from: data, lengthFieldSize: lengthFieldSize)
    }

    private static func extractAnnexBNALUnits(from data: Data) -> [Data] {
        var units: [Data] = []
        let bytes = [UInt8](data)
        let count = bytes.count
        var index = 0
        var nalStart: Int?

        while index < count {
            if let startCodeLength = startCodeLength(in: bytes, at: index) {
                if let start = nalStart, start < index {
                    units.append(Data(bytes[start ..< index]))
                }
                index += startCodeLength
                nalStart = index
            } else {
                index += 1
            }
        }

        if let start = nalStart, start < count {
            units.append(Data(bytes[start ..< count]))
        }
        return units
    }

    private static func extractLengthPrefixedNALUnits(from data: Data, lengthFieldSize: Int) -> [Data] {
        guard lengthFieldSize == 1 || lengthFieldSize == 2 || lengthFieldSize == 4 else {
            return []
        }
        var units: [Data] = []
        let bytes = [UInt8](data)
        let count = bytes.count
        var offset = 0

        while offset + lengthFieldSize <= count {
            var nalLength = 0
            for byteIndex in 0 ..< lengthFieldSize {
                nalLength = (nalLength << 8) | Int(bytes[offset + byteIndex])
            }
            offset += lengthFieldSize

            guard nalLength > 0, offset + nalLength <= count else {
                break
            }
            units.append(Data(bytes[offset ..< (offset + nalLength)]))
            offset += nalLength
        }
        return units
    }

    private static func startCodeLength(in bytes: [UInt8], at index: Int) -> Int? {
        let remaining = bytes.count - index
        if remaining >= 4 && bytes[index] == 0x00 && bytes[index + 1] == 0x00 && bytes[index + 2] == 0x00 && bytes[index + 3] == 0x01 {
            return 4
        }
        if remaining >= 3 && bytes[index] == 0x00 && bytes[index + 1] == 0x00 && bytes[index + 2] == 0x01 {
            return 3
        }
        return nil
    }
}
