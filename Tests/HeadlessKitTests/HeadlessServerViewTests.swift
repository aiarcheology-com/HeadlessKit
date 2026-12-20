//
//  HeadlessServerViewTests.swift
//  HeadlessKitTests
//

#if canImport(SwiftUI) && canImport(Network)
import Foundation
import HeadlessKit
@testable import HeadlessKitTransport
@testable import HeadlessKitUI
import Network
import SwiftUI
import XCTest
#if canImport(AppKit)
import AppKit
#endif

/// The controller behind `HeadlessServerView`: one server per process, started once.
@available(iOS 17.0, *)
@MainActor
final class HeadlessServerViewTests: XCTestCase {

	private var directory: URL!
	private var controller: HeadlessController!
	private var statuses: [HeadlessStatus] = []
	private var made = 0

	override func setUp() async throws {
		directory = FileManager.default.temporaryDirectory.appendingPathComponent("HeadlessKitUITests-\(UUID().uuidString)")
		controller = HeadlessController()
		statuses = []
		made = 0
	}

	override func tearDown() async throws {
		controller.server?.stop()
		try? FileManager.default.removeItem(at: directory) // Best-effort cleanup of a temp directory.
		controller = nil
	}

	private var endpointFile: URL { directory.appendingPathComponent("endpoint.json") }

	private func configuration(_ application: @escaping @MainActor () throws -> any HeadlessApplication) -> HeadlessController.Configuration {
		HeadlessController.Configuration(
			appMoves: .oneHop,
			endpointFile: endpointFile,
			onStatus: { [unowned self] in statuses.append($0) },
			application: application
		)
	}

	/// Makes a counter application and counts it. A closure, not a method: a method reference
	/// partially applies the non-Sendable test case, which Swift 6.2 (Xcode 26) refuses to convert
	/// to the factory's implicitly `@Sendable` `@MainActor` function type.
	private var counter: @MainActor () -> any HeadlessApplication {
		{ [unowned self] in
			made += 1
			return CounterApp()
		}
	}

	func testServesTheApplicationAndPublishesTheEndpoint() async throws {
		await controller.start(configuration(counter))

		guard case .listening(let endpoint) = controller.status else {
			return XCTFail("expected listening, got \(controller.status)")
		}
		XCTAssertEqual(try HeadlessEndpoint.read(from: endpointFile), endpoint)
		XCTAssertEqual(statuses, [.starting, .listening(endpoint)])
		XCTAssertFalse(controller.status.description.contains(endpoint.token), "the status line never shows the token")
		let hello = try await HeadlessClient(endpoint: endpoint).connect()
		XCTAssertEqual(hello.metadata["app"], "counter")
	}

	// MARK: - settle

	/// The `settle` given to the view is the session's: awaited after an action's handler, before
	/// the response is read.
	func testAViewsSettleIsAwaitedAfterEachHandler() async throws {
		var settled = 0
		let view = HeadlessServerView(endpointFile: endpointFile, settle: { settled += 1 }, application: counter)
		XCTAssertNotNil(view.configuration.settle)
		XCTAssertNil(HeadlessServerView(endpointFile: endpointFile, application: counter).configuration.settle, "the 1.0.0 initializer reads at once")
		await controller.start(view.configuration)
		guard case .listening(let endpoint) = controller.status else {
			return XCTFail("expected listening, got \(controller.status)")
		}
		let client = HeadlessClient(endpoint: endpoint)
		_ = try await client.send(.state)
		XCTAssertEqual(settled, 0, "reading the screen runs no handler")
		let response = try await client.send(.perform(action: "increment", arguments: [:]))
		XCTAssertTrue(response.ok, "\(response)")
		XCTAssertEqual(settled, 1)
		await client.close()
	}

	/// The first `HeadlessServerView` inside `view`, found by walking its stored values: the
	/// modifier returns an opaque view, and what it built is the thing under test.
	private func serverView(in view: Any, depth: Int = 0) -> HeadlessServerView? {
		if let found = view as? HeadlessServerView { return found }
		guard depth < 8 else { return nil }
		for child in Mirror(reflecting: view).children {
			if let found = serverView(in: child.value, depth: depth + 1) { return found }
		}
		return nil
	}

