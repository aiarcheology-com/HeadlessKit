//
//  HeadlessSimulatorChoice.swift
//  HeadlessSimulatorLauncher
//

// Compiled only into Debug builds and host tools; see "Release footprint" in README.md.
#if DEBUG || HeadlessHost
#if os(macOS)

import Foundation

/// Picks the runtime and device type for a new headless device from `simctl list runtimes -j`.
enum HeadlessSimulatorChoice {

	struct Choice: Equatable {
		let runtimeIdentifier: String
		let deviceTypeIdentifier: String
	}

	struct Unavailable: Error, CustomStringConvertible {
		let description: String
	}

	private struct RuntimeList: Decodable {
		let runtimes: [Runtime]
	}

	private struct Runtime: Decodable {
		let identifier: String
		let version: String
		let platform: String?
		let isAvailable: Bool
		let supportedDeviceTypes: [DeviceType]?
	}

	private struct DeviceType: Decodable {
		let identifier: String
		let productFamily: String?
		let minRuntimeVersion: Int?
	}

	/// The newest available iOS runtime the active SDK can drive, and its newest iPhone — "newest"
	/// by `minRuntimeVersion`, because neither list is sorted by recency.
	static func choose(runtimesJSON: Data, sdkVersion: String) throws -> Choice {
		let list = try JSONDecoder().decode(RuntimeList.self, from: runtimesJSON)
		let cap = version(sdkVersion)
		let candidates = list.runtimes
			.filter { runtime in
				// Only as precise as the SDK: a patch runtime (26.0.1) runs under its SDK (26.0).
				let runtimeVersion = Array(version(runtime.version).prefix(cap.count))
				// The in-app server requires Observation, independent of the app deployment target.
				guard let major = runtimeVersion.first, major >= 17 else { return false }
				let isDrivable = runtimeVersion == cap || runtimeVersion.lexicographicallyPrecedes(cap)
				return runtime.isAvailable && (runtime.platform ?? "iOS") == "iOS" && isDrivable
			}
			.sorted { version($1.version).lexicographicallyPrecedes(version($0.version)) }
		for runtime in candidates {
			let phones = (runtime.supportedDeviceTypes ?? []).filter { $0.productFamily == "iPhone" }
			if let newest = phones.max(by: { ($0.minRuntimeVersion ?? 0, $0.identifier) < ($1.minRuntimeVersion ?? 0, $1.identifier) }) {
				return Choice(runtimeIdentifier: runtime.identifier, deviceTypeIdentifier: newest.identifier)
			}
		}
		throw Unavailable(description: "no available iOS 17 or newer runtime at or below SDK \(sdkVersion) with an iPhone device type")
	}

	/// `"27.0"` → `[27, 0]`, compared lexicographically.
	static func version(_ text: String) -> [Int] {
		text.split(separator: ".").compactMap { Int($0) }
	}
}

#endif
#endif
