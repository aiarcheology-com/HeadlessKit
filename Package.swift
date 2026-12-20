// swift-tools-version: 6.1

import PackageDescription

// iOS 16 is the floor an app's target must meet; serving needs iOS 17 (Observation) at run time,
// which every Simulator the tool creates has. Below it, `.headless` and `HeadlessUIKit.serve`
// do nothing.
//
// Drive an app through screens and actions without its UI. App-agnostic and dependency-free on
// purpose: an adopter takes these products without anything else.
//
// Serving code compiles only under `DEBUG || HeadlessHost`. Release probe markers return self.
// Host tools (a CLI, a scenario runner) that must
// keep the client and runner in a `-c release` build enable the `HeadlessHost` trait.
let package = Package(
	name: "HeadlessKit",
	platforms: [
		.iOS(.v16),
		.macOS(.v14)
	],
	products: [
		.library(name: "HeadlessKit", targets: ["HeadlessKit"]),
		.library(name: "HeadlessKitTransport", targets: ["HeadlessKitTransport"]),
		.library(name: "HeadlessScenario", targets: ["HeadlessScenario"]),
		.library(name: "HeadlessKitUI", targets: ["HeadlessKitUI"]),
		.library(name: "HeadlessKitUIKit", targets: ["HeadlessKitUIKit"]),
		.library(name: "HeadlessKitProbes", targets: ["HeadlessKitProbes"]),
		.library(name: "HeadlessSimulatorLauncher", targets: ["HeadlessSimulatorLauncher"]),
		.executable(name: "headless", targets: ["HeadlessCLI"])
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
		// HeadlessKitUIKit, for the transition wait a `-headlessViews live` session settles on: on iOS
		// SwiftUI's stacks and sheets are view controllers. That module is empty on macOS.
		.target(name: "HeadlessKitUI", dependencies: ["HeadlessKit", "HeadlessKitTransport", "HeadlessKitUIKit", "HeadlessKitProbes"]),
		// View probes: modifiers an app writes inline, which report a mounted view's state and actions.
		// Its one ungated file holds only @_alwaysEmitIntoClient methods whose Release body is `self`
		// (docs/proposals/VIEW-PROBES.md); the rest is gated like every other module.
		.target(name: "HeadlessKitProbes", dependencies: ["HeadlessKit"]),
		// The in-app wiring for a UIKit app: serving, and settling after an action. Empty where there
		// is no UIKit, macOS included.
		.target(name: "HeadlessKitUIKit", dependencies: ["HeadlessKit", "HeadlessKitTransport"]),
		// Host tools only, never linked by an app: the macOS side that drives an app in the Simulator,
		// and the `headless` command built on it. Gated like the rest, so a release build needs the trait.
		.target(name: "HeadlessSimulatorLauncher", dependencies: ["HeadlessKit", "HeadlessKitTransport", "HeadlessScenario"]),
		.executableTarget(name: "HeadlessCLI", dependencies: ["HeadlessSimulatorLauncher"]),
		.testTarget(
			name: "HeadlessKitTests",
			dependencies: ["HeadlessKit", "HeadlessKitTransport", "HeadlessScenario", "HeadlessKitUI", "HeadlessKitUIKit", "HeadlessKitProbes", "HeadlessSimulatorLauncher"],
			exclude: ["Fixtures"]
		)
	]
)
