// swift-tools-version: 6.1

import PackageDescription

// The smallest SwiftUI adopter: a counter with a headless mode, and the subject of the
// Release-footprint check (scripts/check-example-footprint.sh). It links the two products an app
// imports and uses them only under `#if DEBUG`.
let package = Package(
	name: "CounterApp",
	platforms: [
		.macOS(.v14)
	],
	dependencies: [
		.package(name: "HeadlessKit", path: "../..")
	],
	targets: [
		.executableTarget(
			name: "CounterApp",
			dependencies: [
				.product(name: "HeadlessKit", package: "HeadlessKit"),
				.product(name: "HeadlessKitUI", package: "HeadlessKit")
			]
		)
	]
)
