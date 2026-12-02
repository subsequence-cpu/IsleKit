import AppKit
import ApplicationServices

// Optional WindowServer APIs for identifying and selecting windows across Spaces.
enum WindowServer {
  private static func symbol<T>(_ name: String, _: T.Type) -> T? {
    guard let pointer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
    return unsafeBitCast(pointer, to: T.self)
  }

  private static let connection = symbol("CGSMainConnectionID", (@convention(c) () -> UInt32).self)?() ?? 0
  private static let copySpaces = symbol("CGSCopySpacesForWindows",
    (@convention(c) (UInt32, Int32, CFArray) -> Unmanaged<CFArray>?).self)
  private static let isOrdered = symbol("CGSWindowIsOrderedIn",
    (@convention(c) (UInt32, CGWindowID, UnsafeMutablePointer<UInt8>) -> CGError).self)
  private static let axNumber = symbol("_AXUIElementGetWindow",
    (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError).self)
  private static let getProcess = symbol("GetProcessForPID",
    (@convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus).self)
  private static let front = symbol("_SLPSSetFrontProcessWithOptions",
    (@convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> CGError).self)
  private static let capture = symbol("CGSHWCaptureWindowList",
    (@convention(c) (UInt32, UnsafeMutablePointer<CGWindowID>, UInt32, UInt32) -> Unmanaged<CFArray>?).self)

  static func spaces(_ id: CGWindowID) -> [NSNumber]? {
    guard connection != 0 else { return nil }
    return copySpaces?(connection, 7, [NSNumber(value: id)] as CFArray)?.takeRetainedValue() as? [NSNumber]
  }

  static func ordered(_ id: CGWindowID) -> Bool? {
    var value: UInt8 = 0
    guard connection != 0, isOrdered?(connection, id, &value) == .success else { return nil }
    return value != 0
  }

  static func number(_ element: AXUIElement) -> CGWindowID? {
    var id: CGWindowID = 0
    return axNumber?(element, &id) == .success && id != 0 ? id : nil
  }

  static func raise(_ id: CGWindowID, pid: pid_t) -> Bool {
    var process = ProcessSerialNumber()
    guard getProcess?(pid, &process) == noErr else { return false }
    return front?(&process, id, 0x200) == .success
  }

  // Caller supplies only windows eligible for screen sharing. Return a bounded thumbnail.
  static func thumbnail(_ id: CGWindowID, width: CGFloat, height: CGFloat) -> CGImage? {
    var number = id
    guard CGPreflightScreenCaptureAccess(), connection != 0,
      let result = capture?(connection, &number, 1, (1 << 8) | (1 << 11))?.takeRetainedValue(),
      let images = result as? [CGImage], let image = images.first, image.width > 1, image.height > 1 else { return nil }
    let scale = min(1, width / CGFloat(image.width), height / CGFloat(image.height))
    let w = max(1, Int(CGFloat(image.width) * scale)), h = max(1, Int(CGFloat(image.height) * scale))
    guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.interpolationQuality = .medium
    context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    return context.makeImage()
  }
}
