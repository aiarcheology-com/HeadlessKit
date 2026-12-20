//
//  HeadlessServerView.swift
//  HeadlessKitUI
//

// Compiled only into Debug builds and host tools; see "Release footprint" in README.md.
#if DEBUG || HeadlessHost

#if canImport(SwiftUI) && canImport(Network)
import Foundation
import HeadlessKit
import HeadlessKitTransport
import SwiftUI
#if canImport(UIKit)
import HeadlessKitUIKit
#endif

/// Where a headless process is: shown by ``HeadlessServerView`` and handed to its `onStatus`.
/// Declared beside the server, and named here so `import HeadlessKitUI` alone reaches it.
public typealias HeadlessStatus = HeadlessKitTransport.HeadlessStatus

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
@available(iOS 17.0, *)
public struct HeadlessServerView: View {

	private let controller: HeadlessController
	let configuration: HeadlessController.Configuration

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

	/// The same, for a session that awaits `settle` after each action's handler, before it reads the
	/// landing and the screen (`HeadlessSession.settle`): `{ await HeadlessWait.mainQueueDrained() }`
	/// for an app whose effects are dispatched to the main queue. It does not wait for a `Task` a
	/// handler started; see ``HeadlessWait/untilChanged(timeout:pollInterval:_:after:until:)``.
	public init(
		appMoves: AppMoves = HeadlessLaunch.current.appMoves,
		endpointFile: URL = HeadlessEndpoint.defaultFile,
		onStatus: @escaping @MainActor (HeadlessStatus) -> Void = { _ in },
		settle: @escaping @MainActor () async throws -> Void,
		application: @escaping @MainActor () throws -> any HeadlessApplication
	) {
		self.init(
			controller: .shared,
			configuration: .init(appMoves: appMoves, endpointFile: endpointFile, onStatus: onStatus, settle: settle, application: application)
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

@available(iOS 17.0, *)
extension HeadlessServerView {

	/// The `settle` a `-headlessViews live` session awaits when the adopter gave none.
	///
	/// A destination's `.onAppear` and `.task` run a few milliseconds after the model changes, but
	/// a pop's or a dismissal's `.onDisappear` runs when the transition ends, about half a second
	/// later: a drained main queue returns before it. So on iOS this waits until no view controller
	/// is in transition, as a UIKit app's session does; SwiftUI's stacks and sheets are view
	/// controllers there. Elsewhere it lets the main queue drain.
	@MainActor
	static func liveSettle() async throws {
		#if canImport(UIKit)
		try await HeadlessUIKit.settle()
		#else
		await HeadlessWait.mainQueueDrained()
		#endif
	}
}

extension View {

	/// This view, or, when `requested`, a ``HeadlessServerView`` in its place.
	///
	/// For an app with one `App`: put it on the window's root view, inside `#if DEBUG`, since the
	/// kit compiles to nothing in Release.
	///
	/// A launch with `-headlessViews live` (``HeadlessViews/live``) keeps this view mounted and
	/// serves beside it, so its own `.task`, `.onAppear` and `.onDisappear` run when the model
	/// navigates. That session awaits a `settle` that waits for the transition to end.
	@ViewBuilder
	public func headless(
		when requested: Bool = HeadlessLaunch.isRequested,
		endpointFile: URL = HeadlessEndpoint.defaultFile,
		onStatus: @escaping @MainActor (HeadlessStatus) -> Void = { _ in },
		application: @escaping @MainActor () throws -> any HeadlessApplication
	) -> some View {
		// Below iOS 17 the view as it is: serving needs Observation, and the tool's Simulators run newer.
		if #available(iOS 17.0, *) {
			headless(views: HeadlessLaunch.current.views, when: requested, endpointFile: endpointFile, onStatus: onStatus, settle: nil, application: application)
		} else {
			self
		}
	}

	/// ``headless(when:endpointFile:onStatus:application:)`` for a session that awaits `settle` after
	/// each action's handler, as ``HeadlessServerView/init(appMoves:endpointFile:onStatus:settle:application:)``.
	/// With `-headlessViews live`, this `settle` replaces that mode's own.
	@ViewBuilder
	public func headless(
		when requested: Bool = HeadlessLaunch.isRequested,
		endpointFile: URL = HeadlessEndpoint.defaultFile,
		onStatus: @escaping @MainActor (HeadlessStatus) -> Void = { _ in },
		settle: @escaping @MainActor () async throws -> Void,
		application: @escaping @MainActor () throws -> any HeadlessApplication
	) -> some View {
		if #available(iOS 17.0, *) {
			headless(views: HeadlessLaunch.current.views, when: requested, endpointFile: endpointFile, onStatus: onStatus, settle: settle, application: application)
		} else {
			self
		}
	}

	/// Both modifiers, with the launch's views mode as a parameter. `views` is read only when
	/// `requested`: a UI launch never reads the headless arguments. `controller` and `liveSettle`
	/// are parameters for tests, which serve from a controller of their own and count the default.
	@available(iOS 17.0, *)
	@ViewBuilder
	func headless(
		views: @autoclosure () -> HeadlessViews,
		when requested: Bool,
		endpointFile: URL,
		onStatus: @escaping @MainActor (HeadlessStatus) -> Void,
		settle: (@MainActor () async throws -> Void)?,
		liveSettle: @escaping @MainActor () async throws -> Void = HeadlessServerView.liveSettle,
		controller: HeadlessController = .shared,
		application: @escaping @MainActor () throws -> any HeadlessApplication
	) -> some View {
		if requested {
			switch views() {
			case .replaced:
				HeadlessServerView(controller: controller, configuration: .init(
					appMoves: HeadlessLaunch.current.appMoves, endpointFile: endpointFile, onStatus: onStatus, settle: settle, application: application
				))
			case .live:
				// Behind the view and hidden: it takes no space and draws nothing, and its `.task`,
				// which starts the server, still runs.
				background {
					HeadlessServerView(controller: controller, configuration: .init(
						appMoves: HeadlessLaunch.current.appMoves, endpointFile: endpointFile, onStatus: onStatus,
						settle: settle ?? liveSettle, application: application
					))
					.hidden()
					.accessibilityHidden(true)
				}
			}
		} else {
			self
		}
	}
}

#endif

#endif
