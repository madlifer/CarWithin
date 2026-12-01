import CoreImage
import Foundation
import VideoToolbox

/// 春风仪表（HUName 形如 CFMOTO-xxxxxx）的输出规格。
/// 仪表原生像素：5 寸 800×386，6.2 寸 1024×515；H.264 4:2:0 要求偶数，
/// 1024×515 按 1024×516 编码，协议里回给仪表的就是实际编码尺寸。
///
/// 2026-11-26 改动（对齐极核 AE2 Pro 逻辑，见 TailingDisplayProfile.zeehoAE2）：
/// 5 寸不再写死 30 FPS / 3.5 Mbit/s，改成默认 25 FPS / 2.5 Mbit/s，
/// 实际帧率、码率跟仪表协商结果走：码率 = 2_500_000 * fps / 25。
/// 尺寸也不再按 16 对齐（800×386 会被压成 800×384），
/// 改成只保证偶数（800×386 保持 800×386，1024×515 编成 1024×516）。
struct CfmotoProfile: Equatable {
    let width: Int
    let height: Int
    let fps: Int
    let bitrate: Int
    let label: String

    var discoversEasyConn = false

    /// PXC 端口方案。春风用 `.standard`（10920/10921/10922/10930）；
    /// 福特亿连同协议族但媒体/视频换到 10710/10711。
    var ports: PxcConnection.PortPlan = .standard

    /// 圆角输出。样本用 `CIRoundedRectangleGenerator` 生成遮罩、再由
    /// `CIBlendWithAlphaMask` 与黑底混合，对应界面上的「福特圆角输出 · 等比例适配」。
    /// 只有福特亿连开启，春风保持直角。
    var roundedCorners = false

    /// 圆角半径（像素）。按短边 4.5% 取值，960×544 下约 24.5。
    var cornerRadius: CGFloat = 24

    static let fiveInch = CfmotoProfile(width: 800, height: 386, fps: 25, bitrate: 2_500_000, label: "春风 5 寸")
    static let sixInch = CfmotoProfile(width: 1024, height: 515, fps: 30, bitrate: 4_500_000, label: "春风 6.2 寸")

    /// 福特亿连（Ford / Yilian）。
    ///
    /// 卡片副标题在样本里是固定串 `960×544 · H.264 · 30 FPS`，故 960×544 是设定值；
    /// 媒体协商若下发真实宽高，`fittedImage` 会按新尺寸重建缓冲，这里只是初值。
    /// 圆角由 `roundedCorners` 打开，对应「福特圆角输出 · 等比例适配」。
    static let fordYilian: CfmotoProfile = {
        var profile = CfmotoProfile(width: 960, height: 544, fps: 30, bitrate: 4_000_000,
                                    label: "福特亿连", ports: .yilian)
        profile.roundedCorners = true
        profile.cornerRadius = min(CGFloat(profile.width), CGFloat(profile.height)) * 0.045
        return profile
    }()

    var encodeWidth: Int { width - width % 2 }
    var encodeHeight: Int { height % 2 == 0 ? height : height + 1 }
    var sourceFPS: Int { max(30, fps) }
    var title: String { "\(width)×\(height)" }

    /// 极核 AE2 逻辑：只保证偶数，不按 16 对齐。
    /// 800×386 → 800×386，1024×515 → 1024×516。
    var pxcWidth: Int { width & ~1 }
    var pxcHeight: Int { height % 2 == 0 ? height : height + 1 }

    /// 极核码率公式：2.5 Mbit/s @25 FPS，按协商帧率线性换算。
    static func bitrate(for fps: Int) -> Int { 2_500_000 * max(1, fps) / 25 }
}

