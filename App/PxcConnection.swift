import Foundation

/// 春风 CFMOTO 仪表（MotoPlay / EasyConn / PXC）会话。
///
/// 拓扑和台铃/极核不同，是官方 APP 实车抓包确认的那一套：
/// 1. 手机是服务端，监听 10920（视频）/10921（媒体）/10922（控制）；
/// 2. 手机向 仪表:10930 发一次探测帧（0x70000010），仪表回 {"status":true} 后手机主动断开；
/// 3. 仪表反过来连回手机的三个端口，在 10922 上驱动控制握手（通道选择、身份、SN 校验）；
/// 4. 10921 上仪表下发采集配置与开流请求，10920 上仪表用 114 逐帧"拉"裸 H.264。
final class PxcConnection: @unchecked Sendable {
    struct MediaSize: Equatable {
        let width: Int
        let height: Int
        let fps: Int
    }

    /// 端口方案。
    ///
    /// 春风实测拓扑见类注释：视频 10920 / 媒体 10921 / 控制 10922 / 探测 10930。
    /// 福特亿连（Ford / Yilian）与春风同属 PXC 协议族，帧格式、命令字、握手顺序、
    /// 反连方向全部一致，只有视频与媒体两个端口不同（10710 / 10711）。
    struct PortPlan: Equatable, Sendable {
        let video: UInt16
        let media: UInt16
        let control: UInt16
        let probe: UInt16

        /// 春风 MotoPlay / EasyConn。
        static let standard = PortPlan(video: 10920, media: 10921, control: 10922, probe: 10930)

        /// 福特亿连：仅视频/媒体换口，控制与探测沿用。
        /// 依据：TDSCarKit 的 sub_100089984 立即数 0x29D6(10710)/0x29D7(10711)
        /// 与同一函数内的 PXC 命令字 0x10010/0x103E0/0x10690/0x70000000 并存。
        static let yilian = PortPlan(video: 10710, media: 10711, control: 10922, probe: 10930)
    }

    private enum Command {
        static let channelControl: UInt32 = 0x10000
        static let channelData: UInt32 = 0x20000
        static let clientInfo: UInt32 = 0x10010
        static let querySpeed: UInt32 = 0x10690
        static let checkSN: UInt32 = 0x103e0
        static let heartbeat: UInt32 = 0x70000000
        static let probe: UInt32 = 0x70000010
        static let probeAck: UInt32 = 0x70000011

        static let configCapture: UInt16 = 16
        static let getVersion: UInt16 = 48
        static let mediaHeartbeat: UInt16 = 64
        static let configExtend: UInt16 = 96
        static let dataStart: UInt16 = 112
        static let dataNext: UInt16 = 114
        /// 车机（显示端）回传的屏幕触摸。命令号取自 libEPSDK 的
        /// `CarbitEPSDK::EPHardwareAuth::getScreenTouchCmd()`
        /// （0x1af730: `mov w0, #0x20; ret`）。
        static let screenTouch: UInt16 = 0x20
    }

    private let localIP: String
    private var targetIP: String
    private let ports: PortPlan
    private var probePort: UInt16
    private var discoveryPackage: String?
    private let discoversEasyConn: Bool
    /// true = 车机连本机热点（iPhone 开热点，车机加入）。
    /// 此时不需要也不应该主动探测，只监听等车机连入，且来源 IP 不可预知。
    private let awaitsDashboard: Bool
    private let phone: TailingPhoneInfo
    private let dashboard: String
    private let identityProvider: () throws -> TailingIdentity
    private let log: (String) -> Void

    private let condition = NSCondition()
    private var resources: [TailingSocket] = []
    private var closed = false
    private var failure: Error?
    private var identity: TailingIdentity?
    private var huid: String?
    private var video: TailingSocket?
    private var configured = false
    private var mediaStarted = false
    private var frameRequested = false
    /// 车机累计发来的 0x72 拉帧次数。只用于诊断「车机是否在要画面」。
    private var frameRequestCount = 0
    private var negotiated = MediaSize(width: 800, height: 384, fps: 30)
    private var framesSent = 0
    /// 车机在媒体通道回传的触摸：action 1/2/3（5 为取消），x/y 是车机像素坐标。
    /// 只在车机反连、媒体通道已通时出现，不参与握手判定。
    var onTouch: ((_ action: Int, _ x: Int, _ y: Int) -> Void)?

