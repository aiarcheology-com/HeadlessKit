//
//  HeadlessServerView.swift
//  HeadlessKitUI
//

// Compiled only into Debug builds and host tools; see "Release footprint" in README.md.
#if DEBUG || HeadlessHost

#if canImport(SwiftUI)
import Foundation
import HeadlessKit
import HeadlessKitTransport
import SwiftUI

/// Where a headless process is: shown by ``HeadlessServerView`` and handed to its `onStatus`.
public enum HeadlessStatus: Equatable, Sendable, CustomStringConvertible {
	case starting
	case listening(HeadlessEndpoint)
	/// The application factory threw a ``HeadlessRefusal``: this process will not be served.
	case refused(String)
	/// The factory threw another error, or the server could not start.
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

/// A headless process in place of an app's views: one status line, and a `HeadlessServer`
/// serving the application `application` makes.
///
/// ```swift
/// WindowGroup {
///     #if DEBUG
///     ContentView(model: model).headless { CounterHeadless(model: model) }
///     #else
///     ContentView(model: model)
///     #endif
/// }
/// ```
///
/// The server belongs to the process, not to the view: it starts the first time any
/// `HeadlessServerView` appears and runs until the process ends. A second window, or the view made
/// again, shows the same status and starts nothing; the first view's arguments are the ones used.
/// `application` runs at most once, on the main actor, when the server starts. A refusal or a
/// failure is final for the process.
public struct HeadlessServerView: View {

	private let controller: HeadlessController
	private let configuration: HeadlessController.Configuration

	/// - Parameters:
	///   - appMoves: the session's rule for the app's own moves, by default the launch's
	///     `-headlessAppMoves`.
	///   - endpointFile: where the server publishes its endpoint for the client that launched it.
	///   - onStatus: called with every status change, for an app's own logging.
	///   - application: makes the application to serve; throw a ``HeadlessRefusal`` to refuse.
	public init(
		appMoves: AppMoves = HeadlessLaunch.current.appMoves,
		endpointFile: URL = HeadlessEndpoint.defaultFile,
		onStatus: @escaping @MainActor (HeadlessStatus) -> Void = { _ in },
		application: @escaping @MainActor () throws -> any HeadlessApplication
	) {
		self.init(
			controller: .shared,
			configuration: .init(appMoves: appMoves, endpointFile: endpointFile, onStatus: onStatus, application: application)
		)
	}

	init(controller: HeadlessController, configuration: HeadlessController.Configuration) {
		self.controller = controller
		self.configuration = configuration
	}

	public var body: some View {
		// Not localized: a developer-only line in a Debug-only build.
		Text(verbatim: controller.status.description)
			.font(.system(.footnote, design: .monospaced))
			.padding()
			.task { await controller.start(configuration) }
	}
}

extension View {

	/// This view, or, when `requested`, a ``HeadlessServerView`` in its place.
	///
	/// For an app with one `App`: put it on the window's root view, inside `#if DEBUG`, since the
	/// kit compiles to nothing in Release.
	@ViewBuilder
	public func headless(
		when requested: Bool = HeadlessLaunch.isRequested,
		endpointFile: URL = HeadlessEndpoint.defaultFile,
		onStatus: @escaping @MainActor (HeadlessStatus) -> Void = { _ in },
		application: @escaping @MainActor () throws -> any HeadlessApplication
	) -> some View {
		if requested {
			HeadlessServerView(endpointFile: endpointFile, onStatus: onStatus, application: application)
		} else {
			self
		}
	}
}

/// Owns the process's one server.
@MainActor
@Observable
final class HeadlessController {

	struct Configuration {
		let appMoves: AppMoves
		let endpointFile: URL
		let onStatus: @MainActor (HeadlessStatus) -> Void
		let application: @MainActor () throws -> any HeadlessApplication
	}

	static let shared = HeadlessController()

	private(set) var status = HeadlessStatus.starting
	private(set) var server: HeadlessServer?
	private var hasStarted = false

	/// Serves `configuration`'s application, once: every later call returns at once.
	func start(_ configuration: Configuration) async {
		// Set before the first suspension, so a concurrent call sees it.
		guard hasStarted == false else { return }
		hasStarted = true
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
		let server = HeadlessServer(
			session: HeadlessSession(application: application, appMoves: configuration.appMoves),
			endpointFile: configuration.endpointFile
		)
		self.server = server
		do {
			report(.listening(try await server.start()), to: configuration)
		} catch {
			self.server = nil
			report(.failed("the server did not start: \(error)"), to: configuration)
		}
	}

	private func report(_ status: HeadlessStatus, to configuration: Configuration) {
		self.status = status
		configuration.onStatus(status)
	}
}

#endif

#endif
