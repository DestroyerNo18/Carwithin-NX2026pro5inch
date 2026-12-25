import CoreImage
import Foundation
import VideoToolbox

/// 小牛 NX 风速 Pro 5 寸 WiFi 仪表。
///
/// 仪表开热点，手机连接后作为 TCP 客户端连到 `192.168.1.1:11119`：
/// - 控制：`05 09` 握手、`05 07` 开始、`05 08` 结束（仪表回 `06 xx`）
/// - 视频：`5A A5` + u16BE 长度 + 13 字节头（`03 05` + 6B 保留 + u24BE 整帧长度
///   + u16BE 倒计数分片号）+ H.264 Annex-B + 2B 校验 + `0x96`
/// - 每片数据 ≤ 4096 字节；校验实测可固定填 `00 00`
///
/// 编码要求：H.264 High、无 B 帧、无 AUD、IDR 约 1 秒并重复 SPS/PPS。
/// VideoToolbox 的 AutoLevel 会选 High@3.0，这里在发送前把 SPS 的 level_idc
/// 改写为 2.2，与官方码流一致；实际单参考帧、≤ 1.2 Mbps 都在 Level 2.2 限制内。
///
/// 实车反馈长时间/拖动地图后出现马赛克，官方码流只按需发送（平均约 4 FPS，
/// 动画时约 13 FPS）。这里做了三件事：
/// 1. 静止画面去重，不再按固定帧率重复编码/发送同一张图（每 5 秒补一个关键帧）；
/// 2. 解码队列积压时整条解码链复位并等待 IDR，避免丢帧后参考帧错位造成的花屏；
/// 3. 帧率、分辨率、码率可在输出设置里调整，默认对齐官方：800×480、13 FPS、约 0.8 Mbps。
final class NiuOutput: @unchecked Sendable {
    /// 解码队列上限；超过后丢弃到下一个关键帧并重连解码器，保证不破坏参考链。
    static let maximumQueuedFrames = 10
    /// 静止画面最多重复发送的间隔（秒）。1 秒一个 IDR，避免长期只有 P 帧导致
    /// 仪表解码器参考漂移；比 5 秒更积极，代价是静态时约 20–40 KB/s。
    static let staticKeepAlive = 1.0
    /// 主动延迟缓冲上限（帧）。2 秒 × 60 FPS 再加余量。
    static let maximumDelayedFrames = 150

    private let queue = DispatchQueue(label: "CarWithin.niu", qos: .userInitiated)
    private let overlayLock = NSLock()
    private var storedBMSOverlay: CGImage?
    private var storedBMSConfiguration = ANTBMSCardConfiguration()
    private var session: Session?

    deinit { stop() }

    func start(localAddress: String, targetAddress: String,
               waitingMessage: String = "仪表已连接，等待 CarPlay 画面…",
               onState: @escaping (String) -> Void,
               onLog: @escaping (String) -> Void, requestKeyframe: @escaping () -> Void) {
        stop()
        let next = Session(queue: queue, localAddress: localAddress, targetAddress: targetAddress,
                           settings: NiuVideoSettings.load(), waitingMessage: waitingMessage,
                           onState: onState, onLog: onLog,
                           requestKeyframe: requestKeyframe)
        session = next
        let overlay = overlayLock.withLock { (storedBMSOverlay, storedBMSConfiguration) }
        next.setBMSOverlay(overlay.0, configuration: overlay.1)
        next.start()
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { return }
        session?.append(data, keyframe: keyframe)
    }

    /// 视频投送测试 / 手机屏幕镜像：直接喂入已解码的像素帧，复用同一套缩放、BMS/图案合成、
    /// H.264 编码、分片发送、看门狗与大帧动态压缩参数；不做二次解码。
    func appendRawFrame(_ image: CVPixelBuffer) {
        session?.appendRawFrame(image)
    }

