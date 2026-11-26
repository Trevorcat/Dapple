import Cocoa
import CryptoKit
import FlutterMacOS

@_silgen_name("dapple_is_supported_file") private func supported(_ path: UnsafePointer<CChar>) -> Int32

/// Only Powerbox and Finder URLs enter here. Originals are copied into the app's inbox
/// while their grant is active. Only the export folder needs a persistent grant.
final class DesktopFiles {
  private let channel: FlutterMethodChannel
  private let defaults: UserDefaults
  private let bookmarkKey = "DappleExportFolder"
  var automationSelection: URL?
  var automationBookmark: Data?
  var automationInbox: URL?
  private var inboxScopes: [String: URL] = [:]

  deinit { for url in inboxScopes.values { url.stopAccessingSecurityScopedResource() } }

  private func restoreInbox() throws -> URL {
    if let url = automationInbox { return url }
    let key = "DappleInboxBookmarks"
    var saved = defaults.dictionary(forKey: key) as? [String: Data] ?? [:]
    for (id, data) in saved where inboxScopes[id] == nil {
      var stale = false
      if let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale),
         url.startAccessingSecurityScopedResource() {
        inboxScopes[id] = url
        if stale, let fresh = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
          saved[id] = fresh
          defaults.set(saved, forKey: key)
        }
      }
    }
    if let id = defaults.string(forKey: "DappleInboxChoice") {
      guard let url = inboxScopes[id] else { throw CocoaError(.fileReadNoPermission) }
      return url
    }
    return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Pictures/Dapple Inbox", isDirectory: true)
  }
  private var waiting: [URL] = []
  private var ready = false

  init(messenger: FlutterBinaryMessenger, defaults: UserDefaults = .standard) {
    self.defaults = defaults
    channel = FlutterMethodChannel(name: "dapple/desktop", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in self?.handle(call, result) }
  }

  private func panel(folder: Bool, export: Bool = false, prompt: String? = nil, completion: @escaping ([URL]) -> Void) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = folder
    panel.canChooseFiles = !folder
    panel.allowsMultipleSelection = !export
    panel.canCreateDirectories = export
    panel.prompt = prompt ?? (export ? "选择导出文件夹" : "打开")
    panel.begin { completion($0 == .OK ? panel.urls : []) }
  }

  func open(folder: Bool) { panel(folder: folder) { self.enqueue($0) } }

  func enqueue(_ urls: [URL]) {
    waiting.append(contentsOf: urls)
    if ready && !urls.isEmpty { channel.invokeMethod("pending", arguments: nil) }
  }

  func chooseExportFolder(_ completion: @escaping (Bool) -> Void) {
    panel(folder: true, export: true) { urls in
      guard let folder = urls.first else { completion(false); return }
      let access = folder.startAccessingSecurityScopedResource()
      defer { if access { folder.stopAccessingSecurityScopedResource() } }
      do {
        let data = try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        self.defaults.set(data, forKey: self.bookmarkKey)
        completion(true)
      } catch { completion(false) }
    }
  }

  private func exportFolder() -> URL? {
    guard let data = automationBookmark ?? defaults.data(forKey: bookmarkKey) else { return nil }
    var stale = false
    guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale),
          url.startAccessingSecurityScopedResource() else { return nil }
    if stale, let fresh = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
      if automationBookmark != nil { automationBookmark = fresh } else { defaults.set(fresh, forKey: bookmarkKey) }
    }
    return url
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "ready":
      ready = true
      result(!waiting.isEmpty)
    case "pick":
      guard let dest = args["dest"] as? String else { return result([]) }
      let known = Set(args["known"] as? [String] ?? [])
      let copy: ([URL]) -> Void = { urls in
        DispatchQueue.global(qos: .userInitiated).async {
          let rows = self.copyOriginals(urls, URL(fileURLWithPath: dest), known)
          DispatchQueue.main.async { result(rows) }
        }
      }
      let source = args["source"] as? String
      if let folder = automationSelection {
        automationSelection = nil
        copy([folder])
      } else if source == "drop" {
        let urls = waiting
        waiting.removeAll()
        copy(urls)
      } else { panel(folder: source == "folder", completion: copy) }
    case "inbox":
      do { result(try restoreInbox().path) }
      catch { result(FlutterError(code: "inbox", message: error.localizedDescription, details: nil)) }
    case "chooseInbox":
      panel(folder: true, export: true, prompt: "选择接收文件夹") { urls in
        guard let url = urls.first else { return result(nil) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
          let data = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
          var saved = self.defaults.dictionary(forKey: "DappleInboxBookmarks") as? [String: Data] ?? [:]
          saved[url.path] = data
          self.defaults.set(saved, forKey: "DappleInboxBookmarks")
          self.defaults.set(url.path, forKey: "DappleInboxChoice")
          result(try self.restoreInbox().path)
        } catch { result(FlutterError(code: "inbox", message: error.localizedDescription, details: nil)) }
      }
    case "chooseExport": chooseExportFolder { result($0) }
    case "prepareExport":
      if let folder = exportFolder() {
        folder.stopAccessingSecurityScopedResource()
        result(true)
      } else { chooseExportFolder { result($0) } }
    case "save":
      guard let path = args["path"] as? String, let name = args["name"] as? String,
            let dir = exportFolder() else { return result(false) }
      DispatchQueue.global(qos: .userInitiated).async {
        defer { dir.stopAccessingSecurityScopedResource() }
        let fm = FileManager.default
        let file = dir.appendingPathComponent((name as NSString).lastPathComponent)
        var candidate = file
        var n = 1
        do {
          while true {
            do { try fm.copyItem(at: URL(fileURLWithPath: path), to: candidate); break }
            catch CocoaError.fileWriteFileExists {
              n += 1
              candidate = dir.appendingPathComponent("\(file.deletingPathExtension().lastPathComponent)-\(n).jpg")
            }
          }
          DispatchQueue.main.async { result(true) }
        } catch { DispatchQueue.main.async { result(FlutterError(code: "save", message: error.localizedDescription, details: nil)) } }
      }
    default: result(FlutterMethodNotImplemented)
    }
  }

  private func copyOriginals(_ roots: [URL], _ inbox: URL, _ known: Set<String>) -> [[String: Any]] {
    let fm = FileManager.default
    var seen = known
    var rows: [[String: Any]] = []
    func copy(_ url: URL, explicit: Bool) {
      let name = url.lastPathComponent
      guard supported(url.path) != 0 else {
        if explicit { rows.append(["name": name, "error": "unsupported"]) }
        return
      }
      do {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { return }
        let identity = "\(url.standardizedFileURL.path)|\(values.fileSize ?? 0)|\(values.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        let digest = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        let key = "mac:" + digest
        if seen.contains(key) { rows.append(["name": name, "key": key, "dup": true]); return }
        let dst = inbox.appendingPathComponent(UUID().uuidString).appendingPathExtension(url.pathExtension)
        try fm.copyItem(at: url, to: dst)
        seen.insert(key)
        rows.append(["name": name, "key": key, "path": dst.path, "size": values.fileSize ?? 0])
      } catch { rows.append(["name": name, "error": "copy"]) }
    }
    for root in roots {
      let access = root.startAccessingSecurityScopedResource()
      defer { if access { root.stopAccessingSecurityScopedResource() } }
      if (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
        let entries = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
        while let url = entries?.nextObject() as? URL { copy(url, explicit: false) }
      } else { copy(root, explicit: true) }
    }
    return rows
  }
}