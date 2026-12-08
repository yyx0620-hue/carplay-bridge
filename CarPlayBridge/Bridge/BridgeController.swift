//
//  BridgeController.swift
//  CarPlayBridge
//
//  链路变成了两段进程：
//
//    ① 录屏扩展（BroadcastExtension，录制期间常驻）
//          ReplayKit 整屏帧 → ScreenFrameEncoder（裁剪/缩放 → 848×304 JPEG）
//          → MySpinSession（mySPIN 7195，车机按需拉帧）→ 杜卡迪 6.5" TFT
//
//    ② 主 App（这个文件）
//          写配置、显示状态与预览、看日志。录屏期间它在后台，不参与推流。
//
//  为什么不在 App 里推：用户要切到高德，App 一进后台就被挂起，TCP 会停——
//  车机上就是一张冻图。这是换到扩展里跑的全部理由。
//
//  「测试图案」模式仍然由 App 自己连车机，用来把故障域限定在"车机这一段"。
//

import Foundation
import UIKit

final class BridgeController: ObservableObject {

    enum SourceMode: String, CaseIterable {
        case screenMirror
        case testPattern

        var label: String {
            switch self {
            case .screenMirror: return "屏幕镜像"
            case .testPattern:  return "测试图案"
            }
        }
    }

    struct Stats {
        var frames = 0      // 抓到的屏帧
        var dropped = 0     // 限流丢帧
        var encoded = 0     // 编成 JPEG
        var pushed = 0      // 推给车机
        var fps = 0
        var kbps = 0
    }

    // MARK: - 用户可调（镜像参数会写进 App Group，扩展启动时读）

    @Published var dashHost: String = "192.168.10.2"
    @Published var mode: SourceMode = .screenMirror
    @Published var fitMode: FitMode = .crop
    @Published var maxFPS: Int = 12
    @Published var jpegQuality: Double = 0.62
    @Published var rotation: Rotation = .auto

    enum Rotation: String, CaseIterable {
        case auto, cw, ccw
        var label: String {
            switch self {
            case .auto: return "不旋转"
            case .cw:   return "顺时针 90°"
            case .ccw:  return "逆时针 90°"
            }
        }
    }

    // MARK: - 状态

    @Published private(set) var captureState: String = "未录屏"
    @Published private(set) var dashState: String = "未连接"
    @Published private(set) var preview: UIImage?
    @Published private(set) var logs: [String] = []
    @Published private(set) var stats = Stats()
    @Published private(set) var recordingFresh = false

    // MARK: - 组件

    private let session = MySpinSession()
    private let testSource = TestPatternSource()
    private let discovery = DashDiscovery()

    private let frameLock = NSLock()
    private var pushedCount = 0
    private var tickTimer: Timer?
    private var lastPreviewGeneration = -1
    private var seenMirrorLogCount = 0

    init() {
        session.delegate = self
        discovery.delegate = self

        let s = BridgeShared.Settings.load()
        dashHost = s.dashHost
        fitMode = FitMode(rawValue: s.fitMode) ?? .crop
        maxFPS = s.maxFPS
        jpegQuality = s.jpegQuality
        rotation = Rotation(rawValue: s.rotation) ?? .auto

        startTicker()
        log(BridgeShared.containerURL == nil
            ? "⚠️ App Group 不可用：扩展将使用默认参数 192.168.10.2:7195，App 里改地址不生效"
            : "App Group 就绪：\(BridgeShared.appGroupID)")
    }

    // MARK: - 操作

    /// 把当前参数写进 App Group，扩展（下一次）录屏时读
    func applyMirrorSettings() {
        var s = BridgeShared.Settings()
        s.dashHost = dashHost.trimmed
        s.dashPort = 7195
        s.fitMode = fitMode.rawValue
        s.jpegQuality = jpegQuality
        s.maxFPS = maxFPS
        s.rotation = rotation.rawValue
        s.width = BridgeShared.targetWidth
        s.height = BridgeShared.targetHeight
        s.save()
        log("镜像参数已保存：\(s.dashHost):\(s.dashPort) · \(s.width)×\(s.height) · \(fitMode.label) · ≤\(s.maxFPS)fps · \(rotation.label)")
    }

    func startMirror() {
        applyMirrorSettings()
        log("下一步：点上面的录屏按钮 → 选「车机镜子」→ 切到高德（建议横屏）")
    }

    func connectDash() {
        guard mode == .testPattern else {
            log("镜像模式下由录屏扩展连车机，请直接开始录屏")
            return
        }
        session.connect(host: dashHost.trimmed, port: 7195)
    }

    func disconnectDash() {
        session.disconnect()
    }

    func startAll() {
        switch mode {
        case .screenMirror: startMirror()
        case .testPattern:  connectDash()
        }
    }

