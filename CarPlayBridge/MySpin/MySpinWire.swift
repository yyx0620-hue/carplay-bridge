//
//  MySpinWire.swift
//  DucatiMirror
//
//  Bosch mySPIN 2.0 screen protocol — wire format.
//
//  Ported from SpinBridge's DashWire.java (AGPL-3.0, FalkF/hackasaki-spinbridge)
//  and verified byte-for-byte against a real Ducati Multistrada V4 capture
//  (/tmp/airportSniffhEUgdY.cap, 2026-12-07).
//
//  Packet layout (little-endian, 9-byte header):
//      u8 type | u8 0 | u8 0 | u16 0 | u32 payloadLength | payload
//  Strings: u8 encoding (1=UTF-8, 2=ISO-8859-1) | u16 length | bytes
//
//  Ducati specifics confirmed on the wire:
//    - Phone is the TCP CLIENT (connects to dash host:port from UDP discovery)
//    - Screen 848x304, model ICC_6_5, vendor GEN3
//    - ServerInit OS string is "iOS" (not "Android")
//    - Frame compression is JPEG (bit 1)
//

import Foundation

enum MySpinType: UInt8 {
    // dash -> phone
    case clientProtocolVersion   = 1
    case serverProtocolAck       = 2   // phone -> dash
    case clientInit              = 11
    case serverInitAck           = 12  // phone -> dash
    case serverInit              = 14  // phone -> dash
    case clientInitDone          = 17
    case serverInitDone          = 18  // phone -> dash
    case overrideCompression     = 23
    case overrideCompressionAck  = 24  // phone -> dash
    case framebufferUpdateRequest = 25
    case framebufferUpdate       = 26  // phone -> dash
    case softkeyEvent            = 31
    case touchEvent              = 33
    case clientState             = 35
    case serverState             = 36  // phone -> dash
    case positionInformation     = 37
    case vehicleData             = 55
    case clientCustomData        = 67
    case serverCustomData        = 68  // phone -> dash
    case clientSettings          = 69
    case setMaxFrameSize         = 169
    // both ways
    case ping                    = 128
    case pingAck                 = 129
    case oemData                 = 161
    case request                 = 162
}

// MARK: - Packet reader

struct WireReader {
    private let bytes: [UInt8]
    private var pos: Int = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    var remaining: Int { bytes.count - pos }

    private func need(_ n: Int) throws {
        if pos + n > bytes.count { throw MySpinError.shortPayload }
    }

    mutating func u8() throws -> UInt8 {
        try need(1); defer { pos += 1 }; return bytes[pos]
    }

    mutating func u16() throws -> UInt16 {
        try need(2); defer { pos += 2 }
        return UInt16(bytes[pos]) | (UInt16(bytes[pos + 1]) << 8)
    }

    mutating func u32() throws -> UInt32 {
        try need(4); defer { pos += 4 }
        var v: UInt32 = 0
        for i in 0..<4 { v |= UInt32(bytes[pos + i]) << UInt32(8 * i) }
        return v
    }

    mutating func u64() throws -> UInt64 {
        try need(8); defer { pos += 8 }
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(bytes[pos + i]) << UInt64(8 * i) }
        return v
    }

    mutating func data(_ n: Int) throws -> Data {
        try need(n); defer { pos += n }
        return Data(bytes[pos..<(pos + n)])
    }

    mutating func string() throws -> String {
        _ = try u8()               // encoding: 1=UTF-8, 2=ISO-8859-1 (names are ASCII either way)
        let n = Int(try u16())
        let raw = try data(n)
        return String(data: raw, encoding: .utf8)
            ?? String(raw.map { Character(UnicodeScalar($0)) })
    }
}

// MARK: - Packet writer

struct WireWriter {
    private(set) var payload = Data()

    mutating func u8(_ v: UInt8)    { payload.append(v) }
    mutating func u16(_ v: UInt16)  { appendLE(UInt64(v), 2) }
    mutating func u32(_ v: UInt32)  { appendLE(UInt64(v), 4) }
    mutating func u64(_ v: UInt64)  { appendLE(v, 8) }
    mutating func bytes(_ b: Data)  { payload.append(b) }

