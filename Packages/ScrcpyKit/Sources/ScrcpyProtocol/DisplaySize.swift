import Foundation

/// The Android setting uses "WIDTHxHEIGHT/DPI".
public struct DisplaySize: Equatable, Hashable, Codable, Sendable, CustomStringConvertible {
    public var width: Int
    public var height: Int
    public var dpi: Int

    /// Some phones stopped at 3024 pixels. 2560 pixels operates correctly.
    public static let safeLongestSide = 2560

    public init(width: Int, height: Int, dpi: Int) {
        (self.width, self.height, self.dpi) = (width, height, dpi)
    }

    /// Makes one dp as large as one point.
    /// - Parameters:
    ///   - points: The length of `width` in points.
    ///   - reserved: Pixels to keep free at the bottom.
    public init(
        screenWidth width: Int, height: Int, points: Double, reserved: Int = 0, longestSide limit: Int = safeLongestSide
    ) {
        let height = reserved > 0 ? (height - reserved) / 8 * 8 : height
        let dpi = points > 0 ? 160 * Double(width) / points : 320
        let longest = max(width, height)
        guard limit > 0, longest > limit else {
            self.init(width: width, height: height, dpi: Int(dpi.rounded()))
            return
        }
        // Also change the density, to keep the size of all items. scrcpy needs multiples of 8.
        let scale = Double(limit) / Double(longest)
        self.init(
            width: Int(Double(width) * scale) / 8 * 8, height: Int(Double(height) * scale) / 8 * 8,
            dpi: Int((dpi * scale).rounded()))
    }

    public var description: String { "\(width)x\(height)/\(dpi)" }
}
