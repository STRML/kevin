import GhosttyTerminal
import IOSurface
import UIKit

extension UITerminalView {
    /// A value that changes when Ghostty hands the render server a new frame:
    /// the IOSurface its layer shows and that surface's seed. Ghostty has no
    /// frame-presented callback, so the scroll slide polls this each display
    /// tick. Nil before the surface layer has contents.
    var presentedFrameToken: String? {
        for layer in layer.sublayers ?? [] where !(layer.delegate is UIView) {
            guard let contents = layer.contents else { continue }
            let object = contents as CFTypeRef
            guard CFGetTypeID(object) == IOSurfaceGetTypeID() else { return "other:\(type(of: contents))" }
            let surface = unsafeBitCast(object, to: IOSurfaceRef.self)
            let address = Int(bitPattern: Unmanaged.passUnretained(surface).toOpaque())
            return "\(address):\(IOSurfaceGetSeed(surface))"
        }
        return nil
    }

    /// The colour at the picture's top-left corner, which is the terminal's
    /// background: what shows in the strip a slide uncovers.
    func cornerColor() -> UIColor? {
        guard let image = snapshotImage()?.cgImage?.cropping(to: CGRect(x: 0, y: 0, width: 1, height: 1)) else {
            return nil
        }
        var pixel = [UInt8](repeating: 0, count: 4)
        let drew = pixel.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        guard drew, pixel[3] > 0 else { return nil }
        return UIColor(
            red: CGFloat(pixel[0]) / 255, green: CGFloat(pixel[1]) / 255,
            blue: CGFloat(pixel[2]) / 255, alpha: 1)
    }
}

extension HeelerTerminalView {
    /// A hash of the pixels the layer tree holds for one row of the grid, drawn
    /// on its own so reading it each display tick stays cheap. The slide uses it
    /// to see when the pixels of a row a frame changed are on screen. It draws
    /// at one pixel per point and opaque, a ninth of a phone's pixels: the hash
    /// only has to differ when the row's picture does.
    func rowPixelHash(_ row: Int) -> Int? {
        let mapper = gridPointMapper
        let rect = CGRect(
            x: 0, y: mapper.gridOrigin.y + CGFloat(row) * mapper.cellSize.height,
            width: bounds.width, height: mapper.cellSize.height)
        guard rect.height > 0, rect.width > 0 else { return nil }
        var drew = false
        let image = UIGraphicsImageRenderer(bounds: rect, format: Self.rowHashFormat).image { _ in
            drew = drawHierarchy(in: bounds, afterScreenUpdates: false)
        }
        guard drew, let data = image.cgImage?.dataProvider?.data else { return nil }
        return (data as Data).hashValue
    }

    private static let rowHashFormat: UIGraphicsImageRendererFormat = {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return format
    }()
}
