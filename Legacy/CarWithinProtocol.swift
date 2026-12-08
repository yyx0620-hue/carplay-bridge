//
//  CarWithinProtocol.swift
//  CarPlayBridge
//
//  CarWithin 局域网接收端协议 —— 从官方 IPA（v1.0.11, Bundle TDSCarKit）里的
//  内嵌接收页 Receiver.en.html 逆向出来的线格式，未改动其实现，只做客户端。
//
//  传输：WebSocket  ws://<iPhone>:9888/stream        （binary frame = ArrayBuffer）
//
//  文本帧（JSON，双向）：
//    server -> {type:"hello",  page, perf, showTouches, audio, securePort}
//    server -> {type:"status", text}
//    server -> {type:"format", page, decoder:"webcodecs"|"mse", codec:"avc1.640028",
//                       name:"H.264", description:"<base64 avcC/hvcC>"}
//    server -> {type:"pong",   t0, s}
//    client -> {type:"ready",  decoder, viewer, audioClock}      // 必须在 format 前发
//    client -> {type:"ping",   t0}
//    client -> {type:"display",w,h,dpr,sw,sh,hz,h265,fullscreen,ua}
//    client -> {type:"keyframe", reason}
//
//  二进制帧：
//    u8[0] = 1 → 关键帧(IDR)；0 → 普通帧；3 → 音频包
//    u8[1..8] = 大端 u64 时间戳（微秒）
//    u8[9...] = 负载：H.264/H.265 的 AVCC 格式（4 字节长度前缀的 NAL 串）
//

import Foundation

// MARK: - 服务端下发的格式描述

struct CWFormat: Equatable {
    /// "webcodecs" 或 "mse"（我们只请求 webcodecs：拿裸流，自己解码）
    var decoder: String
    /// "avc1.640028" / "hvc1.2.4.L120.B0"
    var codec: String
    /// "H.264" / "H.265"，仅用于日志
    var name: String
    /// avcC / hvcC 参数集 box 的原始字节
    var description: Data

    var isHEVC: Bool { codec.lowercased().hasPrefix("hvc1") || codec.lowercased().hasPrefix("hev1") }
}

// MARK: - 文本帧

enum CWTextMessage {
    case hello(page: String, audio: Bool)
    case status(String)
    case format(CWFormat)
    case pong(t0: Double, s: Double)
    case other(type: String)
}

enum CWProtocol {

    // MARK: 解析服务端文本帧

    static func parseText(_ data: Data) -> CWTextMessage? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return nil }

        switch type {
        case "hello":
            let page = (obj["page"] as? String) ?? ""
            let audio = (obj["audio"] as? Bool) ?? false
            return .hello(page: page, audio: audio)

        case "status":
            return .status((obj["text"] as? String) ?? "")

        case "pong":
            let t0 = (obj["t0"] as? NSNumber)?.doubleValue ?? 0
            let s  = (obj["s"]  as? NSNumber)?.doubleValue ?? 0
            return .pong(t0: t0, s: s)

        case "format":
            guard let codec = obj["codec"] as? String,
                  let b64 = obj["description"] as? String,
                  let desc = Data(base64Encoded: b64) else { return nil }
            let fmt = CWFormat(decoder: (obj["decoder"] as? String) ?? "webcodecs",
                               codec: codec,
                               name: (obj["name"] as? String) ?? codec,
                               description: desc)
            return .format(fmt)

        default:
            return .other(type: type)
        }
    }

    // MARK: 二进制媒体帧

    struct Packet {
        let isKeyframe: Bool
        let timestampUS: UInt64
        let payload: Data
    }

    static func parsePacket(_ data: Data) -> Packet? {
        guard data.count >= 10 else { return nil }
        let b = [UInt8](data.prefix(9))
        // b[0] == 3 是音频包，桥接层不需要（画面投车机，声音仍从手机出）
        guard b[0] == 0 || b[0] == 1 else { return nil }
        var ts: UInt64 = 0
        for i in 1...8 { ts = (ts << 8) | UInt64(b[i]) }
        let body = data.subdata(in: (data.startIndex + 9)..<data.endIndex)
        guard !body.isEmpty else { return nil }
        return Packet(isKeyframe: b[0] == 1, timestampUS: ts, payload: body)
    }

    // MARK: 客户端控制帧

    static func readyFrame(viewer: String, preferHEVC: Bool) -> Data {
        json(["type": "ready",
              "decoder": "webcodecs",
              "viewer": viewer,
              "audioClock": false])
    }

    static func displayFrame(width: Int, height: Int, preferHEVC: Bool) -> Data {
        json(["type": "display",
              "w": width, "h": height, "dpr": 1,
              "sw": width, "sh": height,
              "hz": 60,
              "h265": preferHEVC,
              "fullscreen": true,
              "ua": "CarPlayBridge/1.0 (iPhone; iOS)"])
    }

    static func keyframeFrame(reason: String) -> Data {
        json(["type": "keyframe", "reason": reason])
    }

    static func pingFrame(t0US: Double) -> Data {
        json(["type": "ping", "t0": t0US])
    }

    static func json(_ obj: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj, options: [])) ?? Data("{}".utf8)
    }
}