/// 春风仪表投屏输出：把 CarPlay 的 H.264 解回像素，缩放成仪表尺寸重新编码，
/// 再按仪表逐帧请求（PXC 协议，10920/10921/10922）送过去。
/// 握手、身份、SN 校验、媒体配置全部由 PxcConnection 负责。
final class CfmotoOutput {
    private let queue: DispatchQueue
    private var session: Session?
    /// 会话未启动时 append 原本走可选链静默丢弃，这里保留日志回调用于节流提示。
    private let noticeLock = NSLock()
    private var lastLog: ((String) -> Void)?
    private var lastMissingSessionNotice: TimeInterval = 0
    /// 车机（锐界 L 无线亿联）回传的触摸，坐标已归一化到 0…1。
    /// 空数组表示该源的手指全部抬起。
    var onTouches: (([TouchPoint]) -> Void)?

    init(name: String = "cfmoto") {
        queue = DispatchQueue(label: "My Carplay.\(name)", qos: .userInitiated)
    }

    deinit { stop() }

    func start(localAddress: String, targetAddress: String, phone: TailingPhoneInfo, profile: CfmotoProfile,
               onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
               requestKeyframe: @escaping () -> Void, onGiveUp: (() -> Void)? = nil) {
        stop()
        let next = Session(queue: queue, localAddress: localAddress, targetAddress: targetAddress,
                           phone: phone, profile: profile,
                           onState: onState, onLog: onLog, requestKeyframe: requestKeyframe, onGiveUp: onGiveUp,
                           onTouches: onTouches)
        session = next
        lastLog = onLog
        next.start()
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { return }
        guard let session else {
            noticeMissingSession()
            return
        }
        session.append(data, keyframe: keyframe)
    }

    /// 输出端未 start() 或已 stop() 时帧被静默丢弃。
    /// 「PXC 通道已通却没有首帧」在日志里将完全无从判断，这里补一条节流提示。
    private func noticeMissingSession() {
        let now = ProcessInfo.processInfo.systemUptime
        let shouldLog = noticeLock.withLock { () -> Bool in
            guard now - lastMissingSessionNotice >= 10 else { return false }
            lastMissingSessionNotice = now
            return true
        }
        guard shouldLog, let lastLog else { return }
        lastLog("视频会话未启动，CarPlay 帧已丢弃：输出端尚未 start() 或已 stop()")
    }

    func stop() {
        guard let previous = session else { return }
        session = nil
        previous.cancel()
        queue.async { previous.close() }
    }

    private final class Session: @unchecked Sendable {
        let queue: DispatchQueue
        let profile: CfmotoProfile
        let onState: (String) -> Void
        let onLog: (String) -> Void
        let requestKeyframe: () -> Void
        let onGiveUp: (() -> Void)?
        let onTouches: (([TouchPoint]) -> Void)?
        private let lock = NSLock()
        private var cancelled = false
        private var acceptingFrames = true
        private var queued = 0
        private var skipping = false
        private var decoded: CVPixelBuffer?
        private var decodeError: Error?
        private var lastIDRNotice: TimeInterval = 0
        private var encoded: Result<H264EncodedFrame, Error>?

        private let localAddress: String
        private let targetAddress: String
        private let phone: TailingPhoneInfo
        private var encodeWidth: Int
        private var encodeHeight: Int
        /// 极核逻辑：帧率、码率不写死，跟仪表协商结果走。
        /// 协商前用 profile 的默认值（5 寸 25 FPS / 2.5 Mbit/s），协商后用仪表报的 fps 换算。
        private var effectiveFps: Int
        private var effectiveBitrate: Int
        private var connection: PxcConnection?
        private var decoder: TailingH264Decoder?
        private var encoder: H264Encoder?
        private var scaledBuffer: CVPixelBuffer?
        private var scaledBufferSize = (0, 0)
        private var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
        private var latest: CVPixelBuffer?
        private lazy var compositor = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
        private var lastKeyframe = -Double.infinity
        private var lastCodecFailure = -Double.infinity
        private var status = ""