    init(localIP: String, targetIP: String, phone: TailingPhoneInfo, dashboard: String,
         identityProvider: @escaping () throws -> TailingIdentity = TailingIdentity.load,
         discoversEasyConn: Bool = false,
         awaitsDashboard: Bool = false,
         ports: PortPlan = .standard,
         log: @escaping (String) -> Void) {
        self.discoversEasyConn = discoversEasyConn
        self.awaitsDashboard = awaitsDashboard
        self.ports = ports
        self.probePort = ports.probe
        self.localIP = localIP
        self.targetIP = targetIP
        self.phone = phone
        self.dashboard = dashboard
        self.identityProvider = identityProvider
        self.log = log
    }

    /// 仪表在媒体配置里要求的实际编码尺寸（已按 16 对齐）。
    var mediaSize: MediaSize {
        condition.lock(); defer { condition.unlock() }
        return negotiated
    }

    /// iPhone 个人热点是固定 172.20.10.0/28，客户端从 .2 起。
    /// 用户填了地址就先试它，然后再扫一遍整段，避免填错就彻底连不上。
    static func hotspotCandidates(_ configured: String) -> [String] {
        var list: [String] = []
        let trimmed = configured.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty, trimmed != TailingSocket.anyAddress, trimmed.contains(".") { list.append(trimmed) }
        for host in 2...14 {
            let address = "172.20.10.\(host)"
            if !list.contains(address) { list.append(address) }
        }
        return list
    }

    /// 探测端口是否有人监听。只做 TCP 连接，不发协议数据。
    static func reachable(_ address: String, port: UInt16) -> Bool {
        guard let socket = try? TailingSocket.create() else { return false }
        defer { socket.close() }
        do {
            try socket.connect(localIP: TailingSocket.anyAddress, remoteIP: address, port: port, timeout: 0.4)
            return true
        } catch {
            return false
        }
    }

    /// 由本机 IP 推出来的仪表网关地址：春风仪表热点固定把仪表放在网关（.1）。
    static func gateway(for localIP: String) -> String? {
        var parts = localIP.split(separator: ".").map(String.init)
        guard parts.count == 4, Int(parts[3]) != nil else { return nil }
        parts[3] = "1"
        return parts.joined(separator: ".")
    }

    struct CaptureConfiguration {
        let size: MediaSize
        let reportedFPS: UInt32?
        let encoder: UInt32
        let extensionFlag: UInt8
    }

    static func captureConfiguration(_ body: Data) throws -> CaptureConfiguration {
        // The fork accepts older short configurations and unspecified FPS (zero).
        // Encoding is a peer protocol field, not a proven 0/2-only enumeration.
        guard body.count >= 4 else { throw TailingError.protocolFailure("仪表媒体配置缺少完整尺寸") }
        let width = Int(body.uint16LE(0)), height = Int(body.uint16LE(2))
        guard (240...1920).contains(width), (240...1080).contains(height) else {
            throw TailingError.protocolFailure("仪表媒体尺寸超出安全范围：\(width)×\(height)")
        }
        let reportedFPS = body.count >= 8 ? body.uint32LE(4) : nil
        let fps = reportedFPS.flatMap { (1...60).contains($0) ? Int($0) : nil } ?? (width == 800 && height == 386 ? 25 : 30)
        let encoder = body.count >= 12 ? body.uint32LE(8) : 2
        return CaptureConfiguration(size: MediaSize(width: width & ~1, height: height % 2 == 0 ? height : height + 1, fps: fps),
            reportedFPS: reportedFPS, encoder: encoder == 0 ? 2 : encoder,
            extensionFlag: body.count >= 30 ? body[body.startIndex + 29] : 0)
    }

    static func validatedMediaSize(_ body: Data) throws -> MediaSize {
        try captureConfiguration(body).size
    }

