//
//  DolbyVisionP7Handler.swift
//  KSPlayer
//
//  Identifies dual-layer Dolby Vision Profile 7 (BL + EL + RPU) streams,
//  distinguishes MEL vs FEL enhancement layers, rewrites 24-byte `dvcC`
//  decoder configuration records to Profile 8.1, and recommends playback
//  fallbacks for Apple platforms.
//

import Foundation
import FFmpegKit
import Libavformat

/// Playback strategy for Dolby Vision Profile 7 content on Apple platforms.
public enum P7HandlingStrategy: String, Sendable {
    case convertToProfile8_1
    case baseLayerHDR10Fallback
    case ffmpegSoftwareFallback
}

/// Analysis result for a potential dual-layer Dolby Vision Profile 7 stream.
public struct DolbyVisionP7Analysis: Sendable, Equatable {
    public let isProfile7: Bool
    public let hasFEL: Bool
    public let hasMEL: Bool
    public let blSignalCompatibilityId: Int
    public let recommendedStrategy: P7HandlingStrategy

    public init(
        isProfile7: Bool,
        hasFEL: Bool,
        hasMEL: Bool,
        blSignalCompatibilityId: Int,
        recommendedStrategy: P7HandlingStrategy
    ) {
        self.isProfile7 = isProfile7
        self.hasFEL = hasFEL
        self.hasMEL = hasMEL
        self.blSignalCompatibilityId = blSignalCompatibilityId
        self.recommendedStrategy = recommendedStrategy
    }
}

/// Helper utilities for inspecting and converting Dolby Vision Profile 7 streams.
public enum DolbyVisionP7Handler {
    /// Expected size of a standard `AVDOVIDecoderConfigurationRecord` / ISO `dvcC` box payload.
    public static let decoderConfigRecordSize = 24

    /// Analyzes a ``DolbyVisionInfo`` value and optional `AVStream` metadata to
    /// identify Profile 7 dual-layer streams (MEL vs FEL).
    public static func analyze(
        info: DolbyVisionInfo,
        stream: UnsafeMutablePointer<AVStream>? = nil,
        hardwareSupportsDV: Bool = DolbyVisionPipeline.supportsNativeDolbyVisionDisplay()
    ) -> DolbyVisionP7Analysis {
        guard info.profile == 7 else {
            return DolbyVisionP7Analysis(
                isProfile7: false,
                hasFEL: false,
                hasMEL: false,
                blSignalCompatibilityId: info.blSignalCompatibilityId,
                recommendedStrategy: .baseLayerHDR10Fallback
            )
        }

        var metadata = [String: String]()
        if let stream {
            metadata = toDictionary(stream.pointee.metadata)
        }

        let hintText = metadata.values.joined(separator: " ").lowercased()
        let explicitFEL = hintText.contains("fel") || hintText.contains("full enhancement")
        let explicitMEL = hintText.contains("mel") || hintText.contains("minimal enhancement")

        // When an enhancement layer is present without explicit metadata,
        // assume FEL if not tagged MEL so callers avoid silently dropping
        // differential reconstruction data.
        let hasFEL: Bool
        let hasMEL: Bool
        if info.elPresent {
            if explicitMEL && !explicitFEL {
                hasMEL = true
                hasFEL = false
            } else {
                hasFEL = true
                hasMEL = false
            }
        } else {
            hasFEL = false
            hasMEL = explicitMEL
        }

        let prelim = DolbyVisionP7Analysis(
            isProfile7: true,
            hasFEL: hasFEL,
            hasMEL: hasMEL,
            blSignalCompatibilityId: info.blSignalCompatibilityId,
            recommendedStrategy: .baseLayerHDR10Fallback
        )
        let strategy = recommendedStrategy(for: prelim, hardwareSupportsDV: hardwareSupportsDV)

        return DolbyVisionP7Analysis(
            isProfile7: true,
            hasFEL: hasFEL,
            hasMEL: hasMEL,
            blSignalCompatibilityId: info.blSignalCompatibilityId,
            recommendedStrategy: strategy
        )
    }

    /// Rewrites a 24-byte `AVDOVIDecoderConfigurationRecord` / `dvcC` payload
    /// from Profile 7 to Profile 8.1 (HDR10 base-layer compatible).
    ///
    /// Bit layout (ISO/IEC 14496 / Dolby Vision v2.1.2):
    /// - Byte 2: `dv_profile` (7 bits) | `dv_level` MSB (1 bit)
    /// - Byte 3: `dv_level` low (5 bits) | `rpu_present_flag` (1) | `el_present_flag` (1) | `bl_present_flag` (1)
    /// - Byte 4: `dv_bl_signal_compatibility_id` (4 bits) | reserved (4 bits)
    ///
    /// Returns `nil` if `record` is shorter than 24 bytes or is not Profile 7.
    public static func rewriteToProfile8_1ConfigRecord(_ record: Data) -> Data? {
        guard record.count >= decoderConfigRecordSize else {
            return nil
        }

        var bytes = [UInt8](record)
        let currentProfile = (bytes[2] >> 1) & 0x7F
        guard currentProfile == 7 else {
            return nil
        }

        // Preserve dv_level MSB (bit 0 of byte 2) and set dv_profile = 8.
        let levelMSB = bytes[2] & 0x01
        bytes[2] = (UInt8(8) << 1) | levelMSB

        // Clear el_present_flag (bit 1 of byte 3) while keeping rpu_present_flag and bl_present_flag.
        bytes[3] &= ~(1 << 1)

        // Set dv_bl_signal_compatibility_id = 1 (HDR10 compatible) in upper nibble of byte 4.
        bytes[4] = (UInt8(1) << 4) | (bytes[4] & 0x0F)

        return Data(bytes)
    }

    /// Recommends the best playback strategy for an analyzed Profile 7 stream.
    public static func recommendedStrategy(
        for analysis: DolbyVisionP7Analysis,
        hardwareSupportsDV: Bool
    ) -> P7HandlingStrategy {
        guard analysis.isProfile7 else {
            return .baseLayerHDR10Fallback
        }
        if hardwareSupportsDV {
            // MEL converts cleanly to P8.1; FEL can also be stripped to P8.1
            // when base-layer compatibility ID indicates HDR10 (1).
            if analysis.hasMEL || analysis.blSignalCompatibilityId == 6 || analysis.blSignalCompatibilityId == 1 {
                return .convertToProfile8_1
            }
            return .baseLayerHDR10Fallback
        }
        if analysis.blSignalCompatibilityId == 1 || analysis.blSignalCompatibilityId == 6 {
            return .baseLayerHDR10Fallback
        }
        return .ffmpegSoftwareFallback
    }
}