    mutating func string(_ s: String) {
        let b = Data(s.utf8)
        u8(1)                 // UTF-8
        u16(UInt16(min(b.count, 0xFFFF)))
        bytes(b)
    }

    private mutating func appendLE(_ v: UInt64, _ n: Int) {
        for i in 0..<n { payload.append(UInt8((v >> UInt64(8 * i)) & 0xFF)) }
    }

    func frame(type: MySpinType) -> Data {
        var out = Data()
        out.append(type.rawValue)
        out.append(contentsOf: [0, 0, 0, 0])   // u8, u8, u16 reserved
        var len = UInt32(payload.count)
        for _ in 0..<4 { out.append(UInt8(len & 0xFF)); len >>= 8 }
        out.append(payload)
        return out
    }
}

// MARK: - Framing (stream <-> packets)

enum MySpinFraming {
    static let headerSize = 9
    static let maxPayload = 8 * 1024 * 1024

    /// Parse a single packet from a complete frame (header + payload).
    static func parse(_ frame: Data) throws -> (type: MySpinType, payload: Data)? {
        guard frame.count >= headerSize else { return nil }
        let rawType = frame[frame.startIndex]
        guard let type = MySpinType(rawValue: rawType) else { return nil }
        let b = [UInt8](frame)
        var len: UInt32 = 0
        for i in 0..<4 { len |= UInt32(b[5 + i]) << UInt32(8 * i) }
        guard len <= maxPayload else { throw MySpinError.payloadTooLarge(Int(len)) }
        let start = frame.startIndex + headerSize
        let end = start + Int(len)
        guard end <= frame.endIndex else { throw MySpinError.shortPayload }
        return (type, frame.subdata(in: start..<end))
    }

    /// Read exactly n bytes from a socket-backed reader callback. Returns nil on EOF.
    static func readExactly(_ n: Int, _ read: (Int) throws -> Data?) throws -> Data? {
        var acc = Data()
        while acc.count < n {
            guard let chunk = try read(n - acc.count), !chunk.isEmpty else { return nil }
            acc.append(chunk)
        }
        return acc
    }
}

// MARK: - ClientInit (dash describes itself)

struct ClientInit {
    var name: String = ""
    var width: UInt16 = 0
    var height: UInt16 = 0
    var physicalWidthMM: UInt16 = 0
    var physicalHeightMM: UInt16 = 0
    var capabilities: UInt32 = 0
    var pixelFormat: UInt8 = 0
    var pixelEndianness: UInt8 = 0
    var compressionOverride: UInt32 = 0
    var frameExtra: UInt8 = 0
    var compressionSupported: UInt32 = 0
    var customData: [UInt16] = []
    var keyCodes: [UInt8] = []

    static func parse(_ data: Data) throws -> ClientInit {
        var r = WireReader(data)
        var c = ClientInit()
        c.name = try r.string()
        c.width = try r.u16()
        c.height = try r.u16()
        c.physicalWidthMM = try r.u16()
        c.physicalHeightMM = try r.u16()
        c.capabilities = try r.u32()
        c.pixelFormat = try r.u8()
        c.pixelEndianness = try r.u8()
        c.compressionOverride = try r.u32()
        c.frameExtra = try r.u8()
        c.compressionSupported = try r.u32()
        let nc = Int(try r.u8())
        for _ in 0..<nc { c.customData.append(try r.u16()) }
        let nk = Int(try r.u8())
        for _ in 0..<nk { c.keyCodes.append(try r.u8()) }
        // trailing u16 + u32 ignored
        return c
    }

    var isTwoWheeler: Bool { (capabilities & (1 << 9)) != 0 }
    var supportsJPEG: Bool { (compressionSupported & 1) != 0 }
}

// MARK: - Builders for phone -> dash packets

enum MySpinBuild {
    /// type 2 — ServerProtocolAck
    static func serverProtocolAck() -> Data {
        var w = WireWriter(); w.u8(1); return w.frame(type: .serverProtocolAck)
    }

