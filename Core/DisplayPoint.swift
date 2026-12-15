/// A position on the built-in display in points, with the display scale recorded beside it.
///
/// Keeping the scale lets a stored position map back to pixels of the frame it came from.
/// The schema pull request owns the full coordinate convention.
public struct DisplayPoint: Equatable, Sendable {
  public var x: Double
  public var y: Double
  /// Pixels per point when the position was recorded, such as 2 on a Retina display.
  public var scale: Double

  public init(x: Double, y: Double, scale: Double) {
    self.x = x
    self.y = y
    self.scale = scale
  }

  /// Converts a position in frame pixels to points.
  public init(pixelX: Double, pixelY: Double, scale: Double) {
    self.init(x: pixelX / scale, y: pixelY / scale, scale: scale)
  }

  public var pixelX: Double { x * scale }
  public var pixelY: Double { y * scale }
}
