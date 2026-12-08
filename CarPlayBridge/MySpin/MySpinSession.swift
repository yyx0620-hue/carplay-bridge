//
//  MySpinSession.swift
//  DucatiMirror
//
//  TCP screen session with the dash. The phone is the TCP CLIENT (confirmed on
//  Ducati): connect to hostname:port from the UDP discovery, run the handshake,
//  then serve JPEG frames on demand (one FramebufferUpdate per request).
//
//  Handshake (verified against /tmp/airportSniffhEUgdY.cap):
//    dash -> type 1  ClientProtocolVersion (v2.0.9)
//    phone -> type 2 ServerProtocolAck
//    dash -> type 11 ClientInit
//    phone -> type 12 ServerInitAck
//    phone -> type 14 ServerInit ("iOS")
//    phone -> type 18 ServerInitDone
//    dash -> type 17 ClientInitDone      (handshake complete)
//

import Foundation
import Network

protocol MySpinSessionDelegate: AnyObject {
    func session(_ s: MySpinSession, log: String)
    func session(_ s: MySpinSession, state: MySpinSession.State)
    /// Request a fresh JPEG frame. Called on the frame queue when the dash asks.
    func session(_ s: MySpinSession, jpegForFrameOfSize width: Int, height: Int) -> Data?
    func session(_ s: MySpinSession, keyCode: UInt8, action: UInt16)
}

final class MySpinSession {
    enum State: String {
        case idle, connecting, handshake, streaming, disconnected, error
    }

    weak var delegate: MySpinSessionDelegate?

    /// 回调派发队列。主 App 用主队列；录屏扩展里没有可靠的 main runloop，
    /// 传自己的串行队列（见 MirrorPipeline）。
    var callbackQueue: DispatchQueue = .main

    private(set) var state: State = .idle {
        didSet { callbackQueue.async { self.delegate?.session(self, state: self.state) } }
    }

    private var connection: NWConnection?
    private let q = DispatchQueue(label: "mirror.session", qos: .userInitiated)
    private let frameQ = DispatchQueue(label: "mirror.frames", qos: .userInitiated)
    private var pingTimer: DispatchSourceTimer?
    private var pingCounter: UInt32 = 1

    // 自动重试：车机同一时间只服务一个客户端，原厂 App 占着会话时会立刻
    // dash closed connection。这里在握手阶段被关闭时自动重连，给用户时间
    // 去彻底退出原厂 App。
    private var retryHost: String?
    private var retryPort: Int = 7195
    private var retryCount = 0
    private let maxAutoRetry = 12
    private var retryWork: DispatchWorkItem?

    // A small receive buffer to reassemble TCP segments into 9-byte-header packets.
    private var rxBuffer = Data()

    // MARK: Connect

    func connect(host: String, port: Int) {
        cancelRetry()
        retryHost = host
        retryPort = port
        retryCount = 0
        establish(host: host, port: port)
    }

