// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacControlLanes",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "MCLContracts", targets: ["MCLContracts"]),
        .library(name: "MCLLockedUse", targets: ["MCLLockedUse"]),
        .library(name: "MCLProtocol", targets: ["MCLProtocol"]),
        .library(name: "MCLSemantics", targets: ["MCLSemantics"]),
        .library(name: "MCLRouting", targets: ["MCLRouting"]),
        .library(name: "MCLDesktopObserve", targets: ["MCLDesktopObserve"]),
        .library(name: "MCLDesktopInput", targets: ["MCLDesktopInput"]),
        .library(name: "MCLBrowserCDP", targets: ["MCLBrowserCDP"]),
        .library(name: "MCLBrowserEngine", targets: ["MCLBrowserEngine"]),
        .library(name: "MCLVirtualization", targets: ["MCLVirtualization"]),
        .executable(name: "MacControlLanes", targets: ["MacControlLanesApp"]),
        .executable(name: "MCLLockScreenGuardian", targets: ["MCLLockScreenGuardian"]),
        .executable(name: "lanesctl", targets: ["lanesctl"]),
        .executable(name: "lanes-login", targets: ["lanes-login"]),
        .executable(name: "lanes-vm", targets: ["lanes-vm"]),
    ],
    targets: [
        // Frozen shared contracts — zero AppKit/VZ dependencies
        .target(
            name: "MCLContracts",
            path: "Sources/MCLContracts"
        ),
        .testTarget(
            name: "MCLContractsTests",
            dependencies: ["MCLContracts"],
            path: "SwiftTests/MCLContractsTests"
        ),
        .target(
            name: "MCLLockedUse",
            dependencies: ["MCLContracts"],
            path: "Sources/MCLLockedUse"
        ),
        .executableTarget(
            name: "MCLLockScreenGuardian",
            dependencies: ["MCLContracts", "MCLLockedUse", "MCLDesktopObserve"],
            path: "Sources/MCLLockScreenGuardian"
        ),
        .testTarget(
            name: "MCLLockedUseTests",
            dependencies: ["MCLLockedUse", "MCLContracts"],
            path: "SwiftTests/MCLLockedUseTests"
        ),

        // Astra-01: MCP stdio JSON-RPC, ultra-lean tool catalogs, Unix socket IPC
        .target(
            name: "MCLProtocol",
            dependencies: ["MCLContracts"],
            path: "Sources/MCLProtocol"
        ),
        .testTarget(
            name: "MCLProtocolTests",
            dependencies: ["MCLProtocol", "MCLContracts"],
            path: "SwiftTests/MCLProtocolTests"
        ),

        // Astra-02: Unified AX/DOM semantic projection, row collapsing, diffs, find, image dedup
        .target(
            name: "MCLSemantics",
            dependencies: ["MCLContracts"],
            path: "Sources/MCLSemantics"
        ),
        .testTarget(
            name: "MCLSemanticsTests",
            dependencies: ["MCLSemantics", "MCLContracts"],
            path: "SwiftTests/MCLSemanticsTests"
        ),

        // Sol-01: Top-20 macOS app declarative routing & safety matrix
        .target(
            name: "MCLRouting",
            dependencies: ["MCLContracts"],
            path: "Sources/MCLRouting"
        ),
        .testTarget(
            name: "MCLRoutingTests",
            dependencies: ["MCLRouting", "MCLContracts"],
            path: "SwiftTests/MCLRoutingTests"
        ),

        // Astra-03: ScreenCaptureKit window capture, fast scoped AX, SessionOracle, PermissionProbe
        .target(
            name: "MCLDesktopObserve",
            dependencies: ["MCLContracts", "MCLRouting"],
            path: "Sources/MCLDesktopObserve"
        ),
        .testTarget(
            name: "MCLDesktopObserveTests",
            dependencies: ["MCLDesktopObserve", "MCLContracts"],
            path: "SwiftTests/MCLDesktopObserveTests"
        ),

        // Astra-04: Background-first 4-tier input waterfall, atomic gates, receipts, verify_state, wait_for_user
        .target(
            name: "MCLDesktopInput",
            dependencies: ["MCLContracts", "MCLDesktopObserve"],
            path: "Sources/MCLDesktopInput"
        ),
        .testTarget(
            name: "MCLDesktopInputTests",
            dependencies: ["MCLDesktopInput", "MCLDesktopObserve", "MCLContracts"],
            path: "SwiftTests/MCLDesktopInputTests"
        ),

        // Astra-05: Native Swift Chrome CDP broker, password-manager OOPIF immunity, TabLedger, headless worker
        .target(
            name: "MCLBrowserCDP",
            dependencies: ["MCLContracts"],
            path: "Sources/MCLBrowserCDP"
        ),
        .testTarget(
            name: "MCLBrowserCDPTests",
            dependencies: ["MCLBrowserCDP", "MCLContracts"],
            path: "SwiftTests/MCLBrowserCDPTests"
        ),

        // Astra-06: Compact browser interaction engine, read-only SQLite auth status, Tab Groups v2 rendezvous
        .target(
            name: "MCLBrowserEngine",
            dependencies: ["MCLContracts"],
            path: "Sources/MCLBrowserEngine",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .testTarget(
            name: "MCLBrowserEngineTests",
            dependencies: ["MCLBrowserEngine", "MCLContracts"],
            path: "SwiftTests/MCLBrowserEngineTests"
        ),

        // Astra-07: Apple Silicon Virtualization.framework runner & authenticated vsock guest/host transport
        .target(
            name: "MCLVirtualization",
            dependencies: ["MCLContracts"],
            path: "Sources/MCLVirtualization"
        ),
        .testTarget(
            name: "MCLVirtualizationTests",
            dependencies: ["MCLVirtualization", "MCLContracts"],
            path: "SwiftTests/MCLVirtualizationTests"
        ),
        .executableTarget(
            name: "lanes-vm",
            dependencies: ["MCLContracts", "MCLVirtualization"],
            path: "Sources/lanes-vm"
        ),

        // Astra-08: Signed menu-bar AppKit broker app + SMAppService login helper
        .executableTarget(
            name: "MacControlLanesApp",
            dependencies: [
                "MCLContracts",
                "MCLLockedUse",
                "MCLProtocol",
                "MCLSemantics",
                "MCLRouting",
                "MCLDesktopObserve",
                "MCLDesktopInput",
                "MCLBrowserCDP",
                "MCLBrowserEngine",
                "MCLVirtualization",
            ],
            path: "Sources/MacControlLanesApp",
            swiftSettings: [
                .define("MCL_INTEGRATED_TRANSPORTS")
            ]
        ),
        .testTarget(
            name: "MacControlLanesAppTests",
            dependencies: [
                "MacControlLanesApp",
                "MCLContracts",
                "MCLProtocol",
                "MCLSemantics",
                "MCLRouting",
                "MCLDesktopObserve",
                "MCLDesktopInput",
                "MCLBrowserCDP",
                "MCLBrowserEngine",
                "MCLVirtualization",
            ],
            path: "SwiftTests/MacControlLanesAppTests",
            swiftSettings: [
                .define("MCL_INTEGRATED_TRANSPORTS")
            ]
        ),
        .executableTarget(
            name: "lanes-login",
            dependencies: ["MCLContracts"],
            path: "Sources/lanes-login"
        ),

        // Astra-09: Lightweight native CLI & MCP stdio relay (no AppKit/VZ linkage)
        .executableTarget(
            name: "lanesctl",
            dependencies: ["MCLContracts", "MCLProtocol", "MCLSemantics", "MCLLockedUse"],
            path: "Sources/lanesctl"
        ),
        .testTarget(
            name: "lanesctlTests",
            dependencies: ["MCLContracts", "MCLProtocol", "MCLSemantics"],
            path: "SwiftTests/lanesctlTests"
        ),
    ]
)
