import AppKit
import CoreGraphics
import CryptoKit

enum ScreenLocator {
    static func underMouse() -> NSScreen? {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { NSMouseInRect(location, $0.frame, false) }) ?? NSScreen.main
    }
}

enum ImageDecoding {
    static func cgImage(from image: NSImage) -> CGImage? {
        guard image.size.width > 1, image.size.height > 1 else { return nil }
        var proposed = CGRect(origin: .zero, size: image.size)
        if let cg = image.cgImage(forProposedRect: &proposed, context: nil, hints: nil),
           cg.width > 1, cg.height > 1 {
            return cg
        }

        let pixelsWide = max(1, Int(image.size.width.rounded()))
        let pixelsHigh = max(1, Int(image.size.height.rounded()))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelsWide,
            pixelsHigh: pixelsHigh,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }

        rep.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.clear.setFill()
        NSRect(origin: .zero, size: image.size).fill()
        image.draw(in: NSRect(origin: .zero, size: image.size), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }

    /// 把图片缩成小图再取哈希，同一张图无论来自剪贴板还是文件都能对上。
    static func fingerprint(of image: NSImage) -> String {
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &pixels,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            return UUID().uuidString
        }

        let graphics = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()

        let digest = SHA256.hash(data: Data(pixels))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func thumbnail(of image: NSImage, height: CGFloat = 36) -> NSImage {
        let aspect = max(0.2, image.size.width / max(image.size.height, 1))
        let thumbSize = NSSize(width: max(18, min(72, height * aspect)), height: height)
        return NSImage(size: thumbSize, flipped: false) { rect in
            image.draw(in: rect)
            return true
        }
    }

    static func stableImage(cgImage: CGImage) -> NSImage {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        let image = NSImage(size: NSSize(width: rep.pixelsWide, height: rep.pixelsHigh))
        image.addRepresentation(rep)
        return image
    }
}
