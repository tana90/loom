import Foundation

/// What `loom serve` shows in the terminal while it runs.
struct Dashboard: Sendable {
    let options: Options
    let engine: SharedEngine

    /// Where other programs find the server.
    var url: String { "http://\(addresses[0]):\(options.port.rawValue)/v1" }

    func run() async {
        while !Task.isCancelled {
            let lines = rows.map { "  " + $0.padding(toLength: 10, withPad: " ", startingAt: 0) + $1 }
            showPanel([""] + lines)
            // Only cancellation cuts the sleep short, and the loop checks for it.
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    private var rows: [(String, String)] {
        let status = engine.status.withLock { $0 }
        let model = engine.model.withLock { $0 }
        return [
            ("Model", model.lastPathComponent + (Models.hasMTP(model) ? ", with MTP" : "")),
            ("IP", addresses.joined(separator: ", ")),
            ("Port", "\(options.port.rawValue)"),
            ("URL", url),
            ("Open to", options.isPrivate ? "this Mac only" : "the whole network, no password"),
            ("Context", "\(options.contextLimit) tokens"),
            ("Cache", "\(options.cacheGigabytes) GB at most, in \(Loom.folderName)/cache"),
            ("Memory", memoryInUse().formatted(.byteCount(style: .memory))),
            ("Requests", "\(status.total), \(status.open) at work"),
            ("Now", status.activity.description),
        ]
    }

    private var addresses: [String] {
        guard options.host == Options.everyAddress else { return [options.host] }
        let found = Self.networkAddresses()
        return found.isEmpty ? [Options.thisMac] : found
    }

    /// This Mac's IPv4 addresses, over Wi-Fi and cable.
    private static func networkAddresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        return sequence(first: first, next: \.pointee.ifa_next).compactMap { entry in
            guard String(cString: entry.pointee.ifa_name).hasPrefix("en"),
                let address = entry.pointee.ifa_addr, address.pointee.sa_family == AF_INET
            else { return nil }
            let text = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                String(cString: inet_ntoa($0.pointee.sin_addr))
            }
            // Made up by the system for a link without a network, such as an iPhone on a cable.
            return text.hasPrefix("169.254.") ? nil : text
        }
    }

    /// The memory that the engine's process takes, as Activity Monitor counts it.
    private func memoryInUse() -> Int64 {
        var usage = rusage_info_v6()
        // If the process has ended, this stays 0.
        _ = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(engine.host.withLock { $0 }, RUSAGE_INFO_V6, $0)
            }
        }
        return Int64(usage.ri_phys_footprint)
    }
}
