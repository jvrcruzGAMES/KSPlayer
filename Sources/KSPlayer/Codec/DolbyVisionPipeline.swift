//
//  DolbyVisionPipeline.swift
//  KSPlayer
//
//  Detects Dolby Vision configuration records via FFmpegKit side data,
//  evaluates native Apple hardware display support, and builds
//  CMVideoFormatDescription extensions for compatible P5/P8 streams.
//

import AVFoundation
import CoreMedia
import Foundation
import FFmpegKit
import Libavcodec
import Libavformat
#if os(macOS)
import AppKit
#endif

/// Parsed summary of a Dolby Vision decoder configuration record (`dvcC`/`dvvC`).
public struct DolbyVisionInfo: Sendable, Equatable {
    public let profile: Int
    public let level: Int
    public let rpuPresent: Bool
    public let elPresent: Bool
    public let blPresent: Bool
    public let blSignalCompatibilityId: Int
    public let isAppleHardwareCompatible: Bool
    public let recommendedFourCC: String?

    public init(
        profile: Int,
        level: Int,
        rpuPresent: Bool,
        elPresent: Bool,
        blPresent: Bool,
        blSignalCompatibilityId: Int,
        isAppleHardwareCompatible: Bool,
        recommendedFourCC: String?
    ) {
        self.profile = profile
        self.level = level
        self.rpuPresent = rpuPresent
        self.elPresent = elPresent
        self.blPresent = blPresent
        self.blSignalCompatibilityId = blSignalCompatibilityId
        self.isAppleHardwareCompatible = isAppleHardwareCompatible
        self.recommendedFourCC = recommendedFourCC
    }
}

/// Dolby Vision detection, capability checking, and playback routing helpers.
public enum DolbyVisionPipeline {
    /// Recommended playback strategy for a detected Dolby Vision stream.
    public enum Strategy: String, Sendable {
        case nativeHardwarePassthrough
        case profile8_1Compatibility
        case ffmpegToneMappingFallback
    }

    /// Inspects a video `AVStream` for `AV_PKT_DATA_DOVI_CONF` side data using FFmpegKit.
    public static func inspect(stream: UnsafeMutablePointer<AVStream>) -> DolbyVisionInfo? {
        guard let codecpar = stream.pointee.codecpar else {
            return nil
        }
        return inspect(codecParameters: codecpar)
    }

    /// Inspects `AVCodecParameters` coded side data for a `DOVIDecoderConfigurationRecord`.
    public static func inspect(codecParameters: UnsafePointer<AVCodecParameters>) -> DolbyVisionInfo? {
        let count = Int(codecParameters.pointee.nb_coded_side_data)
        guard count > 0, let sideDataArray = codecParameters.pointee.coded_side_data else {
            return nil
        }

        for index in 0 ..< count {
            let sideData = sideDataArray[index]
            if sideData.type == AV_PKT_DATA_DOVI_CONF,
               let data = sideData.data,
               sideData.size >= MemoryLayout<DOVIDecoderConfigurationRecord>.size {
                let record = data.withMemoryRebound(to: DOVIDecoderConfigurationRecord.self, capacity: 1) {
                    $0.pointee
                }
                return makeInfo(from: record)
            }
        }
        return nil
    }

    /// Converts KSPlayer's `DOVIDecoderConfigurationRecord` into a `Sendable` ``DolbyVisionInfo``.
    public static func makeInfo(from record: DOVIDecoderConfigurationRecord) -> DolbyVisionInfo {
        let profile = Int(record.dv_profile)
        let level = Int(record.dv_level)
        let rpuPresent = record.rpu_present_flag != 0
        let elPresent = record.el_present_flag != 0
        let blPresent = record.bl_present_flag != 0
        let blCompatId = Int(record.dv_bl_signal_compatibility_id)

        // Apple VideoToolbox natively decodes single-layer Profile 5 (`dvh1`) and
        // Profile 8.1/8.2/8.4 (`hvc1` or `dvh1` with compatibility layer).
        let isAppleCompatible: Bool
        let fourCC: String?
        switch profile {
        case 5:
            isAppleCompatible = true
            fourCC = "dvh1"
        case 8:
            isAppleCompatible = blCompatId == 1 || blCompatId == 2 || blCompatId == 4
            fourCC = "hvc1"
        case 9:
            isAppleCompatible = blCompatId == 1 || blCompatId == 2
            fourCC = "avc1"
        case 7:
            // Dual-layer Profile 7 requires conversion to P8.1 or HDR10 BL fallback.
            isAppleCompatible = false
            fourCC = "hvc1"
        default:
            isAppleCompatible = false
            fourCC = nil
        }

        return DolbyVisionInfo(
            profile: profile,
            level: level,
            rpuPresent: rpuPresent,
            elPresent: elPresent,
            blPresent: blPresent,
            blSignalCompatibilityId: blCompatId,
            isAppleHardwareCompatible: isAppleCompatible,
            recommendedFourCC: fourCC
        )
    }