	/// The modifier hands its `settle` to the server view it puts in the view's place: the session
	/// that view serves awaits it after a handler. Without one, the 1.0.0 modifier's view has none.
	func testTheModifiersSettleReachesTheSessionItServes() async throws {
		var settled = 0
		let application = counter
		let modified = Text(verbatim: "content").headless(when: true, endpointFile: endpointFile, settle: { settled += 1 }) { application() }
		let view = try XCTUnwrap(serverView(in: modified), "requested: a server view stands in the content's place")
		XCTAssertNotNil(view.configuration.settle, "the modifier dropped its settle")
		XCTAssertEqual(view.configuration.endpointFile, endpointFile)
		let plain = try XCTUnwrap(serverView(in: Text(verbatim: "content").headless(when: true, endpointFile: endpointFile) { application() }))
		XCTAssertNil(plain.configuration.settle)

		await controller.start(view.configuration)
		guard case .listening(let endpoint) = controller.status else {
			return XCTFail("expected listening, got \(controller.status)")
		}
		let client = HeadlessClient(endpoint: endpoint)
		let response = try await client.send(.perform(action: "increment", arguments: [:]))
		XCTAssertTrue(response.ok, "\(response)")
		XCTAssertEqual(settled, 1, "awaited after the handler")
		await client.close()
	}

	// MARK: - -headlessViews

	/// The first `Text` inside `view`: the content the modifier was applied to, when it kept it.
	private func content(in view: Any, depth: Int = 0) -> Text? {
		if let found = view as? Text { return found }
		guard depth < 8 else { return nil }
		for child in Mirror(reflecting: view).children {
			if let found = content(in: child.value, depth: depth + 1) { return found }
		}
		return nil
	}

	/// How often the live default settle ran: the tests pass a counting one in its place.
	private var defaultSettles = 0

	private func modified(views: HeadlessViews, when requested: Bool = true, settle: (@MainActor () async throws -> Void)? = nil) -> some View {
		let application = counter
		return Text(verbatim: "content").headless(
			views: views, when: requested, endpointFile: endpointFile, onStatus: { _ in }, settle: settle,
			liveSettle: { [unowned self] in defaultSettles += 1 }, application: application
		)
	}

	/// `replaced` discards the content for the server view; `live` keeps it and adds the server view.
	func testLiveViewsKeepTheContentAndReplacedOnesDiscardIt() throws {
		let replaced = modified(views: .replaced)
		XCTAssertNotNil(serverView(in: replaced))
		XCTAssertNil(content(in: replaced), "replaced: nothing of the content is in the tree")

		let live = modified(views: .live)
		XCTAssertNotNil(content(in: live), "live: the content stays mounted")
		let server = try XCTUnwrap(serverView(in: live), "live: the server view is beside the content")
		XCTAssertEqual(server.configuration.endpointFile, endpointFile)

		XCTAssertNotNil(content(in: modified(views: .live, when: false)))
		XCTAssertNil(serverView(in: modified(views: .live, when: false)), "not requested: the mode is not read, and nothing is served")
	}

	/// A UI launch never reads the views mode: the launch arguments it comes from are read only
	/// when headless mode was asked for.
	func testTheViewsModeIsNotReadWhenNotRequested() {
		var read = 0
		func mode() -> HeadlessViews {
			read += 1
			return .live
		}
		let application = counter
		_ = Text(verbatim: "content").headless(views: mode(), when: false, endpointFile: endpointFile, onStatus: { _ in }, settle: nil, application: application)
		XCTAssertEqual(read, 0)
		_ = Text(verbatim: "content").headless(views: mode(), when: true, endpointFile: endpointFile, onStatus: { _ in }, settle: nil, application: application)
		XCTAssertEqual(read, 1)
	}

	/// Each mode's own settle: none for replaced views, as in 1.0.0, and the live default for
	/// live ones, since a pop's `.onDisappear` runs after the handler returned.
	func testEachViewsModeHasItsOwnDefaultSettle() async throws {
		XCTAssertNil(try XCTUnwrap(serverView(in: modified(views: .replaced))).configuration.settle)
		XCTAssertEqual(defaultSettles, 0)
		let live = try XCTUnwrap(serverView(in: modified(views: .live)))
		try await XCTUnwrap(live.configuration.settle, "live views settle by default")()
		XCTAssertEqual(defaultSettles, 1, "the live session's settle is the live default")
	}

