//
//  App.swift
//  CarPlayBridge
//
//  手机屏幕（高德 App）→ 录屏扩展抓帧 → 裁剪缩放 → 848×304 JPEG → mySPIN 7195 → 杜卡迪车机。
//  与 DucatiMirror 是两个独立工程：那边是自研高德导航，这边只搬画面。
//

import SwiftUI

@main
struct CarPlayBridgeApp: App {
    @StateObject private var controller = BridgeController()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(controller)
                .preferredColorScheme(.dark)
        }
    }
}