    /// 把 BMS 悬浮窗合成进真正发给仪表的画面；手机预览层的悬浮窗不会进入编码流。
    func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
        overlayLock.withLock {
            storedBMSOverlay = image
            storedBMSConfiguration = configuration
        }
        session?.setBMSOverlay(image, configuration: configuration)
    }

    /// 内部刷新：暂停发送一瞬间、请求 CarPlay 关键帧并重建编解码器，不重连 NIU TCP。
    /// 对应“开相机再回来 / 锁屏再解锁”后画面恢复的现象。
    func requestRefresh() {
        session?.requestSoftRefresh()
    }

    /// 深度刷新：额外重连 NIU TCP，让仪表解码器彻底复位。
    func requestDeepRefresh() {
        session?.requestDeepRefresh()
    }

    func stop() {
        guard let previous = session else { return }
        session = nil
        previous.cancel()
        queue.async { previous.close() }
    }

    private final class Session: @unchecked Sendable {
        let queue: DispatchQueue
        let localAddress: String
        let targetAddress: String
        let settings: NiuVideoSettings
        let waitingMessage: String
        let onState: (String) -> Void
        let onLog: (String) -> Void
        let requestKeyframe: () -> Void

        private let lock = NSLock()
        private var cancelled = false
        private var acceptingFrames = true
        private var queued = 0
        /// 输入积压后暂停接收非关键帧，直到下一个 IDR。
        private var resyncPending = false
        private var lastKeyframeRequest = -Double.infinity
        private var keyframeRequests = 0
        private var bigFrameGuardEvents = 0
        private var refreshing = false
        private var pausedUntil = 0.0
        private var lastAutoRefresh = ProcessInfo.processInfo.systemUptime
        private var motionActive = false
        private var lastMotionAt = 0.0
        private var lastMotionRefreshAt = -Double.infinity
        private var previousSample: [UInt8]?
        /// 最近一次喂入原始像素帧的时间；仅相册视频/屏幕镜像的静止采样重置使用。
        private var lastDecodedAt = -Double.infinity
        private var bmsOverlay: CIImage?
        private var bmsConfiguration = ANTBMSCardConfiguration()
        private var delayGeneration = 0
        private var delayPending = 0
        private var lastActivityAt = ProcessInfo.processInfo.systemUptime
        private var lastSourceAt = ProcessInfo.processInfo.systemUptime
        private var lastSuccessfulWriteAt = 0.0
        private var backlogSince: Double?
        private var lastStaticFlashAt = -Double.infinity
        private var pendingStaticFlash = false
        private var pendingStaticRestore = false
        private var animationWasActive = false
        private var cachedAnimationPhase = -1
        private var cachedAnimationFrame: CVPixelBuffer?
        private lazy var animationCompositor = CIContext(options: [.cacheIntermediates: false])
        /// 弹跳桌宠（仅「弹跳桌宠（自定义）」风格加载；每会话从本机存储读一次配置，帧按需懒加载）。
        private var desktopPetEngine: NiuDesktopPetEngine?

        private var socket: TailingSocket?
        private var socketGeneration = 0
        private var closedGeneration = -1

        private var decoder: TailingH264Decoder?
        private var encoder: H264Encoder?
        private var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
        private var latest: CVPixelBuffer?
        private var pendingRawFrame: CVPixelBuffer?
        private var rawFrameScheduled = false
        private var decoded: CVPixelBuffer?
        private var decodeError: Error?
        private var encoded: Result<H264EncodedFrame, Error>?
        /// 大帧保护：当前编码器使用的临时码率与最近一次超标/恢复时间。
        private var activeEncoderBitrate = 0
        private var lastBigFrameAt = -Double.infinity
        private var lastBigFrameLogAt = -Double.infinity
        private var lastBitrateRaiseAt = -Double.infinity

        private var lastKeyframe = -Double.infinity
        private var lastCodecFailure = -Double.infinity
        private var lastReport = -Double.infinity
        private var lastSentHash: UInt64?
        private var lastSentAt = -Double.infinity
        private var lastSentWasKeyframe = false
        private var lastFrameSizeWarning = -Double.infinity
        private var maxFrameBytes = 0
        private var framesSent = 0
        private var skippedStatic = 0
        private var bytesSent = 0
        private var status = ""
        private lazy var compositor = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])

        init(queue: DispatchQueue, localAddress: String, targetAddress: String,
             settings: NiuVideoSettings, waitingMessage: String,
             onState: @escaping (String) -> Void,
             onLog: @escaping (String) -> Void, requestKeyframe: @escaping () -> Void) {
            self.queue = queue
            self.localAddress = localAddress
            self.targetAddress = targetAddress
            self.settings = settings
            self.waitingMessage = waitingMessage
            self.onState = onState
            self.onLog = onLog
            self.requestKeyframe = requestKeyframe
            if settings.staticFlashStyle == .sticker {
                let engine = NiuDesktopPetEngine(flock: NiuDesktopPetStore.load(),
                                                 width: settings.resolution.width,
                                                 height: settings.resolution.height)
                self.desktopPetEngine = engine.hasPets ? engine : nil
            } else {
                self.desktopPetEngine = nil
            }
        }

        func start() {
            report("正在连接小牛仪表…")
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                var lastProblem: String?
                while active {
                    // Wi-Fi 可能在启动过程中切换/重新拿地址，每次重试都取当前 en0 地址。
                    guard let local = currentLocalAddress() else {
                        let message = "请先加入仪表 Wi-Fi（未获得 IPv4 地址）"
                        report(message)
                        if lastProblem != message { onLog("小牛投屏：\(message)"); lastProblem = message }
                        if active { Thread.sleep(forTimeInterval: 1.5) }
                        continue
                    }
                    guard sameSubnet(local, targetAddress) else {
                        let message = "当前 Wi-Fi（\(local)）不是仪表热点，请连接 NIU Link+"
                        report(message)
                        if lastProblem != message { onLog("小牛投屏：\(message)；仪表 \(targetAddress):\(NiuProtocol.port)"); lastProblem = message }
                        if active { Thread.sleep(forTimeInterval: 2) }
                        continue
                    }
                    do {
                        let socket = try TailingSocket.create()
                        try socket.connect(localIP: local, remoteIP: targetAddress,
                                           port: NiuProtocol.port, timeout: 4)
                        try socket.write(NiuProtocol.handshake)
                        Thread.sleep(forTimeInterval: 0.35)
                        try socket.write(NiuProtocol.start)
                        let generation = install(socket)
                        guard active else {
                            discardSocket()
                            break
                        }
                        lastProblem = nil
                        lock.withLock {
                            refreshing = false
                            lastSourceAt = ProcessInfo.processInfo.systemUptime
                            lastSuccessfulWriteAt = ProcessInfo.processInfo.systemUptime
                            backlogSince = nil
                        }
                        onLog("小牛投屏：已连接 \(local) → \(targetAddress):\(NiuProtocol.port)")
                        if settings.activeDelay, settings.delaySeconds > 0 {
                            onLog("小牛投屏：主动延迟 \(String(format: "%.1f", settings.delaySeconds)) 秒，输出 \(settings.frameRate.rawValue) FPS")
                        }
                        // 新连接的第一帧必须是 IDR，仪表才能独立开始解码。
                        queue.sync { [self] in
                            encoder?.invalidate()
                            encoder = nil
                            lastKeyframe = -.infinity
                            lastSentHash = nil
                            lastSentAt = -.infinity
                            lastSentWasKeyframe = false
                        }
                        startReader(socket, generation: generation)
                        report(waitingMessage)
                        try pump(socket, generation: generation)
                        break
                    } catch {
                        let isRefreshing = lock.withLock { refreshing }
                        if active, !isRefreshing {
                            let message = error.localizedDescription
                            if lastProblem != message {
                                onLog("小牛投屏连接失败：\(message)")
                                lastProblem = message
                            }
                            report("小牛投屏连接失败：\(message)")
                        }
                    }
                    discardSocket()
                    if active { Thread.sleep(forTimeInterval: 1.5) }
                }
            }
        }

        /// 优先使用当前 Wi-Fi 地址；只有配置过的地址仍可用时才回退到它。
        private func currentLocalAddress() -> String? {
            if let live = ReceiverConfiguration.wifiIPv4Address(), ReceiverConfiguration.isBindable(live) {
                return live
            }
            return ReceiverConfiguration.isBindable(localAddress) ? localAddress : nil
        }

        /// 192.168.x 网段不同就一定是连错 Wi-Fi；其他地址（自定义路由）交给 TCP 自己判断。
        private func sameSubnet(_ local: String, _ target: String) -> Bool {
            let localParts = local.split(separator: ".")
            let targetParts = target.split(separator: ".")
            guard local.hasPrefix("192.168."), target.hasPrefix("192.168."),
                  localParts.count == 4, targetParts.count == 4 else { return true }
            return localParts[0] == targetParts[0] && localParts[1] == targetParts[1] && localParts[2] == targetParts[2]
        }

        private var active: Bool { lock.withLock { !cancelled } }

        private func install(_ socket: TailingSocket) -> Int {
            lock.withLock {
                self.socket = socket
                socketGeneration &+= 1
                closedGeneration = -1
                return socketGeneration
            }
        }

        private func markClosed(_ generation: Int) {
            lock.withLock { if generation == socketGeneration { closedGeneration = generation } }
        }

        private func isClosed(_ generation: Int) -> Bool {
            lock.withLock { closedGeneration == generation }
        }

        private func discardSocket() {
            let current: TailingSocket? = lock.withLock {
                let value = socket
                socket = nil
                return value
            }
            current?.close()
        }

        private func takeSocket() -> TailingSocket? {
            lock.withLock {
                let value = socket
                socket = nil
                return value
            }
        }

        private func startReader(_ socket: TailingSocket, generation: Int) {
            DispatchQueue.global(qos: .utility).async { [self] in
                do {
                    while active {
                        // 20 秒没有收到仪表任何回包（06 心跳/应答）就认为链路已死，触发重连。
                        let watchdog = settings.autoReconnectOnStall
                        let header = try socket.readExactly(4, timeout: watchdog ? 20 : nil,
                                                            waitForFirstByte: !watchdog)
                        guard header[0] == 0x5A, header[1] == 0xA5 else {
                            throw TailingError.protocolFailure(CWL("小牛回包帧头错误"))
                        }
                        let length = Int(header[2]) << 8 | Int(header[3])
                        guard length <= 4096 else {
                            throw TailingError.protocolFailure(CWL("小牛回包长度异常"))
                        }
                        if length > 0 { _ = try socket.readExactly(length, timeout: 5) }
                    }
                } catch {
                    let wasActive = active
                    let refreshing = lock.withLock { self.refreshing }
                    if wasActive, !refreshing {
                        onLog("小牛投屏：仪表回包超时/断开，准备重连")
                    }
                }
                markClosed(generation)
            }
        }

        private func pump(_ socket: TailingSocket, generation: Int) throws {
            var next = ProcessInfo.processInfo.systemUptime
            let interval = 1.0 / Double(settings.frameRate.rawValue)
            while active {
                if isClosed(generation) { throw TailingError.closed }
                let now = ProcessInfo.processInfo.systemUptime
                let pausedUntil = lock.withLock { self.pausedUntil }
                if now < pausedUntil {
                    Thread.sleep(forTimeInterval: min(pausedUntil - now, 0.02))
                    continue
                }
                if settings.autoReconnectOnStall {
                    let (lastSource, lastWrite) = lock.withLock { (lastSourceAt, lastSuccessfulWriteAt) }
                    let maxGap = settings.activeDelay ? settings.delaySeconds + 4 : 4
                    if now - lastSource < 2, lastWrite > 0, now - lastWrite > maxGap {
                        onLog("小牛投屏：\(Int(now - lastWrite)) 秒没有发送成功，自动重连")
                        report("Wi-Fi 链路卡顿，正在重连仪表…")
                        throw TailingError.timeout(CWL("发送停滞"))
                    }
                    if let pending = try? socket.pendingOutputBytes(), pending > 96 * 1024 {
                        if backlogSince == nil { backlogSince = now }
                        if let since = backlogSince, now - since > 3 {
                            onLog("小牛投屏：TCP 发送积压 \(pending / 1024) KB，可能 Wi-Fi 弱，自动重连")
                            report("Wi-Fi 链路积压，正在重连仪表…")
                            throw TailingError.timeout(CWL("网络积压"))
                        }
                    } else {
                        backlogSince = nil
                    }
                }
                // 主动延迟模式下不走定时/大变化刷新：刷新会清空延迟队列，
                // 每 3 秒一次会造成周期性卡顿。需要时用手动刷新。
                let staticAnimation = isStaticAnimationActive(at: now)
                if staticAnimation != animationWasActive {
                    animationWasActive = staticAnimation
                    queue.sync { [self] in
                        cachedAnimationPhase = -1
                        cachedAnimationFrame = nil
                        if staticAnimation { desktopPetEngine?.reset(at: now) }
                    }
                    onLog(staticAnimation
                        ? "小牛投屏：静止动态层已开启（\(settings.staticFlashStyle.title)），用连续小变化刷新仪表"
                        : "小牛投屏：静止动态层已关闭")
                }
                if !settings.activeDelay, !settings.staticFlashStyle.isAnimation, settings.autoRefresh != .off,
                   now - lastAutoRefresh >= Double(settings.autoRefresh.rawValue) {
                    lastAutoRefresh = now
                    requestSoftRefresh(pause: settings.autoRefresh.pause, resetSource: false, quiet: true)
                    continue
                }
                if !settings.activeDelay, settings.refreshAfterMotion {
                    let (active, lastAt) = lock.withLock { (motionActive, lastMotionAt) }
                    if active, now - lastAt >= 0.3, now - lastMotionRefreshAt >= 0.8 {
                        lock.withLock { motionActive = false }
                        lastMotionRefreshAt = now
                        requestSoftRefresh(pause: 0.15, resetSource: false, quiet: true)
                        continue
                    }
                }
                if !settings.activeDelay, !settings.staticFlashStyle.isAnimation, settings.staticFlash != .off {
                    let interval = Double(settings.staticFlash.rawValue)
                    let lastActivity = lock.withLock { lastActivityAt }
                    let flashing = lock.withLock { pendingStaticFlash || pendingStaticRestore }
                    if !flashing, now - lastActivity >= interval, now - lastStaticFlashAt >= interval {
                        lastStaticFlashAt = now
                        lock.withLock { pendingStaticFlash = true }
                    }
                }
                if now < next {
                    Thread.sleep(forTimeInterval: min(next - now, 0.02))
                    continue
                }
                next += interval
                if next < now { next = now }
                guard queue.sync(execute: { latest != nil }) else {
                    Thread.sleep(forTimeInterval: 0.02)
                    continue
                }
                let frame = queue.sync { () -> H264EncodedFrame? in
                    autoreleasepool { encode(at: now) }
                }
                if let frame {
                    let packets = NiuProtocol.packets(for: frame.data, level: spsLevel)
                    if !packets.isEmpty {
                        if settings.fragmentedWrite {
                            // 逐片 write：部分仪表固件对整帧大突发会丢尾部，表现为彩色噪点/半帧花屏。
                            // 自适应模式按帧体积决定间隔：大帧慢发、小帧快发。
                            let delay = fragmentDelaySeconds(for: frame.data.count)
                            for packet in packets {
                                try socket.write(packet, timeout: 2)
                                lock.withLock { lastSuccessfulWriteAt = ProcessInfo.processInfo.systemUptime }
                                bytesSent += packet.count
                                if delay > 0 {
                                    Thread.sleep(forTimeInterval: delay)
                                }
                            }
                        } else {
                            var buffer = Data()
                            for packet in packets { buffer.append(packet) }
                            try socket.write(buffer, timeout: 2)
                            lock.withLock { lastSuccessfulWriteAt = ProcessInfo.processInfo.systemUptime }
                            bytesSent += buffer.count
                        }
                        framesSent += 1
                        maxFrameBytes = max(maxFrameBytes, frame.data.count)
                        if frame.data.count > 32 * 1024, now - lastFrameSizeWarning >= 10 {
                            lastFrameSizeWarning = now
                            onLog("小牛 H.264：单帧 \(frame.data.count / 1024) KB，超过 32 KB 建议上限，可能触发仪表缓冲")
                        }
                    }
                }
                if now - lastReport >= 5 {
                    lastReport = now
                    let resolution = settings.resolution
                    report("正在投屏 · \(resolution.title) · H.264 · \(settings.frameRate.rawValue) FPS")
                    let (skipped, requests, guards) = lock.withLock { (skippedStatic, keyframeRequests, bigFrameGuardEvents) }
                    let kbps = framesSent > 0 ? (bytesSent * 8 / 1000) / max(1, Int(now - startTime)) : 0
                    onLog("小牛 H.264：已发送 \(framesSent) 帧、跳过 \(skipped) 张静止画面，平均 \(bytesSent / max(framesSent, 1)) 字节/帧，最大 \(maxFrameBytes / 1024) KB，约 \(kbps) kbps，关键帧请求 \(requests) 次，大帧保护 \(guards) 次")
                }
            }
        }

        private var startTime = ProcessInfo.processInfo.systemUptime

        /// 800×480 在 Level 2.2 下最高约 27 FPS；更高帧率必须声明 Level 3.0，否则
        /// SPS 与实际 MB/s 不符，部分仪表解码器会直接花屏或拒解。
        private var spsLevel: UInt8 {
            let width = settings.resolution.width, height = settings.resolution.height
            let macroblocks = ((width + 15) / 16) * ((height + 15) / 16)
            let maxFPSForLevel22 = macroblocks > 0 ? 40_500 / macroblocks : 0
            return settings.frameRate.rawValue <= maxFPSForLevel22 ? 22 : 30
        }

        /// 外部像素帧（相册视频 / ReplayKit 屏幕采集）：只保留最新一帧，合并突发输入，
        /// 之后由 pump 按输出帧率编码发送，走与 CarPlay 源相同的 NiuOutput 链路。
        func appendRawFrame(_ image: CVPixelBuffer) {
            let now = ProcessInfo.processInfo.systemUptime
            var shouldSchedule = false
            lock.withLock {
                guard !cancelled, acceptingFrames else { return }
                lastSourceAt = now
                pendingRawFrame = image
                if !rawFrameScheduled {
                    rawFrameScheduled = true
                    shouldSchedule = true
                }
            }
            guard shouldSchedule else { return }
            queue.async { [self] in
                while true {
                    let next: CVPixelBuffer? = lock.withLock {
                        guard !cancelled, acceptingFrames, let frame = pendingRawFrame else {
                            pendingRawFrame = nil
                            rawFrameScheduled = false
                            return nil
                        }
                        pendingRawFrame = nil
                        return frame
                    }
                    guard let next else { return }
                    autoreleasepool { ingestRawFrame(next) }
                }
            }
        }

        private func ingestRawFrame(_ image: CVPixelBuffer) {
            latest = image
            let now = ProcessInfo.processInfo.systemUptime
            // 与 H.264 解码后的运动采样保持同样的静止判定；非 BGRA（如 ReplayKit 的 YUV）
            // 直接按画面活动处理，避免踩错步长，也避免把整屏镜像误判成静止。
            if CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA {
                if lastDecodedAt > 0, now - lastDecodedAt > 0.5 { previousSample = nil }
                lastDecodedAt = now
                let ratio = motionRatio(image)
                if ratio > 0.18 {
                    lock.withLock { lastActivityAt = now }
                }
                if settings.refreshAfterMotion, ratio > 0.08 {
                    lock.withLock {
                        motionActive = true
                        lastMotionAt = now
                    }
                }
            } else {
                previousSample = nil
                lastDecodedAt = -.infinity
                lock.withLock { lastActivityAt = now }
            }
        }

        func append(_ data: Data, keyframe: Bool) {
            lock.withLock { lastSourceAt = ProcessInfo.processInfo.systemUptime }
            if settings.activeDelay, settings.delaySeconds > 0 {
                appendDelayed(data, keyframe: keyframe)
                return
            }
            var resetDecoder = false
            var accepted = false
            lock.lock()
            if !cancelled, acceptingFrames {
                if resyncPending {
                    if keyframe {
                        resyncPending = false
                        resetDecoder = true
                        accepted = true
                    }
                } else if queued >= NiuOutput.maximumQueuedFrames {
                    resyncPending = true
                    if keyframe {
                        resyncPending = false
                        resetDecoder = true
                        accepted = true
                    }
                } else {
                    accepted = true
                }
                if accepted { queued += 1 }
            }
            lock.unlock()

            if accepted, resetDecoder {
                queue.async { [self] in
                    guard active else { return }
                    decoder?.invalidate()
                    decoder = nil
                    waitingForIDR = true
                    lock.withLock { decoded = nil; decodeError = nil }
                    requestKeyframeThrottled()
                }
            } else if !accepted, data.count > 0 {
                requestKeyframeThrottled()
            }
            guard accepted else { return }
            queue.async { [self] in
                defer { lock.withLock { queued -= 1 } }
                guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
                autoreleasepool { decode(data, keyframe: keyframe) }
            }
        }

        func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
            queue.async { [self] in
                bmsOverlay = image.map { CIImage(cgImage: $0) }
                bmsConfiguration = configuration
                cachedAnimationPhase = -1
                cachedAnimationFrame = nil
            }
        }

        /// 主动延迟：把源 AU 延迟 N 秒再交给解码链；输出帧率仍由 pump 的 settings.frameRate 控制。
        /// 这样仪表看到的是“N 秒前的直播”，但收发节奏更平滑。
        private func appendDelayed(_ data: Data, keyframe: Bool) {
            var accepted = false
            var reset = false
            var generation = 0
            lock.lock()
            if !cancelled, acceptingFrames {
                if delayPending >= NiuOutput.maximumDelayedFrames {
                    delayGeneration &+= 1
                    delayPending = 0
                    reset = true
                }
                delayPending += 1
                generation = delayGeneration
                accepted = true
            }
            lock.unlock()
            if reset {
                queue.async { [self] in
                    guard active else { return }
                    decoder?.invalidate()
                    decoder = nil
                    previousSample = nil
                    waitingForIDR = true
                    lock.withLock { decoded = nil; decodeError = nil }
                    requestKeyframeThrottled(force: true)
                }
            }
            guard accepted else { return }
            let delay = settings.delaySeconds
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                let valid = self.lock.withLock {
                    generation == self.delayGeneration && !self.cancelled && self.acceptingFrames
                }
                guard valid else { return }
                self.lock.withLock { self.delayPending = max(0, self.delayPending - 1) }
                autoreleasepool { self.decode(data, keyframe: keyframe) }
            }
        }

        private func decode(_ data: Data, keyframe: Bool) {
            do {
                var picture: [Data] = []
                for unit in try AnnexB.units(in: data) {
                    if VideoCodec.h264.parameterSet(unit) != nil {
                        if parameters.absorb(unit), !waitingForIDR { waitingForIDR = true }
                    } else {
                        picture.append(unit)
                    }
                }
                if waitingForIDR {
                    guard parameters.isComplete, keyframe, !picture.isEmpty else {
                        requestKeyframeThrottled()
                        return
                    }
                    guard ProcessInfo.processInfo.systemUptime - lastCodecFailure >= 0.5 else {
                        requestKeyframeThrottled()
                        return
                    }
                    decoder?.invalidate()
                    previousSample = nil
                    decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                        output: { [weak self] image in
                            guard let self else { return }
                            self.lock.withLock { self.decoded = image }
                        }, failure: { [weak self] error in
                            guard let self else { return }
                            self.lock.withLock { self.decodeError = error }
                        })
                    waitingForIDR = false
                }
                guard let decoder, !picture.isEmpty else { return }
                lock.withLock { decoded = nil; decodeError = nil }
                try decoder.decode(AnnexB.lengthPrefixed(picture),
                    presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000),
                    isKeyframe: keyframe)
                decoder.waitForFrames()
                let (image, error) = lock.withLock {
                    defer { decoded = nil; decodeError = nil }
                    return (decoded, decodeError)
                }
                if let error { throw error }
                if let image {
                    latest = image
                    let ratio = motionRatio(image)
                    let now = ProcessInfo.processInfo.systemUptime
                    // 大范围拖动才算“画面活动”，红绿灯倒计时/车辆图标不会阻止静态动画。
                    if ratio > 0.18 {
                        lock.withLock { lastActivityAt = now }
                    }
                    if settings.refreshAfterMotion, ratio > 0.08 {
                        lock.withLock {
                            motionActive = true
                            lastMotionAt = now
                        }
                    }
                }
            } catch {
                decoder?.invalidate()
                decoder = nil
                previousSample = nil
                lock.withLock { decoded = nil; decodeError = nil }
                waitingForIDR = true
                logCodecFailure("解码", error)
                requestKeyframeThrottled()
            }
        }

        private func encode(at now: Double) -> H264EncodedFrame? {
            var isFlash = false
            var isRestore = false
            lock.lock()
            if pendingStaticFlash {
                pendingStaticFlash = false
                pendingStaticRestore = true
                isFlash = true
            } else if pendingStaticRestore {
                pendingStaticRestore = false
                isRestore = true
            }
            lock.unlock()
            let staticAnimation = isStaticAnimationActive(at: now)
            if isFlash { onLog("小牛投屏：静止\(settings.staticFlashStyle.title)刷新") }
            let image: CVPixelBuffer?
            if isFlash {
                image = makeStaticFlashImage()
            } else if staticAnimation, let latest {
                image = animatedImage(latest, at: now)
            } else {
                image = latest
            }
            guard let image else { return nil }
            let hash = Self.fingerprint(image)
            // 同一张画面不重复编码/发送；但拖动结束刚静止时先补一个 IDR，
            // 尽快清掉上一帧残留的块效应/马赛克，之后每 5 秒保活一次。
            if !isFlash, !isRestore, hash == lastSentHash, now - lastSentAt < NiuOutput.staticKeepAlive {
                if now - lastSentAt < 0.6 || lastSentWasKeyframe {
                    lock.withLock { skippedStatic += 1 }
                    return nil
                }
            }
            do {
                if encoder == nil {
                    guard now - lastCodecFailure >= 0.5 else { return nil }
                    activeEncoderBitrate = settings.bitrate
                    lastBitrateRaiseAt = -.infinity
                    encoder = try makeEncoder(bitrate: activeEncoderBitrate)
                    lastKeyframe = -.infinity
                }
                guard let currentEncoder = encoder else { return nil }
                // 只有大帧保护临时降过码率、且场景安静一段时间后，才逐步把目标码率升回用户设置。
                if settings.bigFrameGuardEnabled, activeEncoderBitrate < settings.bitrate,
                   now - lastBigFrameAt > 6, now - lastBitrateRaiseAt > 2 {
                    let target = settings.bitrate
                    let step = max(250_000, (target - activeEncoderBitrate + 1) / 2)
                    let candidate = min(target, activeEncoderBitrate + step)
                    let previous = activeEncoderBitrate
                    lastBitrateRaiseAt = now
                    if currentEncoder.updateBitrate(candidate) {
                        activeEncoderBitrate = candidate
                        if candidate >= target, previous < target {
                            onLog("小牛投屏：大帧保护结束，编码码率恢复到 \(target / 1000) kbps")
                        }
                    }
                }
                let sourceImage = try fittedImage(image)
                var frame = try encodeOnce(currentEncoder, image: sourceImage, at: now,
                    forceKeyframe: !staticAnimation && (isFlash || isRestore || hash == lastSentHash || now - lastKeyframe >= Double(settings.gop.rawValue)))

                // 大帧动态压缩：超过触发阈值时作废当前编码结果，降低临时码率并重建编码器，
                // 把同一张源画面作为新 IDR 重编码；后续 P 帧继续引用这个新 IDR。
                if settings.bigFrameGuardEnabled, let first = frame {
                    let triggerBytes = settings.bigFrameTrigger.rawValue * 1024
                    let targetBytes = min(settings.bigFrameTrigger.rawValue, settings.bigFrameTarget.rawValue) * 1024
                    if first.data.count > triggerBytes {
                        let originalBytes = first.data.count
                        var lastFrame: H264EncodedFrame? = first
                        var attempts = 0
                        while attempts < settings.bigFrameRetries.rawValue,
                              let current = lastFrame, current.data.count > targetBytes {
                            let ratio = Double(targetBytes) / Double(max(current.data.count, 1))
                            let scaled = Int((Double(activeEncoderBitrate) * ratio * 0.5).rounded())
                            let floorBitrate = min(200_000, activeEncoderBitrate)
                            let nextBitrate = min(activeEncoderBitrate - 1, max(floorBitrate, scaled))
                            guard nextBitrate >= 1, nextBitrate <= activeEncoderBitrate - 25_000 else { break }
                            currentEncoder.invalidate()
                            encoder = nil
                            do {
                                let nextEncoder = try makeEncoder(bitrate: nextBitrate)
                                encoder = nextEncoder
                                activeEncoderBitrate = nextBitrate
                                attempts += 1
                                lastFrame = try encodeOnce(nextEncoder, image: sourceImage, at: now, forceKeyframe: true)
                            } catch H264EncoderError.frameDropped {
                                encoder?.invalidate()
                                encoder = nil
                                lastFrame = nil
                                break
                            } catch {
                                encoder?.invalidate()
                                encoder = nil
                                lock.withLock { encoded = nil }
                                lastKeyframe = -.infinity
                                lastSentHash = nil
                                lastSentWasKeyframe = false
                                logCodecFailure("编码", error)
                                return nil
                            }
                        }
                        frame = lastFrame
                        lock.withLock { bigFrameGuardEvents += 1 }
                        lastBigFrameAt = now
                        if let final = frame {
                            let finalKB = (final.data.count + 1023) / 1024
                            if now - lastBigFrameLogAt >= 1.5 || final.data.count > targetBytes {
                                lastBigFrameLogAt = now
                                onLog("小牛投屏：大帧保护 \((originalBytes + 1023) / 1024) KB → \(finalKB) KB（重编码 \(attempts) 次，临时码率 \(activeEncoderBitrate / 1000) kbps，目标 \(settings.bigFrameTarget.rawValue) KB）")
                            }
                        }
                    }
                }
                guard let frame else {
                    lastKeyframe = -.infinity
                    lastSentHash = nil
                    lastSentWasKeyframe = false
                    return nil
                }
                if frame.isKeyframe { lastKeyframe = now }
                lastSentHash = hash
                lastSentAt = now
                lastSentWasKeyframe = frame.isKeyframe
                return frame
            } catch H264EncoderError.frameDropped {
                // 编码器丢帧会让仪表少一个参考帧；下一帧强制 IDR 立即恢复。
                lastKeyframe = -.infinity
                lastSentHash = nil
                lastSentWasKeyframe = false
                return nil
            } catch {
                encoder?.invalidate()
                encoder = nil
                lastKeyframe = -.infinity
                lastSentHash = nil
                lastSentWasKeyframe = false
                lock.withLock { encoded = nil }
                logCodecFailure("编码", error)
                return nil
            }
        }

        private func makeEncoder(bitrate: Int) throws -> H264Encoder {
            let resolution = settings.resolution
            return try H264Encoder(width: resolution.width, height: resolution.height,
                                   fps: settings.frameRate.rawValue, bitrate: bitrate,
                                   profileLevel: kVTProfileLevel_H264_High_AutoLevel,
                                   keyframeInterval: settings.staticFlashStyle.isAnimation
                                       ? max(60, Double(settings.gop.rawValue))
                                       : Double(settings.gop.rawValue)) { [weak self] result in
                guard let self else { return }
                self.lock.withLock { self.encoded = result }
            }
        }

        private func encodeOnce(_ encoder: H264Encoder, image: CVPixelBuffer, at now: Double,
                                forceKeyframe: Bool) throws -> H264EncodedFrame? {
            lock.withLock { encoded = nil }
            try encoder.encode(image,
                presentationTime: CMTime(seconds: now, preferredTimescale: 1_000_000),
                forceKeyframe: forceKeyframe)
            encoder.complete()
            let result = lock.withLock {
                defer { encoded = nil }
                return encoded
            }
            return try result?.get()
        }

        /// 静止动画是否应该运行：必须开启动画style、非主动延迟、且画面已静止达到设定秒数。
        private func isStaticAnimationActive(at now: Double) -> Bool {
            guard !settings.activeDelay, settings.staticFlashStyle.isAnimation, settings.staticFlash != .off else { return false }
            let lastActivity = lock.withLock { lastActivityAt }
            return now - lastActivity >= Double(settings.staticFlash.rawValue)
        }

        /// 呼吸光影/水波：以 10 Hz 的相位生成小幅全屏变化，避免大 IDR，同时保持仪表持续刷新。
        private func animatedImage(_ image: CVPixelBuffer, at now: Double) -> CVPixelBuffer? {
            let width = settings.resolution.width, height = settings.resolution.height
            let phaseTime = (now * 10).rounded(.down) / 10
            if Int(phaseTime * 10) == cachedAnimationPhase, let cachedAnimationFrame { return cachedAnimationFrame }
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                             [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            guard status == kCVReturnSuccess, let buffer else { return nil }
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            let fitted: CVPixelBuffer
            if CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height {
                fitted = image
            } else if let scaled = try? fittedImage(image) {
                fitted = scaled
            } else { return nil }
            let source = CIImage(cvPixelBuffer: fitted)
            let angle = phaseTime.truncatingRemainder(dividingBy: 8) / 8 * 2 * Double.pi
            let brightness = CGFloat(1.0 + 0.03 * sin(phaseTime * 2 * Double.pi / 5))
            let rVector = CIVector(x: brightness, y: 0, z: 0, w: 0)
            let gVector = CIVector(x: 0, y: brightness, z: 0, w: 0)
            let bVector = CIVector(x: 0, y: 0, z: brightness, w: 0)
            let aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
            let colorMatrix: [String: Any] = [
                "inputRVector": rVector, "inputGVector": gVector,
                "inputBVector": bVector, "inputAVector": aVector
            ]
            var output = source.applyingFilter("CIColorMatrix", parameters: colorMatrix)
            let widthD = Double(width), heightD = Double(height)
            let minSide = Double(min(width, height))
            if settings.staticFlashStyle == .water {
                let waterCenter = CIVector(
                    x: CGFloat(widthD / 2 + cos(angle) * widthD * 0.28),
                    y: CGFloat(heightD / 2 + sin(angle) * heightD * 0.22)
                )
                let waterParams: [String: Any] = [
                    kCIInputCenterKey: waterCenter,
                    kCIInputRadiusKey: minSide * 0.42,
                    kCIInputScaleKey: 0.018
                ]
                output = output.applyingFilter("CIBumpDistortion", parameters: waterParams)
            }
            let stickerActive = settings.staticFlashStyle == .sticker && desktopPetEngine != nil
            if !stickerActive {
                let center = CIVector(
                    x: CGFloat(widthD / 2 + cos(angle + .pi) * widthD * 0.32),
                    y: CGFloat(heightD / 2 + sin(angle + .pi) * heightD * 0.25)
                )
                let glowParams: [String: Any] = [
                    "inputCenter": center,
                    "inputRadius0": 0,
                    "inputRadius1": minSide * 0.55,
                    "inputColor0": CIColor(red: 1, green: 1, blue: 1, alpha: 0.06),
                    "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0)
                ]
                let glow = CIFilter(name: "CIRadialGradient", parameters: glowParams)?.outputImage?.cropped(to: bounds)
                if let glow { output = glow.composited(over: output) }
            }
            if stickerActive, let sprites = desktopPetOverlay(at: now, width: width, height: height) {
                output = sprites.composited(over: output)
            }
            animationCompositor.render(output.cropped(to: bounds), to: buffer, bounds: bounds,
                                       colorSpace: CGColorSpaceCreateDeviceRGB())
            cachedAnimationPhase = Int(phaseTime * 10)
            cachedAnimationFrame = buffer
            return buffer
        }

        /// 弹跳桌宠：物理/状态机由 NiuDesktopPetEngine 驱动；每只桌宠按固定显示框居中渲染，
        /// 碰撞反应或状态切换只替换当前帧素材，尺寸和位置连续不跳变。
        private func desktopPetOverlay(at now: Double, width: Int, height: Int) -> CIImage? {
            guard let engine = desktopPetEngine else { return nil }
            engine.advance(to: now)
            let items = engine.renderItems()
            guard !items.isEmpty else { return nil }
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            let canvasHeight = CGFloat(height)
            var composite: CIImage?
            for item in items {
                guard let frame = NiuDesktopPetStore.frame(petID: item.petID,
                                                           state: item.state,
                                                           index: item.frameIndex) else { continue }
                let source = CIImage(cgImage: frame)
                let sourceWidth = max(1, source.extent.width)
                let sourceHeight = max(1, source.extent.height)
                let side = max(8, item.boxSide)
                let scale = side / max(sourceWidth, sourceHeight)
                let scaledWidth = sourceWidth * scale
                let scaledHeight = sourceHeight * scale
                let originX = item.center.x - scaledWidth / 2
                let originY = canvasHeight - item.center.y - scaledHeight / 2
                let sprite = source
                    .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                    .transformed(by: CGAffineTransform(translationX: originX, y: originY))
                if let existing = composite {
                    composite = sprite.composited(over: existing)
                } else {
                    composite = sprite
                }
            }
            return composite?.cropped(to: bounds)
        }

        /// 生成一张全屏黑场/暗场：整屏像素都变化，强制仪表重绘静止区域。
        private func makeStaticFlashImage() -> CVPixelBuffer? {
            let width = settings.resolution.width, height = settings.resolution.height
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                             [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            guard status == kCVReturnSuccess, let buffer else { return nil }
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            let source: CIImage
            if settings.staticFlashStyle == .dim, let latest, let fitted = try? fittedImage(latest) {
                source = CIImage(cvPixelBuffer: fitted)
            } else {
                source = CIImage(color: CIColor(red: 0, green: 0, blue: 0))
            }
            let overlay = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: settings.staticFlashStyle == .dim ? 0.12 : 1.0))
            compositor.render(overlay.composited(over: source).cropped(to: bounds),
                              to: buffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
            return buffer
        }

        /// 自适应逐片间隔：按整帧体积分档。大帧多花一点时间发完，避免仪表接收缓冲被突发打爆。
        private func fragmentDelaySeconds(for frameBytes: Int) -> TimeInterval {
            guard settings.adaptiveFragmentPacing else {
                return Double(settings.fragmentDelayMs) / 1000
            }
            let kb = Double(frameBytes) / 1024
            let milliseconds: Double
            switch kb {
            case ..<8: milliseconds = 0.5
            case ..<16: milliseconds = 1
            case ..<24: milliseconds = 2
            case ..<32: milliseconds = 4
            default: milliseconds = 6
            }
            // 用户设置的固定间隔作为下限，避免自适应把间隔降到 0。
            return max(Double(settings.fragmentDelayMs), milliseconds) / 1000
        }

        /// 采样亮度平面，统计相邻帧变化比例；拖动/大范围重绘会明显高于阈值。
        private func motionRatio(_ image: CVPixelBuffer) -> Double {
            guard settings.refreshAfterMotion || settings.staticFlash != .off else {
                previousSample = nil
                return 0
            }
            guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return 0 }
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(image) else { return 0 }
            let width = CVPixelBufferGetWidth(image)
            let height = CVPixelBufferGetHeight(image)
            let bytesPerRow = CVPixelBufferGetBytesPerRow(image)
            guard width > 0, height > 0, bytesPerRow > 0 else { return 0 }
            let bytesPerPixel = max(1, bytesPerRow / width)
            let columns = 40, rows = 30
            let columnStep = max(1, width / columns)
            let rowStep = max(1, height / rows)
            let pointer = base.assumingMemoryBound(to: UInt8.self)
            var sample: [UInt8] = []
            sample.reserveCapacity(columns * rows)
            for row in stride(from: 0, to: height, by: rowStep) {
                let line = pointer + row * bytesPerRow
                for column in stride(from: 0, to: width, by: columnStep) {
                    sample.append(line[column * bytesPerPixel])
                }
            }
            let previous = previousSample
            previousSample = sample
            guard let previous, previous.count == sample.count else { return 0 }
            var changed = 0
            for index in 0..<sample.count where abs(Int(sample[index]) - Int(previous[index])) > 12 {
                changed += 1
            }
            return Double(changed) / Double(sample.count)
        }

        private func fittedImage(_ image: CVPixelBuffer) throws -> CVPixelBuffer {
            let width = settings.resolution.width, height = settings.resolution.height
            let overlay = bmsOverlay
            if CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height, overlay == nil {
                return image
            }
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                             [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            guard status == kCVReturnSuccess, let buffer else {
                throw ConfigurationError(CWL("无法分配小牛仪表缩放画面（{1}）", [String(describing: status)]))
            }
            let source = CIImage(cvPixelBuffer: image)
            let scale = min(CGFloat(width) / source.extent.width, CGFloat(height) / source.extent.height)
            let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let positioned = scaled.transformed(by: CGAffineTransform(
                translationX: (CGFloat(width) - scaled.extent.width) / 2,
                y: (CGFloat(height) - scaled.extent.height) / 2))
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            var canvas = positioned.composited(over: CIImage(color: .black)).cropped(to: bounds)
            if let overlay {
                canvas = BMSVideoCompositor.composite(overlay, configuration: bmsConfiguration,
                                                      over: canvas, in: bounds)
            }
            compositor.render(canvas, to: buffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
            return buffer
        }

        /// 低成本的画面指纹：在亮度平面上等距采样。用于识别“CarPlay 没有更新画面”，
        /// 避免按固定帧率重复编码同一帧。
        private static func fingerprint(_ image: CVPixelBuffer) -> UInt64 {
            guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return 0 }
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(image) else { return 0 }
            let width = CVPixelBufferGetWidth(image)
            let height = CVPixelBufferGetHeight(image)
            let bytesPerRow = CVPixelBufferGetBytesPerRow(image)
            guard width > 0, height > 0, bytesPerRow > 0 else { return 0 }
            let bytesPerPixel = max(1, bytesPerRow / width)
            let pointer = base.assumingMemoryBound(to: UInt8.self)
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            let rowStep = max(1, height / 60)
            let columnStep = max(1, width / 100)
            for row in stride(from: 0, to: height, by: rowStep) {
                let line = pointer + row * bytesPerRow
                for column in stride(from: 0, to: width, by: columnStep) {
                    hash = (hash ^ UInt64(line[column * bytesPerPixel])) &* 0x100_0000_01b3
                }
            }
            return hash
        }

        /// 关键帧请求做 1 秒节流：CarPlay 侧本身还有 250 毫秒合并，这里避免每帧都发。
        /// 手动/自动刷新用 force 绕过节流，确保真的向 CarPlay 要一个新 IDR。
        private func requestKeyframeThrottled(force: Bool = false) {
            let now = ProcessInfo.processInfo.systemUptime
            let allowed = lock.withLock { () -> Bool in
                guard force || now - lastKeyframeRequest >= 1 else { return false }
                lastKeyframeRequest = now
                keyframeRequests += 1
                return true
            }
            guard allowed else { return }
            requestKeyframe()
        }

        private func logCodecFailure(_ stage: String, _ error: Error) {
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastCodecFailure > 4 else { return }
            lastCodecFailure = now
            onLog("小牛\(stage)恢复：\(error.localizedDescription)")
        }

        private func report(_ message: String) {
            let shouldReport = lock.withLock { () -> Bool in
                guard !cancelled, message != status else { return false }
                status = message
                return true
            }
            guard shouldReport else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                self.onState(message)
            }
        }

        /// 内部刷新：暂停发送 0.45 秒 + 重建源解码器/编码器 + 请求 CarPlay 关键帧。
        /// 不关闭 TCP，对应相机/锁屏恢复时“CarPlay 没断，但画面被新 IDR 刷新”的路径。
        func requestSoftRefresh(pause: TimeInterval = 1.0, resetSource: Bool = true, quiet: Bool = false) {
            if !quiet { report("正在刷新画面…") }
            let now = ProcessInfo.processInfo.systemUptime
            lock.withLock { pausedUntil = max(pausedUntil, now + pause) }
            // 自动刷新最高 5 次/秒，向 CarPlay 请求关键帧保持 1 秒节流，避免请求风暴和日志刷屏。
            requestKeyframeThrottled(force: !quiet)
            queue.async { [self] in
                guard active else { return }
                lock.withLock { delayGeneration &+= 1; delayPending = 0; pendingStaticFlash = false; pendingStaticRestore = false }
                cachedAnimationPhase = -1; cachedAnimationFrame = nil
                encoder?.invalidate()
                encoder = nil
                if resetSource {
                    decoder?.invalidate()
                    decoder = nil
                    previousSample = nil
                    waitingForIDR = true
                    lock.withLock { decoded = nil; decodeError = nil }
                }
                lastKeyframe = -.infinity
                lastSentHash = nil
                lastSentWasKeyframe = false
            }
            if !quiet {
                onLog(pause > 0
                    ? "小牛投屏：内部刷新画面（暂停 \(String(format: "%.1f", pause)) 秒，不重连 TCP）"
                    : "小牛投屏：内部刷新画面（不暂停，仅重建编码器并强制新 IDR）")
            }
        }

        /// 深度刷新：内部刷新 + 重连 NIU TCP。
        func requestDeepRefresh() {
            report("正在重连仪表…")
            lock.withLock { refreshing = true }
            requestKeyframeThrottled(force: true)
            queue.async { [self] in
                guard active else { return }
                lock.withLock { delayGeneration &+= 1; delayPending = 0; pendingStaticFlash = false; pendingStaticRestore = false }
                cachedAnimationPhase = -1; cachedAnimationFrame = nil
                encoder?.invalidate()
                encoder = nil
                lastKeyframe = -.infinity
                lastSentHash = nil
                lastSentWasKeyframe = false
                decoder?.invalidate()
                decoder = nil
                waitingForIDR = true
                lock.withLock { decoded = nil; decodeError = nil }
            }
            if let current = takeSocket() { current.close() }
            onLog("小牛投屏：重连仪表（深度刷新）")
        }

        func cancel() {
            lock.withLock {
                cancelled = true
                acceptingFrames = false
                pendingRawFrame = nil
                rawFrameScheduled = false
            }
        }

        func close() {
            lock.withLock {
                cancelled = true
                acceptingFrames = false
                pendingRawFrame = nil
                rawFrameScheduled = false
            }
            if let current = takeSocket() {
                try? current.write(NiuProtocol.end, timeout: 0.5)
                current.close()
            }
            decoder?.invalidate()
            decoder = nil
            encoder?.invalidate()
            encoder = nil
            latest = nil
            desktopPetEngine = nil
        }
    }
}