	/// The adopter's `settle` is the session's in both modes, alone: the live default must not
	/// run beside it, or every command would also pay the transition wait the adopter replaced.
	func testAnAdoptersSettleReplacesTheLiveDefault() async throws {
		for views in [HeadlessViews.replaced, .live] {
			var settled = 0
			let view = try XCTUnwrap(serverView(in: modified(views: views, settle: { settled += 1 })), "\(views)")
			try await XCTUnwrap(view.configuration.settle, "\(views)")()
			XCTAssertEqual(settled, 1, "\(views)")
			XCTAssertEqual(defaultSettles, 0, "\(views): the default ran beside the adopter's")
		}
	}

	/// The live default itself. `swift test` runs on macOS, where there is no UIKit and the default
	/// is the drained main queue: this proves that it suspends until what was already enqueued
	/// has run, and so fails if the function is emptied. It cannot prove the iOS half, the wait
	/// for a view controller's transition: that needs a Simulator, and is what CounterApp's
	/// `live-views` scenario asserts (`scripts/check-example.sh`), where a pop's `.onDisappear`
	/// must show in the response of the command that popped.
	func testTheLiveDefaultSettleWaitsForTheMainQueue() async throws {
		var ran = false
		DispatchQueue.main.async { ran = true }
		try await HeadlessServerView.liveSettle()
		XCTAssertTrue(ran, "returned before the main queue drained")
	}

	#if canImport(AppKit)
	/// Mounted for real, in a window: live views run the content's `.onAppear` and the hidden
	/// server view still starts the server; replaced views start the server and run nothing of
	/// the content.
	func testMountedLiveViewsRunTheContentAndStartTheServer() async throws {
		for (views, expected) in [(HeadlessViews.live, 1), (.replaced, 0)] {
			let controller = HeadlessController()
			var appeared = 0
			let application = counter
			let root = Text(verbatim: "content")
				.onAppear { appeared += 1 }
				.headless(views: views, when: true, endpointFile: endpointFile, onStatus: { _ in }, settle: nil, controller: controller, application: application)
			let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
			window.isReleasedWhenClosed = false
			window.contentView = NSHostingView(rootView: root)
			window.orderFront(nil)
			defer {
				window.close()
				controller.server?.stop()
			}
			let listening = try await HeadlessWait.until(timeout: .seconds(10)) {
				if case .listening = controller.status { true } else { false }
			}
			XCTAssertTrue(listening, "\(views): the server view's .task did not start the server, \(controller.status)")
			XCTAssertEqual(appeared, expected, "\(views)")
		}
	}
	#endif

	/// Both spellings compile beside the 1.0.0 ones, which `SourceCompatibility100Tests` holds; not
	/// requested, the modifier is the view itself.
	func testTheModifierTakesASettleAndIsTheViewWhenNotRequested() {
		let application = counter
		let unlabelled = Text(verbatim: "content").headless(when: false, settle: { await HeadlessWait.mainQueueDrained() }) { application() }
		let labelled = Text(verbatim: "content").headless(when: false, endpointFile: endpointFile, onStatus: { _ in }, settle: {}, application: application)
		XCTAssertNil(serverView(in: unlabelled))
		XCTAssertNil(serverView(in: labelled))
		XCTAssertEqual(made, 0, "not requested: the application is never made")
	}

	func testARefusalIsReportedAndPublishesNothing() async {
		await controller.start(configuration { throw HeadlessRefusal("backend is production") })

		XCTAssertEqual(controller.status, .refused("backend is production"))
		XCTAssertEqual(controller.status.description, "Headless: refused, backend is production")
		XCTAssertNil(controller.server)
		XCTAssertFalse(FileManager.default.fileExists(atPath: endpointFile.path))
	}

