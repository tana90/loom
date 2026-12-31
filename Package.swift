// swift-tools-version: 6.2

import PackageDescription

/// Has the executable carry a file inside itself.
func embedded(_ path: String, as section: String) -> LinkerSetting {
    .unsafeFlags(["-sectcreate", "__TEXT", section, path].flatMap { ["-Xlinker", $0] })
}

// build.sh compiles MLX's Metal kernels and passes their path here. Without it (in Xcode), MLX loads them
// from its own resource bundle.
let kernels = Context.environment["LOOM_KERNELS"].map { embedded($0, as: "__metallib") }
let highlight = embedded(
    "\(Context.packageDirectory)/Vendor/highlight.js/highlight.min.js", as: "__highlight")

let package = Package(
    name: "loom",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift", .upToNextMinor(from: "0.33.1")),
        .package(
            // 3.33.0, the newest release, can't load Qwen4.
            url: "https://github.com/ml-explore/mlx-swift-lm",
            revision: "e1862000dc1abe22317b907bf56ca84e1d23ee01", traits: []),
        .package(
            url: "https://github.com/huggingface/swift-transformers", .upToNextMinor(from: "1.4.0")),
    ],
    targets: [
        .executableTarget(
            name: "loom",
            dependencies: [
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXNN", package: "mlx-swift"),
                .product(name: "MLXVLM", package: "mlx-swift-lm"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ],
            linkerSettings: [highlight] + (kernels.map { [$0] } ?? [])
        )
    ]
)