        init(queue: DispatchQueue, localAddress: String, targetAddress: String, phone: TailingPhoneInfo,
             profile: CfmotoProfile, onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             requestKeyframe: @escaping () -> Void, onGiveUp: (() -> Void)? = nil,
             onTouches: (([TouchPoint]) -> Void)? = nil) {
            self.queue = queue
            self.localAddress = localAddress
            self.targetAddress = targetAddress
            self.phone = phone
            self.profile = profile
            self.encodeWidth = profile.pxcWidth
            self.encodeHeight = profile.pxcHeight
            self.effectiveFps = profile.fps
            self.effectiveBitrate = profile.bitrate
            self.onState = onState
            self.onLog = onLog
            self.requestKeyframe = requestKeyframe
            self.onGiveUp = onGiveUp
            self.onTouches = onTouches
        }

        func start() {
            report("正在连接\(profile.label)仪表…")
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                var retryAttempt = 0
                let retryDelays = [1.5, 3.0, 5.0]
                var disconnectedSince: TimeInterval?
                let maxReconnectDuration: TimeInterval = 180
                while active {
                    // 福特「车机连手机热点」：连接方向反过来，由车机主动连进 iPhone 热点。
                    let awaitsDashboard = profile.discoversEasyConn
                        && UserDefaults.standard.integer(forKey: "fordConnectionMode") == 1
                    let conn = PxcConnection(localIP: localAddress, targetIP: targetAddress,
                                             phone: phone, dashboard: profile.label,
                                             discoversEasyConn: profile.discoversEasyConn,
                                             awaitsDashboard: awaitsDashboard,
                                             ports: profile.ports, log: onLog)
                    // 车机触摸 → CarPlay HID。坐标按当前协商尺寸归一化；抬起或取消时清空该源，
                    // 否则触点会一直卡在 HID 槽里保持按下。
                    conn.onTouch = { [weak self] action, x, y in
                        guard let self else { return }
                        let (width, height) = self.queue.sync { (self.encodeWidth, self.encodeHeight) }
                        guard action != 3, action != 5, x >= 0, y >= 0 else {
                            self.onTouches?([])
                            return
                        }
                        // 车机可能按像素上报，也可能按 0…65535 上报；超量程时按 65535 换算，
                        // 免得手指只在内屏一小块里移动。
                        let overRange = x > width || y > height
                        let nx = min(max(Double(x) / (overRange ? 65535 : Double(max(width, 1))), 0), 1)
                        let ny = min(max(Double(y) / (overRange ? 65535 : Double(max(height, 1))), 0), 1)
                        self.onTouches?([TouchPoint(id: 0, x: nx, y: ny)])
                    }
                    guard installConnection(conn) else { break }
                    do {
                        try conn.start()
                        guard active else { break }
                        let size = conn.mediaSize
                        queue.sync {
                            encodeWidth = size.width
                            encodeHeight = size.height
                            // 极核逻辑：用仪表报的 fps，码率按 2.5 Mbit/s @25 FPS 线性换算。
                            // 例：仪表报 25 → 2.5 Mbit/s，报 30 → 3.0 Mbit/s。
                            effectiveFps = profile == .fiveInch ? size.fps : profile.fps
                            effectiveBitrate = profile == .fiveInch ? CfmotoProfile.bitrate(for: size.fps) : profile.bitrate
                            encoder?.invalidate()
                            encoder = nil
                            lastKeyframe = -.infinity
                        }
                        onLog("\(profile.label)协商尺寸 \(size.width)×\(size.height)@\(size.fps)，编码 \(effectiveFps) FPS / \(String(format: "%.1f", Double(effectiveBitrate) / 1_000_000)) Mbit/s")
                        report("仪表已连接，等待 CarPlay 画面…")
                        var first = true
                        var nextFrame = ProcessInfo.processInfo.systemUptime
                        // 视频通道通了却一帧不来时，这个循环原本没有尽头也没有日志，
                        // 现场只能看到「仪表已连接」后彻底安静。按样本措辞补一条 8 秒提示。
                        var waitingForPictureSince = ProcessInfo.processInfo.systemUptime
                        var noticedNoPicture = false
                        while active {
                            try conn.checkHealth()
                            let ready = queue.sync { latest != nil }
                            if !ready {
                                if !noticedNoPicture,
                                   ProcessInfo.processInfo.systemUptime - waitingForPictureSince >= 8 {
                                    noticedNoPicture = true
                                    report("已接入视频通道，未发送首帧。请确认 iPhone 内的 CarPlay 画面已出现。")
                                    onLog("\(profile.label)视频通道 8 秒内没有可发送画面：解码器仍未产出像素")
                                }
                                Thread.sleep(forTimeInterval: 0.05)
                                continue
                            }
                            waitingForPictureSince = ProcessInfo.processInfo.systemUptime
                            noticedNoPicture = false
                            let remaining = nextFrame - ProcessInfo.processInfo.systemUptime
                            if remaining > 0 { Thread.sleep(forTimeInterval: min(remaining, 0.04)); continue }
                            try conn.waitForH264Request()
                            nextFrame = ProcessInfo.processInfo.systemUptime + 1.0 / Double(effectiveFps)
                            guard active else { break }
                            let result = queue.sync { () -> H264EncodedFrame? in
                                guard active, let image = latest else { return nil }
                                return encode(image, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first)
                            }
                            guard let result else {
                                // 仪表已经拉帧，这里保留请求，最多等 3 秒以容忍锁屏重建期间的编码恢复与关键帧到达。
                                var recovered: H264EncodedFrame?
                                for _ in 0..<60 where active && recovered == nil {
                                    try conn.checkHealth()
                                    Thread.sleep(forTimeInterval: 0.05)
                                    recovered = queue.sync {
                                        guard let image = latest else { return nil }
                                        return encode(image, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: true)
                                    }
                                }
                                guard let recovered else { throw TailingError.timeout("等待 H.264 编码画面") }
                                try conn.sendH264(recovered.data)
                                retryAttempt = 0; disconnectedSince = nil
                                first = false
                                report("正在投屏 · \(encodeWidth)×\(encodeHeight) · H.264")
                                continue
                            }
                            try conn.sendH264(result.data)
                            retryAttempt = 0; disconnectedSince = nil
                            first = false
                            report("正在投屏 · \(encodeWidth)×\(encodeHeight) · H.264")
                        }
                    } catch {
                        if active {
                            if profile.discoversEasyConn {
                                onLog("\(profile.label)输出失败：\(error.localizedDescription)")
                                break
                            }
                            let now = ProcessInfo.processInfo.systemUptime
                            if disconnectedSince == nil { disconnectedSince = now }
                            if let since = disconnectedSince, now - since >= maxReconnectDuration {
                                onLog("\(profile.label)连续 3 分钟无法连接仪表，已自动停止以节省后台资源")
                                report("\(profile.label)持续连接失败，已自动停止")
                                clearConnection(conn)
                                conn.close()
                                onGiveUp?()
                                break
                            }
                            let delay = retryDelays[min(retryAttempt, retryDelays.count - 1)]
                            retryAttempt += 1
                            onLog("\(profile.label)输出中断（\(error.localizedDescription)），\(String(format: "%.1f", delay)) 秒后自动重连（第 \(retryAttempt) 次）")
                            report("\(profile.label)断开，正在重连…")
                            clearConnection(conn)
                            conn.close()
                            sleepWhileActive(delay)
                            continue
                        }
                    }
                    clearConnection(conn)
                    conn.close()
                }
                closeCurrentConnection()
                queue.async { [self] in close() }
            }
        }

