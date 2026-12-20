//
//  HeadlessProbesView.swift
//  HeadlessKitUI
//

// Compiled only into Debug builds and host tools; see "Release footprint" in README.md.
#if DEBUG || HeadlessHost

import Foundation
import SwiftUI
import HeadlessKit
import HeadlessKitTransport
import HeadlessKitProbes

extension View {

	/// Serves what this view's mounted subtree reports through `headlessRoute`, `headlessState` and
	/// `headlessAction`, when `requested`. Views stay live, as with `-headlessViews live`, whatever
	/// the launch says: a replaced view reports nothing.
	///
	/// `fallback` makes an adapter to merge with: its screen is served when no probe is on screen,
	/// and its state and actions join the probes' when both name the same route. See
	/// docs/proposals/VIEW-PROBES.md.
	@ViewBuilder
	public func headlessProbes(
		when requested: Bool = HeadlessLaunch.isRequested,
		endpointFile: URL = HeadlessEndpoint.defaultFile,
		onStatus: @escaping @MainActor (HeadlessStatus) -> Void = { _ in },
		fallback: (@MainActor () throws -> any HeadlessApplication)? = nil
	) -> some View {
		// Below iOS 17 the view as it is, as `.headless`: serving needs Observation.
		if #available(iOS 17.0, *), requested {
			modifier(ProbeHost(endpointFile: endpointFile, onStatus: onStatus, fallback: fallback))
		} else {
			self
		}
	}
}

/// Each mounted root owns a registry. A second window cannot contribute to the first server.
@available(iOS 17.0, *)
private struct ProbeHost: ViewModifier {
	let endpointFile: URL
	let onStatus: @MainActor (HeadlessStatus) -> Void
	let fallback: (@MainActor () throws -> any HeadlessApplication)?
	@State private var registry = HeadlessProbeRegistry()

	func body(content: Content) -> some View {
		content
			.environment(\.headlessRegistry, registry)
			.headless(views: .live, when: true, endpointFile: endpointFile, onStatus: onStatus, settle: nil) { [registry, fallback] in
				let adapter = try fallback?()
				guard adapter?.navigationMap.hasCatalog != true else {
					throw HeadlessRefusal("View probes require inline actions. Use .headless for a catalog adapter.")
				}
				return HeadlessProbeApplication(registry: registry, fallback: adapter)
			}
	}
}

#endif