// MARK: - 可调发送参数

enum NiuFrameRate: Int, CaseIterable, Sendable {
    case fps10 = 10
    case fps13 = 13
    case fps15 = 15
    case fps20 = 20
    case fps30 = 30
    case fps40 = 40
    case fps50 = 50
    case fps60 = 60

    var title: String { self == .fps13 ? "13 FPS（官方）" : "\(rawValue) FPS" }
    /// 30 FPS 以上是实车实验档：仪表可能积压，仅用于排查。
    var isExperimental: Bool { rawValue >= 30 }
}

enum NiuResolution: Int, CaseIterable, Sendable {
    case w800 = 800
    case w720 = 720
    case w640 = 640

    var width: Int { rawValue }
    /// 5:3 画面，和仪表 800×480 一致。
    var height: Int { rawValue * 3 / 5 }
    var title: String { "\(width)×\(height)" }
}

enum NiuQuality: Int, CaseIterable, Sendable {
    case saver = 0
    case standard = 1
    case sharp = 2
    case ultra = 3
    case extreme = 4

    var title: String {
        switch self {
        case .saver: CWL("省流")
        case .standard: CWL("标准")
        case .sharp: CWL("清晰")
        case .ultra: CWL("超清")
        case .extreme: CWL("极清")
        }
    }

