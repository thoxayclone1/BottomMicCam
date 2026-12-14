import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import VideoToolbox

/// Hardware-accelerated H.264 encoder using Apple VideoToolbox (runs on A12 silicon,
/// zero B-frames for ultra-low latency, Annex-B output with SPS/PPS on every IDR).
final class H264HardwareEncoder {
    private let encodeQueue = DispatchQueue(label: "com.bottommiccam.h264", qos: .userInteractive)
    private var session: VTCompressionSession?

    private var currentWidth: Int32 = 0
    private var currentHeight: Int32 = 0
    private var currentFPS: Int = 30
    private var currentBitrate: Int = 6_000_000
    private var forceNextKeyFrame: Bool = true
    private let startTime = CACurrentMediaTime()

    var onEncodedFrame: ((Data, Bool, UInt32) -> Void)? // (annexBData, isKeyframe, timestampMs)

    deinit {
        invalidateSession()
    }

    func updateParameters(fps: Int, bitrateMbps: Double) {
        let clampedBitrate = Int(max(1.5, min(16.0, bitrateMbps)) * 1_000_000.0)
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.currentFPS = fps
            self.currentBitrate = clampedBitrate
            if let session = self.session {
                self.applyDynamicProperties(to: session)
            }
            self.forceNextKeyFrame = true
        }
    }

    func requestKeyFrame() {
        encodeQueue.async { [weak self] in
            self?.forceNextKeyFrame = true
        }
    }

    func encode(pixelBuffer: CVPixelBuffer, presentationTimeStamp: CMTime) {
        encodeQueue.async { [weak self] in
            guard let self else { return }
            let width = Int32(CVPixelBufferGetWidth(pixelBuffer))
            let height = Int32(CVPixelBufferGetHeight(pixelBuffer))
            guard width > 0, height > 0 else { return }

            if self.session == nil || width != self.currentWidth || height != self.currentHeight {
                self.recreateSessionLocked(width: width, height: height)
            }

            guard let session = self.session else { return }

            var frameProps: CFDictionary?
            if self.forceNextKeyFrame {
                self.forceNextKeyFrame = false
                frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            }

            let duration = CMTime(value: 1, timescale: CMTimeScale(max(1, self.currentFPS)))
            var infoFlags = VTEncodeInfoFlags()
            let status = VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: presentationTimeStamp,
                duration: duration,
                frameProperties: frameProps,
                sourceFrameRefcon: nil,
                infoFlagsOut: &infoFlags
            )

            if status != noErr {
                // Recover cleanly if iOS invalidated hardware encoder (e.g. after backgrounding)
                self.recreateSessionLocked(width: width, height: height)
            }
        }
    }

    func invalidateSession() {
        encodeQueue.sync {
            if let s = session {
                VTCompressionSessionInvalidate(s)
                session = nil
            }
        }
    }

    private func recreateSessionLocked(width: Int32, height: Int32) {
        if let existing = session {
            VTCompressionSessionInvalidate(existing)
            session = nil
        }

        currentWidth = width
        currentHeight = height

        var newSession: VTCompressionSession?
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        // iOS uses hardware H.264 Media Engine automatically when encoderSpecification is nil
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: Self.compressionOutputCallback,
            refcon: refcon,
            compressionSessionOut: &newSession
        )

        guard status == noErr, let s = newSession else {
            return
        }

        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CABAC)
        applyDynamicProperties(to: s)
        VTCompressionSessionPrepareToEncodeFrames(s)

        self.session = s
        self.forceNextKeyFrame = true
    }

    private func applyDynamicProperties(to s: VTCompressionSession) {
        let fpsNum = NSNumber(value: currentFPS)
        let bitrateNum = NSNumber(value: currentBitrate)
        let bytesPerSecLimit = NSNumber(value: Int(Double(currentBitrate) / 8.0 * 1.5))
        let oneSec = NSNumber(value: 1.0)

        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fpsNum)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: fpsNum)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: oneSec)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrateNum)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: [bytesPerSecLimit, oneSec] as CFArray)
    }

    private static let compressionOutputCallback: VTCompressionOutputCallback = {
        outputCallbackRefCon, _, status, infoFlags, sampleBuffer in
        guard status == noErr,
              !infoFlags.contains(.frameDropped),
              let refCon = outputCallbackRefCon,
              let sampleBuffer,
              CMSampleBufferDataIsReady(sampleBuffer) else {
            return
        }

        let encoder = Unmanaged<H264HardwareEncoder>.fromOpaque(refCon).takeUnretainedValue()
        encoder.handleCompressedSample(sampleBuffer)
    }

    private func handleCompressedSample(_ sampleBuffer: CMSampleBuffer) {
        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var isKeyframe = false

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first {
            let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            isKeyframe = !notSync
        }

        var annexB = Data()

        // Prepend SPS + PPS before every IDR keyframe so any decoder/reconnecting client locks immediately
        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var paramSetCount = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &paramSetCount,
                nalUnitHeaderLengthOut: nil
            )

            for index in 0..<paramSetCount {
                var paramPtr: UnsafePointer<UInt8>?
                var paramSize = 0
                let res = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: index,
                    parameterSetPointerOut: &paramPtr,
                    parameterSetSizeOut: &paramSize,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
                if res == noErr, let ptr = paramPtr, paramSize > 0 {
                    annexB.append(contentsOf: startCode)
                    annexB.append(ptr, count: paramSize)
                }
            }
        }

        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let blockStatus = CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )

        guard blockStatus == kCMBlockBufferNoErr, let basePtr = dataPointer, totalLength > 4 else { return }

        var offset = 0
        let avccHeaderLen = 4
        while offset + avccHeaderLen <= totalLength {
            var naluLenBE: UInt32 = 0
            memcpy(&naluLenBE, basePtr.advanced(by: offset), avccHeaderLen)
            let naluLen = Int(CFSwapInt32BigToHost(naluLenBE))
            offset += avccHeaderLen
            guard naluLen > 0, offset + naluLen <= totalLength else { break }

            annexB.append(contentsOf: startCode)
            let rawPtr = UnsafeRawPointer(basePtr.advanced(by: offset)).assumingMemoryBound(to: UInt8.self)
            annexB.append(rawPtr, count: naluLen)
            offset += naluLen
        }

        guard !annexB.isEmpty else { return }
        let tsMs = UInt32((CACurrentMediaTime() - startTime) * 1000.0)
        onEncodedFrame?(annexB, isKeyframe, tsMs)
    }
}
