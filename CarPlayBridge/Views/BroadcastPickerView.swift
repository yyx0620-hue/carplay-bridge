//
//  BroadcastPickerView.swift
//  CarPlayBridge
//
//  系统录屏扩展的启动入口。iOS 只允许用户手动确认开始录屏（不能代码偷偷开），
//  所以这里嵌系统的 RPSystemBroadcastPickerView，并把 preferredExtension 指到
//  我们自己的扩展，省得用户在一堆直播平台里找。
//

import SwiftUI
import ReplayKit

struct BroadcastPickerView: UIViewRepresentable {

    var preferredExtension: String? = BridgeShared.extensionBundleID
    var tint: UIColor = .white

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let view = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 46, height: 46))
        view.preferredExtension = preferredExtension
        view.showsMicrophoneButton = false
        view.backgroundColor = .clear
        recolor(view)
        return view
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {
        recolor(uiView)
    }

    /// 系统把真正的按钮藏在几层 subview 里，图标是灰色相机，深色背景上几乎看不见。
    /// 递归找到那个 UIButton，换成录制图标并染白。
    private func recolor(_ view: UIView) {
        for sub in view.subviews {
            if let button = sub as? UIButton {
                button.tintColor = tint
                button.setImage(UIImage(systemName: "record.circle"), for: .normal)
                button.setPreferredSymbolConfiguration(
                    UIImage.SymbolConfiguration(pointSize: 30, weight: .regular), forImageIn: .normal)
            } else {
                recolor(sub)
            }
        }
    }
}
