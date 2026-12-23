// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TypixaNativeProbe",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [.library(name: "TypixaNativeProbe", targets: ["TypixaNativeProbe"])],
    dependencies: [.package(url: "https://github.com/google-ai-edge/LiteRT-LM.git", exact: "0.20.1")],
    targets: [
        .target(name: "TypixaNativeProbe", dependencies: [.product(name: "LiteRTLM", package: "LiteRT-LM")])
    ]
)