        private var active: Bool { lock.withLock { !cancelled } }

        private func installConnection(_ next: PxcConnection) -> Bool {
            let previous: PxcConnection? = lock.withLock {
                guard !cancelled else { return nil }
                let old = connection
                connection = next
                return old
            }
            previous?.close()
            return active
        }

        private func clearConnection(_ target: PxcConnection) {
            lock.withLock {
                if connection === target { connection = nil }
            }
        }

        private func closeCurrentConnection() {
            let current = lock.withLock { () -> PxcConnection? in
                let old = connection
                connection = nil
                return old
            }
            current?.close()
        }

        private func sleepWhileActive(_ seconds: TimeInterval) {
            let deadline = ProcessInfo.processInfo.systemUptime + seconds
            while active {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 { break }
                Thread.sleep(forTimeInterval: min(remaining, 0.05))
            }
        }

        func cancel() {
            let current = lock.withLock { () -> PxcConnection? in
                cancelled = true
                let old = connection
                connection = nil
                return old
            }
            current?.close()
        }

        func append(_ data: Data, keyframe: Bool) {
            let (accepted, needsKeyframe) = lock.withLock {
                guard !cancelled, acceptingFrames else { return (false, false) }
                if queued >= 6 {
                    let request = !skipping
                    skipping = true
                    return (false, request)
                }
                guard !skipping || keyframe else { return (false, false) }
                skipping = false
                queued += 1
                return (true, false)
            }
            if needsKeyframe { requestKeyframe() }
            guard accepted else { return }
            queue.async { [self] in
                defer { lock.withLock { queued -= 1 } }
                guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
                decode(data, keyframe: keyframe)
            }
        }

