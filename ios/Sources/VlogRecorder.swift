import AVFoundation
import CoreMedia
import Foundation
import Photos

struct VlogRecordingResult {
    let localURL: URL
    let savedToPhotos: Bool
    let durationSeconds: Double
    let fileSizeMB: Double
    let message: String
}

/// High-bitrate 4K60 / 4K30 / 4K24 Vlog recorder using AVAssetWriter.
/// Combines Video-Only AVCaptureSession frames with BottomMicAudioEngine's
/// host-clock-synchronized Dual-Mono Stereo PCM (48 kHz -> 256 kbps AAC) for 0 ms lip-sync,
/// then automatically saves the finished .mov directly to the iPhone Photos library.
final class VlogRecorder {
    private let writerQueue = DispatchQueue(label: "com.bottommiccam.vlogwriter", qos: .userInitiated)

    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var audioFormatDesc: CMAudioFormatDescription?

    private var isRecordingArmed = false
    private var sessionStarted = false
    private var sessionStartTime: CMTime = .invalid
    private var lastVideoPTS: CMTime = .invalid
    private var nextExpectedAudioPTS: CMTime = .invalid
    private var outputURL: URL?

    private var targetCodec: VlogCodec = .hevc
    private var targetQuality: VlogQualityTier = .high
    private var targetResolution: VideoResolution = .p2160
    private var targetFPS: Int = 30
    private var recordingStartWallTime: TimeInterval = 0

    var onRecordingProgress: ((Double, Double) -> Void)? // (durationSec, fileSizeMB)
    var onRecordingFinished: ((VlogRecordingResult) -> Void)?
    var onRecordingError: ((String) -> Void)?

    private let activeLock = NSLock()
    private var _isActive = false

    var isRecording: Bool {
        activeLock.lock()
        defer { activeLock.unlock() }
        return _isActive
    }

    init() {
        createAudioFormatDescription()
    }

    func startRecording(
        resolution: VideoResolution,
        fps: Int,
        codec: VlogCodec,
        quality: VlogQualityTier
    ) {
        writerQueue.async { [weak self] in
            guard let self else { return }
            guard !self.isRecordingArmed else { return }

            self.targetResolution = resolution
            self.targetFPS = fps
            self.targetCodec = codec
            self.targetQuality = quality

            let fileName = "BottomMicVlog_\(Self.timestampString()).mov"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
            try? FileManager.default.removeItem(at: url)

            self.outputURL = url
            self.assetWriter = nil
            self.videoInput = nil
            self.audioInput = nil
            self.sessionStarted = false
            self.sessionStartTime = .invalid
            self.lastVideoPTS = .invalid
            self.nextExpectedAudioPTS = .invalid
            self.recordingStartWallTime = Date().timeIntervalSince1970
            self.isRecordingArmed = true

            self.activeLock.lock()
            self._isActive = true
            self.activeLock.unlock()
        }
    }

