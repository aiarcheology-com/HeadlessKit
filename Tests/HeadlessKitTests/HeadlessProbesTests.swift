//
//  HeadlessProbesTests.swift
//  HeadlessKitTests
//

import Foundation
import SwiftUI
import XCTest
import HeadlessKit
@testable import HeadlessKitProbes

/// View probes: a screen served from what mounted views report. The registry is driven directly
/// for the composition rules, and a real window for the modifiers' lifecycle.
@MainActor
final class HeadlessProbesTests: XCTestCase {

	private func box(_ value: JSONValue) -> HeadlessProbeBox {
		let box = HeadlessProbeBox()
		box.read = { value }
		return box
	}

	private func screen(_ application: HeadlessProbeApplication) -> (route: Route, state: JSONValue, actions: [String]) {
		let screen = application.currentScreen()
		return (screen.route, screen.state(), screen.actions().map(\.name))
	}

	// MARK: - Composition

	func testTheLatestRouteOnScreenIsTheCurrentOne() {
		let registry = HeadlessProbeRegistry()
		let application = HeadlessProbeApplication(registry: registry)
		let list = UUID(), sheet = UUID()
		registry.addRoute(list, "list")
		let count = box(3)
		registry.add(count.token, .state(key: "count", box: count), route: list)
		XCTAssertEqual(screen(application).route, "list")
		XCTAssertEqual(screen(application).state, ["count": 3])

		// A sheet: its own route and probes replace the list's.
		registry.addRoute(sheet, "settings")
		let step = box(2)
		registry.add(step.token, .state(key: "step", box: step), route: sheet)
		XCTAssertEqual(screen(application).route, "settings")
		XCTAssertEqual(screen(application).state, ["step": 2])

		registry.refreshRoute(list, "updated-list")
		XCTAssertEqual(screen(application).route, "settings", "refreshing an obscured route cannot bring it forward")

		// Dismissed: the list's probes are back.
		registry.remove(sheet)
		registry.remove(step.token)
		XCTAssertEqual(screen(application).route, "updated-list")
		XCTAssertEqual(screen(application).state, ["count": 3])
	}

	func testAProbeBelongsToItsEnclosingRoute() {
		let registry = HeadlessProbeRegistry()
		let application = HeadlessProbeApplication(registry: registry)
		// A child can appear before its enclosing route registers.
		let search = UUID()
		let query = box("a")
		registry.add(query.token, .state(key: "query", box: query), route: search)
		registry.addRoute(search, "search")
		XCTAssertEqual(screen(application).route, "search")
		XCTAssertEqual(screen(application).state, ["query": "a"])
	}

	func testProbesUnderNoRouteJoinEveryScreen() {
		let registry = HeadlessProbeRegistry()
		let application = HeadlessProbeApplication(registry: registry)
		let signedIn = box(true)
		registry.add(signedIn.token, .state(key: "signedIn", box: signedIn), route: nil)
		XCTAssertEqual(screen(application).route, HeadlessProbeApplication.defaultRoute)
		XCTAssertEqual(screen(application).state, ["signedIn": true])
		registry.addRoute(UUID(), "home")
		XCTAssertEqual(screen(application).route, "home")
		XCTAssertEqual(screen(application).state, ["signedIn": true])
	}