    /// 每像素每帧分配的比特数。官方约 800 kbps（800×480@13）对应 0.16。
    var bitsPerPixel: Double {
        switch self {
        case .saver: 0.10
        case .standard: 0.16
        case .sharp: 0.24
        case .ultra: 0.32
        case .extreme: 0.40
        }
    }
}

/// CarPlay 源帧率。源只有 30 FPS 时，输出设 60 FPS 也只是重复帧；改成 60
/// 才能让每一帧的运动量减半，P 帧更小，仪表解码压力更低。
enum NiuSourceFrameRate: Int, CaseIterable, Sendable {
    case fps30 = 30
    case fps60 = 60

    var title: String { "\(rawValue) FPS" }
}

/// 直接指定发送码率；自动档按分辨率/帧率/画质计算。
enum NiuBitrate: Int, CaseIterable, Sendable {
    case auto = 0
    case mbps2 = 2
    case mbps3 = 3
    case mbps4 = 4
    case mbps5 = 5
    case mbps6 = 6

    var title: String { self == .auto ? CWL("自动") : "\(rawValue) Mbps" }
    var bitsPerSecond: Int? { self == .auto ? nil : rawValue * 1_000_000 }
}

/// 自然关键帧间隔。1 秒恢复最快但关键帧最频繁；2–3 秒减少大帧突发。
enum NiuGOP: Int, CaseIterable, Sendable {
    case seconds1 = 1
    case seconds2 = 2
    case seconds3 = 3
    case seconds5 = 5

