//
//  MirrorPipeline.swift
//  BroadcastExtension
//
//  扩展里的"桥"：ReplayKit 抓到的屏帧 → 编码成 JPEG → 车机按需来取。
//
//  为什么 mySPIN 会话要跑在扩展里、而不是主 App 里：
//  录屏一旦开始，用户就切到高德去了，主 App 被挂起（suspend），它的 TCP 连接会
//  停摆——车机那边就是一张冻住的图。而录屏扩展在录制期间是持续存活的，所以把
//  7195 这条连接放在扩展里才稳。代价是扩展内存紧，所以编码路径刻意做得很瘦。
//

import Foundation
import CoreMedia
import CoreVideo

final class MirrorPipeline: NSObject, MySpinSessionDelegate {

    private let settings = BridgeShared.Settings.load()
    private let encoder = ScreenFrameEncoder()
    private let session = MySpinSession()
    private let callbackQueue = DispatchQueue(label: "mirror.callback", qos: .userInitiated)

    private let statLock = NSLock()
    private var captureFrames = 0
    private var pushedFrames = 0
    private var droppedFrames = 0
    private var bytesWindow = 0
    private var fpsWindow = 0
    private var fpsWindowStart = Date()
    private var fps = 0
    private var kbps = 0

    private var lastCaptureAt = Date.distantPast
    private var lastPreviewGeneration = -1
    private var statusTimer: DispatchSourceTimer?
    private var streaming = false
    private var stateText = "启动中"
    private var note = ""

    private var minInterval: TimeInterval { 1.0 / Double(max(settings.maxFPS, 1)) }

    // MARK: - 生命周期

    func start() {
        encoder.configure(width: settings.width,
                          height: settings.height,
                          fitMode: settings.fitMode,
                          rotation: settings.rotation,
                          quality: settings.jpegQuality)

        session.callbackQueue = callbackQueue
        session.delegate = self
        session.connect(host: settings.dashHost, port: settings.dashPort)

        stateText = "连接车机 \(settings.dashHost):\(settings.dashPort)"
        BridgeShared.appendLog("录屏开始：目标 \(settings.width)×\(settings.height) \(settings.fitMode)，上限 \(settings.maxFPS)fps → 车机 \(settings.dashHost):\(settings.dashPort)")
        startStatusTimer()
        publish()
    }

    func pause() {
        BridgeShared.appendLog("录屏被暂停（系统或用户）")
        publish()
    }

    func resume() {
        BridgeShared.appendLog("录屏继续")
        publish()
    }

    func stop() {
        statusTimer?.cancel()
        statusTimer = nil
        session.disconnect()
        statLock.lock()
        streaming = false
        stateText = "已停止"
        statLock.unlock()
        BridgeShared.appendLog("录屏结束，已断开 \(settings.dashHost)")
        publish()
    }

    // MARK: - 抓屏

    func handle(_ sampleBuffer: CMSampleBuffer) {
        let now = Date()
        guard now.timeIntervalSince(lastCaptureAt) >= minInterval else {
            statLock.lock(); droppedFrames += 1; statLock.unlock()
            return
        }
        lastCaptureAt = now
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        encoder.update(pixelBuffer: pixelBuffer)

        statLock.lock()
        captureFrames += 1
        fpsWindow += 1
        statLock.unlock()
    }

    // MARK: - MySpinSessionDelegate（帧队列上调用，必须同步返回）

    func session(_ s: MySpinSession, jpegForFrameOfSize width: Int, height: Int) -> Data? {
        guard let jpeg = encoder.currentJPEG() else { return nil }
        statLock.lock()
        pushedFrames += 1
        bytesWindow += jpeg.count
        statLock.unlock()
        return jpeg
    }

    func session(_ s: MySpinSession, state: MySpinSession.State) {
        statLock.lock()
        switch state {
        case .idle:         stateText = "未连接"; streaming = false
        case .connecting:   stateText = "连接车机…"
        case .handshake:    stateText = "握手中…"
        case .streaming:    stateText = "投屏中"; streaming = true
        case .disconnected: stateText = "已断开"; streaming = false
        case .error:        stateText = "连接失败"; streaming = false
        }
        let text = stateText
        statLock.unlock()
        BridgeShared.appendLog("车机状态：\(text)")
        publish()
    }

    func session(_ s: MySpinSession, log message: String) {
        BridgeShared.appendLog(message)
    }

    func session(_ s: MySpinSession, keyCode: UInt8, action: UInt16) {
        BridgeShared.appendLog("车把按键 key=\(keyCode) action=\(action)")
    }

    // MARK: - 状态回写

    private func startStatusTimer() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "mirror.status"))
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.publish() }
        timer.resume()
        statusTimer = timer
    }

    private func publish() {
        let now = Date()
        let dt = max(now.timeIntervalSince(fpsWindowStart), 0.001)

        statLock.lock()
        let frames = captureFrames
        let pushed = pushedFrames
        let dropped = droppedFrames
        let windowFPS = fpsWindow
        let windowBytes = bytesWindow
        let state = stateText
        let isStreaming = streaming
        if dt >= 1.0 {
            fps = Int((Double(windowFPS) / dt).rounded())
            kbps = Int((Double(windowBytes) * 8 / 1000 / dt).rounded())
            fpsWindow = 0
            bytesWindow = 0
            fpsWindowStart = now
        }
        let currentFPS = fps
        let currentKBPS = kbps
        statLock.unlock()

        var status = BridgeShared.Status()
        status.streaming = isStreaming
        status.state = state
        status.frames = frames
        status.dropped = dropped
        status.encoded = encoder.encodedTotal
        status.pushed = pushed
        status.fps = currentFPS
        status.kbps = currentKBPS
        status.note = note
        BridgeShared.write(status)

        // 每秒落一张预览给主 App（主 App 在后台，回前台就能看见投的是什么）
        let gen = encoder.currentGeneration
        if gen != lastPreviewGeneration, let jpeg = encoder.currentJPEG() {
            lastPreviewGeneration = gen
            BridgeShared.writePreview(jpeg)
        }
    }
}
