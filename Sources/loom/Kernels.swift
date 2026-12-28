import Foundation
import MLX
import MachO

enum Kernels {
    /// MLX only loads its Metal kernels from a file, so the copy inside the executable is written out.
    /// Must run before MLX first touches the GPU.
    static func install() throws {
        var size: UInt = 0
        let header = #dsohandle.assumingMemoryBound(to: mach_header_64.self)
        guard let bytes = getsectiondata(header, "__TEXT", "__metallib", &size) else { return }
        let cache = Loom.folder.appending(path: "cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let file = cache.appending(path: "mlx.metallib")
        try Data(bytes: bytes, count: Int(size)).write(to: file, options: .atomic)
        GPU.metallib = file
    }
}