    /// type 12 — ServerInitAck
    static func serverInitAck() -> Data {
        var w = WireWriter(); w.u8(1); return w.frame(type: .serverInitAck)
    }

    /// type 14 — ServerInit. Ducati expects OS string "iOS".
    static func serverInit(os: String = "iOS") -> Data {
        var w = WireWriter()
        w.u8(1)            // soft-key count
        w.u8(1)            // key
        w.u32(14)          // server type
        w.string(os)
        w.u8(1); w.u16(0)  // empty second string (encoding=1, len=0)
        return w.frame(type: .serverInit)
    }

    /// type 18 — ServerInitDone
    static func serverInitDone() -> Data {
        var w = WireWriter(); w.u8(1); return w.frame(type: .serverInitDone)
    }

    /// type 24 — OverrideCompressionAck
    static func overrideCompressionAck() -> Data {
        var w = WireWriter(); w.u8(1); return w.frame(type: .overrideCompressionAck)
    }

    /// type 128/129 — Ping / PingAck with u32 counter
    static func ping(_ counter: UInt32, ack: Bool = false) -> Data {
        var w = WireWriter(); w.u32(counter)
        return w.frame(type: ack ? .pingAck : .ping)
    }

    /// type 68 — ServerCustomData clock: u8 2, u16 subtype (4=UTC,6=local), u16 8, u64 seconds
    static func clock(subtype: UInt16, seconds: UInt64) -> Data {
        var w = WireWriter()
        w.u8(2); w.u16(subtype); w.u16(8); w.u64(seconds)
        return w.frame(type: .serverCustomData)
    }

    /// type 36 — ServerState
    static func serverState(type: UInt8, value: UInt8, screen: UInt32) -> Data {
        var w = WireWriter(); w.u8(type); w.u8(value); w.u32(screen)
        return w.frame(type: .serverState)
    }

    /// type 26 — FramebufferUpdate: one full-screen rectangle with JPEG.
    static func framebufferUpdate(screen: UInt32,
                                  width: UInt16, height: UInt16,
                                  dash: ClientInit,
                                  compression: UInt32,
                                  jpeg: Data) -> Data {
        var w = WireWriter()
        w.u32(screen)
        w.u8(1)                              // one rectangle
        w.u16(0); w.u16(0)                   // x, y
        w.u16(width); w.u16(height)
        w.u8(dash.pixelFormat); w.u8(dash.pixelEndianness)
        w.u32(compression); w.u8(dash.frameExtra)
        w.u8(100); w.u8(100)                 // x/y scale
        w.u32(UInt32(jpeg.count))
        w.bytes(jpeg)
        return w.frame(type: .framebufferUpdate)
    }
}

// MARK: - Discovery (UDP 8158)

struct MySpinDiscovery: Codable {
    let version: Int
    let type: String
    let hostname: String
    let port: Int
    let btname: String?
    let identification: Identification

    struct Identification: Codable {
        let manufacturer: String
        let vendor: String?
        let model: String?
        let version: String?
    }

    /// Parse the dash's UDP announcement. Accepts Ducati + Kawasaki/BSOT makers.
    static func parse(_ data: Data) -> MySpinDiscovery? {
        guard let d = try? JSONDecoder().decode(MySpinDiscovery.self, from: data) else { return nil }
        let maker = d.identification.manufacturer.lowercased()
        guard maker == "ducati" || maker == "kawasaki" || maker == "bsot" else { return nil }
        guard d.port > 0, d.port <= 65535, !d.hostname.isEmpty else { return nil }
        return d
    }
}

// MARK: - Errors

enum MySpinError: Error, LocalizedError {
    case shortPayload
    case payloadTooLarge(Int)
    case unexpectedType(UInt8)
    case handshakeTimeout
    case handshakeFailed(String)

    var errorDescription: String? {
        switch self {
        case .shortPayload: return "Payload too short"
        case .payloadTooLarge(let n): return "Payload too large: \(n)"
        case .unexpectedType(let t): return "Unexpected packet type \(t)"
        case .handshakeTimeout: return "Handshake timed out"
        case .handshakeFailed(let s): return "Handshake failed: \(s)"
        }
    }
}