    var title: String { "\(rawValue) 秒" }
}

/// 静止画面黑场/暗场刷新：用一次全屏变化强制仪表重绘静止区域。
enum NiuStaticFlash: Int, CaseIterable, Sendable {
    case off = 0
    case seconds5 = 5
    case seconds8 = 8
    case seconds10 = 10
    case seconds15 = 15
    case seconds20 = 20
    case seconds25 = 25
    case seconds30 = 30

    var title: String { self == .off ? CWL("关闭") : "\(rawValue) 秒" }
}

enum NiuStaticFlashStyle: Int, CaseIterable, Sendable {
    case dim = 0
    case black = 1
    case breathe = 2
    case water = 3
    case sticker = 4

    var title: String {
        switch self {
        case .dim: CWL("暗场（更柔和）")
        case .black: CWL("黑场（更彻底）")
        case .breathe: CWL("呼吸光影（推荐）")
        case .water: CWL("水波光影")
        case .sticker: CWL("弹跳桌宠（自定义）")
        }
    }

    var isAnimation: Bool { self == .breathe || self == .water || self == .sticker }
}

/// 弹跳桌宠大小：屏幕短边占比。
enum NiuStickerSize: Int, CaseIterable, Sendable {
    case percent10 = 10
    case percent15 = 15
    case percent20 = 20
    case percent25 = 25
    case percent30 = 30
    case percent40 = 40
    case percent50 = 50
    case percent60 = 60
    case percent70 = 70

