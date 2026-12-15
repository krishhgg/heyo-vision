import Testing

@testable import Core

struct DisplayPointTests {
  @Test func convertsBetweenPointsAndPixels() {
    // The far corner of the built-in display: 1512 by 982 points at scale 2.
    let corner = DisplayPoint(pixelX: 3024, pixelY: 1964, scale: 2)
    #expect(corner == DisplayPoint(x: 1512, y: 982, scale: 2))
    #expect(corner.pixelX == 3024)
    #expect(corner.pixelY == 1964)
  }
}
