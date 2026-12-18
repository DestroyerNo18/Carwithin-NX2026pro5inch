import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 用户导入的弹跳图案（单张 PNG 或 ≤5 秒视频抽出的 10 FPS 序列）。
struct NiuCustomSticker {
    static let maximumDuration: TimeInterval = 5.0
    static let framesPerSecond: Double = 10
    static let maximumPixelSize: CGFloat = 320

    let frames: [CGImage]
    let framesPerSecond: Double
    let isVideo: Bool
    let createdAt: Date
    let sourceName: String

    var duration: TimeInterval {
        Double(frames.count) / max(1, framesPerSecond)
    }

    var summary: String {
        if isVideo {
            return String(format: "视频 · %.1f 秒 · %d 帧", duration, frames.count)
        }
        guard let frame = frames.first else { return "图片" }
        return "图片 · \(frame.width)×\(frame.height)"
    }
}

enum NiuStickerImportError: LocalizedError {
    case unsupportedImage
    case unreadableVideo
    case tooLong(Double)
    case noVideoTrack
    case emptyAfterKeying
    case cannotCreateFrame

    var errorDescription: String? {
        switch self {
        case .unsupportedImage:
            return "无法读取这张图片，请换一张 PNG/JPEG 再试。"
        case .unreadableVideo:
            return "无法读取这个视频，请换一个 MP4/MOV 再试。"
        case .tooLong(let duration):
            return String(format: "视频 %.1f 秒，超过 5 秒上限，请先裁剪到 5 秒以内。", duration)
        case .noVideoTrack:
            return "这个文件里没有可用的视频轨道。"
        case .emptyAfterKeying:
            return "绿幕抠除后没有剩下可见画面，请确认素材是绿幕背景，或改用带透明通道的 PNG。"
        case .cannotCreateFrame:
            return "无法生成图案帧，请换一个小一点的素材再试。"
        }
    }
}

