//
//  FrameConverter.swift
//  CarPlayBridge
//
//  把解码出的 CVPixelBuffer 转成车机能吃的 JPEG：固定 848×304（杜卡迪 ICC_6_5 面板分辨率）。
//  CarPlay 画面是 16:9 / 4:3，跟 2.79:1 的车机屏不是一个比例，两种处理方式：
//    .crop  居中裁剪填满（画面最大，上下会被切掉）
//    .fit   等比缩放 + 上下黑边（画面完整，但只占中间一条）
//

import Foundation
import UIKit
import CoreImage

enum FitMode: String, CaseIterable {
    case crop
    case fit

    var label: String {
        switch self {
        case .crop: return "居中裁剪"
        case .fit:  return "等比留黑边"
        }
    }
}

final class FrameConverter {

    static var targetWidth: Int { BridgeShared.targetWidth }
    static var targetHeight: Int { BridgeShared.targetHeight }

    /// 转换结果（在转换队列上回调）：JPEG + 预览图
    var onFrame: ((Data, UIImage) -> Void)?
    var onLog: ((String) -> Void)?

    var mode: FitMode = .crop
    var jpegQuality: CGFloat = 0.62

    private let queue = DispatchQueue(label: "bridge.convert", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var busy = false
    private var converted = 0
    private var dropped = 0

    var convertedCount: Int { converted }
    var droppedCount: Int { dropped }

    func submit(_ pixelBuffer: CVPixelBuffer) {
        queue.async { [weak self] in
            guard let self = self else { return }
            // 转换跟不上就丢帧：投屏要的是最新一帧，不是全部帧
            if self.busy {
                self.dropped += 1
                return
            }
            self.busy = true
            defer { self.busy = false }

            guard let result = self.convert(pixelBuffer) else { return }
            self.converted += 1
            self.onFrame?(result.0, result.1)
        }
    }

    // MARK: - 转换

    private func convert(_ pb: CVPixelBuffer) -> (Data, UIImage)? {
        let image: UIImage?
        switch mode {
        case .crop: image = cropFill(pb)
        case .fit:  image = scaleFit(pb)
        }
        guard let img = image, let jpeg = img.jpegData(compressionQuality: jpegQuality) else {
            return nil
        }
        return (jpeg, img)
    }

    /// 居中裁剪填满 848×304
    private func cropFill(_ pb: CVPixelBuffer) -> UIImage? {
        let src = CIImage(cvPixelBuffer: pb)
        let ext = src.extent
        guard ext.width > 1, ext.height > 1 else { return nil }

        let targetAspect = CGFloat(Self.targetWidth) / CGFloat(Self.targetHeight)
        let srcAspect = ext.width / ext.height
        var crop = ext
        if srcAspect > targetAspect {
            let w = ext.height * targetAspect
            crop = CGRect(x: ext.midX - w / 2, y: ext.minY, width: w, height: ext.height)
        } else {
            let h = ext.width / targetAspect
            crop = CGRect(x: ext.minX, y: ext.midY - h / 2, width: ext.width, height: h)
        }

        let moved = src.transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        let scale = CGFloat(Self.targetWidth) / crop.width
        let scaled = moved.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let target = CGRect(x: 0, y: 0,
                            width: CGFloat(Self.targetWidth),
                            height: CGFloat(Self.targetHeight))
        guard let cg = context.createCGImage(scaled, from: target) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// 等比缩放 + 上下黑边
    private func scaleFit(_ pb: CVPixelBuffer) -> UIImage? {
        let src = CIImage(cvPixelBuffer: pb)
        let ext = src.extent
        guard ext.width > 1, ext.height > 1 else { return nil }

        let scale = min(CGFloat(Self.targetWidth) / ext.width,
                        CGFloat(Self.targetHeight) / ext.height)
        let w = ext.width * scale
        let h = ext.height * scale
        let scaled = src.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let canvas = CGRect(x: 0, y: 0,
                            width: CGFloat(Self.targetWidth),
                            height: CGFloat(Self.targetHeight))
        let renderer = UIGraphicsImageRenderer(size: canvas.size)
        return renderer.image { ctx in
            UIColor.black.setFill()
            ctx.fill(canvas)
            if let cg = context.createCGImage(scaled, from: scaled.extent) {
                UIImage(cgImage: cg).draw(in: CGRect(x: (canvas.width - w) / 2,
                                                    y: (canvas.height - h) / 2,
                                                    width: w, height: h))
            }
        }
    }
}