    var title: String { "\(rawValue)%" }
}

/// 弹跳桌宠初始速度（按 800×480 输出像素/秒标定）。
enum NiuStickerSpeed: Int, CaseIterable, Sendable {
    case px40 = 40
    case px60 = 60
    case px80 = 80
    case px100 = 100
    case px140 = 140
    case px180 = 180
    case px240 = 240
    case px320 = 320

    var title: String { "\(rawValue) 像素/秒" }
}

/// 大帧保护：触发重编码的单帧体积阈值。
enum NiuBigFrameTrigger: Int, CaseIterable, Sendable {
    case kb32 = 32
    case kb48 = 48
    case kb60 = 60
    case kb80 = 80
    case kb96 = 96
    case kb128 = 128
    case kb160 = 160
    case kb192 = 192
    case kb256 = 256

    var title: String { "\(rawValue) KB" }
}

/// 大帧保护：重编码后的目标单帧体积（不能大于触发阈值）。
enum NiuBigFrameTarget: Int, CaseIterable, Sendable {
    case kb24 = 24
    case kb32 = 32
    case kb40 = 40
    case kb48 = 48
    case kb60 = 60
    case kb80 = 80
    case kb96 = 96
    case kb128 = 128
    case kb160 = 160
    case kb192 = 192
    case kb256 = 256