    func stopAll() {
        session.disconnect()
        frameLock.lock(); pushedCount = 0; frameLock.unlock()
        log("已断开（若正在录屏，请在状态栏红点处停止录屏）")
    }

    func startDiscovery() {
        discovery.start()
        log("监听 UDP 8158 车机广播…")
    }

    func apply(fitMode: FitMode) {
        self.fitMode = fitMode
        applyMirrorSettings()
    }

    /// 生成一张测试图案放进预览（不连车机也能看投屏内容长什么样）
    func previewTestPattern() {
        guard let jpeg = testSource.nextFrame(width: BridgeShared.targetWidth,
                                             height: BridgeShared.targetHeight),
              let image = UIImage(data: jpeg) else { return }
        onMain { self.preview = image }
    }

    func clearLogs() {
        BridgeShared.clearLog()
        seenMirrorLogCount = 0
        onMain { self.logs.removeAll() }
    }

    func stopMirror() {
        log("停止录屏请在状态栏红点或「录屏」横幅里操作；扩展会自己断开 7195")
    }

    // MARK: - 测试图案模式下的帧供给

    private func frameForDash() -> Data? {
        let jpeg = testSource.nextFrame(width: BridgeShared.targetWidth,
                                        height: BridgeShared.targetHeight)
        guard jpeg != nil else { return nil }
        frameLock.lock()
        pushedCount += 1
        let n = pushedCount
        frameLock.unlock()
        onMain { self.stats.frames = n; self.stats.pushed = n }
        return jpeg
    }

    // MARK: - 轮询扩展状态

    private func startTicker() {
        tickTimer?.invalidate()
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.poll()
        }
        RunLoop.main.add(t, forMode: .common)
        tickTimer = t
    }

    private func poll() {
        guard mode == .screenMirror else { return }

        guard let status = BridgeShared.readStatus() else {
            recordingFresh = false
            captureState = "未录屏"
            dashState = "未连接"
            return
        }

        let fresh = BridgeShared.isStatusFresh(status)
        recordingFresh = fresh
        captureState = fresh ? "录屏中" : "已停止"
        dashState = fresh ? status.state : "未连接"

        var s = Stats()
        s.frames = status.frames
        s.dropped = status.dropped
        s.encoded = status.encoded
        s.pushed = status.pushed
        s.fps = status.fps
        s.kbps = status.kbps
        stats = s

        // 预览：扩展每秒落一张
        let gen = status.encoded
        if gen != lastPreviewGeneration,
           let url = BridgeShared.previewURL,
           let data = try? Data(contentsOf: url),
           let image = UIImage(data: data) {
            lastPreviewGeneration = gen
            preview = image
        }

        mergeMirrorLog()
    }

    private func mergeMirrorLog() {
        let lines = BridgeShared.readLog()
        if lines.count < seenMirrorLogCount { seenMirrorLogCount = 0 }
        guard lines.count > seenMirrorLogCount else { return }
        let newLines = lines[seenMirrorLogCount...]
        seenMirrorLogCount = lines.count
        for line in newLines {
            logs.append("〔录屏〕\(line)")
        }
        if logs.count > 400 { logs.removeFirst(logs.count - 400) }
    }

    // MARK: - 日志

    func log(_ message: String) {
        let stamp = Self.timeFormatter.string(from: Date())
        onMain {
            self.logs.append("\(stamp)  \(message)")
            if self.logs.count > 400 { self.logs.removeFirst(self.logs.count - 400) }
        }
        print("[app] \(message)")
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }
}

// MARK: - MySpinSessionDelegate（只在测试图案模式用得上）

extension BridgeController: MySpinSessionDelegate {

    func session(_ s: MySpinSession, log message: String) {
        self.log(message)
    }

    func session(_ s: MySpinSession, state: MySpinSession.State) {
        onMain {
            switch state {
            case .idle:         self.dashState = "未连接"
            case .connecting:   self.dashState = "连接中…"
            case .handshake:    self.dashState = "握手中…"
            case .streaming:    self.dashState = "投屏中"
            case .disconnected: self.dashState = "已断开"
            case .error:        self.dashState = "连接失败"
            }
        }
    }

    func session(_ s: MySpinSession, jpegForFrameOfSize width: Int, height: Int) -> Data? {
        frameForDash()
    }

    func session(_ s: MySpinSession, keyCode: UInt8, action: UInt16) {
        log("车把按键 key=\(keyCode) action=\(action)")
    }
}

// MARK: - DashDiscoveryDelegate

extension BridgeController: DashDiscoveryDelegate {

    func discovery(_ discovery: DashDiscovery, found dash: MySpinDiscovery, from host: String) {
        let model = dash.identification.model ?? dash.identification.manufacturer
        onMain {
            self.dashHost = dash.hostname
            self.log("发现车机 \(model) @ \(dash.hostname):\(dash.port)")
        }
    }
}

// MARK: - 小工具

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