    /// Checks whether the current display and platform support native Dolby Vision / EDR playback.
    public static func supportsNativeDolbyVisionDisplay() -> Bool {
        #if os(iOS) || os(tvOS)
        return AVPlayer.availableHDRModes.contains(.dolbyVision)
        #elseif os(macOS)
        guard let screen = NSScreen.main else { return false }
        return screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.0
        #else
        return false
        #endif
    }

    /// Builds a `CMVideoFormatDescription` extension dictionary containing the
    /// `dvcC` (P5/P8) or `dvvC` (P8.4/P9/high profiles) sample description atom
    /// for Apple hardware-compatible Dolby Vision streams.
    public static func makeFormatDescriptionExtension(from info: DolbyVisionInfo) -> CFDictionary? {
        guard info.isAppleHardwareCompatible else {
            return nil
        }

        let recordData = makeDecoderConfigurationRecord(from: info)
        let atomKey = info.profile <= 7 ? "dvcC" : "dvvC"
        let atoms: [String: Data] = [atomKey: recordData]

        let extensionDict: NSMutableDictionary = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String: atoms,
            "EnableHardwareAcceleratedVideoDecoder": true,
        ]
        if info.profile == 5 || info.blSignalCompatibilityId == 1 {
            extensionDict[kCVImageBufferColorPrimariesKey as String] = kCVImageBufferColorPrimaries_ITU_R_2020
            extensionDict[kCVImageBufferTransferFunctionKey as String] = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
            extensionDict[kCVImageBufferYCbCrMatrixKey as String] = kCVImageBufferYCbCrMatrix_ITU_R_2020
        } else if info.blSignalCompatibilityId == 4 {
            extensionDict[kCVImageBufferColorPrimariesKey as String] = kCVImageBufferColorPrimaries_ITU_R_2020
            extensionDict[kCVImageBufferTransferFunctionKey as String] = kCVImageBufferTransferFunction_ITU_R_2100_HLG
            extensionDict[kCVImageBufferYCbCrMatrixKey as String] = kCVImageBufferYCbCrMatrix_ITU_R_2020
        }
        return extensionDict
    }

    /// Selects the optimal playback strategy for the given Dolby Vision metadata.
    public static func recommendedStrategy(for info: DolbyVisionInfo) -> Strategy {
        let displaySupportsDV = supportsNativeDolbyVisionDisplay()
        if displaySupportsDV && info.profile == 5 {
            return .nativeHardwarePassthrough
        }
        if displaySupportsDV && info.profile == 8 {
            return info.blSignalCompatibilityId == 1 ? .profile8_1Compatibility : .nativeHardwarePassthrough
        }
        if info.profile == 7 && displaySupportsDV {
            return .profile8_1Compatibility
        }
        return .ffmpegToneMappingFallback
    }

    /// Encodes a 24-byte ISO/IEC 14496 `DOVIDecoderConfigurationRecord` (`dvcC`/`dvvC`) payload.
    public static func makeDecoderConfigurationRecord(from info: DolbyVisionInfo) -> Data {
        var bytes = [UInt8](repeating: 0, count: 24)
        bytes[0] = 1 // dv_version_major
        bytes[1] = 0 // dv_version_minor
        let clampedProfile = UInt8(max(0, min(127, info.profile)))
        let clampedLevel = UInt8(max(0, min(63, info.level)))
        bytes[2] = (clampedProfile << 1) | ((clampedLevel >> 5) & 0x01)
        bytes[3] = ((clampedLevel & 0x1F) << 3)
            | ((info.rpuPresent ? 1 : 0) << 2)
            | ((info.elPresent ? 1 : 0) << 1)
            | (info.blPresent ? 1 : 0)
        let clampedCompatId = UInt8(max(0, min(15, info.blSignalCompatibilityId)))
        bytes[4] = clampedCompatId << 4
        return Data(bytes)
    }
}