    var title: String { "\(rawValue) KB" }
    static func allowed(upTo trigger: NiuBigFrameTrigger) -> [NiuBigFrameTarget] {
        allCases.filter { $0.rawValue <= trigger.rawValue }
    }
}

/// 大帧保护：单帧最多重编码次数。
enum NiuBigFrameRetries: Int, CaseIterable, Sendable {
    case once = 1
    case twice = 2

    var title: String { "\(rawValue) 次" }
}

/// 可选：每隔一段时间自动做一次“内部刷新”（新 IDR + 编码器重建，不重连 TCP）。
enum NiuAutoRefresh: Int, CaseIterable, Sendable {
    case off = 0
    case ms200 = 200
    case ms300 = 300
    case ms500 = 500
    case ms750 = 750
    case ms1000 = 1_000
    case ms1500 = 1_500
    case ms2000 = 2_000
    case ms3000 = 3_000
    case ms5000 = 5_000
    case ms8000 = 8_000
    case ms10000 = 10_000
    case ms15000 = 15_000
    case ms20000 = 20_000
    case ms30000 = 30_000
    case ms60000 = 60_000
    case ms120000 = 120_000
    case ms300000 = 300_000

    var title: String {
        guard self != .off else { return CWL("关闭") }
        return String(format: "%g 秒", Double(rawValue) / 1000)
    }

    /// 高频档不能暂停 1 秒，否则 1 秒刷新会变成一直在暂停。
    var pause: TimeInterval {
        guard rawValue > 0 else { return 0 }
        let interval = Double(rawValue) / 1000
        if interval <= 1.0 { return 0 }
        return min(1.0, interval * 0.2)
    }
}

struct NiuVideoSettings: Equatable {
    // 1.5.31 实车验证后的推荐默认值（60 FPS / 6 Mbps / 极清 / 逐片 1 ms / 自动刷新 3 秒）。
    var frameRate: NiuFrameRate = .fps60
    var resolution: NiuResolution = .w800
    var quality: NiuQuality = .extreme
    var bitrateLimit: NiuBitrate = .mbps6
    var sourceFrameRate: NiuSourceFrameRate = .fps60
    /// true = 每个 4096 字节分片单独 write 并间隔；false = 整帧一次 write。
    var fragmentedWrite = true
    /// 逐片发送时每个分片后的间隔（毫秒）；自适应开启时作为下限。
    var fragmentDelayMs = 1
    /// 按帧体积自动调整分片间隔：大帧慢发、小帧快发。
    var adaptiveFragmentPacing = true
    /// 自然关键帧间隔。
    var gop: NiuGOP = .seconds2
    /// 链路卡顿/Wi-Fi 变弱时自动重连 TCP。
    var autoReconnectOnStall = true
    /// 主动延迟：先把 CarPlay 源帧缓存 N 秒再解码/发送。
    var activeDelay = false
    var delaySeconds: Double = 0.5
    var autoRefresh: NiuAutoRefresh = .ms3000
    /// 静止画面每隔 N 秒插入一次黑场/暗场，强制仪表重绘。
    var staticFlash: NiuStaticFlash = .seconds15
    var staticFlashStyle: NiuStaticFlashStyle = .breathe
    /// 旧版单图案默认大小/速度，仅用于从 1.5.474 及以前迁移到桌宠 1；新桌宠按只保存在桌宠配置中。
    var staticStickerSize: NiuStickerSize = .percent30
    var staticStickerSpeed: NiuStickerSpeed = .px80
    /// 大帧动态压缩：编码结果超过触发阈值时降低临时码率并重编码当前帧。
    /// 1.5.476 修订版默认触发阈值 60 KB、目标 32 KB。
    var bigFrameGuardEnabled = true
    var bigFrameTrigger: NiuBigFrameTrigger = .kb60
    var bigFrameTarget: NiuBigFrameTarget = .kb32
    var bigFrameRetries: NiuBigFrameRetries = .twice
    /// 拖动/大幅变化结束后立即做一次内部刷新。
    var refreshAfterMotion = true

    private static let frameRateKey = "niuVideo.frameRate"
    private static let resolutionKey = "niuVideo.width"
    private static let qualityKey = "niuVideo.quality"
    private static let bitrateKey = "niuVideo.bitrate"
    private static let sourceFrameRateKey = "niuVideo.sourceFrameRate"
    private static let fragmentedWriteKey = "niuVideo.fragmentedWrite"
    private static let fragmentDelayKey = "niuVideo.fragmentDelay"
    private static let adaptivePacingKey = "niuVideo.adaptivePacing"
    private static let gopKey = "niuVideo.gop"
    private static let autoReconnectKey = "niuVideo.autoReconnectOnStall"
    private static let activeDelayKey = "niuVideo.activeDelay"
    private static let delaySecondsKey = "niuVideo.delaySeconds"
    private static let staticFlashKey = "niuVideo.staticFlash"
    private static let staticFlashStyleKey = "niuVideo.staticFlashStyle"
    private static let staticStickerSizeKey = "niuVideo.stickerSize"
    private static let staticStickerSpeedKey = "niuVideo.stickerSpeed"
    private static let bigFrameGuardKey = "niuVideo.bigFrameGuard"
    private static let bigFrameTriggerKey = "niuVideo.bigFrameTrigger"
    private static let bigFrameTargetKey = "niuVideo.bigFrameTarget"
    private static let bigFrameRetriesKey = "niuVideo.bigFrameRetries"
    private static let animationDefaultsKey = "niuVideo.animationDefaults.1_5_43"
    private static let autoRefreshMillisecondsKey = "niuVideo.autoRefreshMs"
    private static let legacyAutoRefreshKey = "niuVideo.autoRefresh"
    private static let refreshAfterMotionKey = "niuVideo.refreshAfterMotion"
    private static let recommendedDefaultsKey = "niuVideo.recommendedDefaults.1_5_31"
    /// 1.5.476 修订版：只把仍停留在旧默认 128→60 KB 的设置迁移到 60→32 KB；用户自定义值保持不动。
    private static let bigFrameDefaultsKey = "niuVideo.bigFrameDefaults.60to32"