	func testWritableStateAndActionsBecomeTypedActions() async throws {
		let registry = HeadlessProbeRegistry()
		var text = "a"
		var submitted = 0
		let search = UUID()
		registry.addRoute(search, "search")
		let query = HeadlessProbeBox()
		query.read = { .string(text) }
		query.write = { text = try $0.string("value") }
		query.kind = .string
		registry.add(query.token, .state(key: "query", box: query), route: search)
		let submit = HeadlessProbeBox()
		submit.perform = { submitted += 1 }
		registry.add(submit.token, .action(name: "submit", summary: "Run the search.", leadsTo: [], box: submit), route: search)
		let open = HeadlessProbeBox()
		open.perform = {}
		registry.add(open.token, .action(name: "open", summary: "Open the first result.", leadsTo: ["detail"], box: open), route: search)

		let driver = InProcessDriver(session: HeadlessSession(application: HeadlessProbeApplication(registry: registry), pollInterval: .milliseconds(5)))
		let state = try await driver.send(.state)
		XCTAssertEqual(state.route, "search")
		XCTAssertEqual(state.actions.map(\.name), ["set-query", "submit", "open"])
		XCTAssertEqual(state.actions.first?.parameters.map(\.kind), [.string])
		XCTAssertEqual(state.actions.last?.outcomes, [.route("detail")])

		let set = try await driver.send(.perform(action: "set-query", arguments: ["value": "hello"]))
		XCTAssertTrue(set.ok, "\(String(describing: set.error))")
		XCTAssertEqual(text, "hello")
		XCTAssertEqual(set.state.value(at: "/query"), "hello")

		let ran = try await driver.send(.perform(action: "submit", arguments: [:]))
		XCTAssertTrue(ran.ok, "\(String(describing: ran.error))")
		XCTAssertEqual(submitted, 1)
	}

	func testAnActionWhoseViewHasGoneFails() async throws {
		let registry = HeadlessProbeRegistry()
		let list = UUID()
		registry.addRoute(list, "list")
		let delete = HeadlessProbeBox()
		delete.perform = {}
		registry.add(delete.token, .action(name: "delete", summary: "Delete.", leadsTo: [], box: delete), route: list)
		let screen = HeadlessProbeApplication(registry: registry).currentScreen()
		registry.remove(delete.token)
		let handler = try XCTUnwrap(screen.actions().first { $0.name == "delete" }).handler
		do {
			_ = try await handler(Arguments())
			XCTFail("ran an action that is no longer on screen")
		} catch let error as HeadlessError {
			XCTAssertEqual(error.code, .invalidArgument)
		}
	}

	func testSameNamedRoutesKeepSeparateValuesAndActions() async throws {
		let registry = HeadlessProbeRegistry()
		let app = HeadlessProbeApplication(registry: registry)
		let first = UUID(), second = UUID()
		let note = box("first")
		let edit = HeadlessProbeBox()
		edit.perform = { XCTFail("ran an obscured action") }
		registry.addRoute(first, "detail")
		registry.add(note.token, .state(key: "note", box: note), route: first)
		registry.add(edit.token, .action(name: "edit", summary: "Edit.", leadsTo: [], box: edit), route: first)
		let stale = try XCTUnwrap(app.currentScreen().actions().first)
		registry.addRoute(second, "detail")
		XCTAssertEqual(screen(app).state, [:])
		XCTAssertTrue(screen(app).actions.isEmpty)
		do {
			_ = try await stale.handler(Arguments())
			XCTFail("accepted a stale action")
		} catch let error as HeadlessError {
			XCTAssertEqual(error.code, .invalidArgument)
		}
		registry.remove(second)
		XCTAssertEqual(screen(app).state, ["note": "first"])
		XCTAssertEqual(screen(app).actions, ["edit"])
	}

	// MARK: - With an adapter

	final class Adapter: HeadlessApplication {
		var route: Route = "list"
		var snapshot: JSONValue = ["count": 1, "source": "adapter"]
		func currentScreen() -> any HeadlessScreen { Screen(route: route, snapshot: snapshot) }

		struct Screen: HeadlessScreen {
			let route: Route
			let snapshot: JSONValue
			func state() -> JSONValue { snapshot }
			func actions() -> [HeadlessAction] {
				[
					HeadlessAction("refresh", summary: "Reload.") { _ in nil },
					HeadlessAction("submit", summary: "The adapter's submit.") { _ in nil }
				]
			}
		}
	}