    func start() throws {
        if awaitsDashboard {
            // 亿连是「手机先探车机 10930，车机再回连手机 10922」。
            // 车机加入 iPhone 热点后 IP 由热点分配，事先不知道，所以先扫一遍热点子网。
            let candidates = Self.hotspotCandidates(targetIP)
            log("\(dashboard) 热点模式：扫描 \(candidates.count) 个地址的 \(ports.probe) 找仪表")
            var found: String?
            for address in candidates {
                if Self.reachable(address, port: ports.probe) { found = address; break }
            }
            guard let hit = found else {
                throw TailingError.protocolFailure(CWL("热点子网里没有找到仪表。请确认车机已加入本机热点，并停在原厂无线亿联页面"))
            }
            targetIP = hit
            log("\(dashboard) 热点模式：仪表在 \(hit):\(ports.probe)，开始握手")
        } else if discoversEasyConn {
            if let endpoint = EasyConnDiscovery.find(expected: targetIP.isEmpty ? nil : targetIP) {
                targetIP = endpoint.address; probePort = endpoint.port; discoveryPackage = endpoint.package
                log("EasyConn mDNS：\(endpoint.address):\(endpoint.port)，\(endpoint.package)")
            } else {
                if targetIP.isEmpty { targetIP = Self.gateway(for: localIP) ?? "" }
                log("EasyConn 未发现 mDNS，尝试用户地址/网关的 10930 完整握手；失败不会视为已找到仪表")
            }
            guard !targetIP.isEmpty, targetIP != localIP else { throw TailingError.protocolFailure("未找到仪表地址") }
        }
        let loaded = try identityProvider()
        condition.lock(); identity = loaded; condition.unlock()

        // 车机连手机热点时，车机拿到的 IP 由热点分配，事先不知道；
        // 绑 0.0.0.0 才能在任何本机地址上收到车机的回连。
        let listenIP = awaitsDashboard ? TailingSocket.anyAddress : localIP
        var listeners: [(UInt16, TailingSocket)] = []
        for port in [ports.control, ports.media, ports.video] {
            let server = try tracked(TailingSocket.create())
            try server.listen(localIP: listenIP, port: port)
            listeners.append((port, server))
        }
        for (port, server) in listeners {
            DispatchQueue.global(qos: .userInitiated).async { [self] in accept(server, port: port) }
        }
        let localAddresses = ReceiverConfiguration.localIPv4Addresses().joined(separator: " / ")
        log("\(dashboard) 本机 IPv4：\(localAddresses.isEmpty ? "无（热点未开启？）" : localAddresses)")
        log("\(dashboard) TCP 已监听 \(listenIP):\(ports.control)/\(ports.media)/\(ports.video)"
            + "（\(awaitsDashboard ? "热点模式·等车机连入" : "亿连模式·主动探测 \(targetIP)")）")

        try probe()

        let deadline = Date().addingTimeInterval(20)
        condition.lock()
        defer { condition.unlock() }
        while !closed && failure == nil && (huid == nil || !configured || !mediaStarted || video == nil) {
            if !condition.wait(until: deadline) {
                // 三态（HUID 身份 / 0x10 媒体配置 / 0x40 开流 / 视频通道）合并成一个超时，
                // 不打印快照就无法判断断在哪一步。
                log("\(dashboard) 协商超时快照：HUID=\(huid == nil ? "未收到" : "已收到")，媒体配置=\(configured ? "已回 17" : "未收到 0x10")，开流=\(mediaStarted ? "已回 113" : "未收到 0x40")，视频通道=\(video == nil ? "未回连" : "已连接")，拉帧=\(frameRequestCount) 次")
                throw TailingError.timeout("仪表未完成媒体协商，请确认仪表停在「手机互联」页面并退出官方投屏")
            }
        }
        try checkLocked()
        log("\(dashboard) 媒体协商完成，\(negotiated.width)×\(negotiated.height)@\(negotiated.fps)，等待仪表逐帧请求")
    }

