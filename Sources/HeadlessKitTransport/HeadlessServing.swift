//
//  HeadlessServing.swift
//  HeadlessKitTransport
//

// Compiled only into Debug builds and host tools; see "Release footprint" in README.md.
#if DEBUG || HeadlessHost

#if canImport(Network)
import Foundation
import HeadlessKit
import Observation

/// Where a headless process is: shown by `HeadlessServerView`, and handed to the `onStatus` of
/// `HeadlessKitUI` and `HeadlessKitUIKit`, which both name it without this module's import.
public enum HeadlessStatus: Equatable, Sendable, CustomStringConvertible {
	case starting
	case listening(HeadlessEndpoint)
	/// The application factory threw a ``HeadlessRefusal``: this process will not be served.
	case refused(String)
	/// The factory threw another error, the server could not start, or it stopped after it was
	/// listening.
	case failed(String)

	/// One line for a person. Never the endpoint's token.
	public var description: String {
		switch self {
		case .starting: "Headless: starting"
		case .listening(let endpoint): "Headless: listening on \(endpoint.host):\(endpoint.port)"
		case .refused(let reason): "Headless: refused, \(reason)"
		case .failed(let reason): "Headless: failed, \(reason)"
		}
	}
}

/// Owns the process's one server, for the kit's in-app products: `HeadlessKitUI`'s view and
/// `HeadlessKitUIKit`'s `serve` both start ``shared``.
/// iOS 17 for Observation. The package's floor is iOS 16, so an app below 17 can link the kit;
/// the serving entry points do nothing there.
@available(iOS 17.0, *)
@MainActor
@Observable
package final class HeadlessController {

	package struct Configuration {
		package let appMoves: AppMoves
		package let endpointFile: URL
		package let onStatus: @MainActor (HeadlessStatus) -> Void
		/// The session's `settle`, awaited after each action's handler; `nil` for a session without one.
		package let settle: (@MainActor () async throws -> Void)?
		package let application: @MainActor () throws -> any HeadlessApplication

		package init(
			appMoves: AppMoves,
			endpointFile: URL,
			onStatus: @escaping @MainActor (HeadlessStatus) -> Void,
			settle: (@MainActor () async throws -> Void)? = nil,
			application: @escaping @MainActor () throws -> any HeadlessApplication
		) {
			self.appMoves = appMoves
			self.endpointFile = endpointFile
			self.onStatus = onStatus
			self.settle = settle
			self.application = application
		}
	}

	package static let shared = HeadlessController()

	package private(set) var status = HeadlessStatus.starting
	package private(set) var server: HeadlessServer?
	private var hasStarted = false

	/// What the console says, once per process, when a later entry is ignored. It cannot say more:
	/// a second scene's `serve` and a view shown again arrive here exactly as a second, different
	/// entry does, and those are as intended. So it is a line for whoever reads the console, never a
	/// status: the server that runs is not failing.
	package static let ignoredEntryNote = "HeadlessKit: already serving; a later headless entry was ignored"

	/// Where that line goes; a test collects it.
	@ObservationIgnored package var note: @MainActor (String) -> Void = { print($0) }
	@ObservationIgnored private var hasNotedAnIgnoredEntry = false

	package init() {}

	/// Serves `configuration`'s application, once: every later call returns at once. Its
	/// `application` is never made and its `onStatus` never called; the first such call is noted
	/// on the console (``ignoredEntryNote``).
	package func start(_ configuration: Configuration) async {
		// Set before the first suspension, so a concurrent call sees it.
		guard hasStarted == false else {
			if hasNotedAnIgnoredEntry == false {
				hasNotedAnIgnoredEntry = true
				note(Self.ignoredEntryNote)
			}
			return
		}
		hasStarted = true
		// What an earlier launch published must not be read as this one's. Absent is fine.
		try? FileManager.default.removeItem(at: HeadlessEndpoint.statusFile(beside: configuration.endpointFile))
		configuration.onStatus(status)
		let application: any HeadlessApplication
		do {
			application = try configuration.application()
		} catch let refusal as HeadlessRefusal {
			report(.refused(refusal.message), to: configuration)
			return
		} catch {
			report(.failed(String(describing: error)), to: configuration)
			return
		}
		let session: HeadlessSession
		if let settle = configuration.settle {
			session = HeadlessSession(application: application, appMoves: configuration.appMoves, settle: settle)
		} else {
			session = HeadlessSession(application: application, appMoves: configuration.appMoves)
		}
		let server = HeadlessServer(
			session: session,
			endpointFile: configuration.endpointFile,
			onTermination: { [weak self] error in
				self?.server = nil
				self?.report(.failed("the server stopped: \(error)"), to: configuration)
			}
		)
		self.server = server
		do {
			report(.listening(try await server.start()), to: configuration)
		} catch {
			self.server = nil
			report(.failed("the server did not start: \(error)"), to: configuration)
		}
	}

	/// A refusal or a failure is final: nothing reported after it changes the status, so a listening
	/// that arrives after the server has already stopped is dropped.
	///
	/// A final status is also published beside the endpoint file
	/// (``HeadlessEndpoint/statusFile(beside:)``), where the host that launched the app is looking:
	/// it would otherwise wait for an endpoint that never comes.
	package func report(_ status: HeadlessStatus, to configuration: Configuration) {
		guard self.status.isFinal == false else { return }
		self.status = status
		if let published = status.published {
			// Best effort: the status is still shown and handed to `onStatus`, and a host that does
			// not find the file waits out its deadline as before.
			try? HeadlessEndpoint.writeOwnerOnly(
				try HeadlessCoding.makeEncoder().encode(published),
				to: HeadlessEndpoint.statusFile(beside: configuration.endpointFile)
			)
		}
		configuration.onStatus(status)
	}
}

private extension HeadlessStatus {
	var isFinal: Bool {
		switch self {
		case .refused, .failed: true
		case .starting, .listening: false
		}
	}

	/// What a final status publishes for the host; `nil` for any other.
	var published: HeadlessPublishedStatus? {
		switch self {
		case .refused(let reason): HeadlessPublishedStatus(status: .refused, reason: reason)
		case .failed(let reason): HeadlessPublishedStatus(status: .failed, reason: reason)
		case .starting, .listening: nil
		}
	}
}

#endif

#endif
