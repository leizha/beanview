// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "Beanview", platforms: [.macOS(.v14)], targets: [
    .executableTarget(name: "Beanview"),
    .testTarget(name: "BeanviewTests", dependencies: ["Beanview"])
])
