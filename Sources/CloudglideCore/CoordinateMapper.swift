import Foundation

/// Maps coordinates reliably across multi-display macOS setups and Retina scaling factors.
///
/// Coordinate spaces:
/// - Image pixel space: (0,0) top-left of captured frame, (imageWidth, imageHeight) bottom-right.
/// - CG global screen point space: (0,0) top-left of primary display, Y grows downward.
///   Secondary displays can have negative X or Y origins.
/// - AppKit global screen point space: (0,0) bottom-left of primary display, Y grows upward.
public struct CoordinateMapper: Sendable {
    public let primaryDisplayHeight: Double

    public init(primaryDisplayHeight: Double) {
        self.primaryDisplayHeight = primaryDisplayHeight
    }

    private static func clampedFinite(_ value: Double, lower: Double, upper: Double) -> Double {
        guard !value.isNaN else { return lower }
        if value <= lower { return lower }
        if value >= upper { return upper }
        return value
    }

    private static func hasValidBounds(_ display: DisplayDescriptor) -> Bool {
        let b = display.cgBounds
        return b.x.isFinite && b.y.isFinite && b.width.isFinite && b.height.isFinite && b.width > 0 && b.height > 0
    }

    /// Converts a point in captured image pixels to CoreGraphics global screen points,
    /// strictly clamped to the display's half-open CG bounds `[minX, maxX) × [minY, maxY)`.
    public func imagePixelToCGScreenPoint(
        pixel: Point2D,
        imageWidth: Int,
        imageHeight: Int,
        display: DisplayDescriptor
    ) -> Point2D {
        guard imageWidth > 0, imageHeight > 0, Self.hasValidBounds(display) else {
            let safeX = display.cgBounds.x.isFinite ? display.cgBounds.x : 0.0
            let safeY = display.cgBounds.y.isFinite ? display.cgBounds.y : 0.0
            return Point2D(x: safeX, y: safeY)
        }
        let clampedX = Self.clampedFinite(pixel.x, lower: 0.0, upper: Double(imageWidth - 1))
        let clampedY = Self.clampedFinite(pixel.y, lower: 0.0, upper: Double(imageHeight - 1))

        let normX = clampedX / Double(imageWidth)
        let normY = clampedY / Double(imageHeight)

        let rawX = display.cgBounds.x + normX * display.cgBounds.width
        let rawY = display.cgBounds.y + normY * display.cgBounds.height
        let maxX = max(display.cgBounds.minX, display.cgBounds.maxX.nextDown)
        let maxY = max(display.cgBounds.minY, display.cgBounds.maxY.nextDown)
        return Point2D(
            x: Self.clampedFinite(rawX, lower: display.cgBounds.minX, upper: maxX),
            y: Self.clampedFinite(rawY, lower: display.cgBounds.minY, upper: maxY)
        )
    }

    /// Converts a CoreGraphics global screen point back to clamped captured image pixel coordinates.
    public func cgScreenPointToImagePixel(
        point: Point2D,
        imageWidth: Int,
        imageHeight: Int,
        display: DisplayDescriptor
    ) -> Point2D {
        guard imageWidth > 0, imageHeight > 0, Self.hasValidBounds(display) else {
            return Point2D(x: 0, y: 0)
        }
        let normX = (point.x - display.cgBounds.minX) / display.cgBounds.width
        let normY = (point.y - display.cgBounds.minY) / display.cgBounds.height
        let px = Self.clampedFinite(normX * Double(imageWidth), lower: 0.0, upper: Double(imageWidth - 1))
        let py = Self.clampedFinite(normY * Double(imageHeight), lower: 0.0, upper: Double(imageHeight - 1))
        return Point2D(x: px, y: py)
    }

    /// Converts a rect in captured image pixels to CoreGraphics global screen points,
    /// standardizing negative dimensions and clamping to display bounds.
    public func imageRectToCGScreenRect(
        rect: Rect2D,
        imageWidth: Int,
        imageHeight: Int,
        display: DisplayDescriptor
    ) -> Rect2D {
        guard imageWidth > 0, imageHeight > 0, Self.hasValidBounds(display),
              rect.x.isFinite, rect.y.isFinite, rect.width.isFinite, rect.height.isFinite else {
            let safeX = display.cgBounds.x.isFinite ? display.cgBounds.x : 0.0
            let safeY = display.cgBounds.y.isFinite ? display.cgBounds.y : 0.0
            return Rect2D(x: safeX, y: safeY, width: 0, height: 0)
        }
        let maxW = Double(imageWidth)
        let maxH = Double(imageHeight)
        let x0 = Self.clampedFinite(min(rect.x, rect.x + rect.width), lower: 0.0, upper: maxW)
        let x1 = Self.clampedFinite(max(rect.x, rect.x + rect.width), lower: 0.0, upper: maxW)
        let y0 = Self.clampedFinite(min(rect.y, rect.y + rect.height), lower: 0.0, upper: maxH)
        let y1 = Self.clampedFinite(max(rect.y, rect.y + rect.height), lower: 0.0, upper: maxH)

        let sx = display.cgBounds.width / maxW
        let sy = display.cgBounds.height / maxH
        return Rect2D(
            x: display.cgBounds.x + x0 * sx,
            y: display.cgBounds.y + y0 * sy,
            width: max(0.0, (x1 - x0) * sx),
            height: max(0.0, (y1 - y0) * sy)
        )
    }

