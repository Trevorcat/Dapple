import Cocoa
import FlutterMacOS

/// A release-test channel for this window only. Launch Services must deliver the
/// configured directory (the ordinary sandbox grant) before any script runs.
final class MacAutomation {
  private let directory: URL
  private weak var window: NSWindow?
  private let presenter: DappleViewPlugin
  private let files: DesktopFiles
  private var grant: URL?
  private var scoped = false
  private var waiting: FlutterResult?

  init?(window: NSWindow, files: DesktopFiles, presenter: DappleViewPlugin, messenger: FlutterBinaryMessenger) {
    guard let path = ProcessInfo.processInfo.environment["DAPPLE_AUTOMATION_DIR"], path.hasPrefix("/") else { return nil }
    directory = URL(fileURLWithPath: path).standardizedFileURL
    self.window = window
    self.files = files
    self.presenter = presenter
    let channel = FlutterMethodChannel(name: "dapple/mac-automation", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in self?.handle(call, result) }
  }

  deinit { if scoped { grant?.stopAccessingSecurityScopedResource() } }

  func accept(_ url: URL) -> Bool {
    guard url.standardizedFileURL.path == directory.path else { return false }
    if grant == nil {
      scoped = url.startAccessingSecurityScopedResource()
      grant = url
      waiting?(directory.path)
      waiting = nil
    }
    return true
  }

  private func child(_ name: Any?) throws -> URL {
    guard let name = name as? String, !name.isEmpty, name != ".", name != "..",
          !name.contains("/"), let grant = grant else { throw CocoaError(.fileReadInvalidFileName) }
    let url = grant.appendingPathComponent(name)
    guard url.resolvingSymlinksInPath().deletingLastPathComponent().path == grant.resolvingSymlinksInPath().path else {
      throw CocoaError(.fileReadNoPermission)
    }
    return url
  }

  // WindowServer can return an opaque black window with valid dimensions.
  private func containsContent(_ image: CGImage) -> Bool {
    let width = 32, height = 24
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    return pixels.withUnsafeMutableBytes { bytes in
      guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      let rgba = bytes.bindMemory(to: UInt8.self)
      return (0..<width * height).filter { i in
        let p = i * 4
        return rgba[p + 3] > 200 && max(rgba[p], rgba[p + 1], rgba[p + 2]) > 24
      }.count > width * height / 8
    }
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    guard let window = window else { return result(FlutterError(code: "window", message: "Window closed", details: nil)) }
    do {
      switch call.method {
      case "directory":
        guard grant != nil else { waiting = result; return }
        result(directory.path)
      case "openFolder":
        files.automationSelection = try child(call.arguments)
        result(nil)
      case "ftpInbox":
        files.automationInbox = try child(call.arguments)
        result(nil)
      case "exportFolder":
        let folder = try child(call.arguments)
        files.automationBookmark = try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        result(nil)
      case "resize":
        guard let size = call.arguments as? [Int], size.count == 2 else { throw CocoaError(.coderInvalidValue) }
        window.setContentSize(NSSize(width: size[0], height: size[1]))
        let actual = window.contentRect(forFrameRect: window.frame).size
        guard Int(actual.width.rounded()) == size[0], Int(actual.height.rounded()) == size[1] else {
          throw NSError(domain: "DappleAutomation", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Requested \(size[0])×\(size[1]) content, got \(actual)"
          ])
        }
        result(nil)
      case "capture":
        let url = try child(call.arguments)
        guard url.pathExtension == "png",
              let image = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber), [.boundsIgnoreFraming, .bestResolution]),
              containsContent(image),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
          result(false)
          return
        }
        try png.write(to: url, options: .atomic)
        result(true)
      case "lastFrame":
        guard let (id, buffer) = presenter.completedSurface() else { result(nil); return }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(buffer), h = CVPixelBufferGetHeight(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw CocoaError(.fileReadUnknown) }
        result(["id": id, "w": CVPixelBufferGetWidth(buffer), "h": h, "stride": stride,
                "bgra": FlutterStandardTypedData(bytes: Data(bytes: base, count: h * stride))])
      case "writeCapture":
        let args = call.arguments as? [String: Any]
        let url = try child(args?["name"])
        guard url.pathExtension == "png", let png = args?["png"] as? FlutterStandardTypedData else { throw CocoaError(.coderInvalidValue) }
        try png.data.write(to: url, options: .atomic)
        result(nil)
      case "quit":
        result(nil)
        DispatchQueue.main.async { NSApp.terminate(nil) }
      default: result(FlutterMethodNotImplemented)
      }
    } catch {
      result(FlutterError(code: "automation", message: error.localizedDescription, details: nil))
    }
  }
}
