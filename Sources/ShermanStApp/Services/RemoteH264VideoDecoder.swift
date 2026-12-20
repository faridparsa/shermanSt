import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Hardware-accelerated H.264 decoder (`VTDecompressionSession`) for Sherman St's
/// `0x20` binary `videoFrame` packets prefixed with `"H264"`.
final class RemoteH264VideoDecoder: @unchecked Sendable {
    static let magicBytes: [UInt8] = [0x48, 0x32, 0x36, 0x34] // "H264"

    private let lock = NSLock()
    private var formatDescription: CMVideoFormatDescription?
    private var decompressionSession: VTDecompressionSession?
    private var lastSPS: Data?
    private var lastPPS: Data?
    private var waitingForKeyframe: Bool = true

    deinit {
        reset()
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        if let session = decompressionSession {
            VTDecompressionSessionInvalidate(session)
            decompressionSession = nil
        }
        formatDescription = nil
        lastSPS = nil
        lastPPS = nil
        waitingForKeyframe = true
    }

    static func isH264Packet(_ data: Data) -> Bool {
        data.count >= 9 && data.prefix(4).elementsEqual(magicBytes)
    }

    /// Decodes a single `"H264"` packet synchronously on the caller's thread via hardware VideoToolbox
    /// and returns a ready-to-display `CGImage`.
    func decodeFrame(packet: Data) -> CGImage? {
        guard packet.count >= 9, packet.prefix(4).elementsEqual(Self.magicBytes) else {
            return nil
        }

        let flags = packet[packet.startIndex + 4]
        let isKeyframe = (flags & 0x01) != 0
        let spsLen = (Int(packet[packet.startIndex + 5]) << 8) | Int(packet[packet.startIndex + 6])
        let ppsLen = (Int(packet[packet.startIndex + 7]) << 8) | Int(packet[packet.startIndex + 8])
        let headerLen = 9 + spsLen + ppsLen
        guard packet.count > headerLen else { return nil }

        let spsStart = packet.startIndex + 9
        let ppsStart = spsStart + spsLen
        let avccStart = ppsStart + ppsLen

        let sps = spsLen > 0 ? Data(packet[spsStart..<ppsStart]) : nil
        let pps = ppsLen > 0 ? Data(packet[ppsStart..<avccStart]) : nil
        let avccData = Data(packet[avccStart...])
        guard !avccData.isEmpty else { return nil }

        lock.lock()
        defer { lock.unlock() }

        if isKeyframe, let sps, let pps, !sps.isEmpty, !pps.isEmpty {
            if sps != lastSPS || pps != lastPPS || decompressionSession == nil {
                guard configureSession(sps: sps, pps: pps) else {
                    waitingForKeyframe = true
                    return nil
                }
                lastSPS = sps
                lastPPS = pps
            }
            waitingForKeyframe = false
        } else if waitingForKeyframe || decompressionSession == nil {
            return nil
        }

        guard let session = decompressionSession, let formatDesc = formatDescription else {
            return nil
        }

        var blockBuffer: CMBlockBuffer?
        let avccCount = avccData.count
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avccCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avccCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        status = avccData.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: avccCount
            )
        }
        guard status == kCMBlockBufferNoErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = avccCount
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else { return nil }

        final class DecodedFrameBox: @unchecked Sendable {
            var cgImage: CGImage?
        }
        let box = DecodedFrameBox()

        let decodeStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: nil
        ) { status, _, imageBuffer, _, _ in
            guard status == noErr, let pixelBuffer = imageBuffer else { return }
            var cgImage: CGImage?
            if VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImage) == noErr {
                box.cgImage = cgImage
            }
        }
        if decodeStatus != noErr {
            waitingForKeyframe = true
            return nil
        }
        return box.cgImage
    }

    private func configureSession(sps: Data, pps: Data) -> Bool {
        if let existing = decompressionSession {
            VTDecompressionSessionInvalidate(existing)
            decompressionSession = nil
        }
        formatDescription = nil

        var newFormatDesc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsBuf in
            pps.withUnsafeBytes { ppsBuf in
                guard let spsPtr = spsBuf.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsBuf.bindMemory(to: UInt8.self).baseAddress else {
                    return kCMFormatDescriptionError_InvalidParameter
                }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &newFormatDesc
                )
            }
        }
        guard status == noErr, let newFormatDesc else { return false }

        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA
        ]
        var newSession: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: newFormatDesc,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard createStatus == noErr, let newSession else { return false }
        VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)

        self.formatDescription = newFormatDesc
        self.decompressionSession = newSession
        return true
    }
}
