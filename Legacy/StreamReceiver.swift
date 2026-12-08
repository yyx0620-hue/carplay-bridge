//
//  StreamReceiver.swift
//  CarPlayBridge
//
//  连 CarWithin 的局域网接收端（WebSocket ws://<iPhone>:9888/stream），
//  要一路 H.264/H.265 裸流出来。协议细节见 CarWithinProtocol.swift。
//
//  注意：CarWithin 必须先在自己 App 里「启动 CarPlay」并选「浏览器」输出，
//  这个端口才存在。它跑的是 iOS 私有接口，我们只是它的一个接收端。
//

import Foundation

final class StreamReceiver {

    enum State: String {
        case idle, connecting, open, closed, failed
    }

    var onLog: ((String) -> Void)?
    var onState: ((State) -> Void)?
    var onFormat: ((CWFormat) -> Void)?
    var onPacket: ((CWProtocol.Packet) -> Void)?

    /// 想要 H.265 就用 true（车机侧解码压力小），默认 H.264 更通用
    var preferHEVC = false
    /// 告诉 CarWithin 把画面编码成多大（车机面板 848×304，直接要这个尺寸最省）
    var displayWidth = FrameConverter.targetWidth
    var displayHeight = FrameConverter.targetHeight

    private(set) var state: State = .idle {
        didSet { if state != oldValue { onState?(state) } }
    }

    private(set) var packetCount = 0
    private(set) var byteCount = 0
    private(set) var keyframeCount = 0

    private let queue = DispatchQueue(label: "bridge.ws", qos: .userInitiated)
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var pingTimer: DispatchSourceTimer?
    private var lastKeyframeRequest = Date.distantPast
    private var lastMessageAt = Date.distantPast
    private let viewerID = UUID().uuidString.lowercased()

    // MARK: - 连接

    func connect(host: String, port: Int = 9888) {
        disconnect()
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: "ws://\(trimmed):\(port)/stream") else {
            onLog?("地址不合法：\(host):\(port)")
            state = .failed
            return
        }
        state = .connecting
        onLog?("连接 \(url.absoluteString)")

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10
        cfg.waitsForConnectivity = false
        let s = URLSession(configuration: cfg, delegate: nil, delegateQueue: nil)
        session = s

        let t = s.webSocketTask(with: url)
        t.maximumMessageSize = 4 * 1024 * 1024
        task = t
        t.resume()
        state = .open
        onLog?("WebSocket 已建立，发送 ready")

        // 跟官方接收页一样：连上就 ready + display，然后等 format
        send(CWProtocol.readyFrame(viewer: viewerID, preferHEVC: preferHEVC))
        send(CWProtocol.displayFrame(width: displayWidth, height: displayHeight,
                                     preferHEVC: preferHEVC))
        receiveLoop()
        startPing()
    }

    func disconnect() {
        pingTimer?.cancel()
        pingTimer = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        if state != .failed { state = .idle }
    }

    // MARK: - 收

    private func receiveLoop() {
        task?.receive { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let error):
                let text = "\(error)"
                // 正常断开时 task 已被置空，不报错
                if self.task != nil {
                    self.onLog?("接收中断：\(text)")
                    self.state = .failed
                }
            case .success(let message):
                self.lastMessageAt = Date()
                switch message {
                case .string(let text):
                    self.handleText(text)
                case .data(let data):
                    self.handleBinary(data)
                @unknown default:
                    break
                }
                self.receiveLoop()
            }
        }
    }

    private func handleText(_ text: String) {
        guard let data = text.data(using: .utf8),
              let msg = CWProtocol.parseText(data) else { return }

        switch msg {
        case .hello(let page, let audio):
            onLog?("hello page=\(page) audio=\(audio)")

        case .status(let s):
            onLog?("CarWithin: \(s)")

        case .pong:
            break

        case .format(let fmt):
            onLog?("格式：\(fmt.name) \(fmt.codec)，参数集 \(fmt.description.count)B")
            onFormat?(fmt)

        case .other(let t):
            onLog?("未处理消息：\(t)")
        }
    }

    private func handleBinary(_ data: Data) {
        byteCount += data.count
        guard let packet = CWProtocol.parsePacket(data) else { return }
        packetCount += 1
        if packet.isKeyframe { keyframeCount += 1 }
        onPacket?(packet)
    }

    // MARK: - 发

    private func send(_ data: Data) {
        task?.send(.data(data)) { [weak self] error in
            if let error = error { self?.onLog?("发送失败：\(error)") }
        }
    }

    /// 请求一个关键帧。每秒最多一次——每次强制 IDR 的码率约是普通帧的 10 倍。
    func requestKeyframe(_ reason: String) {
        let now = Date()
        guard now.timeIntervalSince(lastKeyframeRequest) > 1.0 else { return }
        lastKeyframeRequest = now
        onLog?("请求关键帧：\(reason)")
        send(CWProtocol.keyframeFrame(reason: reason))
    }

    private func startPing() {
        pingTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self = self, self.task != nil else { return }
            let us = Date().timeIntervalSince1970 * 1_000_000
            self.send(CWProtocol.pingFrame(t0US: us))
        }
        t.resume()
        pingTimer = t
    }
}
