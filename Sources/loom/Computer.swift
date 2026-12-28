import Foundation

/// Another computer that the user reaches, as ~/.ssh/config has it.
struct Computer {
    /// What the user calls it there.
    let name: String
    /// Nil when it is reached over a port of this Mac, as through a tunnel.
    let address: String?
    /// Whether it is in the user's own network, as far as its address tells: by a name that only counts
    /// there, such as nas or nas.local, or by one of the numbers that are kept for such networks.
    var isNear: Bool {
        let name = #/[^.:]+|.+\.(?:local|lan|home|internal)/#.ignoresCase()
        let number = #/(?:10|192\.168|172\.(?:1[6-9]|2\d|3[01])|169\.254)\.[\d.]+/#
        return address?.wholeMatch(of: name) != nil || address?.wholeMatch(of: number) != nil
    }

    /// Without patterns such as *.
    static func all() -> [Computer] {
        let file = URL.homeDirectory.appending(path: ".ssh/config")
        // Most people have none.
        guard let config = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        let thisMac = ["localhost", Options.thisMac]
        return config.split(separator: #/(?im)^\s*Host[\s=]+/#, omittingEmptySubsequences: false).dropFirst()
            .flatMap { host -> [Computer] in
                let line = host.prefix { !$0.isNewline }
                let names = line.split(whereSeparator: \.isWhitespace).map(String.init)
                let place = host.firstMatch(of: #/(?im)^\s*HostName[\s=]+(\S+)/#).map { String($0.1) }
                return names.filter { !$0.contains(#/[*?!]/#) && !thisMac.contains($0) }.map { name in
                    let address = place ?? name
                    return Computer(name: name, address: thisMac.contains(address) ? nil : address)
                }
            }
    }
}
