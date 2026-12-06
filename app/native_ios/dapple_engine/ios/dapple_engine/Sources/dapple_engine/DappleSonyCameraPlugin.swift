import CoreBluetooth
import Darwin
import Flutter
import Foundation
import Security

/// Only transports bytes. Sony pairing and provisioning are verified by the Dart protocol layer.
final class DappleSonyCameraPlugin: NSObject, FlutterStreamHandler, CBCentralManagerDelegate, CBPeripheralDelegate {
    private static let services = [CBUUID(string: "8000cc00-cc00-ffff-ffff-ffffffffffff"), CBUUID(string: "8000ee00-ee00-ffff-ffff-ffffffffffff")]
    private var central: CBCentralManager!
    private var sink: FlutterEventSink?
    private var devices: [UUID: CBPeripheral] = [:]
    private var disconnecting: Set<UUID> = []
    private var names: [UUID: String] = [:]
    private var peripheral: CBPeripheral?
    private var chars: [String: CBCharacteristic] = [:]
    private var remainingServices = 0
    private var pending: FlutterResult?
    private var operation = ""
    private var operationUUID: String?
    private var expectedNotify = false
    private var timer: DispatchWorkItem?
    private var whenReady: (() -> Void)?
    private var scanStarted = false
    private lazy var cameraWifi = DappleSonyWifiConnection(addresses: Self.networkAddresses) { [weak self] value in
        self?.sink?(value)
    }

    init(registrar: FlutterPluginRegistrar) {
        super.init()
        FlutterMethodChannel(name: "dapple/sony", binaryMessenger: registrar.messenger()).setMethodCallHandler { [weak self] call, result in
            guard let self = self else { result(FlutterError(code: "closed", message: "Sony transport closed", details: nil)); return }
            self.handle(call, result)
        }
        FlutterEventChannel(name: "dapple/sony_events", binaryMessenger: registrar.messenger()).setStreamHandler(self)
        // Lazily initialized by scan/connect so startup does not request Bluetooth access.
    }

    deinit {
        timer?.cancel()
        central?.stopScan()
        if let p = peripheral { p.delegate = nil; central?.cancelPeripheralConnection(p) }
    }

    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? { sink = events; return nil }
    func onCancel(withArguments arguments: Any?) -> FlutterError? { sink = nil; return nil }

    private func error(_ code: String, _ message: String) -> FlutterError { FlutterError(code: code, message: message, details: nil) }
    private func finish(_ value: Any?) {
        timer?.cancel(); timer = nil; whenReady = nil
        let callback = pending
        pending = nil; operation = ""; operationUUID = nil
        callback?(value)
    }
    private func begin(_ name: String, _ result: @escaping FlutterResult, seconds: Double = 20) -> Bool {
        guard pending == nil else { result(error("busy", "Another Bluetooth operation is in progress")); return false }
        operation = name; pending = result
        armTimeout(seconds)
        return true
    }
    private func armTimeout(_ seconds: Double) {
        timer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.pending != nil else { return }
            if self.operation == "scan", self.scanStarted {
                self.central.stopScan(); self.scanStarted = false
                self.finish(self.scanResults())
            } else {
                self.closeConnection(reason: "timeout")
                self.finish(self.error("timeout", "Bluetooth operation timed out"))
            }
        }
        timer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
    private func ready(_ action: @escaping () -> Void) {
        whenReady = action
        if central == nil { central = CBCentralManager(delegate: self, queue: .main) }
        else { centralManagerDidUpdateState(central) }
    }
    private func closeConnection(reason: String) {
        central?.stopScan(); scanStarted = false; whenReady = nil
        if let p = peripheral {
            if p.state != .disconnected { disconnecting.insert(p.identifier) }
            peripheral = nil; p.delegate = nil; central?.cancelPeripheralConnection(p)
            sink?(["type": "disconnected", "reason": reason])
        }
        chars.removeAll(); remainingServices = 0
    }
    private func scanResults() -> [[String: String]] {
        names.map { ["id": $0.key.uuidString, "name": $0.value] }.sorted { ($0["id"] ?? "") < ($1["id"] ?? "") }
    }

