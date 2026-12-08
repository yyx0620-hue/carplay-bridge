//
//  TestPatternSource.swift
//  CarPlayBridge
//
//  不需要 CarWithin 也能验证「JPEG → mySPIN → 车机」这一段：车机每次请求帧时
//  现画一张测试图案（网格 + 移动色块 + 帧计数）。桥接链路出问题时，先用它把锅
//  限定在两端之一。
//

import Foundation
import UIKit

final class TestPatternSource {

    private var frameIndex = 0
    private let lock = NSLock()

    /// 车机请求帧时调用（在 mySPIN 的帧队列上）
    func nextFrame(width: Int, height: Int) -> Data? {
        lock.lock()
        frameIndex += 1
        let index = frameIndex
        lock.unlock()

        let size = CGSize(width: CGFloat(max(width, 1)), height: CGFloat(max(height, 1)))
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { ctx in
            let cg = ctx.cgContext

            // 底色
            UIColor(red: 0.05, green: 0.06, blue: 0.09, alpha: 1).setFill()
            cg.fill(CGRect(origin: .zero, size: size))

            // 网格
            cg.setStrokeColor(UIColor(white: 1, alpha: 0.10).cgColor)
            cg.setLineWidth(1)
            var x: CGFloat = 0
            while x < size.width { cg.move(to: CGPoint(x: x, y: 0)); cg.addLine(to: CGPoint(x: x, y: size.height)); x += 40 }
            var y: CGFloat = 0
            while y < size.height { cg.move(to: CGPoint(x: 0, y: y)); cg.addLine(to: CGPoint(x: size.width, y: y)); y += 40 }
            cg.strokePath()

            // 边框
            cg.setStrokeColor(UIColor(red: 0.9, green: 0.15, blue: 0.1, alpha: 1).cgColor)
            cg.setLineWidth(3)
            cg.stroke(CGRect(origin: .zero, size: size).insetBy(dx: 2, dy: 2))

            // 移动色块：一眼看出帧在刷新
            let t = CGFloat(index % 60) / 60.0
            let blockW: CGFloat = 90
            let bx = (size.width - blockW) * t
            UIColor(red: 0.1, green: 0.55, blue: 1.0, alpha: 1).setFill()
            cg.fill(CGRect(x: bx, y: size.height - 34, width: blockW, height: 6))

            // 文字
            let title = "CarPlayBridge · TEST PATTERN"
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 24, weight: .semibold),
                .foregroundColor: UIColor.white
            ]
            title.draw(at: CGPoint(x: 16, y: 14), withAttributes: titleAttrs)

            let frameText = "frame \(index)   \(width)×\(height)   JPEG"
            let frameAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: 16, weight: .regular),
                .foregroundColor: UIColor(white: 0.75, alpha: 1)
            ]
            frameText.draw(at: CGPoint(x: 16, y: 46), withAttributes: frameAttrs)

            let hint = "如果车机看到这张图：投屏链路 OK，问题在 CarWithin 那头"
            let hintAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 14),
                .foregroundColor: UIColor(white: 0.55, alpha: 1)
            ]
            hint.draw(at: CGPoint(x: 16, y: size.height - 30), withAttributes: hintAttrs)
        }

        return image.jpegData(compressionQuality: 0.7)
    }

    func reset() {
        lock.lock(); frameIndex = 0; lock.unlock()
    }
}