    /// Converts a CoreGraphics global screen point (top-left origin) to AppKit screen point (bottom-left origin).
    public func cgPointToAppKitPoint(_ point: Point2D) -> Point2D {
        Point2D(x: point.x, y: primaryDisplayHeight - point.y)
    }

    /// Converts a CoreGraphics global rect (top-left origin) to AppKit screen rect (bottom-left origin).
    public func cgRectToAppKitRect(_ rect: Rect2D) -> Rect2D {
        let minX = min(rect.x, rect.x + rect.width)
        let maxY = max(rect.y, rect.y + rect.height)
        return Rect2D(
            x: minX,
            y: primaryDisplayHeight - maxY,
            width: abs(rect.width),
            height: abs(rect.height)
        )
    }

    /// Converts an image-pixel point directly to display-local AppKit overlay coordinates (origin bottom-left of that display).
    public func imagePixelToDisplayLocalAppKitPoint(
        pixel: Point2D,
        imageWidth: Int,
        imageHeight: Int,
        display: DisplayDescriptor
    ) -> Point2D {
        guard imageWidth > 0, imageHeight > 0, Self.hasValidBounds(display) else {
            return Point2D(x: 0, y: 0)
        }
        let normX = Self.clampedFinite(pixel.x, lower: 0.0, upper: Double(imageWidth)) / Double(imageWidth)
        let normY = Self.clampedFinite(pixel.y, lower: 0.0, upper: Double(imageHeight)) / Double(imageHeight)
        let localX = normX * display.cgBounds.width
        let localY = (1.0 - normY) * display.cgBounds.height
        return Point2D(x: localX, y: localY)
    }

    /// Converts an image-pixel rect directly to display-local AppKit overlay coordinates (origin bottom-left of that display),
    /// standardizing negative dimensions and clamping to display bounds.
    public func imageRectToDisplayLocalAppKitRect(
        rect: Rect2D,
        imageWidth: Int,
        imageHeight: Int,
        display: DisplayDescriptor
    ) -> Rect2D {
        guard imageWidth > 0, imageHeight > 0, Self.hasValidBounds(display),
              rect.x.isFinite, rect.y.isFinite, rect.width.isFinite, rect.height.isFinite else {
            return Rect2D(x: 0, y: 0, width: 0, height: 0)
        }
        let maxW = Double(imageWidth)
        let maxH = Double(imageHeight)
        let x0 = Self.clampedFinite(min(rect.x, rect.x + rect.width), lower: 0.0, upper: maxW)
        let x1 = Self.clampedFinite(max(rect.x, rect.x + rect.width), lower: 0.0, upper: maxW)
        let y0 = Self.clampedFinite(min(rect.y, rect.y + rect.height), lower: 0.0, upper: maxH)
        let y1 = Self.clampedFinite(max(rect.y, rect.y + rect.height), lower: 0.0, upper: maxH)

        let sx = display.cgBounds.width / maxW
        let sy = display.cgBounds.height / maxH
        let localX = x0 * sx
        let localW = max(0.0, (x1 - x0) * sx)
        let localH = max(0.0, (y1 - y0) * sy)
        let localY = max(0.0, display.cgBounds.height - (y1 * sy))
        return Rect2D(x: localX, y: localY, width: localW, height: localH)
    }
}

/// Computes a fast 64-bit difference hash (dHash) over luminance samples for frame-change detection.
public enum FrameHash {
    /// Computes Hamming distance between two 64-bit perceptual hashes (0 = identical, 64 = completely different).
    public static func hammingDistance(_ a: UInt64, _ b: UInt64) -> Int {
        (a ^ b).nonzeroBitCount
    }

    /// Computes a 64-bit dHash from an array of 9x8 (72) grayscale luminance bytes.
    public static func dHash9x8(_ grayscale: [UInt8]) -> UInt64 {
        guard grayscale.count >= 72 else { return 0 }
        var hash: UInt64 = 0
        var bit: UInt64 = 0
        for row in 0..<8 {
            let offset = row * 9
            for col in 0..<8 {
                if grayscale[offset + col] < grayscale[offset + col + 1] {
                    hash |= (1 << bit)
                }
                bit += 1
            }
        }
        return hash
    }
}
