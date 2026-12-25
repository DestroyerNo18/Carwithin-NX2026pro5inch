import CoreMedia
import CoreVideo
import Foundation
import ReplayKit

enum NiuScreenMirrorError: LocalizedError {
    case unavailable
    case cancelled

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return CWL("当前系统不允许 ReplayKit 屏幕采集（可能正在 AirPlay/录屏，或设备不支持）。")
        case .cancelled:
            return CWL("屏幕采集已取消。")
        }
    }
}

/// 屏幕投送最小实验原型：仅使用 `RPScreenRecorder.startCapture` 采集 CarWithin 自身
/// 前台画面，把像素帧直接喂给 NiuOutput 的共享编码/分片链路。
///
/// 边界（iOS 公开能力）：
/// - 只能采集当前 App 的屏幕；离开 CarWithin 或锁屏会停止，不能镜像桌面或其他 App；
/// - 系统级“屏幕镜像”只发现 AirPlay 接收器，而小牛 5 寸仪表不是 AirPlay 接收端；
/// - 整机/跨 App 采集必须新增 Broadcast Upload Extension + App Group，本版不集成。
final class NiuScreenMirror: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = UUID()
    private var active = false
    private var starting = false

    func start(onFrame: @escaping (CVPixelBuffer) -> Void,
               onLog: @escaping (String) -> Void,
               completion: @escaping (Result<Void, Error>) -> Void) {
        let recorder = RPScreenRecorder.shared()
        guard recorder.isAvailable else {
            completion(.failure(NiuScreenMirrorError.unavailable))
            return
        }
        stopCaptureIfNeeded()
        let id = UUID()
        lock.withLock {
            generation = id
            active = true
            starting = true
        }
        recorder.isMicrophoneEnabled = false
        recorder.isCameraEnabled = false
        recorder.startCapture { [weak self] sampleBuffer, bufferType, _ in
            guard let self, bufferType == .video, self.isActive(id),
                  let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            onFrame(pixelBuffer)
        } completionHandler: { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                let shouldContinue = self.lock.withLock { () -> Bool in
                    self.starting = false
                    return self.active && self.generation == id
                }
                if let error {
                    self.lock.withLock {
                        if self.generation == id {
                            self.active = false
                            self.starting = false
                            self.generation = UUID()
                        }
                    }
                    completion(.failure(error))
                } else if shouldContinue {
                    onLog("小牛屏幕镜像：ReplayKit 已开始采集（仅 CarWithin 前台，YUV/BGRA 像素交给 NiuOutput 缩放编码）")
                    completion(.success(()))
                } else {
                    RPScreenRecorder.shared().stopCapture { _ in }
                    completion(.failure(NiuScreenMirrorError.cancelled))
                }
            }
        }
    }

    func stop(completion: @escaping () -> Void = {}) {
        let shouldStop = lock.withLock { () -> Bool in
            let running = active || starting
            active = false
            starting = false
            generation = UUID()
            return running
        }
        guard shouldStop else {
            completion()
            return
        }
        RPScreenRecorder.shared().stopCapture { _ in
            DispatchQueue.main.async(execute: completion)
        }
    }

    private func stopCaptureIfNeeded() {
        let running = lock.withLock { active || starting }
        guard running else { return }
        lock.withLock {
            active = false
            starting = false
            generation = UUID()
        }
        RPScreenRecorder.shared().stopCapture { _ in }
    }

    private func isActive(_ id: UUID) -> Bool {
        lock.withLock { active && generation == id }
    }
}
