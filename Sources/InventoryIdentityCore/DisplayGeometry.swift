import CoreGraphics

public enum DisplayGeometry {
  public static func bounds(of display: CGDirectDisplayID) -> CGRect? {
    bounds(of: display, isOnline: { CGDisplayIsOnline($0) != 0 }, readBounds: CGDisplayBounds)
  }

  static func bounds(of display: CGDirectDisplayID, isOnline: (CGDirectDisplayID) -> Bool,
    readBounds: (CGDirectDisplayID) -> CGRect) -> CGRect? {
    guard display != kCGNullDirectDisplay, isOnline(display) else { return nil }
    let frame = readBounds(display)
    return isOnline(display) && ItemFrame(frame).isUsable ? frame : nil
  }
}
