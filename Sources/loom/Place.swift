import Foundation
import NetFS

/// A folder that the user names by its path or by its address on a network share, smb://server/share/folder.
enum Place {
    static func folder(at text: String) throws -> URL {
        guard text.contains("://") else {
            let path = (text as NSString).expandingTildeInPath
            return URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL
        }
        guard let address = URLComponents(string: text), address.scheme == "smb", address.host != nil,
            let share = address.path.split(separator: "/").first
        else {
            throw CommandError("\(text) should look like smb://server/share/folder")
        }
        var root = address
        root.path = "/\(share)"
        let disk = try mounted(root) ?? mount(root)
        return address.path.split(separator: "/").dropFirst().reduce(disk) { $0.appending(path: $1) }
    }

    /// Where the share is, if it is already connected.
    private static func mounted(_ share: URLComponents) -> URL? {
        let disks = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeURLForRemountingKey], options: [])
        return disks?.first { disk in
            // A disk that can't tell its address isn't the one.
            let values = try? disk.resourceValues(forKeys: [.volumeURLForRemountingKey])
            guard let address = values?.volumeURLForRemounting.flatMap({
                URLComponents(url: $0, resolvingAgainstBaseURL: false)
            }) else { return false }
            return address.scheme == share.scheme
                && address.host?.lowercased() == share.host?.lowercased()
                && address.path.lowercased() == share.path.lowercased()
        }
    }

    /// Connects the share as the Finder does: macOS asks for the password and can keep it in the keychain.
    private static func mount(_ share: URLComponents) throws -> URL {
        // Without the user and password, which the address may have.
        let name = "\(share.host ?? "")\(share.path)"
        log("connecting to \(name)")
        var points: Unmanaged<CFArray>?
        let status = NetFSMountURLSync(share.url! as CFURL, nil, nil, nil, nil, nil, &points)
        let paths = points?.takeRetainedValue() as? [String]
        guard let path = paths?.first else {
            let reason = status > 0 ? String(cString: strerror(status)) : "error \(status)"
            throw CommandError("can't connect to \(name): \(reason)")
        }
        return URL(filePath: path, directoryHint: .isDirectory)
    }
}
