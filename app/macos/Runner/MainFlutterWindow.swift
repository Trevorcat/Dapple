import Cocoa
import FlutterMacOS
import Metal

@_silgen_name("dapple_gpu_configure") private func configureGPU(_ cache: UnsafePointer<CChar>, _ version: UnsafePointer<CChar>, _ system: UnsafePointer<CChar>)
@_silgen_name("dapple_gpu_warmup") private func warmGPU()
@_silgen_name("dapple_film_load_pack_memory") private func loadFilm(_ data: UnsafeRawPointer?, _ size: Int) -> Int32

final class MainFlutterWindow: NSWindow {
  private var automation: MacAutomation?
  private var presenter: DappleViewPlugin?
  private var files: DesktopFiles?

  // A release capture can exercise a desktop larger than the attached display.
  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
    if automation != nil { return frameRect }
    return super.constrainFrameRect(frameRect, to: screen)
  }

  override func awakeFromNib() {
    let flutter = FlutterViewController()
    let registrar = flutter.registrar(forPlugin: "DappleDesktop")
    let files = DesktopFiles(messenger: registrar.messenger)
    self.files = files
    let presenter = DappleViewPlugin(registrar: registrar)
    self.presenter = presenter
    automation = MacAutomation(window: self, files: files, presenter: presenter, messenger: registrar.messenger)

    let host = NSViewController()
    let drop = PhotoDropView()
    drop.files = files
    drop.registerForDraggedTypes([.fileURL])
    host.view = drop
    host.addChild(flutter)
    flutter.view.frame = drop.bounds
    flutter.view.autoresizingMask = [.width, .height]
    drop.addSubview(flutter.view)
    contentViewController = host
    contentMinSize = NSSize(width: 780, height: 550)
    setContentSize(NSSize(width: 1080, height: 700))
    center()
    RegisterGeneratedPlugins(registry: flutter)

    let menu = NSMenu(title: "文件")
    for (title, action, keys) in [
      ("打开照片…", #selector(openPhotos), NSEvent.ModifierFlags.command),
      ("打开文件夹…", #selector(openFolder), [.command, .shift])
    ] {
      let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "o")
      item.keyEquivalentModifierMask = keys
      item.target = self
    }
    let folder = menu.addItem(withTitle: "选择导出文件夹…", action: #selector(exportFolder), keyEquivalent: "")
    folder.target = self
    let item = NSMenuItem()
    item.submenu = menu
    NSApp.mainMenu?.insertItem(item, at: 1)

    setenv("DAPPLE_GPU", "auto", 0)
    let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("dapple-gpu")
    try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    let version = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
    let system = ProcessInfo.processInfo.operatingSystemVersionString + " " + (MTLCreateSystemDefaultDevice()?.name ?? "")
    configureGPU(cache.path, version, system)
    if let framework = Bundle(url: Bundle.main.privateFrameworksURL!.appendingPathComponent("App.framework")),
       let pack = framework.url(forResource: "dapple", withExtension: "dfp", subdirectory: "flutter_assets/assets/film"),
       let data = try? Data(contentsOf: pack) {
      _ = data.withUnsafeBytes { loadFilm($0.baseAddress, data.count) }
    }
    warmGPU()
    super.awakeFromNib()
  }

  func acceptFiles(_ urls: [URL]) { files?.enqueue(urls.filter { automation?.accept($0) != true }) }

  @objc private func openPhotos() { files?.open(folder: false) }
  @objc private func openFolder() { files?.open(folder: true) }
  @objc private func exportFolder() { files?.chooseExportFolder { _ in } }
}

private final class PhotoDropView: NSView {
  weak var files: DesktopFiles?
  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ? .copy : []
  }
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
          !urls.isEmpty else { return false }
    files?.enqueue(urls)
    return true
  }
}