    private func probe() throws {
        var lastError: Error?
        for attempt in 1...4 {
            do {
                let socket = try TailingSocket.create()
                defer { socket.close() }
                try socket.connect(localIP: localIP, remoteIP: targetIP, port: probePort, timeout: 3)
                let body = try Self.probeBody(ports: ports, discoveryPackage: discoveryPackage, phone: phone)
                try socket.write(TailingProtocol.control(Command.probe, payload: body))
                let reply = try TailingProtocol.readControl { try socket.readExactly($0, timeout: 4) }
                let text = String(data: reply.payload, encoding: .utf8) ?? ""
                log("\(dashboard) 探测#\(attempt) ← 0x\(String(format: "%08x", reply.command)) \(text)")
                guard reply.command == Command.probeAck, try TailingProtocol.object(reply.payload)["status"] as? Bool == true else {
                    throw TailingError.protocolFailure("仪表拒绝了投屏探测：\(text)")
                }
                log("\(dashboard) 仪表同意投屏，正在等它回连 \(ports.control)/\(ports.media)/\(ports.video)")
                return
            } catch {
                lastError = error
                log("\(dashboard) 探测仪表\(targetIP):\(probePort) 第 \(attempt) 次失败：\(error.localizedDescription)")
                if let tailing = error as? TailingError, case .system(_, let code) = tailing, code == EPERM {
                    log("系统拒绝访问局域网（EPERM）。请到 iPhone「设置 → 隐私与安全性 → 本地网络」把 My Carplay 打开后重试。")
                }
                if attempt < 4 { Thread.sleep(forTimeInterval: 1.2) }
            }
        }
        throw lastError ?? TailingError.timeout("探测仪表")
    }

    /// 探测帧请求体。
    ///
    /// 福特亿连（`TDSCarKit`）在 `0x1000CE8E8` 处取 `0x10026B4F0` 起 **65 字节**的固定字面量，
    /// 长度由 `0x1000CE8F8 MOV X0,#0xD000000000000041` 给死，随后 `0x1000CE90C`
    /// `MOV W0,#0x70000010` 直接发出——`phoneType` 是 `iOS`、`packageName` 是
    /// `com.skymotor.wujie`，且保留 JSON 里的换行与 `" : "` 空格排版。
    /// 复刻侧若用 `JSONSerialization` 现拼，字节序列与样本不同，故此处按字节对齐。
    ///
    /// 春风（`PortPlan.standard`）没有对应样本可依，保持原来的动态拼装。
    private static func probeBody(ports: PortPlan,
                                  discoveryPackage: String?,
                                  phone: TailingPhoneInfo) throws -> Data {
        guard ports == PortPlan.yilian else {
            return try TailingProtocol.json(["phoneType": "Android",
                                             "packageName": discoveryPackage ?? phone.package])
        }
        return Data("""
        {
          "packageName" : "com.skymotor.wujie",
          "phoneType" : "iOS"
        }
        """.utf8)
    }

    // MARK: - 反向连接

    private func accept(_ server: TailingSocket, port: UInt16) {
        do {
            while true {
                let socket = try tracked(server.accept(remoteIP: awaitsDashboard ? nil : targetIP) { peer in
                    self.log("\(self.dashboard) TCP\(port) 收到连接，来源 \(peer)")
                })
                log("\(dashboard) ★ 仪表回连 TCP\(port)（\(awaitsDashboard ? "热点模式，来源已记录" : "来自 \(targetIP)")）")
                if port == ports.video {
                    condition.lock()
                    if video == nil && !closed { video = socket; condition.broadcast() }
                    else { socket.close() }
                    condition.unlock()
                }
                DispatchQueue.global(qos: .userInitiated).async { [self] in serve(socket, port: port) }
            }
        } catch { fail(error) }
    }