    func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        switch call.method {
        case "joinCameraWifi": cameraWifi.join(args, result)
        case "releaseCameraWifi": cameraWifi.release(args["leaseId"] as? String); result(nil)
        case "createHotspot": result(error("unsupported", "iOS cannot create Personal Hotspot through a public API. Enable it in Settings or use shared Wi-Fi."))
        case "releaseHotspot": result(nil)
        // iOS has no explicit bonding API. A protected EE characteristic operation
        // lets CoreBluetooth present the system pairing dialog when necessary.
        case "beginPairing": result(false)
        case "networkAddresses": result(Self.networkAddresses())
        case "readSecret", "writeSecret", "deleteSecret": secret(call.method, args, result)
        case "disconnect":
            closeConnection(reason: "requested")
            finish(error("cancelled", "Bluetooth connection closed")); result(nil)
        case "scan":
            guard peripheral == nil else { result(error("busy", "Disconnect before scanning")); return }
            guard begin("scan", result, seconds: 10) else { return }
            names.removeAll(); devices.removeAll()
            ready { [weak self] in
                guard let self = self else { return }
                self.scanStarted = true
                self.central.scanForPeripherals(withServices: Self.services, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
                self.armTimeout(5)
            }
        case "connect":
            guard let text = args["id"] as? String, let id = UUID(uuidString: text) else { result(error("args", "A peripheral UUID is required")); return }
            guard peripheral == nil else { result(error("busy", "Disconnect the current camera first")); return }
            guard !disconnecting.contains(id) else { result(error("busy", "The previous camera connection is still closing; retry shortly")); return }
            guard begin("connect", result, seconds: 30) else { return }
            ready { [weak self] in
                guard let self = self else { return }
                guard let p = self.devices[id] ?? self.central.retrievePeripherals(withIdentifiers: [id]).first else {
                    self.finish(self.error("not_found", "Scan for this camera again")); return
                }
                self.peripheral = p; p.delegate = self; self.chars.removeAll()
                self.central.connect(p, options: nil)
            }
        case "characteristics":
            guard peripheral?.state == .connected, operation != "connect" else { result(error("disconnected", "Camera services are not ready")); return }
            result(chars.keys.sorted())
        case "read", "write", "notify":
            guard let p = peripheral, p.state == .connected else { result(error("disconnected", "Camera is disconnected")); return }
            guard let raw = args["uuid"] as? String, let uuid = UUID(uuidString: raw) else { result(error("args", "A full characteristic UUID is required")); return }
            let key = uuid.uuidString.lowercased()
            guard let c = chars[key] else { result(error("unsupported", "Camera characteristic is unavailable")); return }
            if call.method == "read", !c.properties.contains(.read) { result(error("unsupported", "Characteristic is not readable")); return }
            if call.method == "write", !c.properties.contains(.write) { result(error("unsupported", "Characteristic does not support acknowledged writes")); return }
            if call.method == "notify", !c.properties.contains(.notify) && !c.properties.contains(.indicate) { result(error("unsupported", "Characteristic does not support notifications")); return }
            var data: Data?
            if call.method == "write" {
                guard let value = args["value"] as? FlutterStandardTypedData else { result(error("args", "value must be bytes")); return }
                guard value.data.count <= p.maximumWriteValueLength(for: .withResponse) else { result(error("write_too_long", "Value exceeds the negotiated acknowledged-write limit")); return }
                data = value.data
            }
            if call.method == "notify", args["enabled"] as? Bool == nil { result(error("args", "enabled must be a boolean")); return }
            guard begin(call.method, result) else { return }
            operationUUID = key
            if call.method == "read" { p.readValue(for: c) }
            else if let data = data { p.writeValue(data, for: c, type: .withResponse) }
            else {
                expectedNotify = args["enabled"] as? Bool ?? false
                if c.isNotifying == expectedNotify { finish(nil) }
                else { p.setNotifyValue(expectedNotify, for: c) }
            }
        default: result(FlutterMethodNotImplemented)
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            let action = whenReady; whenReady = nil; action?()
        } else if central.state != .unknown && central.state != .resetting {
            let code = central.state == .unauthorized ? "permission_denied" : "bluetooth_unavailable"
            closeConnection(reason: code)
            finish(error(code, "Enable Bluetooth and allow Dapple access in Settings"))
            disconnecting.removeAll()
        } else if peripheral != nil {
            closeConnection(reason: "bluetooth_reset")
            finish(error("bluetooth_unavailable", "Bluetooth is resetting"))
            // Reset invalidates peripheral objects and may omit disconnect callbacks.
            disconnecting.removeAll()
            devices.removeAll()
        }
    }
    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard operation == "scan", scanStarted else { return }
        devices[p.identifier] = p
        names[p.identifier] = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? p.name ?? "Sony camera"
    }
    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        guard peripheral === p, operation == "connect" else { central.cancelPeripheralConnection(p); return }
        p.discoverServices(Self.services)
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        disconnecting.remove(p.identifier)
        guard peripheral === p else { return }
        closeConnection(reason: "connection_failed")
        finish(self.error("connection_failed", "Could not connect to the camera"))
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        disconnecting.remove(p.identifier)
        guard peripheral === p else { return }
        closeConnection(reason: "disconnected")
        finish(self.error("disconnected", "Camera disconnected"))
        disconnecting.remove(p.identifier)
    }
    func peripheral(_ p: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard peripheral === p else { return }
        closeConnection(reason: "services_changed")
        finish(error("services_changed", "Camera services changed; reconnect to discover them again"))
    }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === p, operation == "connect" else { return }
        guard error == nil, let services = p.services, !services.isEmpty else { failDiscovery(); return }
        remainingServices = services.count
        for service in services { p.discoverCharacteristics(nil, for: service) }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === p, operation == "connect" else { return }
        guard error == nil else { failDiscovery(); return }
        for c in service.characteristics ?? [] { chars[c.uuid.uuidString.lowercased()] = c }
        remainingServices -= 1
        if remainingServices == 0 {
            // CoreBluetooth handles ATT long writes. It does not expose the actual MTU.
            finish(["mtu": 0,
                    "maxWriteLength": p.maximumWriteValueLength(for: .withResponse)])
        }
    }
    private func failDiscovery() {
        closeConnection(reason: "discovery_failed")
        finish(error("unsupported", "Sony Bluetooth services could not be discovered"))
    }
    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard peripheral === p else { return }
        let key = c.uuid.uuidString.lowercased()
        if operation == "read", operationUUID == key {
            if error != nil { finish(self.error("gatt_read", "Camera read failed; confirm pairing on both devices")) }
            else { finish(FlutterStandardTypedData(bytes: c.value ?? Data())) }
        } else if error == nil, let data = c.value {
            sink?(["type": "notification", "uuid": key, "value": FlutterStandardTypedData(bytes: data)])
        }
    }
    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        guard peripheral === p, operation == "write", operationUUID == c.uuid.uuidString.lowercased() else { return }
        finish(error == nil ? nil : self.error("gatt_write", "Camera write failed; confirm pairing on both devices"))
    }
    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard peripheral === p, operation == "notify", operationUUID == c.uuid.uuidString.lowercased() else { return }
        finish(error == nil && c.isNotifying == expectedNotify ? nil : self.error("gatt_notify", "Camera notification subscription failed"))
    }

    private func secret(_ method: String, _ args: [String: Any], _ result: FlutterResult) {
        guard let key = args["key"] as? String, !key.isEmpty else { result(error("args", "A secret key is required")); return }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: "dapple.sony", kSecAttrAccount as String: key]
        if method == "readSecret" {
            var read = query
            read[kSecReturnData as String] = true; read[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            let status = SecItemCopyMatching(read as CFDictionary, &item)
            if status == errSecItemNotFound { result(nil) }
            else if status == errSecSuccess, let data = item as? Data, let text = String(data: data, encoding: .utf8) { result(text) }
            else { result(error("keychain", "Could not read camera credentials")) }
        } else if method == "deleteSecret" {
            let status = SecItemDelete(query as CFDictionary)
            result(status == errSecSuccess || status == errSecItemNotFound ? nil : error("keychain", "Could not delete camera credentials"))
        } else {
            guard let value = args["value"] as? String else { result(error("args", "A secret value is required")); return }
            let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8), kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
            var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            if status == errSecItemNotFound {
                status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
            }
            result(status == errSecSuccess ? nil : error("keychain", "Could not save camera credentials"))
        }
    }

    private static func networkAddresses() -> [[String: String]] {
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
