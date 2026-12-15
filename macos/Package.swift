// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "HouseControl",
    defaultLocalization: "en",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(path: "../core")
    ],
    targets: [
        .executableTarget(name: "HouseControl",
                          dependencies: [.product(name: "HouseCore", package: "core"),
                                         .product(name: "HouseSmartLife", package: "core")],
                          path: "Sources/HouseControl",
                          // The menus' and windows' text in the iPhone app's eleven languages
                          // (scripts/build-app.sh copies the compiled .lproj folders into the app).
                          resources: [.process("Resources/Localizable.xcstrings"),
                                      .process("Resources/InfoPlist.xcstrings")])
    ]
)
