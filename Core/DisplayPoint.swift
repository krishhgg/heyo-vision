/// A position on the built-in display in points, with the display scale recorded beside it.
///
/// The origin is the top-left corner of the built-in display and y grows downward, as in screen
/// frames. Positions from AppKit, whose origin is bottom-left, are flipped before they reach
/// `Core`. Keeping the scale lets a stored position map back to pixels of the frame it came from.
public struct DisplayPoint: Codable, Hashable, Sendable {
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

/// A rectangle on the built-in display, such as the region a signal names. It uses the same
/// points, origin and scale as `DisplayPoint`, and `x` and `y` are its top-left corner.
public struct DisplayRect: Codable, Hashable, Sendable {
  public var x: Double
  public var y: Double
  public var width: Double
  public var height: Double
  public var scale: Double

  public init(x: Double, y: Double, width: Double, height: Double, scale: Double) {
    self.x = x
    self.y = y
    self.width = width
    self.height = height
    self.scale = scale
  }
}
