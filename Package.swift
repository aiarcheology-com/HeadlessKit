// swift-tools-version: 6.1

import PackageDescription

// Drive an app through screens and actions without its UI. App-agnostic and dependency-free on
// purpose: an adopter takes these products without anything else.
//
// Zero Release footprint: every source file compiles only under `DEBUG || HeadlessHost`, so an
// app's Release build links empty modules. Host tools (a CLI, a scenario runner) that must
// keep the client and runner in a `-c release` build enable the `HeadlessHost` trait.
let package = Package(
	name: "HeadlessKit",
	platforms: [
		.iOS(.v17),
		.macOS(.v14)
	],
	products: [
		.library(name: "HeadlessKit", targets: ["HeadlessKit"]),
		.library(name: "HeadlessKitTransport", targets: ["HeadlessKitTransport"]),
		.library(name: "HeadlessScenario", targets: ["HeadlessScenario"]),
		.library(name: "HeadlessKitUI", targets: ["HeadlessKitUI"])
	],
	traits: [
		.trait(
			name: "HeadlessHost",
			description: "Compile the kit outside Debug, for host tools. Never enable it in an app."
		)
	],
	targets: [
		.target(name: "HeadlessKit"),
		.target(name: "HeadlessKitTransport", dependencies: ["HeadlessKit"]),
		.target(name: "HeadlessScenario", dependencies: ["HeadlessKit"]),
		// The in-app wiring for a SwiftUI app: the status view that owns the server. Separate, so
		// the other products stay free of SwiftUI.
		.target(name: "HeadlessKitUI", dependencies: ["HeadlessKit", "HeadlessKitTransport"]),
		.testTarget(
			name: "HeadlessKitTests",
			dependencies: ["HeadlessKit", "HeadlessKitTransport", "HeadlessScenario", "HeadlessKitUI"]
		)
	]
)
