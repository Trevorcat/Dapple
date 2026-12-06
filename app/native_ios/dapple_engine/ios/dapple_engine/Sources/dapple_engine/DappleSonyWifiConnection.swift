import Flutter
import Foundation
import Network
import NetworkExtension

/// Temporary camera Wi-Fi only. Never creates a phone hotspot or logs credentials.
final class DappleSonyWifiConnection {
    private let leases = DappleSonyWifiLeaseGuard.processShared
    private var leaseId: String?
    private let addresses: () -> [[String: String]]
    private let event: ([String: String]) -> Void
    private var pending: FlutterResult?
    private var ssid: String?
    private var password: String?
    private var bssid: String?
    private var info: [String: String]?
    private var ownedConfiguration = false
    private var monitor: NWPathMonitor?
    private var poll: DispatchSourceTimer?
    private var deadline = Date.distantPast
    private var checking = false
    private var missedNetwork = 0

    init(addresses: @escaping () -> [[String: String]], event: @escaping ([String: String]) -> Void) {
        self.addresses = addresses
        self.event = event
    }

    private func failure(_ code: String, _ message: String) -> FlutterError {
        FlutterError(code: code, message: message, details: nil)
    }

    func join(_ args: [String: Any], _ result: @escaping FlutterResult) {
        guard let name = args["ssid"] as? String, (1...32).contains(name.utf8.count), !name.contains("\0"),
              let secret = args["password"] as? String, (8...63).contains(secret.utf8.count),
              secret.utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7e }) else {
            result(failure("args", "Camera Wi-Fi credentials are invalid")); return
        }
        let targetBssid = (args["bssid"] as? String)?.lowercased()
        if let targetBssid = targetBssid,
           targetBssid.range(of: "^(?:[0-9a-f]{2}:){5}[0-9a-f]{2}$", options: .regularExpression) == nil {
            result(failure("args", "Camera Wi-Fi address is invalid")); return
        }
        if let info = info, ssid == name, password == secret, bssid == targetBssid { result(info); return }
        guard let id = leases.begin() else {
            result(failure("busy", "Finish or cancel the current Wi-Fi join before retrying")); return
        }
        leaseId = id; ssid = name; password = secret; bssid = targetBssid; pending = result; info = nil
        ownedConfiguration = false; checking = false; missedNetwork = 0
        deadline = Date().addingTimeInterval(45)
        let path = NWPathMonitor(requiredInterfaceType: .wifi)
        monitor = path
        path.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.checkNetwork(id) }
        }
        path.start(queue: .global(qos: .utility))
        let timer = DispatchSource.makeTimerSource(queue: .main)
        poll = timer
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.checkNetwork(id) }
        timer.resume()
        let configuration = NEHotspotConfiguration(ssid: name, passphrase: secret, isWEP: false)
        configuration.joinOnce = true
        let ownership = leases
        NEHotspotConfigurationManager.shared.apply(configuration) { [weak self] applyError in
            DispatchQueue.main.async {
                let alreadyAssociated = (applyError as NSError?)?.domain == NEHotspotConfigurationErrorDomain &&
                    (applyError as NSError?)?.code == NEHotspotConfigurationError.alreadyAssociated.rawValue
                let ownedPendingApply = ownership.applying == id
                let accepted = ownership.settleApply(id)
                guard let self = self, accepted else {
                    // Process-wide ownership also covers engine replacement. No
                    // newer apply can begin before this main-queue cleanup ends.
                    if ownedPendingApply && applyError == nil {
                        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: name)
                    }
                    return
                }
                if applyError != nil && !alreadyAssociated {
                    self.fail(id, "wifi_join_failed", "Could not join camera Wi-Fi; accept the system request and check Wi-Fi capability signing")
                    return
                }
                self.ownedConfiguration = applyError == nil
                self.checkNetwork(id)
            }
        }
    }

    private func checkNetwork(_ id: String) {
        guard leases.accepts(id) else { return }
        if pending != nil && Date() >= deadline {
            fail(id, "timeout", "Camera Wi-Fi join timed out"); return
        }
        guard leases.applying == nil, !checking else { return }
        checking = true
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            guard let self = self, self.leases.accepts(id) else { return }
            self.checking = false
            guard let network = network, network.ssid == self.ssid,
                  self.bssid == nil || network.bssid.lowercased() == self.bssid,
                  let path = self.monitor?.currentPath, path.status == .satisfied,
                  let iface = path.availableInterfaces.first(where: { $0.type == .wifi })?.name,
                  let address = self.addresses().first(where: { $0["iface"] == iface }),
                  let ip = address["ip"] else {
                if self.info != nil {
                    self.missedNetwork += 1
                    if self.missedNetwork >= 3 { self.lost(id) }
                }
                return
            }
            self.missedNetwork = 0
            if self.info != nil {
                if self.info?["ip"] != ip || self.info?["iface"] != iface {
                    self.lost(id, reason: "address_changed")
                }
                return
            }
            var value = ["ip": ip, "iface": iface, "leaseId": id]
            // Use only an actual IPv4 Wi-Fi gateway; never guess a camera address.
            for gateway in path.gateways {
                if case let .hostPort(host, _) = gateway, case let .ipv4(ipv4) = host {
                    let bytes = Array(ipv4.rawValue)
                    if bytes.count == 4, bytes[0] != 0, bytes[0] != 127, bytes[0] < 224,
                       !(bytes[0] == 169 && bytes[1] == 254) {
                        value["cameraHost"] = bytes.map(String.init).joined(separator: ".")
                        break
                    }
                }
            }
            self.info = value
            let callback = self.pending; self.pending = nil
            callback?(value)
        }
    }

    private func lost(_ id: String, reason: String = "disconnected") {
        guard leases.accepts(id) else { return }
        release(id)
        event(["type": "networkLost", "reason": reason, "leaseId": id])
    }

    private func fail(_ id: String, _ code: String, _ message: String) {
        guard leases.accepts(id) else { return }
        let callback = pending; pending = nil
        release(id)
        callback?(failure(code, message))
    }

    func release(_ expected: String? = nil) {
        guard let id = leaseId, expected == nil || expected == id,
              leases.release(id) != nil else { return }
        leaseId = nil
        poll?.setEventHandler {}; poll?.cancel(); poll = nil
        monitor?.cancel(); monitor = nil
        let callback = pending; pending = nil
        if ownedConfiguration, let name = ssid {
            NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: name)
        }
        ownedConfiguration = false; ssid = nil; password = nil; bssid = nil; info = nil; checking = false
        callback?(failure("cancelled", "Camera Wi-Fi join cancelled"))
    }

    deinit {
        if let id = leaseId { leases.release(id) }
        poll?.setEventHandler {}; poll?.cancel(); monitor?.cancel()
        if ownedConfiguration, let name = ssid {
            NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: name)
        }
    }
}
