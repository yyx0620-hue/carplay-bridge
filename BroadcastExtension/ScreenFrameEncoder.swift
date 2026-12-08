//
//  ScreenFrameEncoder.swift
//  BroadcastExtension
//
//  录屏帧（CVPixelBuffer，通常是 1179×2556 的 BGRA）→ 车机能吃的 848×304 JPEG。
//
//  三条约束决定了这里的写法：
//    1. 扩展进程内存上限很紧（50MB 量级），所以不碰 UIImage，全程 CIImage + CGImage +
//       ImageIO，只留一张 848×304 的成品图（约 1MB）。
//    2. 抓屏回调给的 pixelBuffer 在回调返回后会被系统回收，必须当场渲染掉，不能存引用。
//    3. 车机是按需拉帧的，同一张图可能被要两次；按"代次"缓存编码结果，避免重复编码。
//

import Foundation
import CoreImage
import CoreVideo
import ImageIO
import MobileCoreServices

final class ScreenFrameEncoder {

    private let lock = NSLock()
    private let context = CIContext(options: [.cacheIntermediates: false, .name: "screen-encoder"])

    private var width = 848
    private var height = 304
    private var fitMode = "crop"
    private var rotation = "auto"
    private var quality: CGFloat = 0.62

    private var latestImage: CGImage?
    private var generation = 0
    private var cachedJPEG: Data?
    private var cachedGeneration = -1
    private var encodedCount = 0

    var encodedTotal: Int {
        lock.lock(); defer { lock.unlock() }
        return encodedCount
    }

    var currentGeneration: Int {
        lock.lock(); defer { lock.unlock() }
        return generation
    }

    func configure(width: Int, height: Int, fitMode: String, rotation: String, quality: Double) {
        lock.lock(); defer { lock.unlock() }
        self.width = max(64, width)
        self.height = max(64, height)
        self.fitMode = fitMode
        self.rotation = rotation
        self.quality = CGFloat(min(max(quality, 0.2), 0.95))
        cachedJPEG = nil
        cachedGeneration = -1
    }

    // MARK: - 抓屏帧进来

    func update(pixelBuffer: CVPixelBuffer) {
        var image = CIImage(cvPixelBuffer: pixelBuffer)

        // 旋转：ReplayKit 一般已经按屏幕方向给好，只有投出来是躺着的才需要动这里
        switch rotation {
        case "cw":  image = image.oriented(.right)
        case "ccw": image = image.oriented(.left)
        default:    break
        }

        lock.lock()
        let w = CGFloat(width), h = CGFloat(height)
        let mode = fitMode
        lock.unlock()

        let extent = image.extent
        guard extent.width > 1, extent.height > 1 else { return }
        let canvas = CGRect(x: 0, y: 0, width: w, height: h)
        let targetAspect = w / h
        let srcAspect = extent.width / extent.height

        var cg: CGImage?

        if mode == "fit" {
            // 等比缩到 canvas 里，四周补黑
            let scale = min(w / extent.width, h / extent.height)
            let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let sw = extent.width * scale
            let sh = extent.height * scale
            let placed = scaled.transformed(by: CGAffineTransform(
                translationX: (w - sw) / 2 - scaled.extent.minX,
                y: (h - sh) / 2 - scaled.extent.minY))
            let background = CIImage(color: CIColor.black).cropped(to: canvas)
            cg = context.createCGImage(placed.composited(over: background), from: canvas)
        } else {
            // 居中裁剪填满：手机是竖长的，横屏导航下这里会切掉左右一点点
            var crop = extent
            if srcAspect > targetAspect {
                let cw = extent.height * targetAspect
                crop = CGRect(x: extent.midX - cw / 2, y: extent.minY, width: cw, height: extent.height)
            } else {
                let ch = extent.width / targetAspect
                crop = CGRect(x: extent.minX, y: extent.midY - ch / 2, width: extent.width, height: ch)
            }
            let moved = image.transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            let scale = w / crop.width
            let scaled = moved.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            cg = context.createCGImage(scaled, from: canvas)
        }

        guard let image2 = cg else { return }
        lock.lock()
        latestImage = image2
        generation += 1
        lock.unlock()
    }

    // MARK: - 车机拉帧时取 JPEG

    /// 同一代只编一次；返回 nil 表示还没抓到任何画面。
    func currentJPEG() -> Data? {
        lock.lock()
        if cachedGeneration == generation, let data = cachedJPEG {
            lock.unlock()
            return data
        }
        guard let image = latestImage else {
            lock.unlock()
            return nil
        }
        let q = quality
        let gen = generation
        lock.unlock()

        guard let data = Self.encodeJPEG(image, quality: q) else { return nil }

        lock.lock()
        // 编码期间又来新帧也没关系：以最新的为准
        cachedJPEG = data
        cachedGeneration = gen
        encodedCount += 1
        lock.unlock()
        return data
    }

    private static func encodeJPEG(_ image: CGImage, quality: CGFloat) -> Data? {
        let buffer = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(buffer, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image,
                                   [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return buffer as Data
    }
}
