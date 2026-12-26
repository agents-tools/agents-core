// swift-tools-version: 6.3
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
  name: "kagome-core",
  platforms: [
    .macOS(.v15)
  ],
  products: [
    .library(name: "KagomePaths", targets: ["KagomePaths"]),
    .library(name: "KagomeManifest", targets: ["KagomeManifest"]),
    .library(name: "KagomeCore", targets: ["KagomeCore"]),
    .library(name: "KagomeSkills", targets: ["KagomeSkills"]),
    .library(name: "KagomeInstructions", targets: ["KagomeInstructions"]),
    .library(name: "KagomeUpdates", targets: ["KagomeUpdates"]),
    .library(name: "KagomeCredentials", targets: ["KagomeCredentials"]),
    .library(name: "KagomeUsage", targets: ["KagomeUsage"]),
  ],
  dependencies: [
    .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "0.12.1"),
    .package(url: "https://github.com/apple/swift-crypto.git", from: "5.0.0"),
    .package(url: "https://github.com/jpsim/Yams", exact: "6.2.2"),
    .package(url: "https://github.com/swiftlang/swift-markdown.git", from: "0.9.0"),
    .package(url: "https://github.com/tree-sitter/tree-sitter", exact: "0.25.10"),
  ],
  targets: [
    .target(name: "KagomePaths"),
    .testTarget(name: "KagomePathsTests", dependencies: ["KagomePaths", "KagomeCredentials"]),
    .target(
      name: "TOMLSemantics",
      exclude: ["LICENSE", "provenance.json", "PATCHES.md", "upstream.patch"]),
    .target(
      name: "TreeSitterTOML", exclude: ["LICENSE", "provenance.json"],
      sources: ["parser.c", "scanner.c"], publicHeadersPath: "include",
      cSettings: [.headerSearchPath(".")]),
    .target(
      name: "NativeDocuments",
      dependencies: [
        "KagomeCore", "TOMLSemantics", "TreeSitterTOML",
        .product(name: "TreeSitter", package: "tree-sitter"),
      ]),
    .testTarget(
      name: "NativeDocumentsTests",
      dependencies: ["NativeDocuments", "TOMLSemantics", "KagomeCore"]),
    .target(
      name: "CPlatform",
      linkerSettings: [
        .linkedLibrary("z"),
        .linkedFramework("IOKit", .when(platforms: [.macOS])),
        .linkedFramework("CoreFoundation", .when(platforms: [.macOS])),
      ]),
    .target(
      name: "KagomeCredentials", dependencies: ["CPlatform", "KagomePaths"],
      linkerSettings: [
        .linkedFramework("Security", .when(platforms: [.macOS])),
        .linkedFramework("AppKit", .when(platforms: [.macOS])),
      ]),
    .target(name: "KagomeUsage", dependencies: ["KagomeCredentials", "KagomePaths"]),
    .testTarget(name: "KagomeCredentialsTests", dependencies: ["KagomeCredentials", "CPlatform"]),
    .testTarget(name: "KagomeUsageTests", dependencies: ["KagomeUsage", "KagomeCredentials"]),
    .target(name: "CSQLite", linkerSettings: [.linkedLibrary("sqlite3")]),
    .target(
      name: "TreeSitterYAML", exclude: ["LICENSE", "provenance.json"],
      sources: ["parser.c", "scanner.c"], publicHeadersPath: "include",
      cSettings: [.headerSearchPath(".")]),
    .target(
      name: "KagomeManifest",
      dependencies: [
        "KagomeCore", "TreeSitterYAML", "Yams",
        .product(name: "TreeSitter", package: "tree-sitter"),
      ], exclude: ["Resources/facet.schema.json"]),
    .target(
      name: "KagomeCore",
      dependencies: [
        "KagomePaths", "CPlatform", "CSQLite", "TOMLSemantics",
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "Markdown", package: "swift-markdown"), "Yams",
      ]
    ),
    .target(
      name: "KagomeInstructions",
      dependencies: [
        "KagomeCore", "KagomeManifest", .product(name: "Markdown", package: "swift-markdown"),
      ]
    ),
    .target(name: "KagomeSkills", dependencies: ["KagomeCore", "KagomeManifest", "Yams"]),
    .target(
      name: "KagomeUpdates",
      dependencies: [
        "KagomeCore", "KagomeManifest", "KagomeSkills", "KagomeInstructions", "CPlatform",
        "Components", "NativeDocuments",
      ]),
    .target(
      name: "Components",
      dependencies: [
        "KagomeCore", "KagomeManifest", "KagomeSkills", "KagomeInstructions", "NativeDocuments",
        .product(name: "MCP", package: "swift-sdk"),
      ]),
    .testTarget(
      name: "ComponentsTests",
      dependencies: [
        "Components", "KagomeCore", "KagomeManifest", "KagomeSkills", "KagomeInstructions",
        "StateTestSupport",
      ], resources: [.copy("Fixtures")]),
    // SwiftPM builds the process fixtures as executables. Tests launch them by path.
    .executableTarget(
      name: "MCPTestProcess", dependencies: ["CPlatform"], path: "Tests/MCPTestProcess"),
    .target(
      name: "StateTestSupport", dependencies: ["KagomeCore", "KagomeManifest"],
      path: "Tests/StateTestSupport"),
    .executableTarget(
      name: "StateTestProcess",
      dependencies: [
        "KagomeCore", "KagomeManifest", "KagomeInstructions", "KagomeSkills", "KagomeUpdates",
        "CPlatform", "StateTestSupport", "Components",
      ],
      path: "Tests/StateTestProcess"),
    .testTarget(
      name: "KagomeCoreTests",
      dependencies: [
        "KagomeCore", "KagomeManifest", "StateTestSupport", "CPlatform",
      ]),
    .testTarget(
      name: "KagomeInstructionsTests",
      dependencies: [
        "KagomeInstructions", "KagomeSkills", "KagomeManifest", "KagomeUpdates", "StateTestSupport",
      ]),
    .target(
      name: "ManifestTestSupport", dependencies: ["KagomeManifest"],
      path: "Tests/ManifestTestSupport"),
    .executableTarget(
      name: "ManifestTestProcess",
      dependencies: ["KagomeManifest", "KagomeCore", "ManifestTestSupport"],
      path: "Tests/ManifestTestProcess"),
    .testTarget(
      name: "KagomeManifestTests",
      dependencies: [
        "KagomeManifest", "KagomeCore", "ManifestTestSupport",
      ]),
    .testTarget(
      name: "KagomeUpdatesTests",
      dependencies: [
        "KagomeUpdates", "KagomeManifest", "StateTestSupport", "CPlatform",
      ]),
    .testTarget(
      name: "KagomeSkillsTests",
      dependencies: [
        "KagomeSkills", "KagomeCore", "KagomeManifest", "KagomeInstructions", "KagomeUpdates",
        "Yams",
        "StateTestSupport", "CPlatform",
      ]),
  ],
  swiftLanguageModes: [.v6]
)
