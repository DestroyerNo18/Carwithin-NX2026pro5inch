import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

enum NiuAlbumVideoTestError: LocalizedError {
    case unreadableVideo
    case noVideoTrack
    case noVideoFrames
    case readerFailed(String)

    var errorDescription: String? {
        switch self {
        case .unreadableVideo:
            return CWL("无法读取这个视频，请在相册中选择可播放的 MP4/MOV 视频。")
        case .noVideoTrack:
            return CWL("这个文件没有视频轨道。")
        case .noVideoFrames:
            return CWL("没有解码出可发送的视频帧。")
        case .readerFailed(let message):
            return CWL("视频解码失败：{1}", [message])
        }
    }
}

/// 相册视频测试源：用 AVAssetReader 按源时间戳实时解码为 BGRA 帧，再喂给 NiuOutput。
/// 只负责解码、旋正方向与节拍；缩放、静止层、BMS 合成、H.264 编码、分片和大帧保护
/// 全部复用 NiuOutput 现有链路，不绕开任何输出参数。
final class NiuAlbumVideoTest: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = UUID()
    private var active = false
    private var reader: AVAssetReader?

    func stop() {
        // 只改状态，不跨线程调用 AVAssetReader.cancelReading()；工作线程在下一次
        // 采样/等待检查到 active=false 后会自行取消 reader 并退出。
        lock.withLock {
            active = false
            generation = UUID()
            reader = nil
        }
    }

    func start(url: URL,
               onFrame: @escaping (CVPixelBuffer) -> Void,
               onLog: @escaping (String) -> Void,
               onFailure: @escaping (String) -> Void) {
        stop()
        let id = UUID()
        lock.withLock {
            generation = id
            active = true
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                try await self.run(id: id, url: url, onFrame: onFrame, onLog: onLog)
            } catch {
                if self.isActive(id) {
                    onFailure(error.localizedDescription)
                }
            }
            self.lock.withLock {
                if self.generation == id {
                    self.active = false
                    self.reader = nil
                }
            }
        }
    }

    private func isActive(_ id: UUID) -> Bool {
        lock.withLock { active && generation == id }
    }

    private func run(id: UUID, url: URL,
                     onFrame: @escaping (CVPixelBuffer) -> Void,
                     onLog: @escaping (String) -> Void) async throws {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0.02 else { throw NiuAlbumVideoTestError.unreadableVideo }
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = tracks.first else { throw NiuAlbumVideoTestError.noVideoTrack }
        let composition = try await AVVideoComposition.videoComposition(withPropertiesOf: asset)
        guard isActive(id) else { return }

        let renderSize = composition.renderSize
        let nominalFrameRate = try await track.load(.nominalFrameRate)
        let fps = nominalFrameRate > 0 ? String(format: "%.0f", nominalFrameRate) : "?"
        onLog(String(format: "小牛相册视频测试：开始解码 %@ · %d×%d · %.1f 秒 · 源约 %@ FPS；按源时间轴循环播放，走 NiuOutput 当前设置",
                     url.lastPathComponent, Int(renderSize.width), Int(renderSize.height), seconds, fps))

        var round = 0
        var totalFrames = 0
        var lastProgressLogAt = -Double.infinity
        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ]

        while isActive(id) {
            round += 1
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: outputSettings)
            output.videoComposition = composition
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw NiuAlbumVideoTestError.readerFailed(CWL("解码输出配置无效")) }
            reader.add(output)

            let installed = lock.withLock { () -> Bool in
                guard active, generation == id else { return false }
                self.reader = reader
                return true
            }
            guard installed else {
                reader.cancelReading()
                return
            }
            guard reader.startReading() else {
                throw NiuAlbumVideoTestError.readerFailed(reader.error?.localizedDescription ?? CWL("无法启动解码"))
            }

            var baseTime: CMTime?
            var clockStart = ProcessInfo.processInfo.systemUptime
            var framesThisRound = 0
            while isActive(id), let sample = output.copyNextSampleBuffer() {
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                let now = ProcessInfo.processInfo.systemUptime
                if baseTime == nil {
                    baseTime = pts
                    clockStart = now
                }
                let offset = baseTime.map { CMTimeGetSeconds(pts - $0) } ?? 0
                let target = clockStart + (offset.isFinite ? max(0, offset) : 0)
                guard wait(until: target, id: id) else {
                    reader.cancelReading()
                    return
                }
                guard let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { continue }
                onFrame(pixelBuffer)
                framesThisRound += 1
                totalFrames += 1
            }

            lock.withLock { if self.reader === reader { self.reader = nil } }
            guard isActive(id) else {
                reader.cancelReading()
                return
            }
            if reader.status == .failed {
                throw NiuAlbumVideoTestError.readerFailed(reader.error?.localizedDescription ?? CWL("未知错误"))
            }
            guard framesThisRound > 0 else { throw NiuAlbumVideoTestError.noVideoFrames }

            let logNow = ProcessInfo.processInfo.systemUptime
            if logNow - lastProgressLogAt >= 10 {
                lastProgressLogAt = logNow
                onLog("小牛相册视频测试：已循环 \(round) 轮，累计喂入 \(totalFrames) 帧")
            }
        }
    }

    /// 跟随视频源 PTS 实时喂帧；分段 sleep 以便停止/退到后台时及时退出。
    private func wait(until target: Double, id: UUID) -> Bool {
        while true {
            guard isActive(id) else { return false }
            let remaining = target - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { return true }
            Thread.sleep(forTimeInterval: min(remaining, 0.02))
        }
    }
}
