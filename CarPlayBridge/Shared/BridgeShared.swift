//
//  BridgeShared.swift
//  CarPlayBridge / BroadcastExtension 共用
//
//  主 App 和录屏扩展是两个独立进程：
//    主 App    —— 写配置（车机地址、比例、帧率…）、显示状态与预览
//    录屏扩展  —— 抓屏、编码 JPEG、跑 mySPIN 7195 推给车机
//
//  两者通过 App Group 的 UserDefaults + 共享容器里的三个文件通信：
//    mirror-status.json   扩展每秒写一次状态
//    mirror-preview.jpg   扩展每秒落一张最新帧（App 回前台时能看见投的是什么）
//    mirror.log           扩展的日志，App 轮询后并进自己的日志区
//
//  注意：App Group 需要付费开发者账号。没有的话本文件会退回默认参数
//  （车机 192.168.10.2:7195），扩展照样能跑，只是 App 里改地址不生效。
//

import Foundation

enum BridgeShared {

    static let appGroupID = "group.com.example.CarPlayBridge"
    static let extensionBundleID = "com.example.CarPlayBridge.Broadcast"

    /// 车机面板分辨率。mySPIN 的 ClientInit 会带真实尺寸，这里只是编码目标。
    static let targetWidth = 848
    static let targetHeight = 304

    // MARK: - App Group 句柄

    static var groupDefaults: UserDefaults? { UserDefaults(suiteName: appGroupID) }

    static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    static var statusURL: URL? { containerURL?.appendingPathComponent("mirror-status.json") }
    static var previewURL: URL? { containerURL?.appendingPathComponent("mirror-preview.jpg") }
    static var logURL: URL? { containerURL?.appendingPathComponent("mirror.log") }

    // MARK: - 配置

    struct Settings {
        var dashHost: String = "192.168.10.2"
        var dashPort: Int = 7195
        /// "crop" 居中裁剪 / "fit" 等比留黑边
        var fitMode: String = "crop"
        var jpegQuality: Double = 0.62
        /// 抓屏上限帧率。车机按需拉帧，抓太密只是白烧电。
        var maxFPS: Int = 12
        /// "auto" 不旋转 / "cw" 顺时针 90° / "ccw" 逆时针 90°
        var rotation: String = "auto"
        var width: Int = BridgeShared.targetWidth
        var height: Int = BridgeShared.targetHeight

        static func load() -> Settings {
            guard let d = BridgeShared.groupDefaults else { return Settings() }
            var s = Settings()
            if let h = d.string(forKey: "dashHost"), !h.isEmpty { s.dashHost = h }
            let p = d.integer(forKey: "dashPort")
            if p > 0 { s.dashPort = p }
            if let f = d.string(forKey: "fitMode"), !f.isEmpty { s.fitMode = f }
            let q = d.double(forKey: "jpegQuality")
            if q > 0.1 { s.jpegQuality = q }
            let fps = d.integer(forKey: "maxFPS")
            if fps > 0 { s.maxFPS = min(fps, 30) }
            if let r = d.string(forKey: "rotation"), !r.isEmpty { s.rotation = r }
            let w = d.integer(forKey: "width")
            if w > 0 { s.width = w }
            let hh = d.integer(forKey: "height")
            if hh > 0 { s.height = hh }
            return s
        }

        func save() {
            guard let d = BridgeShared.groupDefaults else { return }
            d.set(dashHost, forKey: "dashHost")
            d.set(dashPort, forKey: "dashPort")
            d.set(fitMode, forKey: "fitMode")
            d.set(jpegQuality, forKey: "jpegQuality")
            d.set(maxFPS, forKey: "maxFPS")
            d.set(rotation, forKey: "rotation")
            d.set(width, forKey: "width")
            d.set(height, forKey: "height")
        }
    }

    // MARK: - 状态

    struct Status: Codable {
        var updated: Double = 0          // timeIntervalSince1970
        var streaming: Bool = false
        var state: String = ""
        var frames: Int = 0              // 抓到的屏帧
        var dropped: Int = 0             // 抓屏限流丢掉的帧
        var encoded: Int = 0             // 编成 JPEG 的次数
        var pushed: Int = 0              // 真正推给车机的帧
        var fps: Int = 0                 // 抓屏帧率
        var kbps: Int = 0                // JPEG 码率
        var note: String = ""
    }

    static func write(_ status: Status) {
        guard let url = statusURL else { return }
        var s = status
        s.updated = Date().timeIntervalSince1970
        guard let data = try? JSONEncoder().encode(s) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func readStatus() -> Status? {
        guard let url = statusURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Status.self, from: data)
    }

    /// 状态是否还新鲜（扩展活着才会每秒刷新）
    static func isStatusFresh(_ s: Status, within seconds: TimeInterval = 3) -> Bool {
        let now = Date().timeIntervalSince1970
        return s.updated > 0 && now - s.updated < seconds
    }

    static func writePreview(_ jpeg: Data) {
        guard let url = previewURL else { return }
        try? jpeg.write(to: url, options: .atomic)
    }

    // MARK: - 日志

    private static let logStamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    static func appendLog(_ line: String) {
        guard let url = logURL else { return }
        let text = "\(logStamp.string(from: Date()))  \(line)\n"
        guard let data = text.data(using: .utf8) else { return }
        guard let handle = try? FileHandle(forWritingTo: url) else {
            try? data.write(to: url)
            return
        }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)

        // 超过 256 KB 就只留最后 200 行，别让共享文件无限长
        if let size = try? handle.offset(), size > 256 * 1024 {
            try? handle.close()
            let lines = (try? String(contentsOf: url, encoding: .utf8))?
                .split(separator: "\n").suffix(200) ?? []
            try? (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }

    static func readLog() -> [String] {
        guard let url = logURL, let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    static func clearLog() {
        guard let url = logURL else { return }
        try? "".write(to: url, atomically: true, encoding: .utf8)
    }
}
