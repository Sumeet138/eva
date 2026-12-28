// swift-tools-version:6.0
import Foundation
import PackageDescription

// Module name -> modules it depends on. `EVA_ONLY=<Module>` limits the package to that
// module, what it depends on and its own tests, so work on one module is never blocked
// by another module that does not compile yet.
let graph: [(name: String, deps: [String])] = [
    ("EvaCore", []),
    ("EvaAccessibility", ["EvaCore"]),
    ("EvaDesktop", ["EvaCore", "EvaAccessibility"]),
    ("EvaProviders", ["EvaCore"]),
    ("EvaVoice", ["EvaCore"]),
    ("EvaAgent", ["EvaCore", "EvaAccessibility", "EvaDesktop", "EvaProviders", "EvaVoice"]),
    ("EvaApp", ["EvaCore", "EvaAccessibility", "EvaDesktop", "EvaProviders", "EvaVoice", "EvaAgent"]),
]

// `EVA_WITHOUT=<Module>[,<Module>]` leaves modules out, for work that must build before
// one of its dependencies is finished.
let without = Set((ProcessInfo.processInfo.environment["EVA_WITHOUT"] ?? "").split(separator: ",").map(String.init))
let only = ProcessInfo.processInfo.environment["EVA_ONLY"].flatMap { name in
    graph.first { $0.name == name }
}
let included = (only.map { Set($0.deps + [$0.name]) } ?? Set(graph.map(\.name))).subtracting(without)
let tested = only.map { Set([$0.name]) } ?? included

let v5: [SwiftSetting] = [.swiftLanguageMode(.v5)]
// With only the Command Line Tools installed (no Xcode), SwiftPM does not find the
// Swift Testing macro plugin on its own.
let cltPlugins = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
let testSettings: [SwiftSetting] = FileManager.default.fileExists(atPath: cltPlugins)
    ? v5 + [.unsafeFlags(["-plugin-path", cltPlugins])] : v5
var targets: [Target] = []
for module in graph where included.contains(module.name) {
    let deps = module.deps.filter(included.contains).map { Target.Dependency(stringLiteral: $0) }
    if module.name == "EvaApp" {
        targets.append(.executableTarget(name: module.name, dependencies: deps, swiftSettings: v5))
    } else {
        targets.append(.target(name: module.name, dependencies: deps, swiftSettings: v5))
    }
    if tested.contains(module.name) {
        targets.append(.testTarget(
            name: module.name + "Tests",
            dependencies: [.init(stringLiteral: module.name)],
            swiftSettings: testSettings
        ))
    }
}

// Benchmark tools: a window the benchmarks can check, and a stand-in for a person's input.
// Neither is part of the app.
var products: [Product] = included.contains("EvaApp") ? [.executable(name: "eva", targets: ["EvaApp"])] : []
if only == nil {
    for tool in ["EvaFixture", "EvaFakeUser"] {
        targets.append(.executableTarget(name: tool, swiftSettings: v5))
        products.append(.executable(name: tool, targets: [tool]))
    }
}

let package = Package(
    name: "Eva",
    platforms: [.macOS(.v14)],
    products: products,
    targets: targets
)