    func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        guard isRecording else { return }
        // Retain sampleBuffer asynchronously on writerQueue
        writerQueue.async { [weak self] in
            guard let self, self.isRecordingArmed else { return }
            guard CMSampleBufferDataIsReady(sampleBuffer),
                  let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard pts.isValid else { return }

            if self.assetWriter == nil {
                let width = CVPixelBufferGetWidth(pixelBuffer)
                let height = CVPixelBufferGetHeight(pixelBuffer)
                guard self.setupAssetWriterLocked(width: width, height: height) else {
                    self.abortLocked(reason: "Không thể khởi tạo bộ ghi video 4K.")
                    return
                }
            }

            guard let writer = self.assetWriter, let vInput = self.videoInput else { return }

            if !self.sessionStarted {
                guard writer.startWriting() else {
                    self.abortLocked(reason: "Lỗi startWriting: \(writer.error?.localizedDescription ?? "unknown")")
                    return
                }
                writer.startSession(atSourceTime: pts)
                self.sessionStartTime = pts
                self.sessionStarted = true
                self.recordingStartWallTime = Date().timeIntervalSince1970
            }

            if writer.status == .writing, vInput.isReadyForMoreMediaData {
                if vInput.append(sampleBuffer) {
                    self.lastVideoPTS = pts
                }
            } else if writer.status == .failed {
                self.abortLocked(reason: "Lỗi ghi video: \(writer.error?.localizedDescription ?? "unknown")")
            }
        }
    }

    func appendAudio(stereoInt16Data: Data, frameCount: Int, hostPTS: CMTime) {
        guard isRecording else { return }
        writerQueue.async { [weak self] in
            guard let self,
                  self.isRecordingArmed,
                  self.sessionStarted,
                  let writer = self.assetWriter,
                  writer.status == .writing,
                  let aInput = self.audioInput,
                  aInput.isReadyForMoreMediaData,
                  let fmtDesc = self.audioFormatDesc,
                  frameCount > 0 else { return }

            // Drop audio predating the first video frame
            if hostPTS < self.sessionStartTime {
                return
            }

            // Sample-accurate contiguous timestamping anchored to Host Clock (resync only if >35ms drift)
            let samplePTS: CMTime
            if !self.nextExpectedAudioPTS.isValid {
                samplePTS = hostPTS
            } else {
                let drift = abs((hostPTS - self.nextExpectedAudioPTS).seconds)
                samplePTS = (drift > 0.035) ? hostPTS : self.nextExpectedAudioPTS
            }

            let duration = CMTime(value: CMTimeValue(frameCount), timescale: CMTimeScale(StreamConstants.audioSampleRate))
            self.nextExpectedAudioPTS = samplePTS + duration

            if let cmSample = Self.makeAudioSampleBuffer(
                data: stereoInt16Data,
                frameCount: frameCount,
                pts: samplePTS,
                formatDescription: fmtDesc
            ) {
                aInput.append(cmSample)
            }
        }
    }

    func pollProgress() {
        guard isRecording else { return }
        writerQueue.async { [weak self] in
            guard let self, self.isRecordingArmed, self.sessionStarted, let url = self.outputURL else { return }
            let dur = max(0, Date().timeIntervalSince1970 - self.recordingStartWallTime)
            let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.doubleValue ?? 0
            let mb = bytes / (1024.0 * 1024.0)
            DispatchQueue.main.async {
                self.onRecordingProgress?(dur, mb)
            }
        }
    }

    func stopRecording() {
        writerQueue.async { [weak self] in
            guard let self, self.isRecordingArmed else { return }
            self.isRecordingArmed = false
            self.activeLock.lock()
            self._isActive = false
            self.activeLock.unlock()

            guard let writer = self.assetWriter, self.sessionStarted, let url = self.outputURL else {
                self.cleanupHandlesLocked()
                DispatchQueue.main.async {
                    self.onRecordingError?("Chưa có khung hình nào được ghi.")
                }
                return
            }

            let duration = max(0.1, (self.lastVideoPTS.isValid && self.sessionStartTime.isValid)
                ? (self.lastVideoPTS - self.sessionStartTime).seconds
                : (Date().timeIntervalSince1970 - self.recordingStartWallTime))

            self.videoInput?.markAsFinished()
            self.audioInput?.markAsFinished()

            writer.finishWriting { [weak self] in
                guard let self else { return }
                let status = writer.status
                let errMsg = writer.error?.localizedDescription
                self.cleanupHandlesLocked()

                guard status == .completed else {
                    DispatchQueue.main.async {
                        self.onRecordingError?("Lỗi lưu file: \(errMsg ?? "không rõ")")
                    }
                    return
                }

                let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.doubleValue ?? 0
                let sizeMB = bytes / (1024.0 * 1024.0)

                self.saveToPhotosLibrary(url: url, duration: duration, sizeMB: sizeMB)
            }
        }
    }

    private func setupAssetWriterLocked(width: Int, height: Int) -> Bool {
        guard let url = outputURL else { return false }
        do {
            let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
            writer.shouldOptimizeForNetworkUse = false

            let bitrate = targetQuality.targetBitrate(
                resolution: targetResolution,
                fps: targetFPS,
                codec: targetCodec
            )

            var compressionProps: [String: Any] = [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: targetFPS,
                AVVideoMaxKeyFrameIntervalKey: targetFPS
            ]
            if targetCodec == .h264 {
                compressionProps[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
            }

            let videoSettings: [String: Any] = [
                AVVideoCodecKey: targetCodec == .hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: compressionProps
            ]

            let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            vInput.expectsMediaDataInRealTime = true
            vInput.transform = .identity

            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: StreamConstants.audioSampleRate,
                AVEncoderBitRateKey: 256_000
            ]

            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aInput.expectsMediaDataInRealTime = true

            guard writer.canAdd(vInput), writer.canAdd(aInput) else { return false }
            writer.add(vInput)
            writer.add(aInput)

            self.assetWriter = writer
            self.videoInput = vInput
            self.audioInput = aInput
            return true
        } catch {
            return false
        }
    }

    private func saveToPhotosLibrary(url: URL, duration: Double, sizeMB: Double) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] authStatus in
            guard let self else { return }
            guard authStatus == .authorized || authStatus == .limited else {
                let res = VlogRecordingResult(
                    localURL: url,
                    savedToPhotos: false,
                    durationSeconds: duration,
                    fileSizeMB: sizeMB,
                    message: "Đã quay xong nhưng chưa có quyền lưu vào Thư viện Ảnh (vào Cài đặt → Ảnh để bật)."
                )
                DispatchQueue.main.async { self.onRecordingFinished?(res) }
                return
            }

            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { success, error in
                let msg: String
                if success {
                    msg = String(format: "Đã lưu vào Thư viện Ảnh (%.0fs • %.1f MB)", duration, sizeMB)
                } else {
                    msg = "Không lưu được vào Ảnh: \(error?.localizedDescription ?? "lỗi không rõ")"
                }
                let res = VlogRecordingResult(
                    localURL: url,
                    savedToPhotos: success,
                    durationSeconds: duration,
                    fileSizeMB: sizeMB,
                    message: msg
                )
                DispatchQueue.main.async { self.onRecordingFinished?(res) }
            }
        }
    }

    private func abortLocked(reason: String) {
        isRecordingArmed = false
        activeLock.lock()
        _isActive = false
        activeLock.unlock()
        assetWriter?.cancelWriting()
        cleanupHandlesLocked()
        DispatchQueue.main.async {
            self.onRecordingError?(reason)
        }
    }

    private func cleanupHandlesLocked() {
        assetWriter = nil
        videoInput = nil
        audioInput = nil
        sessionStarted = false
        sessionStartTime = .invalid
        lastVideoPTS = .invalid
        nextExpectedAudioPTS = .invalid
    }

    private func createAudioFormatDescription() {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: StreamConstants.audioSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var desc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &desc
        )
        self.audioFormatDesc = desc
    }

    private static func makeAudioSampleBuffer(
        data: Data,
        frameCount: Int,
        pts: CMTime,
        formatDescription: CMAudioFormatDescription
    ) -> CMSampleBuffer? {
        let dataLength = data.count
        guard dataLength > 0 else { return nil }

        var blockBuffer: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: dataLength,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: dataLength,
            flags: CMBlockBufferFlags(kCMBlockBufferAssureMemoryNowFlag),
            blockBufferOut: &blockBuffer
        )
        guard status == kCMBlockBufferNoErr, let block = blockBuffer else { return nil }

        let copyStatus = data.withUnsafeBytes { rawBuf -> OSStatus in
            guard let base = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: dataLength
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        let createStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDescription,
            sampleCount: CMItemCount(frameCount),
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard createStatus == noErr else { return nil }
        return sampleBuffer
    }

    private static func timestampString() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f.string(from: Date())
    }

    static func freeStorageGB() -> Double {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        if let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let bytes = vals.volumeAvailableCapacityForImportantUsage {
            return Double(bytes) / 1_000_000_000.0
        }
        return 0
    }
}
