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

    /// Converts a point in captured image pixels to CoreGraphics global screen points, clamped to display bounds.
    public func imagePixelToCGScreenPoint(
        pixel: Point2D,
        imageWidth: Int,
        imageHeight: Int,
        display: DisplayDescriptor
    ) -> Point2D {
        guard imageWidth > 0, imageHeight > 0 else {
            return Point2D(x: display.cgBounds.x, y: display.cgBounds.y)
        }
        let clampedX = min(max(pixel.x, 0.0), Double(imageWidth - 1))
        let clampedY = min(max(pixel.y, 0.0), Double(imageHeight - 1))

        let normX = clampedX / Double(imageWidth)
        let normY = clampedY / Double(imageHeight)

        let screenX = display.cgBounds.x + normX * display.cgBounds.width
        let screenY = display.cgBounds.y + normY * display.cgBounds.height
        return Point2D(x: screenX, y: screenY)
    }

    /// Converts a rect in captured image pixels to CoreGraphics global screen points.
    public func imageRectToCGScreenRect(
        rect: Rect2D,
        imageWidth: Int,
        imageHeight: Int,
        display: DisplayDescriptor
    ) -> Rect2D {
        guard imageWidth > 0, imageHeight > 0 else {
            return Rect2D(x: display.cgBounds.x, y: display.cgBounds.y, width: 0, height: 0)
        }
        let sx = display.cgBounds.width / Double(imageWidth)
        let sy = display.cgBounds.height / Double(imageHeight)
        return Rect2D(
            x: display.cgBounds.x + rect.x * sx,
            y: display.cgBounds.y + rect.y * sy,
            width: rect.width * sx,
            height: rect.height * sy
        )
    }

    /// Converts a CoreGraphics global screen point (top-left origin) to AppKit screen point (bottom-left origin).
    public func cgPointToAppKitPoint(_ point: Point2D) -> Point2D {
        Point2D(x: point.x, y: primaryDisplayHeight - point.y)
    }

    /// Converts a CoreGraphics global rect (top-left origin) to AppKit screen rect (bottom-left origin).
    public func cgRectToAppKitRect(_ rect: Rect2D) -> Rect2D {
        Rect2D(
            x: rect.x,
            y: primaryDisplayHeight - (rect.y + rect.height),
            width: rect.width,
            height: rect.height
        )
    }

    /// Converts an image-pixel point directly to display-local AppKit overlay coordinates (origin bottom-left of that display).
    public func imagePixelToDisplayLocalAppKitPoint(
        pixel: Point2D,
        imageWidth: Int,
        imageHeight: Int,
        display: DisplayDescriptor
    ) -> Point2D {
        guard imageWidth > 0, imageHeight > 0 else {
            return Point2D(x: 0, y: 0)
        }
        let normX = min(max(pixel.x, 0.0), Double(imageWidth)) / Double(imageWidth)
        let normY = min(max(pixel.y, 0.0), Double(imageHeight)) / Double(imageHeight)
        let localX = normX * display.cgBounds.width
        let localY = (1.0 - normY) * display.cgBounds.height
        return Point2D(x: localX, y: localY)
    }

    /// Converts an image-pixel rect directly to display-local AppKit overlay coordinates (origin bottom-left of that display).
    public func imageRectToDisplayLocalAppKitRect(
        rect: Rect2D,
        imageWidth: Int,
        imageHeight: Int,
        display: DisplayDescriptor
    ) -> Rect2D {
        guard imageWidth > 0, imageHeight > 0 else {
            return Rect2D(x: 0, y: 0, width: 0, height: 0)
        }
        let sx = display.cgBounds.width / Double(imageWidth)
        let sy = display.cgBounds.height / Double(imageHeight)
        let localX = rect.x * sx
        let localW = rect.width * sx
        let localH = rect.height * sy
        let localY = display.cgBounds.height - ((rect.y + rect.height) * sy)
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