        /// waitingForIDR 期间每一帧都被丢弃且不留日志，是「通道已通、首帧发不出」的隐蔽原因。
        /// 每 5 秒最多提示一次，并指出缺的是哪一项。
        private func noteWaitingForIDR(parametersComplete: Bool, keyframe: Bool, unitCount: Int) {
            let now = ProcessInfo.processInfo.systemUptime
            let shouldLog = lock.withLock { () -> Bool in
                guard now - lastIDRNotice >= 5 else { return false }
                lastIDRNotice = now
                return true
            }
            guard shouldLog else { return }
            var missing: [String] = []
            if !parametersComplete { missing.append("SPS/PPS 未齐") }
            if !keyframe { missing.append("本帧不是关键帧") }
            if unitCount == 0 { missing.append("没有可解码 NAL") }
            onLog("等待首个 IDR 才建解码器：\(missing.joined(separator: "，"))")
        }

        private func decode(_ data: Data, keyframe: Bool) {
            autoreleasepool {
                do {
                    var picture: [Data] = []
                    for unit in try AnnexB.units(in: data) {
                        if VideoCodec.h264.parameterSet(unit) != nil {
                            if parameters.absorb(unit) { waitingForIDR = true }
                        } else { picture.append(unit) }
                    }
                    if waitingForIDR {
                        guard parameters.isComplete, keyframe, !picture.isEmpty else {
                            noteWaitingForIDR(parametersComplete: parameters.isComplete,
                                              keyframe: keyframe, unitCount: picture.count)
                            return
                        }
                        guard ProcessInfo.processInfo.systemUptime - lastCodecFailure >= 0.5 else {
                            requestKeyframe()
                            return
                        }
                        decoder?.invalidate()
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
                    try decoder.decode(AnnexB.lengthPrefixed(picture),
                        presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000), isKeyframe: keyframe)
                    decoder.waitForFrames()
                    let (image, error) = lock.withLock {
                        defer { decoded = nil; decodeError = nil }
                        return (decoded, decodeError)
                    }
                    if let error { throw error }
                    if let image { latest = image }
                } catch {
                    decoder?.invalidate()
                    decoder = nil
                    lock.withLock { decoded = nil; decodeError = nil }
                    waitingForIDR = true
                    logCodecFailure("解码", error)
                    requestKeyframe()
                }
            }
        }