    private func serve(_ socket: TailingSocket, port: UInt16) {
        do {
            if port == ports.control {
                var readingHeader = true
                while true {
                    let request = try TailingProtocol.readControl { count in
                        defer { readingHeader = false }
                        return try socket.readExactly(count, waitForFirstByte: readingHeader)
                    }
                    readingHeader = true
                    try control(socket, request)
                }
            } else {
                var readingHeader = true
                while true {
                    let request = try TailingProtocol.readAuxiliary { count in
                        defer { readingHeader = false }
                        return try socket.readExactly(count, waitForFirstByte: readingHeader)
                    }
                    readingHeader = true
                    try media(socket, port: port, request)
                }
            }
        } catch {
            if let tailing = error as? TailingError, case .closed = tailing { return }
            if !isClosed { log("\(dashboard) TCP\(port) 链路中断：\(error.localizedDescription)") }
            fail(error)
        }
    }

    // MARK: - 控制面

    private func control(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        switch request.command {
        case Command.channelControl:
            try reply(socket, request.command, payload: Data())
        case Command.channelData:
            try reply(socket, request.command, payload: Data())
        case Command.clientInfo:
            try clientInfo(socket, request)
        case Command.querySpeed:
            log("\(dashboard) 仪表查询链路速度：\(String(data: request.payload, encoding: .utf8) ?? "")")
            try reply(socket, request.command, payload: Data())
        case Command.checkSN:
            try checkSerialNumber(socket, request)
        case Command.heartbeat:
            try reply(socket, request.command, payload: Data())
            // 样本 sub_10001D4EC 的 case 0x70000000：应答 0x70000001 之后，
            // 0x10001D7D8 处 sub_100181330(5.0) 固定停 5 秒才进入下一轮读帧。
            Thread.sleep(forTimeInterval: 5.0)
        default:
            let head = request.payload.prefix(180)
            let hex = head.map { String(format: "%02x", $0) }.joined(separator: " ")
            log(String(format: "\(dashboard) 控制通道未命名命令 0x%08x（%d 字节）hex=%@",
                       request.command, request.payload.count, hex))
            if let text = String(data: request.payload.prefix(600), encoding: .utf8), !text.isEmpty {
                log("\(dashboard) 未命名命令载荷文本：\(text)")
            }
            // 未知命令先按「请求-应答」模式回空，避免车机停在等待应答上。
            try? reply(socket, request.command, payload: Data())
        }
    }

    private func clientInfo(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        let encoded = String(data: request.payload, encoding: .utf8) ?? ""
        log("\(dashboard) ★ 仪表自报身份：\(encoded.prefix(240))")
        guard let object = try? TailingProtocol.object(request.payload) else {
            log("\(dashboard) 仪表身份不是 JSON，跳过")
            return
        }
        let name = (object["HUName"] ?? object["huName"]).map { "\($0)" } ?? "-"
        guard let huid = (object["HUID"] ?? object["huid"]).map({ "\($0)" }), !huid.isEmpty else {
            throw TailingError.protocolFailure("仪表自报身份缺少 HUID")
        }
        condition.lock(); let identity = self.identity; condition.unlock()
        guard let identity else { throw TailingError.closed }
        let signature = try identity.sign(huid)
        let replyObject: [String: Any] = [
            "pxcVersion": "1.0.2",
            "phoneUUID": identity.phoneID,
            "phoneBrand": "Apple",
            "phoneModel": phone.model,
            "phoneOsVersion": phone.systemVersion,
            "phoneOs": "iOS",
            "package": phone.package,
            "versionCode": phone.versionCode,
            "token": 0,
            "pubkey": try identity.publicKey().base64EncodedString(),
            "encryptedHUID": signature.base64EncodedString(),
            "bluetoothName": "My Carplay",
            "supportH264IFrame": true,
            "supportFunction": 0,
            "appVersionFingerPrint": "mycarplay"
        ]
        try reply(socket, request.command, payload: try TailingProtocol.json(replyObject))
        condition.lock()
        self.huid = huid
        condition.broadcast()
        condition.unlock()
        let channel = object["channel"].map { "\($0)" } ?? "-"
        let flavor = object["flavor"].map { "\($0)" } ?? "-"
        log("\(dashboard) 仪表型号=\(name) HUID=\(huid) channel=\(channel) flavor=\(flavor)，已回应本机 RSA 身份")
    }