	func testTheAdapterIsServedWhenNoProbeIsOnScreen() {
		let application = HeadlessProbeApplication(registry: HeadlessProbeRegistry(), fallback: Adapter())
		XCTAssertEqual(screen(application).route, "list")
		XCTAssertEqual(screen(application).actions, ["refresh", "submit"])
	}

	func testRouteAndActionProbesKeepNonObjectAdapterState() {
		let registry = HeadlessProbeRegistry()
		let adapter = Adapter()
		adapter.snapshot = .array([1, 2])
		let app = HeadlessProbeApplication(registry: registry, fallback: adapter)
		let route = UUID()
		registry.addRoute(route, "list")
		XCTAssertEqual(app.currentScreen().state(), adapter.snapshot)
		let action = HeadlessProbeBox()
		action.perform = {}
		registry.add(action.token, .action(name: "save", summary: "Save.", leadsTo: [], box: action), route: route)
		XCTAssertEqual(app.currentScreen().state(), adapter.snapshot)
		let note = box("note")
		registry.add(note.token, .state(key: "text", box: note), route: route)
		XCTAssertEqual(app.currentScreen().state(), ["text": "note"])
	}

	func testProbesMergeIntoTheAdaptersScreenOnTheSameRoute() {
		let registry = HeadlessProbeRegistry()
		let adapter = Adapter()
		let application = HeadlessProbeApplication(registry: registry, fallback: adapter)
		let list = UUID()
		registry.addRoute(list, "list")
		let source = box("probe")
		registry.add(source.token, .state(key: "source", box: source), route: list)
		let submit = HeadlessProbeBox()
		submit.perform = {}
		registry.add(submit.token, .action(name: "submit", summary: "The view's submit.", leadsTo: [], box: submit), route: list)

		XCTAssertEqual(screen(application).state, ["count": 1, "source": "probe"], "a probe wins on a key")
		XCTAssertEqual(screen(application).actions, ["refresh", "submit"], "one action per name, the probe's")

		// The adapter elsewhere: the probes' route alone.
		adapter.route = "settings"
		XCTAssertEqual(screen(application).route, "list")
		XCTAssertEqual(screen(application).state, ["source": "probe"])
		XCTAssertEqual(screen(application).actions, ["submit"])
		XCTAssertEqual(application.metadata["probes"], true)
	}

	// MARK: - Mounted

	#if canImport(AppKit)
	struct ChangingView: View {
		@State var text = "a"
		@State var alternate = false
		@State var locked = false

		var body: some View {
			Button("Edit") { text = "edited" }
				.headlessState(alternate ? "new" : "old", $text)
				.headlessState(alternate ? "size" : "length", text.count)
				.headlessAction(alternate ? "save" : "edit", summary: alternate ? "Save" : "Edit", leadsTo: alternate ? ["next"] : []) {
					text = "edited"
				}
				.disabled(locked)
				.headlessAction("switch", summary: "Switch fields") { alternate.toggle() }
				.headlessAction("lock", summary: "Toggle lock") { locked.toggle() }
				.headlessRoute(alternate ? "second" : "first")
		}
	}

