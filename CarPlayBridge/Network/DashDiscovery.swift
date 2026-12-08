//
//  DashDiscovery.swift
//  DucatiMirror
//
//  Listens for the dash's UDP 8158 announcement. Confirmed on a real Ducati:
//  the dash broadcasts to the phone's IP on port 8158 a JSON object like:
//    {"version":2,"type":"TCP","hostname":"192.168.10.2","port":7195,
//     "btname":"DUCATI#0624",
//     "identification":{"manufacturer":"Ducati","vendor":"GEN3","model":"ICC_6_5","version":"1.0"}}
//

import Foundation
import Network

protocol DashDiscoveryDelegate: AnyObject {
    func discovery(_ discovery: DashDiscovery, found dash: MySpinDiscovery, from host: String)
}

final class DashDiscovery {
    weak var delegate: DashDiscoveryDelegate?
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "mirror.discovery", qos: .userInitiated)
    static let discoveryPort: UInt16 = 8158

    func start() {
        stop()
        guard let port = NWEndpoint.Port(rawValue: Self.discoveryPort) else { return }
        do {
            let l = try NWListener(using: .udp, on: port)
            l.stateUpdateHandler = { [weak self] state in
                if case .failed(let e) = state { print("[discovery] failed: \(e)") }
            }
            l.newConnectionHandler = { [weak self] conn in
                guard let self = self else { conn.cancel(); return }
                conn.stateUpdateHandler = { state in
                    if case .ready = state {
                        conn.receiveMessage { [weak self] data, _, _, _ in
                            guard let self = self, let data = data else { return }
                            self.handle(data, conn: conn)
                        }
                    }
                }
                conn.start(queue: self.queue)
            }
            self.listener = l
            l.start(queue: queue)
            print("[discovery] listening on UDP \(Self.discoveryPort)")
        } catch {
            print("[discovery] could not start: \(error)")
        }
    }

    private func handle(_ data: Data, conn: NWConnection) {
        guard let dash = MySpinDiscovery.parse(data) else {
            print("[discovery] ignored non-matching announcement")
            return
        }
        print("[discovery] dash \(dash.identification.manufacturer) \(dash.identification.model ?? "") at \(dash.hostname):\(dash.port)")
        DispatchQueue.main.async {
            self.delegate?.discovery(self, found: dash, from: dash.hostname)
        }
        conn.cancel()
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }
}