    private func checkSerialNumber(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        let text = String(data: request.payload, encoding: .utf8) ?? ""
        let object = (try? TailingProtocol.object(request.payload)) ?? [:]
        let sn = object["sn"].map { "\($0)" } ?? ""
        log("\(dashboard) SN 校验：\(text)")
        try reply(socket, request.command, payload: Data())
        let result: [String: Any] = ["isOk": true, "errCode": 0, "errMsg": "", "id": sn, "client_set": "easy_conn"]
        try socket.write(TailingProtocol.control(0x201c0, payload: try TailingProtocol.json(result)))
        log("\(dashboard) → SN 校验通过")
    }

    private func reply(_ socket: TailingSocket, _ command: UInt32, payload: Data) throws {
        try socket.write(TailingProtocol.control(command &+ 1, payload: payload))
    }

    // MARK: - 媒体面

    private func media(_ socket: TailingSocket, port: UInt16, _ request: TailingProtocol.Auxiliary) throws {
        switch request.command {
        case Command.configCapture:
            let body = request.payload
            log("\(dashboard) 媒体配置 command=16，长度=\(body.count)，原始字节=\(body.prefix(64).map { String(format: "%02x", $0) }.joined())")
            let capture = try Self.captureConfiguration(body)
            let size = capture.size
            let width = Int(body.uint16LE(0)), height = Int(body.uint16LE(2))
            let fps = size.fps, encoder = capture.encoder
            let ext = capture.extensionFlag
            let alignedWidth = size.width, alignedHeight = size.height
            condition.lock()
            let changed = configured && (negotiated.width != size.width || negotiated.height != size.height)
            condition.unlock()
            guard !changed else { throw TailingError.protocolFailure("仪表会话内媒体尺寸发生变化，请重新连接") }
            var payload = Data()
            payload.appendLE(encoder)
            payload.appendLE(UInt16(alignedWidth))
            payload.appendLE(UInt16(alignedHeight))
            payload.append(ext)
            try socket.write(TailingProtocol.auxiliary(Command.configCapture + 1, token: request.token, payload: payload))
            condition.lock()
            negotiated = MediaSize(width: alignedWidth, height: alignedHeight, fps: fps > 0 ? fps : 30)
            configured = true
            condition.broadcast()
            condition.unlock()
            log("\(dashboard) 仪表要求 \(width)×\(height)，原始帧率=\(capture.reportedFPS.map(String.init) ?? "缺省")，帧率参考=\(fps)，回应编码字段=\(encoder) → 回 17（\(alignedWidth)×\(alignedHeight)）")
        case Command.getVersion:
            var payload = Data()
            payload.appendLE(UInt32(3))
            payload.appendLE(UInt32(1))
            try socket.write(TailingProtocol.auxiliary(Command.getVersion + 1, token: request.token, payload: payload))
        case Command.mediaHeartbeat:
            try socket.write(TailingProtocol.auxiliary(Command.mediaHeartbeat + 1, token: request.token, payload: Data()))
        case Command.configExtend:
            let payload = try TailingProtocol.json(["state": 0])
            try socket.write(TailingProtocol.auxiliary(Command.configExtend + 1, token: request.token, payload: payload))
            log("\(dashboard) 扩展采集配置 \(request.payload.count) 字节 → 回 97")
        case Command.dataStart:
            condition.lock()
            guard configured else { condition.unlock(); throw TailingError.protocolFailure("仪表在媒体配置前请求开流") }
            mediaStarted = true; condition.broadcast(); condition.unlock()
            try socket.write(TailingProtocol.auxiliary(Command.dataStart + 1, token: request.token, payload: Data()))
            log("\(dashboard) 仪表要求开流，已回 113（等待仪表逐帧拉画面）")
        case Command.dataNext:
            condition.lock()
            frameRequested = true
            frameRequestCount += 1
            let requestCount = frameRequestCount
            condition.broadcast()
            condition.unlock()
            // 车机到底有没有在要画面，只能靠这条判断；首条与每 60 条留痕，避免每帧刷屏。
            if requestCount == 1 || requestCount % 60 == 0 {
                log("\(dashboard) 车机拉帧请求第 \(requestCount) 次（0x72，\(request.payload.count) 字节）")
            }
        case Command.screenTouch:
            // 车机把显示端触摸回传：18 字节 = u16 事件 + u16 x + u16 y + 保留。
            // 依据 libEPSDK 的 CtrlMirror::handleScreenEvent（0x1d7064）：
            // `cmp w19,#0x12` 后 memcpy min(len,18)，再读 u16[0]、u32[2..5]、u16[6]。
            let body = request.payload
            let action = body.count >= 2 ? Int(body.uint16LE(0)) : -1
            let x = body.count >= 4 ? Int(body.uint16LE(2)) : -1
            let y = body.count >= 6 ? Int(body.uint16LE(4)) : -1
            log("\(dashboard) 车机触摸 action=\(action) x=\(x) y=\(y) 原始=\(body.map { String(format: "%02x", $0) }.joined())")
            onTouch?(action, x, y)
        default:
            // 视频端口收到非 0x72 的命令，是「通道通了却不出画面」的常见误配，
            // 按样本措辞单列，避免淹没在媒体通道的通用日志里。
            if port == ports.video {
                log(String(format: "\(dashboard) 视频通道收到 0x%04x（%d 字节），预期空载荷 0x72",
                           Int(request.command), request.payload.count))
            } else {
                log(String(format: "\(dashboard) 媒体通道 TCP%d 未命名命令 %d（%d 字节）",
                           Int(port), Int(request.command), request.payload.count))
            }
        }
    }

