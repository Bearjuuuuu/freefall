// swift-tools-version: 6.0
// Freefall macOS client. Builds with Command Line Tools only (no Xcode):
//   swift build && swift test
import Foundation
import PackageDescription

let v5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

/// SpeechAnalyzer shipped with the macOS 26 SDK. The deployment target stays
/// macOS 14, so the new API is compiled only when this SDK actually declares
/// it, and called only at runtime on macOS 26. Older SDKs keep SFSpeechRecognizer.
func sdkDeclaresSpeechAnalyzer() -> Bool {
    let fm = FileManager.default
    var roots = [
        "/Library/Developer/CommandLineTools/SDKs",
        "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs",
    ]
    if let dev = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !dev.isEmpty {
        roots.insert(dev + "/Platforms/MacOSX.platform/Developer/SDKs", at: 0)
    }
    if let sdk = ProcessInfo.processInfo.environment["SDKROOT"], !sdk.isEmpty {
        roots.insert(sdk, at: 0)
    }
    for root in roots {
        let direct = root.hasSuffix(".sdk") ? [root] : ((try? fm.contentsOfDirectory(atPath: root)) ?? [])
            .filter { $0.hasPrefix("MacOSX") }.map { root + "/" + $0 }
        for sdk in direct {
            let modules = sdk + "/System/Library/Frameworks/Speech.framework/Modules/Speech.swiftmodule"
            guard let files = fm.enumerator(atPath: modules) else { continue }
            for case let name as String in files where name.hasSuffix(".swiftinterface") {
                let path = modules + "/" + name
                if let text = try? String(contentsOfFile: path, encoding: .utf8),
                   text.contains("actor SpeechAnalyzer") || text.contains("class SpeechAnalyzer") {
                    return true
                }
            }
        }
    }
    return false
}

let speechAnalyzerSDK = sdkDeclaresSpeechAnalyzer()
let clientSwift: [SwiftSetting] = v5 + (speechAnalyzerSDK ? [.define("FREEFALL_SPEECH_ANALYZER")] : [])

// With Command Line Tools only, swift-testing's Testing.framework lives outside
// the default search path. Add it only when xcode-select points at Command Line
// Tools and the framework is present (no-op under full Xcode).
let cltFrameworks = "/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
func selectedDeveloperDir() -> String? {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
    task.arguments = ["-p"]
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    do {
        try task.run()
    } catch {
        return nil
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    guard task.terminationStatus == 0, let path = String(data: data, encoding: .utf8) else { return nil }
    return URL(fileURLWithPath: path.trimmingCharacters(in: .whitespacesAndNewlines)).resolvingSymlinksInPath().path
}
let cltDeveloperDir = URL(fileURLWithPath: "/Library/Developer/CommandLineTools").resolvingSymlinksInPath().path
let hasCLTTesting = selectedDeveloperDir() == cltDeveloperDir
    && FileManager.default.fileExists(atPath: cltFrameworks + "/Testing.framework")
// The CLT copy of _Testing_Foundation ships without a module, so the
// Testing+Foundation cross-import overlay is turned off.
let testSwift: [SwiftSetting] = v5 + (hasCLTTesting
    ? [.unsafeFlags(["-F", cltFrameworks, "-Xfrontend", "-disable-cross-import-overlays"])] : [])
let testLink: [LinkerSetting] = hasCLTTesting ? [.unsafeFlags(["-F", cltFrameworks, "-Xlinker", "-rpath", "-Xlinker", cltFrameworks])] : []

let package = Package(
    name: "Freefall",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "FreefallCore", targets: ["FreefallCore"]),
        .library(name: "FreefallClient", targets: ["FreefallClient"]),
        .executable(name: "FreefallApp", targets: ["FreefallApp"]),
        .executable(name: "freefall-client", targets: ["freefall-client"]),
        .executable(name: "FixtureApp", targets: ["FixtureApp"]),
    ],
    targets: [
        // Pure Foundation: protocol, parser, mapping, event planning, kill switch.
        .target(name: "FreefallCore", swiftSettings: v5),
        // macOS frameworks: capture, audio, executor, input tap, overlay, session.
        .target(
            name: "FreefallClient",
            dependencies: ["FreefallCore"],
            swiftSettings: clientSwift,
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        .executableTarget(
            name: "FreefallApp",
            dependencies: ["FreefallCore", "FreefallClient"],
            swiftSettings: v5,
            linkerSettings: [.linkedFramework("Carbon"), .linkedFramework("Security")]
        ),
        .executableTarget(name: "freefall-client", dependencies: ["FreefallCore", "FreefallClient"], swiftSettings: v5),
        .executableTarget(name: "FixtureApp", swiftSettings: v5),
        .testTarget(name: "FreefallAppTests", dependencies: ["FreefallApp"], swiftSettings: testSwift, linkerSettings: testLink),
        .testTarget(name: "FreefallCoreTests", dependencies: ["FreefallCore"], swiftSettings: testSwift, linkerSettings: testLink),
        .testTarget(
            name: "FreefallClientTests", dependencies: ["FreefallCore", "FreefallClient"],
            swiftSettings: testSwift, linkerSettings: testLink),
    ]
)