    /// 真正发起一次 TCP 连接。重试时也走这里，不重置 retryCount。
    private func establish(host: String, port: Int) {
        state = .connecting
        log("connecting to \(host):\(port) ...")
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host),
                                           port: NWEndpoint.Port(integerLiteral: UInt16(port)))
        let conn = NWConnection(to: endpoint, using: .tcp)
        self.connection = conn
        conn.stateUpdateHandler = { [weak self] st in
            guard let self = self else { return }
            switch st {
            case .ready:
                self.log("TCP connected")
                self.state = .handshake
                self.startPings()
                self.receiveLoop()
                // The dash speaks first (type 1). We wait for it.
            case .failed(let e):
                self.log("TCP failed: \(e)")
                self.fail()
            case .cancelled:
                self.log("TCP cancelled")
                if self.state != .error { self.state = .disconnected }
            default:
                break
            }
        }
        conn.start(queue: q)
    }

    /// 握手阶段被车机关闭 → 延迟自动重连，并提示用户退出原厂 App。
    private func scheduleRetry() {
        guard retryCount < maxAutoRetry, let h = retryHost else {
            log("已重试 \(retryCount) 次仍被车机拒绝——请彻底退出原厂 Ducati Connect App 后重试")
            state = .error
            return
        }
        retryCount += 1
        if retryCount == 1 {
            log("车机拒绝了连接：请先彻底退出原厂 Ducati Connect App（从多任务上划掉）")
        }
        log("自动重连 \(retryCount)/\(maxAutoRetry) …")
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, let host = self.retryHost else { return }
            self.establish(host: host, port: self.retryPort)
        }
        retryWork = work
        q.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func cancelRetry() {
        retryWork?.cancel()
        retryWork = nil
    }

    func disconnect() {
        cancelRetry()
        stopPings()
        connection?.cancel()
        connection = nil
        rxBuffer.removeAll()
        pingCounter = 1
    }

    private func fail() {
        state = .error
        stopPings()
        connection?.cancel()
        connection = nil
    }

    // MARK: Receive loop

    private func receiveLoop() {
        guard let conn = connection else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let error = error {
                self.log("receive error: \(error)")
                self.fail()
                return
            }
            if let data = data, !data.isEmpty {
                self.rxBuffer.append(data)
                self.drainPackets()
            }
            if isComplete {
                self.log("dash closed connection")
                self.stopPings()
                // 握手还没完成就被关 = 车机会话被原厂 App 占用 → 自动重连。
                // 已 streaming 后被关则视为正常断开，不重试。
                if self.state == .handshake {
                    self.scheduleRetry()
                } else {
                    self.state = .disconnected
                }
                return
            }
            self.receiveLoop()
        }
    }

    private func drainPackets() {
        while rxBuffer.count >= MySpinFraming.headerSize {
            let b = [UInt8](rxBuffer.prefix(MySpinFraming.headerSize))
            var len: UInt32 = 0
            for i in 0..<4 { len |= UInt32(b[5 + i]) << UInt32(8 * i) }
            let total = MySpinFraming.headerSize + Int(len)
            guard rxBuffer.count >= total else { break } // wait for more TCP bytes
            let frame = rxBuffer.prefix(total)
            rxBuffer.removeSubrange(0..<total)
            if let (type, payload) = try? MySpinFraming.parse(Data(frame)) {
                handle(type: type, payload: payload)
            }
        }
    }

    // MARK: Packet handlers

    private var dashInit = ClientInit()
    private var screenId: UInt32 = 0

    private func handle(type: MySpinType, payload: Data) {
        switch type {
        case .clientProtocolVersion:
            var r = WireReader(payload)
            let maj = (try? r.u16()) ?? 0, min = (try? r.u16()) ?? 0, rev = (try? r.u16()) ?? 0
            log("dash protocol \(maj).\(min).\(rev)")
            send(MySpinBuild.serverProtocolAck())

        case .clientInit:
            do {
                dashInit = try ClientInit.parse(payload)
                log("dash screen \(dashInit.width)x\(dashInit.height), JPEG=\(dashInit.supportsJPEG), fmt=\(dashInit.pixelFormat)")
                // Ack, then our init triplet.
                send(MySpinBuild.serverInitAck())
                send(MySpinBuild.serverInit(os: "iOS"))
                send(MySpinBuild.serverInitDone())
            } catch {
                log("ClientInit parse failed: \(error)")
            }

        case .clientInitDone:
            var r = WireReader(payload)
            let ok = (try? r.u8()) ?? 0
            log("ClientInitDone=\(ok) -> streaming")
            state = .streaming
            sendClock()

        case .framebufferUpdateRequest:
            var r = WireReader(payload)
            screenId = (try? r.u32()) ?? screenId
            serveFrame()

        case .overrideCompression:
            var r = WireReader(payload)
            let comp = (try? r.u32()) ?? 1
            log("dash forced compression \(comp)")
            send(MySpinBuild.overrideCompressionAck())

        case .ping:
            var r = WireReader(payload)
            let v = (try? r.u32()) ?? 0
            send(MySpinBuild.ping(v, ack: true))

        case .pingAck:
            break

        case .clientCustomData:
            parseCustomData(payload)

        case .clientState:
            var r = WireReader(payload)
            let t = (try? r.u8()) ?? 0
            let v = (try? r.u8()) ?? 0
            if t == 3 { log(v > 0 ? "dash: frames suspended" : "dash: frames resumed") }
            if t == 4 { log(v > 0 ? "dash: screen visible" : "dash: screen hidden") }

        case .clientSettings, .setMaxFrameSize, .positionInformation, .vehicleData, .oemData, .request:
            break // not needed for a frame-only mirror

        default:
            break
        }
    }

    private func parseCustomData(_ payload: Data) {
        var r = WireReader(payload)
        guard let kind = try? r.u8() else { return }
        if kind == 5 { // handlebar key
            let action = (try? r.u16()) ?? 0
            let key = (try? r.u8()) ?? 0
            log("key \(key) action \(action)")
            self.callbackQueue.async {
                self.delegate?.session(self, keyCode: key, action: action)
            }
        }
    }

    // MARK: Frame serving

    private func serveFrame() {
        frameQ.async { [weak self] in
            guard let self = self, self.state == .streaming else { return }
            let w = Int(self.dashInit.width), h = Int(self.dashInit.height)
            guard let jpeg = self.delegate?.session(self, jpegForFrameOfSize: w, height: h), !jpeg.isEmpty else {
                return
            }
            let packet = MySpinBuild.framebufferUpdate(
                screen: self.screenId,
                width: self.dashInit.width, height: self.dashInit.height,
                dash: self.dashInit, compression: 1, jpeg: jpeg) // 1 = JPEG
            self.send(packet)
        }
    }

    private func sendClock() {
        let now = UInt64(Date().timeIntervalSince1970)
        send(MySpinBuild.clock(subtype: 4, seconds: now))  // UTC
        send(MySpinBuild.clock(subtype: 6, seconds: now))  // local
    }

    // MARK: Pings

    private func startPings() {
        stopPings()
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 0.5, repeating: 0.5)
        t.setEventHandler { [weak self] in
            guard let self = self, self.connection != nil else { return }
            let c = self.pingCounter
            self.pingCounter &+= 1
            self.send(MySpinBuild.ping(c))
        }
        t.resume()
        pingTimer = t
    }

    private func stopPings() {
        pingTimer?.cancel()
        pingTimer = nil
    }

    // MARK: Send

    private func send(_ data: Data) {
        guard let conn = connection else { return }
        conn.send(content: data, completion: .idempotent)
    }

    private func log(_ s: String) {
        print("[session] \(s)")
        callbackQueue.async { self.delegate?.session(self, log: s) }
    }
}