        private func encode(_ image: CVPixelBuffer, at now: Double, forceKeyframe: Bool) -> H264EncodedFrame? {
            autoreleasepool {
                do {
                    if encoder == nil {
                        guard now - lastCodecFailure >= 0.5 else { return nil }
                        encoder = try H264Encoder(width: encodeWidth, height: encodeHeight,
                                                  fps: effectiveFps, bitrate: effectiveBitrate) { [weak self] result in
                            guard let self else { return }
                            self.lock.withLock { self.encoded = result }
                        }
                        lastKeyframe = -.infinity
                    }
                    guard let encoder else { return nil }
                    let stamp = CMTime(seconds: now, preferredTimescale: 1_000_000)
                    try encoder.encode(try fittedImage(image), presentationTime: stamp,
                                       forceKeyframe: forceKeyframe || lastKeyframe == -.infinity)
                    encoder.complete()
                    let result = lock.withLock {
                        defer { encoded = nil }
                        return encoded
                    }
                    let frame = try result?.get()
                    if frame?.isKeyframe == true { lastKeyframe = now }
                    return frame
                } catch H264EncoderError.frameDropped {
                    return nil
                } catch {
                    encoder?.invalidate()
                    encoder = nil
                    lastKeyframe = -.infinity
                    lock.withLock { encoded = nil }
                    logCodecFailure("编码", error)
                    return nil
                }
            }
        }

        private func fittedImage(_ image: CVPixelBuffer) throws -> CVPixelBuffer {
            let width = encodeWidth, height = encodeHeight
            if CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height { return image }
            let buffer: CVPixelBuffer
            if let existing = scaledBuffer, scaledBufferSize == (width, height) {
                buffer = existing
            } else {
                var created: CVPixelBuffer?
                let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                                 [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &created)
                guard status == kCVReturnSuccess, let created else {
                    throw ConfigurationError("无法分配\(profile.label)缩放画面（\(status)）")
                }
                scaledBuffer = created
                scaledBufferSize = (width, height)
                buffer = created
            }
            let source = CIImage(cvPixelBuffer: image)
            let scale = min(CGFloat(width) / source.extent.width, CGFloat(height) / source.extent.height)
            let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let positioned = scaled.transformed(by: CGAffineTransform(
                translationX: (CGFloat(width) - scaled.extent.width) / 2,
                y: (CGFloat(height) - scaled.extent.height) / 2))
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            var output = positioned.composited(over: CIImage(color: .black)).cropped(to: bounds)
            if profile.roundedCorners, let mask = roundedMask(bounds: bounds),
               let blended = CIFilter(name: "CIBlendWithAlphaMask", parameters: [
                   kCIInputImageKey: output,
                   kCIInputMaskImageKey: mask,
                   kCIInputBackgroundImageKey: CIImage(color: .black).cropped(to: bounds)
               ])?.outputImage {
                output = blended
            }
            compositor.render(output, to: buffer, bounds: bounds,
                              colorSpace: CGColorSpaceCreateDeviceRGB())
            return buffer
        }

        /// 圆角遮罩（`CIRoundedRectangleGenerator`）。
        /// 环境缺少该 filter 时返回 nil，调用方回落到直角输出，不阻断投屏。
        private func roundedMask(bounds: CGRect) -> CIImage? {
            guard let generator = CIFilter(name: "CIRoundedRectangleGenerator") else { return nil }
            generator.setValue(CIVector(cgRect: bounds), forKey: "inputExtent")
            generator.setValue(profile.cornerRadius, forKey: "inputRadius")
            generator.setValue(CIColor.white, forKey: "inputColor")
            return generator.outputImage
        }

        private func logCodecFailure(_ stage: String, _ error: Error) {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastCodecFailure > 4 {
                // 样本二进制里福特走独立措辞：「福特视频处理失败：」，其余车型沿用 label+阶段。
                if profile.roundedCorners {
                    onLog("福特视频处理失败：\(error.localizedDescription)")
                } else {
                    onLog("\(profile.label)\(stage)恢复：\(error.localizedDescription)")
                }
            }
            lastCodecFailure = now
        }

        private func report(_ message: String) {
            guard active, message != status else { return }
            status = message
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                self.onState(message)
            }
        }

        func close() {
            lock.withLock { acceptingFrames = false }
            closeCurrentConnection()
            decoder?.invalidate()
            decoder = nil
            encoder?.invalidate()
            encoder = nil
            scaledBuffer = nil
            scaledBufferSize = (0, 0)
            latest = nil
        }
    }
}