	func testMountedMetadataAndEnabledStateFollowTheView() async throws {
		let registry = HeadlessProbeRegistry()
		let app = HeadlessProbeApplication(registry: registry)
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		defer { window.close() }
		window.contentView = NSHostingView(rootView: ChangingView().environment(\.headlessRegistry, registry))
		window.orderFront(nil)
		func action(_ name: String) throws -> HeadlessAction {
			try XCTUnwrap(app.currentScreen().actions().first { $0.name == name })
		}
		func reject(_ stale: HeadlessAction) async throws {
			do {
				_ = try await stale.handler(Arguments(["value": "unexpected"]))
				XCTFail("accepted stale or disabled action \(stale.name)")
			} catch let error as HeadlessError {
				XCTAssertEqual(error.code, .invalidArgument)
			}
		}
		let mounted = try await HeadlessWait.until(timeout: .seconds(5)) { registry.currentRoute == "first" }
		XCTAssertTrue(mounted)
		let oldSetter = try action("set-old")
		let edit = try action("edit")
		_ = try await action("switch").handler(Arguments())
		let changed = try await HeadlessWait.until(timeout: .seconds(5)) { registry.currentRoute == "second" }
		XCTAssertTrue(changed)
		XCTAssertEqual(screen(app).state, ["new": "a", "size": 1])
		try await reject(oldSetter)
		try await reject(edit)
		let driver = InProcessDriver(session: HeadlessSession(application: app))
		let response = try await driver.send(.state)
		let spec = try XCTUnwrap(response.actions.first { $0.name == "save" })
		XCTAssertEqual(spec.summary, "Save")
		XCTAssertEqual(spec.outcomes, [.route("next")])
		let save = try action("save")
		let setter = try action("set-new")
		_ = try await action("lock").handler(Arguments())
		let disabled = try await HeadlessWait.until(timeout: .seconds(5)) { !self.screen(app).actions.contains("save") }
		XCTAssertTrue(disabled)
		XCTAssertFalse(screen(app).actions.contains("set-new"))
		try await reject(save)
		try await reject(setter)
		XCTAssertEqual(screen(app).state, ["new": "a", "size": 1])
		_ = try await action("lock").handler(Arguments())
		let enabled = try await HeadlessWait.until(timeout: .seconds(5)) { self.screen(app).actions.contains("save") }
		XCTAssertTrue(enabled)
		XCTAssertTrue(screen(app).actions.contains("set-new"))
	}

	struct SearchView: View {
		@State var query = "a"

		var body: some View {
			Text(verbatim: query)
				.headlessState("query", $query)
				.headlessState("length", query.count)
				.headlessAction("clear", summary: "Clear the query.") { query = "" }
				.headlessRoute("probe-search")
		}
	}

	/// The modifiers on a real view: they report on appear, a write reaches the view's @State, a
	/// value follows the view's next body, and the view's probes leave with it.
	func testMountedViewsReportTheirStateAndActions() async throws {
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		let registry = HeadlessProbeRegistry()
		window.contentView = NSHostingView(rootView: SearchView().environment(\.headlessRegistry, registry))
		window.orderFront(nil)

		let mounted = try await HeadlessWait.until(timeout: .seconds(10)) { registry.currentRoute == "probe-search" }
		XCTAssertTrue(mounted, "the route never appeared")
		let driver = InProcessDriver(session: HeadlessSession(application: HeadlessProbeApplication(registry: registry), pollInterval: .milliseconds(5)))

		let first = try await driver.send(.state)
		XCTAssertEqual(first.route, "probe-search")
		XCTAssertEqual(first.state, ["query": "a", "length": 1])
		XCTAssertEqual(Set(first.actions.map(\.name)), ["set-query", "clear"])

		let set = try await driver.send(.perform(action: "set-query", arguments: ["value": "hello"]))
		XCTAssertTrue(set.ok, "\(String(describing: set.error))")
		let followed = try await HeadlessWait.until(timeout: .seconds(10)) {
			HeadlessProbeApplication(registry: registry).currentScreen().state() == ["query": "hello", "length": 5]
		}
		XCTAssertTrue(followed, "the length probe did not follow the view's next body")

		let cleared = try await driver.send(.perform(action: "clear", arguments: [:]))
		XCTAssertTrue(cleared.ok, "\(String(describing: cleared.error))")
		let empty = try await HeadlessWait.until(timeout: .seconds(10)) {
			HeadlessProbeApplication(registry: registry).currentScreen().state() == ["query": "", "length": 0]
		}
		XCTAssertTrue(empty)

		window.contentView = nil
		window.close()
		let gone = try await HeadlessWait.until(timeout: .seconds(10)) { registry.currentRoute == nil }
		XCTAssertTrue(gone, "the probes stayed after the view left")
	}
	#endif
}
