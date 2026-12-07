import Darwin
import Flutter
import Foundation

/// Channel 'dapple/net': local addresses and camera Wi-Fi leases (split out of
/// the Sony BLE plugin; the code is moved, not rewritten).
final class DappleNetworkPlugin: NSObject, FlutterStreamHandler {
    private var sink: FlutterEventSink?
    private lazy var cameraWifi = DappleSonyWifiConnection(addresses: Self.addresses) { [weak self] value in
        self?.sink?(value)
    }

    init(registrar: FlutterPluginRegistrar) {
        super.init()
        FlutterMethodChannel(name: "dapple/net", binaryMessenger: registrar.messenger()).setMethodCallHandler { [weak self] call, result in
            guard let self = self else { result(FlutterError(code: "closed", message: "Network transport closed", details: nil)); return }
            self.handle(call, result)
        }
        FlutterEventChannel(name: "dapple/net_events", binaryMessenger: registrar.messenger()).setStreamHandler(self)
    }

    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? { sink = events; return nil }
    func onCancel(withArguments arguments: Any?) -> FlutterError? { sink = nil; return nil }

    private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        switch call.method {
        case "addresses": result(Self.addresses())
        case "joinCameraWifi": cameraWifi.join(args, result)
        case "releaseCameraWifi": cameraWifi.release(args["leaseId"] as? String); result(nil)
        case "createHotspot": result(FlutterError(code: "unsupported", message: "iOS cannot create Personal Hotspot through a public API. Enable it in Settings or use shared Wi-Fi.", details: nil))
        case "releaseHotspot": result(nil)
        default: result(FlutterMethodNotImplemented)
        }
    }

    static func addresses() -> [[String: String]] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var rows: [[String: String]] = []
        var cursor = head
        while let item = cursor {
            defer { cursor = item.pointee.ifa_next }
            guard let address = item.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  (item.pointee.ifa_flags & UInt32(IFF_UP)) != 0,
                  (item.pointee.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
            let iface = String(cString: item.pointee.ifa_name)
            // Cellular and VPN endpoints are not reachable by a nearby camera.
            guard iface.hasPrefix("en") || iface.hasPrefix("bridge") || iface.hasPrefix("ap") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if !ip.hasPrefix("169.254.") { rows.append(["iface": iface, "ip": ip]) }
        }
        return rows.sorted { left, right in
            let l = left["iface"] ?? "", r = right["iface"] ?? ""
            if l == "en0", r != "en0" { return true }
            if r == "en0", l != "en0" { return false }
            return l < r
        }
    }
}