/// 把图片/绿幕视频处理成可叠加的透明背景序列，并保存在本机 Application Support。
enum NiuStickerImporter {
    static func image(data: Data, name: String = "图片") throws -> NiuCustomSticker {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw NiuStickerImportError.unsupportedImage
        }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(NiuCustomSticker.maximumPixelSize),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            throw NiuStickerImportError.unsupportedImage
        }
        var frame = try normalize(image)
        // 带透明通道的 PNG 保留原透明；不透明图片按绿幕处理。
        if !hasTransparency(frame) {
            frame = keyGreen(frame)
        }
        let frames = try cropUnion([frame])
        return NiuCustomSticker(frames: frames, framesPerSecond: 1, isVideo: false,
                                createdAt: Date(), sourceName: name)
    }

    static func video(url: URL, name: String = "视频") throws -> NiuCustomSticker {
        let asset = AVURLAsset(url: url)
        let seconds = CMTimeGetSeconds(asset.duration)
        guard seconds.isFinite, seconds > 0.05 else { throw NiuStickerImportError.unreadableVideo }
        guard seconds <= NiuCustomSticker.maximumDuration + 0.05 else {
            throw NiuStickerImportError.tooLong(seconds)
        }
        guard let track = asset.tracks(withMediaType: .video).first else {
            throw NiuStickerImportError.noVideoTrack
        }
        _ = track

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: NiuCustomSticker.maximumPixelSize,
                                       height: NiuCustomSticker.maximumPixelSize)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)

        // 最多 5 秒 × 10 FPS = 50 帧，和静止动态层的 10 Hz 刷新节奏一致。
        let count = min(50, max(1, Int(ceil(seconds * NiuCustomSticker.framesPerSecond))))
        var frames: [RGBAFrame] = []
        for index in 0..<count {
            let sample = min(max(0.02, Double(index) / NiuCustomSticker.framesPerSecond),
                             max(0.02, seconds - 0.02))
            let time = CMTime(seconds: sample, preferredTimescale: 600)
            let image = try generator.copyCGImage(at: time, actualTime: nil)
            var frame = try normalize(image)
            frame = keyGreen(frame)
            frames.append(frame)
        }
        let cropped = try cropUnion(frames)
        return NiuCustomSticker(frames: cropped, framesPerSecond: NiuCustomSticker.framesPerSecond,
                                isVideo: true, createdAt: Date(), sourceName: name)
    }

    // MARK: - 像素处理

    private struct RGBAFrame {
        let width: Int
        let height: Int
        var pixels: [UInt8] // RGBA premultipliedLast，行从上到下
    }

    private static func normalize(_ image: CGImage) throws -> RGBAFrame {
        let sourceWidth = max(1, image.width)
        let sourceHeight = max(1, image.height)
        let scale = min(1, NiuCustomSticker.maximumPixelSize / CGFloat(max(sourceWidth, sourceHeight)))
        let width = max(1, Int((CGFloat(sourceWidth) * scale).rounded()))
        let height = max(1, Int((CGFloat(sourceHeight) * scale).rounded()))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let drawn: Bool = pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: colorSpace, bitmapInfo: bitmapInfo) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { throw NiuStickerImportError.cannotCreateFrame }
        return RGBAFrame(width: width, height: height, pixels: pixels)
    }

    private static func hasTransparency(_ frame: RGBAFrame) -> Bool {
        var index = 3
        while index < frame.pixels.count {
            if frame.pixels[index] < 250 { return true }
            index += 4
        }
        return false
    }

    /// 简易绿幕抠像：绿色明显高于红/蓝的像素按强度转为透明，并做去绿溢色。
    private static func keyGreen(_ input: RGBAFrame) -> RGBAFrame {
        var frame = input
        for index in stride(from: 0, to: frame.pixels.count, by: 4) {
            let r = Int(frame.pixels[index])
            let g = Int(frame.pixels[index + 1])
            let b = Int(frame.pixels[index + 2])
            let maxRB = max(r, b)
            let difference = g - maxRB
            guard g > 42, difference > 6 else { continue }
            let strength = Double(difference) / Double(max(g, 1))
            var alpha = 1.0
            if strength >= 0.26 {
                alpha = 0
            } else if strength > 0.07 {
                alpha = (0.26 - strength) / 0.19
            }
            if alpha < 0.999 {
                let a = max(0, min(255, Int((Double(frame.pixels[index + 3]) * alpha).rounded())))
                frame.pixels[index + 3] = UInt8(a)
                frame.pixels[index] = UInt8(max(0, min(255, Int((Double(r) * alpha).rounded()))))
                frame.pixels[index + 1] = UInt8(max(0, min(255, Int((Double(min(g, maxRB)) * alpha).rounded()))))
                frame.pixels[index + 2] = UInt8(max(0, min(255, Int((Double(b) * alpha).rounded()))))
            } else {
                // 边缘轻微绿溢色：保留像素，只压回红/蓝上限。
                frame.pixels[index + 1] = UInt8(max(0, min(255, maxRB)))
            }
        }
        return frame
    }

    private static func cropUnion(_ frames: [RGBAFrame]) throws -> [CGImage] {
        guard let first = frames.first else { throw NiuStickerImportError.emptyAfterKeying }
        var minX = first.width, minY = first.height, maxX = -1, maxY = -1
        let alphaThreshold: UInt8 = 10
        for frame in frames {
            for y in 0..<frame.height {
                let row = y * frame.width * 4
                for x in 0..<frame.width {
                    if frame.pixels[row + x * 4 + 3] > alphaThreshold {
                        if x < minX { minX = x }
                        if x > maxX { maxX = x }
                        if y < minY { minY = y }
                        if y > maxY { maxY = y }
                    }
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { throw NiuStickerImportError.emptyAfterKeying }
        let padding = 4
        let x0 = max(0, minX - padding)
        let y0 = max(0, minY - padding)
        let x1 = min(first.width - 1, maxX + padding)
        let y1 = min(first.height - 1, maxY + padding)
        let width = max(1, x1 - x0 + 1)
        let height = max(1, y1 - y0 + 1)
        return try frames.map { frame in
            var cropped = [UInt8](repeating: 0, count: width * height * 4)
            let srcWidth = frame.width
            for y in 0..<height {
                let srcStart = ((y0 + y) * srcWidth + x0) * 4
                let dstStart = y * width * 4
                cropped.replaceSubrange(dstStart..<(dstStart + width * 4),
                                        with: frame.pixels[srcStart..<(srcStart + width * 4)])
            }
            guard let provider = CGDataProvider(data: Data(cropped) as CFData),
                  let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                      provider: provider, decode: nil, shouldInterpolate: true,
                                      intent: .defaultIntent) else {
                throw NiuStickerImportError.cannotCreateFrame
            }
            return image
        }
    }
}

/// 存到 Application Support/NiuCustomSticker：manifest.json + frame_000.png…
enum NiuStickerStore {
    private struct Manifest: Codable {
        let framesPerSecond: Double
        let frameCount: Int
        let width: Int
        let height: Int
        let isVideo: Bool
        let createdAt: Date
        let sourceName: String
    }

    private static var directoryURL: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent("NiuCustomSticker", isDirectory: true)
    }

    private static func manifestURL(_ directory: URL) -> URL {
        directory.appendingPathComponent("manifest.json")
    }

    static func metadata() -> (summary: String, isVideo: Bool)? {
        guard let directory = directoryURL,
              let data = try? Data(contentsOf: manifestURL(directory)),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.frameCount > 0 else { return nil }
        let summary: String
        if manifest.isVideo {
            let duration = Double(manifest.frameCount) / max(1, manifest.framesPerSecond)
            summary = String(format: "视频 · %.1f 秒 · %d 帧", duration, manifest.frameCount)
        } else {
            summary = "图片 · \(manifest.width)×\(manifest.height)"
        }
        return (summary, manifest.isVideo)
    }

    static var summary: String {
        metadata()?.summary ?? "未导入"
    }

    static func load() -> NiuCustomSticker? {
        guard let directory = directoryURL,
              let data = try? Data(contentsOf: manifestURL(directory)),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.frameCount > 0 else { return nil }
        var frames: [CGImage] = []
        frames.reserveCapacity(manifest.frameCount)
        for index in 0..<manifest.frameCount {
            let url = directory.appendingPathComponent(String(format: "frame_%03d.png", index))
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let frame = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            frames.append(frame)
        }
        return NiuCustomSticker(frames: frames, framesPerSecond: manifest.framesPerSecond,
                                isVideo: manifest.isVideo, createdAt: manifest.createdAt,
                                sourceName: manifest.sourceName)
    }

    static func save(_ sticker: NiuCustomSticker) throws {
        guard let directory = directoryURL, let first = sticker.frames.first else {
            throw NiuStickerImportError.cannotCreateFrame
        }
        let fileManager = FileManager.default
        let parent = directory.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        let temporary = parent.appendingPathComponent("NiuCustomSticker.importing", isDirectory: true)
        try? fileManager.removeItem(at: temporary)
        try fileManager.createDirectory(at: temporary, withIntermediateDirectories: true)
        do {
            for (index, frame) in sticker.frames.enumerated() {
                let url = temporary.appendingPathComponent(String(format: "frame_%03d.png", index))
                guard let destination = CGImageDestinationCreateWithURL(
                    url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                    throw NiuStickerImportError.cannotCreateFrame
                }
                CGImageDestinationAddImage(destination, frame, nil)
                guard CGImageDestinationFinalize(destination) else {
                    throw NiuStickerImportError.cannotCreateFrame
                }
            }
            let manifest = Manifest(framesPerSecond: sticker.framesPerSecond,
                                    frameCount: sticker.frames.count,
                                    width: first.width, height: first.height,
                                    isVideo: sticker.isVideo, createdAt: sticker.createdAt,
                                    sourceName: sticker.sourceName)
            let data = try JSONEncoder().encode(manifest)
            try data.write(to: manifestURL(temporary), options: .atomic)
            try? fileManager.removeItem(at: directory)
            try fileManager.moveItem(at: temporary, to: directory)
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
    }

    static func delete() {
        guard let directory = directoryURL else { return }
        try? FileManager.default.removeItem(at: directory)
    }
}
