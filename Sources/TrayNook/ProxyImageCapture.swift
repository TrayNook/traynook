import AppKit
import InventoryIdentityCore

/// Captured pixels of one status window. Held in memory for the session only;
/// never written to disk. Public capture works only while the window is
/// onscreen, so hidden items show their last image from when they were visible.
struct ProxyImage {
  let image: NSImage
  let pixelWidth: Int
  let pixels: [UInt8]
}

enum ProxyImageCapture {
  static let preferenceKey = "dropdownGlyphs"
  static var prefersGlyphs: Bool { UserDefaults.standard.bool(forKey: preferenceKey) }
  static var isAuthorized: Bool { CGPreflightScreenCaptureAccess() }

  /// Shows the system prompt once per process; later calls only open System Settings.
  static func request() {
    // TCC lists an app under Screen Recording only after it actually attempts a
    // capture; the request call alone did not register the ad-hoc build. One
    // onscreen pixel is enough and nothing is kept.
    _ = CGWindowListCreateImage(CGRect(x: 0, y: 0, width: 1, height: 1), .optionOnScreenOnly, kCGNullWindowID, [])
    if !CGRequestScreenCaptureAccess() {
      NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }
  }

  /// One onscreen status window. Returns nil without Screen Recording, and
  /// nil for offscreen windows: the public API does not composite those
  /// (verified on macOS 15.7; Ice needs a private SkyLight call for that).
  static func capture(windowID: UInt32, frame: ItemFrame, previous: ProxyImage? = nil) -> ProxyImage? {
    guard isAuthorized, frame.isUsable,
      let cgImage = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(windowID),
        [.boundsIgnoreFraming, .bestResolution])
    else { return nil }
    return prepare(cgImage, frame: frame, previous: previous)
  }

  /// Preserve the previous glyph for empty samples and skip unchanged samples before classification.
  static func prepare(_ cgImage: CGImage, frame: ItemFrame, previous: ProxyImage?) -> ProxyImage? {
    let size = NSSize(width: frame.width, height: frame.height)
    guard cgImage.width > 1, cgImage.height > 1, let pixels = rgba(of: cgImage) else { return nil }
    if let previous, previous.image.size == size, previous.pixelWidth == cgImage.width,
      previous.pixels == pixels { return nil }
    guard let monochrome = glyphsAreMonochrome(rgba: pixels) else { return nil }
    let image = NSImage(cgImage: cgImage, size: size)
    image.isTemplate = monochrome
    return ProxyImage(image: image, pixelWidth: cgImage.width, pixels: pixels)
  }

  private static func rgba(of image: CGImage) -> [UInt8]? {
    var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
    let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
      guard let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
        bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
      context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
      return true
    }
    return drawn ? pixels : nil
  }

  /// A template has fewer than 5% colored pixels. An empty sample has no glyph to replace the cache.
  static func glyphsAreMonochrome(rgba: [UInt8]) -> Bool? {
    guard rgba.count.isMultiple(of: 4) else { return nil }
    var opaque = 0, colored = 0
    for offset in stride(from: 0, to: rgba.count, by: 4) {
      let alpha = Int(rgba[offset + 3])
      guard alpha >= 128 else { continue }
      opaque += 1
      let r = Int(rgba[offset]), g = Int(rgba[offset + 1]), b = Int(rgba[offset + 2])
      // Premultiplied: a spread above ~12% of alpha is real color, not antialiasing.
      if max(abs(r - g), abs(g - b), abs(r - b)) * 255 > 30 * alpha { colored += 1 }
    }
    return opaque == 0 ? nil : colored * 20 < opaque
  }
}