    // MARK: - 逐帧发送

    func waitForH264Request() throws {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(10)
        while !closed && failure == nil && !frameRequested {
            if !condition.wait(until: deadline) {
                // 超时时不留痕会让「卡在等拉帧」和「压根没在等」无法区分。
                log("\(dashboard) 等待视频拉帧请求超时：10 秒内没有收到 0x72")
                throw TailingError.timeout("等待仪表逐帧拉取画面")
            }
        }
        try checkLocked()
        frameRequested = false
    }

    func sendH264(_ accessUnit: Data) throws {
        guard accessUnit.count > 4, accessUnit.count <= 8 * 1_024 * 1_024,
              accessUnit.prefix(4) == Data([0, 0, 0, 1]) else {
            throw TailingError.protocolFailure("H.264 Annex B 帧无效或过长")
        }
        condition.lock()
        guard let socket = video, !closed else { condition.unlock(); throw TailingError.closed }
        condition.unlock()
        var packet = Data()
        packet.appendLE(UInt32(accessUnit.count))
        packet.append(accessUnit)
        do {
            try socket.write(packet)
        } catch {
            throw terminalError(or: TailingError.channel("发送 H.264", error))
        }
        condition.lock()
        let count = framesSent + 1
        framesSent = count
        condition.unlock()
        if count <= 5 || count % 60 == 0 {
            log("\(dashboard) 第 \(count) 帧 \(accessUnit.count) 字节 已送")
        }
    }

    private var isClosed: Bool { condition.lock(); defer { condition.unlock() }; return closed }

    func checkHealth() throws {
        condition.lock()
        defer { condition.unlock() }
        try checkLocked()
    }

    private func checkLocked() throws {
        if let failure { throw failure }
        if closed { throw TailingError.closed }
    }

    private func terminalError(or fallback: Error) -> Error {
        do { try checkHealth() } catch { return error }
        return fallback
    }

    private func tracked(_ socket: TailingSocket) throws -> TailingSocket {
        condition.lock()
        defer { condition.unlock() }
        if closed { socket.close(); throw TailingError.closed }
        resources.append(socket)
        return socket
    }

    private func fail(_ error: Error) {
        condition.lock()
        let shouldFail = !closed && failure == nil
        if shouldFail { failure = error }
        condition.unlock()
        if shouldFail { close() }
    }

    func close() {
        condition.lock()
        if closed { condition.unlock(); return }
        closed = true
        let sockets = resources
        resources.removeAll()
        condition.broadcast()
        condition.unlock()
        sockets.forEach { $0.close() }
    }
}
