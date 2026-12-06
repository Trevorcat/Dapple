import Foundation

/// A cancelled system join may still complete. Keep its apply slot until then,
/// so cleanup from that request cannot remove a newer request's configuration.
final class DappleSonyWifiLeaseGuard {
    // Multiple Flutter engines still share one app's NEHotspot configuration.
    static let processShared = DappleSonyWifiLeaseGuard()
    private(set) var current: String?
    private(set) var applying: String?

    func begin() -> String? {
        guard current == nil, applying == nil else { return nil }
        let id = UUID().uuidString
        current = id
        applying = id
        return id
    }

    func accepts(_ id: String) -> Bool { current == id }

    @discardableResult
    func settleApply(_ id: String) -> Bool {
        guard applying == id else { return false }
        applying = nil
        return accepts(id)
    }

    @discardableResult
    func release(_ expected: String? = nil) -> String? {
        guard let id = current, expected == nil || expected == id else { return nil }
        current = nil
        return id
    }
}
