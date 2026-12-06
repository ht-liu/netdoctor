// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NetDoctor",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "NetDoctorCore", targets: ["NetDoctorCore"]),
        .executable(name: "NetDoctorApp", targets: ["NetDoctorApp"]),
        .executable(name: "netdoctor-cli", targets: ["NetDoctorCLI"])
    ],
    targets: [
        .target(
            name: "NetDoctorCore",
            linkerSettings: [
                .linkedFramework("CoreWLAN")
            ]
        ),
        .executableTarget(
            name: "NetDoctorApp",
            dependencies: ["NetDoctorCore"]
        ),
        .executableTarget(
            name: "NetDoctorCLI",
            dependencies: ["NetDoctorCore"]
        ),
        .testTarget(
            name: "NetDoctorCoreTests",
            dependencies: ["NetDoctorCore"]
        )
    ]
)