    static func load(defaults: UserDefaults = .standard) -> NiuVideoSettings {
        // 1.5.31 首次启动把实车调好的参数写成默认值；只执行一次，之后尊重用户修改。
        if !defaults.bool(forKey: recommendedDefaultsKey) {
            let settings = NiuVideoSettings()
            settings.save(defaults: defaults)
            defaults.set(true, forKey: recommendedDefaultsKey)
            return settings
        }
        var settings = NiuVideoSettings()
        if defaults.object(forKey: frameRateKey) != nil,
           let rate = NiuFrameRate(rawValue: defaults.integer(forKey: frameRateKey)) { settings.frameRate = rate }
        if defaults.object(forKey: resolutionKey) != nil,
           let resolution = NiuResolution(rawValue: defaults.integer(forKey: resolutionKey)) { settings.resolution = resolution }
        if defaults.object(forKey: qualityKey) != nil,
           let quality = NiuQuality(rawValue: defaults.integer(forKey: qualityKey)) { settings.quality = quality }
        if defaults.object(forKey: bitrateKey) != nil,
           let bitrate = NiuBitrate(rawValue: defaults.integer(forKey: bitrateKey)) { settings.bitrateLimit = bitrate }
        if defaults.object(forKey: sourceFrameRateKey) != nil,
           let source = NiuSourceFrameRate(rawValue: defaults.integer(forKey: sourceFrameRateKey)) { settings.sourceFrameRate = source }
        if defaults.object(forKey: fragmentedWriteKey) != nil {
            settings.fragmentedWrite = defaults.bool(forKey: fragmentedWriteKey)
        }
        if defaults.object(forKey: fragmentDelayKey) != nil {
            settings.fragmentDelayMs = max(0, defaults.integer(forKey: fragmentDelayKey))
        }
        if defaults.object(forKey: adaptivePacingKey) != nil {
            settings.adaptiveFragmentPacing = defaults.bool(forKey: adaptivePacingKey)
        }
        if defaults.object(forKey: gopKey) != nil,
           let gop = NiuGOP(rawValue: defaults.integer(forKey: gopKey)) { settings.gop = gop }
        if defaults.object(forKey: autoReconnectKey) != nil {
            settings.autoReconnectOnStall = defaults.bool(forKey: autoReconnectKey)
        }
        if defaults.object(forKey: activeDelayKey) != nil {
            settings.activeDelay = defaults.bool(forKey: activeDelayKey)
        }
        if defaults.object(forKey: delaySecondsKey) != nil {
            settings.delaySeconds = min(2.0, max(0.1, defaults.double(forKey: delaySecondsKey)))
        }
        if defaults.object(forKey: refreshAfterMotionKey) != nil {
            settings.refreshAfterMotion = defaults.bool(forKey: refreshAfterMotionKey)
        }
        if defaults.object(forKey: staticFlashKey) != nil,
           let flash = NiuStaticFlash(rawValue: defaults.integer(forKey: staticFlashKey)) { settings.staticFlash = flash }
        if defaults.object(forKey: staticFlashStyleKey) != nil,
           let style = NiuStaticFlashStyle(rawValue: defaults.integer(forKey: staticFlashStyleKey)) { settings.staticFlashStyle = style }
        if defaults.object(forKey: staticStickerSizeKey) != nil,
           let size = NiuStickerSize(rawValue: defaults.integer(forKey: staticStickerSizeKey)) {
            settings.staticStickerSize = size
        }
        if defaults.object(forKey: staticStickerSpeedKey) != nil,
           let speed = NiuStickerSpeed(rawValue: defaults.integer(forKey: staticStickerSpeedKey)) {
            settings.staticStickerSpeed = speed
        }
        if defaults.object(forKey: bigFrameGuardKey) != nil {
            settings.bigFrameGuardEnabled = defaults.bool(forKey: bigFrameGuardKey)
        }
        if defaults.object(forKey: bigFrameTriggerKey) != nil,
           let trigger = NiuBigFrameTrigger(rawValue: defaults.integer(forKey: bigFrameTriggerKey)) {
            settings.bigFrameTrigger = trigger
        }
        if defaults.object(forKey: bigFrameTargetKey) != nil,
           let target = NiuBigFrameTarget(rawValue: defaults.integer(forKey: bigFrameTargetKey)) {
            settings.bigFrameTarget = target
        }
        if settings.bigFrameTarget.rawValue > settings.bigFrameTrigger.rawValue {
            settings.bigFrameTarget = NiuBigFrameTarget.allowed(upTo: settings.bigFrameTrigger).last ?? .kb24
        }
        if defaults.object(forKey: bigFrameRetriesKey) != nil,
           let retries = NiuBigFrameRetries(rawValue: defaults.integer(forKey: bigFrameRetriesKey)) {
            settings.bigFrameRetries = retries
        }
        // 1.5.43 首次启动把旧的黑场/暗场默认切换为呼吸光影；之后尊重用户选择。
        if !defaults.bool(forKey: animationDefaultsKey) {
            if settings.staticFlashStyle == .black || settings.staticFlashStyle == .dim {
                settings.staticFlashStyle = .breathe
                settings.save(defaults: defaults)
            }
            defaults.set(true, forKey: animationDefaultsKey)
        }
        if defaults.object(forKey: autoRefreshMillisecondsKey) != nil,
           let refresh = NiuAutoRefresh(rawValue: defaults.integer(forKey: autoRefreshMillisecondsKey)) {
            settings.autoRefresh = refresh
        } else if defaults.object(forKey: legacyAutoRefreshKey) != nil {
            // 1.5.1 存的是秒；迁移到毫秒档。
            let seconds = defaults.integer(forKey: legacyAutoRefreshKey)
            if seconds > 0, let refresh = NiuAutoRefresh(rawValue: seconds * 1000) { settings.autoRefresh = refresh }
        }
        // 1.5.476 修订版仅一次性迁移旧默认值；手动改过的阈值/目标不受影响。
        if !defaults.bool(forKey: bigFrameDefaultsKey) {
            if settings.bigFrameTrigger == .kb128, settings.bigFrameTarget == .kb60 {
                settings.bigFrameTrigger = .kb60
                settings.bigFrameTarget = .kb32
                settings.save(defaults: defaults)
            }
            defaults.set(true, forKey: bigFrameDefaultsKey)
        }
        return settings
    }

    func save(defaults: UserDefaults = .standard) {
        defaults.set(frameRate.rawValue, forKey: Self.frameRateKey)
        defaults.set(resolution.rawValue, forKey: Self.resolutionKey)
        defaults.set(quality.rawValue, forKey: Self.qualityKey)
        defaults.set(bitrateLimit.rawValue, forKey: Self.bitrateKey)
        defaults.set(sourceFrameRate.rawValue, forKey: Self.sourceFrameRateKey)
        defaults.set(fragmentedWrite, forKey: Self.fragmentedWriteKey)
        defaults.set(fragmentDelayMs, forKey: Self.fragmentDelayKey)
        defaults.set(adaptiveFragmentPacing, forKey: Self.adaptivePacingKey)
        defaults.set(gop.rawValue, forKey: Self.gopKey)
        defaults.set(autoReconnectOnStall, forKey: Self.autoReconnectKey)
        defaults.set(activeDelay, forKey: Self.activeDelayKey)
        defaults.set(delaySeconds, forKey: Self.delaySecondsKey)
        defaults.set(staticFlash.rawValue, forKey: Self.staticFlashKey)
        defaults.set(staticFlashStyle.rawValue, forKey: Self.staticFlashStyleKey)
        defaults.set(staticStickerSize.rawValue, forKey: Self.staticStickerSizeKey)
        defaults.set(staticStickerSpeed.rawValue, forKey: Self.staticStickerSpeedKey)
        defaults.set(bigFrameGuardEnabled, forKey: Self.bigFrameGuardKey)
        defaults.set(bigFrameTrigger.rawValue, forKey: Self.bigFrameTriggerKey)
        defaults.set(bigFrameTarget.rawValue, forKey: Self.bigFrameTargetKey)
        defaults.set(bigFrameRetries.rawValue, forKey: Self.bigFrameRetriesKey)
        defaults.set(autoRefresh.rawValue, forKey: Self.autoRefreshMillisecondsKey)
        defaults.set(refreshAfterMotion, forKey: Self.refreshAfterMotionKey)
        defaults.removeObject(forKey: Self.legacyAutoRefreshKey)
    }

    var bitrate: Int {
        if let explicit = bitrateLimit.bitsPerSecond { return explicit }
        let bits = Double(resolution.width * resolution.height * frameRate.rawValue) * quality.bitsPerPixel
        return max(400_000, min(6_000_000, Int(bits.rounded())))
    }
}

enum NiuProtocol {
    static let port: UInt16 = 11119
    static let maximumFragment = 4096

    /// 抓包原样控制帧（含官方校验字节）。
    static let handshake = Data([0x5a, 0xa5, 0x00, 0x0a, 0x05, 0x09, 0x00, 0x00, 0x00, 0x00, 0x01, 0x1c, 0xd3, 0x96])
    static let start = Data([0x5a, 0xa5, 0x00, 0x06, 0x05, 0x07, 0x00, 0x34, 0x68, 0x96])
    static let end = Data([0x5a, 0xa5, 0x00, 0x06, 0x05, 0x08, 0x00, 0x60, 0xb2, 0x96])

    /// 把一个访问单元切成 11119 分片；每片自带 13 字节头。
    static func packets(for accessUnit: Data, level: UInt8) -> [Data] {
        let data = patchingLevel(accessUnit, level: level)
        guard !data.isEmpty else { return [] }
        let count = (data.count + maximumFragment - 1) / maximumFragment
        var result: [Data] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            let start = index * maximumFragment
            let end = min(start + maximumFragment, data.count)
            var payload = Data(capacity: 13 + (end - start) + 3)
            payload.append(contentsOf: [0x03, 0x05])
            payload.append(contentsOf: [0, 0, 0, 0, 0, 0])
            payload.append(UInt8((data.count >> 16) & 0xff))
            payload.append(UInt8((data.count >> 8) & 0xff))
            payload.append(UInt8(data.count & 0xff))
            let fragment = count - 1 - index
            payload.append(UInt8((fragment >> 8) & 0xff))
            payload.append(UInt8(fragment & 0xff))
            payload.append(data[start..<end])
            payload.append(contentsOf: [0x00, 0x00, 0x96])
            var frame = Data(capacity: payload.count + 4)
            frame.append(contentsOf: [0x5a, 0xa5])
            frame.append(UInt8((payload.count >> 8) & 0xff))
            frame.append(UInt8(payload.count & 0xff))
            frame.append(payload)
            result.append(frame)
        }
        return result
    }

    /// VideoToolbox 输出 High@自动等级；按分辨率×帧率改写 SPS level_idc（≤27 FPS 用 2.2，更高用 3.0）。
    private static func patchingLevel(_ accessUnit: Data, level: UInt8) -> Data {
        guard let units = try? AnnexB.units(in: accessUnit) else { return accessUnit }
        var changed = false
        var patched: [Data] = []
        patched.reserveCapacity(units.count)
        for unit in units {
            guard unit.count >= 4, unit[0] & 0x1f == 7, unit[3] != level else {
                patched.append(unit)
                continue
            }
            var copy = unit
            copy[3] = level
            patched.append(copy)
            changed = true
        }
        guard changed else { return accessUnit }
        var result = Data()
        for unit in patched {
            result.append(contentsOf: [0, 0, 0, 1])
            result.append(unit)
        }
        return result
    }
}