	func testAnotherErrorIsAFailure() async {
		await controller.start(configuration { throw TestFailure() })

		XCTAssertEqual(controller.status, .failed("the fake action failed"))
		XCTAssertNil(controller.server)
	}

	// MARK: - The status a host reads

	private var statusFile: URL { directory.appendingPathComponent("status.json") }

	/// A refusal or a failure is published beside the endpoint file, for the host that is waiting
	/// for an endpoint: owner-readable only, like the endpoint.
	func testAFinalStatusIsPublishedBesideTheEndpointFile() async throws {
		XCTAssertEqual(HeadlessEndpoint.statusFile(beside: endpointFile), statusFile)
		await controller.start(configuration { throw HeadlessRefusal("no fixtures staged") })
		XCTAssertEqual(HeadlessPublishedStatus.read(from: statusFile), HeadlessPublishedStatus(status: .refused, reason: "no fixtures staged"))
		XCTAssertEqual(
			try HeadlessCoding.makeDecoder().decode(JSONValue.self, from: Data(contentsOf: statusFile)),
			["status": "refused", "reason": "no fixtures staged"]
		)
		let permissions = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: statusFile.path)[.posixPermissions] as? NSNumber)
		XCTAssertEqual(permissions.intValue, 0o600)
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["status.json"], "written in one step, nothing left beside it")

		controller = HeadlessController()
		await controller.start(configuration { throw TestFailure() })
		XCTAssertEqual(HeadlessPublishedStatus.read(from: statusFile), HeadlessPublishedStatus(status: .failed, reason: "the fake action failed"))
	}

	/// `stop()` removes a status published beside the endpoint file, as it removes the endpoint file.
	func testStopRemovesAStatusPublishedBesideTheEndpointFile() async throws {
		let server = HeadlessServer(session: HeadlessSession(application: counter()), endpointFile: endpointFile)
		_ = try await server.start()
		try Data(#"{"status":"failed","reason":"left behind"}"#.utf8).write(to: statusFile)
		server.stop()
		XCTAssertFalse(FileManager.default.fileExists(atPath: statusFile.path))
		XCTAssertFalse(FileManager.default.fileExists(atPath: endpointFile.path))
	}

	/// What an earlier launch published is removed when this one starts, and an app that serves
	/// publishes none.
	func testAStatusAnEarlierLaunchLeftIsRemovedOnStart() async throws {
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		try Data(#"{"status":"refused","reason":"an earlier launch's"}"#.utf8).write(to: statusFile)
		var seenAtStart: Bool?
		let reporting = HeadlessController.Configuration(
			appMoves: .oneHop,
			endpointFile: endpointFile,
			onStatus: { [unowned self] status in
				if status == .starting { seenAtStart = FileManager.default.fileExists(atPath: statusFile.path) }
			},
			application: counter
		)
		await controller.start(reporting)

		XCTAssertEqual(seenAtStart, false, "gone before anything is reported")
		guard case .listening(let endpoint) = controller.status else { return XCTFail("expected listening, got \(controller.status)") }
		XCTAssertFalse(FileManager.default.fileExists(atPath: statusFile.path), "an app that serves publishes no status")

		// A server that stops after listening is a failure the host may still be waiting on.
		try XCTUnwrap(controller.server).listenerStateChanged(.failed(.posix(.ENETDOWN)), port: nil)
		let published = try XCTUnwrap(HeadlessPublishedStatus.read(from: statusFile))
		XCTAssertEqual(published.status, .failed)
		XCTAssertTrue(published.reason.hasPrefix("the server stopped"), published.reason)
		XCTAssertFalse(try String(contentsOf: statusFile, encoding: .utf8).contains(endpoint.token), "never the token")
	}

	func testStartsOnce_whenStartedAgainOrConcurrently() async throws {
		var notes: [String] = []
		controller.note = { notes.append($0) }
		let first = Task { await controller.start(configuration(counter)) }
		let second = Task { await controller.start(configuration(counter)) }
		await first.value
		await second.value
		let server = try XCTUnwrap(controller.server)
		await controller.start(configuration(counter))

		XCTAssertEqual(made, 1, "the application is made once")
		XCTAssertTrue(controller.server === server, "no second server")
		XCTAssertEqual(statuses.count, 2, "starting and listening, once")
		XCTAssertEqual(notes, ["HeadlessKit: already serving; a later headless entry was ignored"], "two later entries, one line")
		XCTAssertEqual(controller.status, statuses.last, "the note is not a status: the server that runs is not failing")
	}

	/// A different entry that comes second is ignored whole: its application is never made and its
	/// `onStatus` never called, and nothing is published for the host. The console line is all.
	func testALaterEntryIsIgnoredSilentlyButForOneConsoleLine() async throws {
		var notes: [String] = []
		controller.note = { notes.append($0) }
		await controller.start(configuration(counter))
		XCTAssertEqual(notes, [], "the first entry is not noted")
		var lateStatuses: [HeadlessStatus] = []
		var lateMade = 0
		let late = HeadlessController.Configuration(
			appMoves: .oneHop,
			endpointFile: directory.appendingPathComponent("late/endpoint.json"),
			onStatus: { lateStatuses.append($0) },
			application: { lateMade += 1; return CounterApp() }
		)
		await controller.start(late)
		await controller.start(late)
		XCTAssertEqual(lateMade, 0)
		XCTAssertEqual(lateStatuses, [], "no status for the entry that was ignored")
		XCTAssertEqual(notes, [HeadlessController.ignoredEntryNote], "once per process")
		XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("late").path), "nothing published for it")
		guard case .listening = controller.status else { return XCTFail("still serving the first: \(controller.status)") }
	}

	func testAnEndpointThatCannotBePublishedIsAFinalFailure() async throws {
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		let blocker = directory.appendingPathComponent("not-a-directory")
		XCTAssertTrue(FileManager.default.createFile(atPath: blocker.path, contents: Data()))
		let unpublishable = HeadlessController.Configuration(
			appMoves: .oneHop,
			endpointFile: blocker.appendingPathComponent("endpoint.json"),
			onStatus: { [unowned self] in statuses.append($0) },
			application: counter
		)

		await controller.start(unpublishable)

		guard case .failed(let reason) = controller.status else {
			return XCTFail("expected failed, got \(controller.status)")
		}
		XCTAssertTrue(reason.hasPrefix("the server did not start"), reason)
		XCTAssertNil(controller.server)
		XCTAssertFalse(FileManager.default.fileExists(atPath: blocker.appendingPathComponent("status.json").path), "a status that cannot be published is only that")
		await controller.start(configuration(counter))
		XCTAssertEqual(controller.status, .failed(reason), "a failure is final")
		XCTAssertEqual(made, 1)
		XCTAssertEqual(statuses.count, 2, "starting, then the failure: \(statuses)")
	}

	func testAServerThatStopsAfterListeningIsAFailure() async throws {
		await controller.start(configuration(counter))
		let server = try XCTUnwrap(controller.server)
		XCTAssertTrue(FileManager.default.fileExists(atPath: endpointFile.path))

		server.listenerStateChanged(.failed(.posix(.ENETDOWN)), port: nil)

		guard case .failed(let reason) = controller.status else {
			return XCTFail("expected failed, got \(controller.status)")
		}
		XCTAssertTrue(reason.hasPrefix("the server stopped"), reason)
		XCTAssertNil(controller.server)
		XCTAssertFalse(FileManager.default.fileExists(atPath: endpointFile.path), "the endpoint file is removed")
		XCTAssertEqual(statuses.count, 3, "starting, listening, failed: \(statuses)")
	}

	func testALateListeningNeverOverwritesAFailure() {
		let reporting = configuration(counter)

		controller.report(.failed("the server stopped: gone"), to: reporting)
		controller.report(.listening(HeadlessEndpoint(port: 1, token: "t")), to: reporting)

		XCTAssertEqual(controller.status, .failed("the server stopped: gone"))
		XCTAssertEqual(statuses, [.failed("the server stopped: gone")])
	}

	func testARefusalIsFinal() async {
		await controller.start(configuration { throw HeadlessRefusal("not now") })
		await controller.start(configuration(counter))

		XCTAssertEqual(controller.status, .refused("not now"))
		XCTAssertEqual(made, 0)
	}
}
#endif
