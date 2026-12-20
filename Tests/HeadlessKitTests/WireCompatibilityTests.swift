//
//  WireCompatibilityTests.swift
//  HeadlessKitTests
//

import Foundation
import XCTest
@testable import HeadlessKit
import HeadlessScenario
@testable import HeadlessSimulatorLauncher

/// Protocol version 1 across the move model, both directions (docs/moves.md, "Compatibility").
///
/// **old → new**: payloads a v1.0.0-rc.2 build really sent (`Fixtures/rc2`, from its CounterApp
/// driven through its `HeadlessSession`) decode with this build's types and mean what rc.2 meant.
/// **new → old**: what this build sends decodes with ``RC2Response`` and ``RC2NavigationMap``,
/// frozen copies of rc.2's decoders, and an rc.2 peer reads what it always read.
@MainActor
final class WireCompatibilityTests: XCTestCase {

	// MARK: - Helpers

	private static let fixtures = URL(fileURLWithPath: #filePath)
		.deletingLastPathComponent()
		.appendingPathComponent("Fixtures/rc2")

	private func fixture(_ name: String) throws -> Data {
		try Data(contentsOf: Self.fixtures.appendingPathComponent(name))
	}

	private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
		try HeadlessCoding.makeDecoder().decode(type, from: data)
	}

	private func encode<T: Encodable>(_ value: T) throws -> Data {
		try HeadlessCoding.makeEncoder().encode(value)
	}

	/// Pretty-printed with sorted keys: how rc.2 and this build write a map file.
	private func encodePretty<T: Encodable>(_ value: T) throws -> Data {
		let encoder = HeadlessCoding.makeEncoder()
		encoder.outputFormatting.insert(.prettyPrinted)
		return try encoder.encode(value)
	}

	private func spec(_ name: String, in response: Response, file: StaticString = #filePath, line: UInt = #line) throws -> ActionSpec {
		try XCTUnwrap(response.actions.first { $0.name == name }, "no action '\(name)'", file: file, line: line)
	}

	/// An edge as both builds see it, without either build's type.
	private struct Edge: Hashable, CustomStringConvertible {
		let action: String?
		let to: String
		let condition: String
		var description: String { "\(action ?? "<app>") -> \(to) [\(condition)]" }
	}

	private func edges(_ transitions: [TransitionDeclaration]) -> [Edge] {
		transitions.map { Edge(action: $0.action, to: $0.to.rawValue, condition: $0.condition) }
	}

	private func edges(_ transitions: [RC2TransitionDeclaration]) -> [Edge] {
		transitions.map { Edge(action: $0.action, to: $0.to.rawValue, condition: $0.condition) }
	}

	// MARK: - old → new: real rc.2 payloads

	func testAnRC2StateResponseReadsNavigatesToAsASingletonAndItsAbsenceAsUnknown() throws {
		let response = try decode(Response.self, try fixture("response-state-home.json"))
		XCTAssertEqual(response.route, "home")
		XCTAssertEqual(response.actions.map(\.name), [
			"open-drawer", "increment", "increment-later", "increment-slowly", "broken-transition", "reject", "crash", "rename"
		])
		XCTAssertEqual(try spec("open-drawer", in: response).outcomes, [.route("drawer")])
		XCTAssertEqual(try spec("broken-transition", in: response).outcomes, [.route("about")])
		XCTAssertEqual(try spec("open-drawer", in: response).navigatesTo, "drawer")
		// No `navigatesTo` is unknown, never invented as `.stays`.
		for name in ["increment", "increment-later", "increment-slowly", "reject", "crash", "rename"] {
			XCTAssertNil(try spec(name, in: response).outcomes, name)
			XCTAssertNil(try spec(name, in: response).navigatesTo, name)
		}
		for action in response.actions {
			XCTAssertNil(action.problem, action.name)
			for parameter in action.parameters {
				XCTAssertNil(parameter.allowed, "\(action.name).\(parameter.name)")
				XCTAssertNil(parameter.minimum, "\(action.name).\(parameter.name)")
				XCTAssertNil(parameter.maximum, "\(action.name).\(parameter.name)")
			}
		}
		let rename = try spec("rename", in: response)
		XCTAssertEqual(rename.parameters.map(\.name), ["name", "loud", "weight"])
		XCTAssertEqual(rename.parameters.map(\.kind), [.string, .boolean, .number])
		XCTAssertEqual(rename.parameters.map(\.isRequired), [true, false, false])
		XCTAssertEqual(try spec("increment", in: response).parameters, [ParameterSpec("by", .integer, required: false)])
	}

	func testRC2PerformAndRefusalResponsesDecode() throws {
		let performed = try decode(Response.self, try fixture("response-perform-open-drawer.json"))
		XCTAssertTrue(performed.ok)
		XCTAssertEqual(performed.route, "drawer")
		XCTAssertEqual(performed.execution, HeadlessExecution(action: "open-drawer", origin: "home", milliseconds: 0))
		XCTAssertEqual(performed.actions.map(\.outcomes), [[.route("home")], [.route("settings")], [.route("settings")], [.route("profile")]])

		let refused = try decode(Response.self, try fixture("response-unreachable.json"))
		XCTAssertFalse(refused.ok)
		XCTAssertEqual(refused.error?.code, .unreachable)
		XCTAssertNil(refused.execution)
	}

	func testAnRC2HelloAndScenarioReportDecode() throws {
		let hello = try decode(ServerHello.self, try fixture("server-hello.json"))
		XCTAssertEqual(hello.protocolVersion, 1)
		XCTAssertEqual(hello.metadata, ["app": "counter"])
		XCTAssertEqual(hello.routes, ["home", "drawer", "settings", "profile", "about"])

		let reports = try decode([ScenarioReport].self, try fixture("scenario-report.json"))
		XCTAssertEqual(reports.count, 1)
		let report = try XCTUnwrap(reports.first)
		XCTAssertEqual(report.scenario, "s")
		XCTAssertTrue(report.completedAllSteps)
		XCTAssertTrue(report.passed)
		XCTAssertEqual(report.steps.map(\.command), ["perform"])
		XCTAssertEqual(report.steps.first?.route, "drawer")
		XCTAssertEqual(report.steps.first?.execution, HeadlessExecution(action: "open-drawer", origin: "home", milliseconds: 0))
	}

	/// The rc.2 map file decodes as a map without a catalog whose action edges are kept verbatim,
	/// and writes back byte for byte.
	func testAnRC2MapFileKeepsItsActionEdgesAndRoundTripsByteEqual() throws {
		let file = try fixture("map-declaration.json")
		let map = try decode(NavigationMap.self, file)
		XCTAssertFalse(map.hasCatalog)
		XCTAssertEqual(map.problems, [])
		XCTAssertEqual(map.routeNames, ["home", "drawer", "settings", "profile", "about"])
		for declaration in map.routes {
			XCTAssertNil(declaration.actions, "\(declaration.route)")
			XCTAssertEqual(declaration.appMoves, [], "\(declaration.route): rc.2's file has no action-less edges")
		}
		let rc2 = try decode(RC2NavigationMap.self, file)
		for (new, old) in zip(map.routes, rc2.routes) {
			XCTAssertEqual(edges(new.legacyEdges), edges(old.transitions), "\(new.route)")
			XCTAssertEqual(edges(new.transitions), edges(old.transitions), "\(new.route)")
		}
		XCTAssertEqual(map.targets(of: "settings-from-header", from: "drawer"), ["settings"])
		XCTAssertTrue(map.declares(action: "profile", from: "drawer", to: "profile"))
		XCTAssertEqual(String(decoding: try encodePretty(map), as: UTF8.self), String(decoding: file, as: UTF8.self))
	}

	/// A host reads an rc.2 map file for its route checks, but a session cannot check a landing
	/// against action edges that no outcome set holds: an app that serves one refuses `perform` and
	/// `goto` until its edges are declared as outcomes, before any handler runs.
	func testASessionRefusesAMapWithRC2ActionEdges() async throws {
		let map = try decode(NavigationMap.self, try fixture("map-declaration.json"))
		XCTAssertEqual(map.problems, [], "still a valid map for a host")
		XCTAssertEqual(HeadlessRouteLint(map: map).mapProblems, [])
		let app = MoveApp(route: "home", map: map)
		app.landing = "drawer"
		app.screens["home"] = [
			HeadlessAction("open-drawer", summary: "Open the drawer.", outcomes: [.route("drawer")], handler: app.handler("open-drawer"))
		]
		let expected = "the navigation map is invalid: route 'home' carries action edges from an rc.2 map file; declare them as outcomes; 1 more"
		let performed = await app.send(.perform(action: "open-drawer", arguments: [:]))
		XCTAssertEqual(performed.error?.code, .invalidDeclaration)
		XCTAssertEqual(performed.error?.message, expected)
		let went = await app.send(.goto("drawer"))
		XCTAssertEqual(went.error?.code, .invalidDeclaration)
		XCTAssertEqual(went.error?.message, expected)
		XCTAssertEqual(app.ran, [], "refused before any handler")
		XCTAssertEqual(app.route, "home")
		let described = await app.send(.map)
		XCTAssertEqual(described.result?.objectValue?["problems"], [
			"route 'home' carries action edges from an rc.2 map file; declare them as outcomes",
			"route 'drawer' carries action edges from an rc.2 map file; declare them as outcomes"
		])
	}

	#if os(macOS)
	/// `exec --format declaration map` against an rc.2 app writes the map file rc.2 wrote.
	func testAnRC2MapResultWritesTheRC2MapFile() throws {
		let response = try decode(Response.self, try fixture("response-map-drawer.json"))
		let result = try XCTUnwrap(response.result)
		XCTAssertEqual(result.objectValue?["undeclared"], .array([]))
		XCTAssertNil(result.objectValue?["problems"], "rc.2 sends no problems")
		let declaration = try HeadlessExecFormat.declaration(of: result)
		XCTAssertEqual(declaration, String(decoding: try fixture("map-declaration.json"), as: UTF8.self))
		let map = try decode(NavigationMap.self, Data(declaration.utf8))
		XCTAssertFalse(map.hasCatalog)
		XCTAssertEqual(map.problems, [])
		XCTAssertEqual(edges(try XCTUnwrap(map.declaration(for: "drawer")).legacyEdges).map(\.description), [
			"close -> home [Always.]",
			"settings-from-header -> settings [Always.]",
			"settings-from-footer -> settings [Always.]",
			"profile -> profile [Given a profile id.]"
		])
	}
	#endif

	/// An rc.2 map's action-less edges are this build's app moves; its edges stay legacy edges, in
	/// the file's order. Written by rc.2's own encoder, since the CounterApp's map has no action-less
	/// edge; the app move comes first, so a reordering write-back would show.
	func testAnRC2MapsActionLessEdgesAreAppMoves() throws {
		let rc2 = RC2NavigationMap(routes: [
			RC2RouteDeclaration(route: "launching", summary: "Starting.", transitions: [
				RC2TransitionDeclaration(action: nil, to: "home", condition: "Once ready."),
				RC2TransitionDeclaration(action: "skip", to: "home", condition: "Always.")
			]),
			RC2RouteDeclaration(route: "home", summary: "Home.", transitions: [
				RC2TransitionDeclaration(action: nil, to: "prompt", condition: "When consent is needed.")
			]),
			RC2RouteDeclaration(route: "prompt", summary: "Consent.", transitions: [])
		])
		let file = try encodePretty(rc2)
		let map = try decode(NavigationMap.self, file)
		XCTAssertFalse(map.hasCatalog)
		XCTAssertEqual(map.problems, [])
		let launching = try XCTUnwrap(map.declaration(for: "launching"))
		XCTAssertEqual(launching.appMoves, [.route("home", when: "Once ready.")])
		XCTAssertEqual(launching.transitions, [
			TransitionDeclaration(action: nil, to: "home", condition: "Once ready."),
			TransitionDeclaration(action: "skip", to: "home", condition: "Always.")
		])
		XCTAssertEqual(map.declaration(for: "home")?.appMoves, [.route("prompt", when: "When consent is needed.")])
		XCTAssertEqual(map.appMoves(from: ["launching", "home"]), ["home", "prompt"])
		// Written back unchanged, edge order included.
		XCTAssertEqual(String(decoding: try encodePretty(map), as: UTF8.self), String(decoding: file, as: UTF8.self))
	}

	/// The new decoder reads a response whose `outcomes` or constraints it cannot read: the action
	/// is still offered, its outcomes unknown (or rc.2's `navigatesTo`), its parameter unconstrained.
	func testMalformedOutcomesAndConstraintsAreDroppedNotFatal() throws {
		let json = #"""
		{"id":"1","ok":true,"route":"home","state":{},"context":{},"actions":[
		 {"name":"a","summary":"","parameters":[{"name":"p","type":"string","required":true,"summary":"","allowed":"happy","minimum":"one","maximum":[5]}],"outcomes":5,"navigatesTo":"drawer"},
		 {"name":"b","summary":"","parameters":[],"outcomes":[{"to":"x","stays":true}]},
		 {"name":"c","summary":"","parameters":[],"outcomes":{"to":"x"},"problem":7}
		]}
		"""#
		let response = try decode(Response.self, Data(json.utf8))
		let a = try spec("a", in: response)
		XCTAssertEqual(a.outcomes, [.route("drawer")], "an unreadable outcome set falls back to navigatesTo")
		XCTAssertEqual(a.parameters, [ParameterSpec("p", .string)])
		XCTAssertNil(try spec("b", in: response).outcomes, "an outcome that both moves and stays makes the set unreadable")
		XCTAssertNil(try spec("c", in: response).outcomes)
		XCTAssertNil(try spec("c", in: response).problem)
	}

	// MARK: - new → old: this build's payloads through rc.2's decoders

	/// A catalog app: every kind of outcome set, a constrained parameter, app moves and routes
	/// that offer nothing.
	static let catalogMap = NavigationMap(routes: [
		RouteDeclaration(route: "home", summary: "Home.", actions: [
			ActionSpec("open", summary: "Open the drawer.", outcomes: [.route("drawer")]),
			ActionSpec("choose", summary: "Pick a side.", outcomes: [.route("left", when: "When left is picked."), .route("right")]),
			ActionSpec("refresh", summary: "Reload.", outcomes: [.stays]),
			ActionSpec("rate", summary: "Rate it.", parameters: [
				ParameterSpec("stars", .integer, minimum: 1, maximum: 5),
				ParameterSpec("mood", .string, required: false, allowed: ["happy", "sad"])
			], outcomes: [.stays, .route("left", when: "On a first rating.")])
		], appMoves: [.route("prompt", when: "When consent is needed.")]),
		RouteDeclaration(route: "drawer", summary: "The drawer.", actions: [
			ActionSpec("close", summary: "Close the drawer.", outcomes: [.route("home")])
		]),
		RouteDeclaration(route: "left", summary: "Left.", actions: []),
		RouteDeclaration(route: "right", summary: "Right.", actions: []),
		RouteDeclaration(route: "prompt", summary: "Consent.", actions: [], appMoves: [.route("home", when: "Once answered.")])
	])

	/// The catalog app on `home`, offering every entry by reference plus `ghost`, which has none.
	private func catalogApp() -> MoveApp {
		let app = MoveApp(route: "home", map: Self.catalogMap)
		app.screens["home"] = ["open", "choose", "refresh", "rate", "ghost"].map { HeadlessAction($0, handler: app.handler($0)) }
		return app
	}

	/// A map without a catalog, on `home`, offering an inline action to a route it does not declare.
	private func undeclaredApp() -> MoveApp {
		let app = MoveApp(route: "home", map: NavigationMap(routes: [
			RouteDeclaration(route: "home", summary: "Home.", appMoves: [.route("drawer", when: "Sometimes.")]),
			RouteDeclaration(route: "drawer", summary: "The drawer.")
		]))
		app.screens["home"] = [
			HeadlessAction("open", summary: "Open the drawer.", outcomes: [.route("drawer")], handler: app.handler("open")),
			HeadlessAction("wander", summary: "Goes off the map.", outcomes: [.route("nowhere")], handler: app.handler("wander"))
		]
		return app
	}

	func testAnRC2PeerReadsTheActionsOfANewResponse() async throws {
		let response = await catalogApp().send(.state)
		XCTAssertTrue(response.ok, String(describing: response.error))
		let data = try encode(response)

		let old = try decode(RC2Response.self, data)
		XCTAssertEqual(old.route, "home")
		XCTAssertEqual(old.actions.map(\.name), ["open", "choose", "refresh", "rate", "ghost"])
		let byName = Dictionary(uniqueKeysWithValues: old.actions.map { ($0.name, $0) })
		XCTAssertEqual(byName["open"]?.navigatesTo, "drawer", "an honest singleton keeps its destination")
		XCTAssertEqual(byName["open"]?.summary, "Open the drawer.")
		XCTAssertNil(byName["choose"]?.navigatesTo, "several outcomes: no single destination")
		XCTAssertNil(byName["refresh"]?.navigatesTo)
		XCTAssertNil(byName["rate"]?.navigatesTo)
		XCTAssertEqual(byName["rate"]?.parameters, [
			RC2ParameterSpec("stars", .integer),
			RC2ParameterSpec("mood", .string, required: false)
		])
		XCTAssertEqual(byName["ghost"], RC2ActionSpec(name: "ghost", summary: ""), "a missing reference carries every rc.2-required field")

		// On the wire: `navigatesTo` is absent, not null, for everything but the singleton.
		let document = try decode(JSONValue.self, data)
		let actions = try XCTUnwrap(document.objectValue?["actions"]?.arrayValue)
		for action in actions {
			let members = try XCTUnwrap(action.objectValue)
			let name = try XCTUnwrap(members["name"]?.stringValue)
			XCTAssertEqual(members["navigatesTo"] != nil, name == "open", name)
			for key in ["name", "summary", "parameters"] {
				XCTAssertNotNil(members[key], "\(name).\(key)")
			}
			for parameter in members["parameters"]?.arrayValue ?? [] {
				for key in ["name", "type", "required", "summary"] {
					XCTAssertNotNil(parameter.objectValue?[key], "\(name) parameter \(key)")
				}
			}
		}
		let ghost = try XCTUnwrap(actions.first { $0.objectValue?["name"] == "ghost" }?.objectValue)
		XCTAssertEqual(ghost["outcomes"], .array([]))
		XCTAssertNotNil(ghost["problem"]?.stringValue)
	}

	func testAnRC2PeerReadsTheProjectionOfANewMapFileAndMapResult() async throws {
		// The map file.
		let file = try encodePretty(Self.catalogMap)
		let fromFile = try decode(RC2NavigationMap.self, file)
		XCTAssertEqual(fromFile.routeNames, Self.catalogMap.routeNames)
		for (new, old) in zip(Self.catalogMap.routes, fromFile.routes) {
			XCTAssertEqual(edges(old.transitions), edges(new.transitions), "\(new.route)")
		}
		XCTAssertEqual(edges(try XCTUnwrap(fromFile.routes.first).transitions).map(\.description), [
			"open -> drawer []",
			"choose -> left [When left is picked.]",
			"choose -> right []",
			"rate -> left [On a first rating.]",
			"<app> -> prompt [When consent is needed.]"
		])
		XCTAssertEqual(fromFile.routes.map(\.transitions.count), [5, 1, 0, 0, 1], "an empty catalog route still sends transitions: []")

		// The `map` result, read as rc.2's `--format declaration` reads it.
		let response = await catalogApp().send(.map)
		XCTAssertTrue(response.ok, String(describing: response.error))
		let old = try decode(RC2Response.self, try encode(response))
		let routes = try XCTUnwrap(old.result?.objectValue?["routes"])
		let fromResult = try decode(RC2NavigationMap.self, try encode(JSONValue.object(["routes": routes])))
		XCTAssertEqual(fromResult, fromFile)
	}

	/// A map file's catalog entries leave `navigatesTo` out: their outcomes say it, and a peer that
	/// reads only `navigatesTo` ignores `actions`. A response's single-outcome action keeps it. The
	/// strict decoder reads an entry with or without it, and ignores it when present.
	func testAMapFilesCatalogEntriesOmitNavigatesToWhileAResponseKeepsIt() async throws {
		let file = try decode(JSONValue.self, try encodePretty(Self.catalogMap))
		let routes = try XCTUnwrap(file.objectValue?["routes"]?.arrayValue)
		let entries = routes.flatMap { $0.objectValue?["actions"]?.arrayValue ?? [] }
		XCTAssertEqual(entries.compactMap { $0.objectValue?["name"]?.stringValue }.first, "open")
		for entry in entries {
			XCTAssertNil(entry.objectValue?["navigatesTo"], "\(entry)")
		}

		let response = try decode(JSONValue.self, try encode(await catalogApp().send(.state)))
		let open = response.objectValue?["actions"]?.arrayValue?.first { $0.objectValue?["name"] == "open" }
		XCTAssertEqual(open?.objectValue?["navigatesTo"], "drawer", "a response's single outcome keeps its rc.2 projection")

		// An entry that carries one (a map file written before this build) reads the same.
		let withNavigatesTo = JSONValue.object(["routes": .array(routes.map { route in
			guard var members = route.objectValue, let actions = members["actions"]?.arrayValue else { return route }
			members["actions"] = .array(actions.map { entry in
				guard var fields = entry.objectValue, fields["name"] == "open" else { return entry }
				fields["navigatesTo"] = "nowhere"
				return .object(fields)
			})
			return .object(members)
		})])
		XCTAssertEqual(try decode(NavigationMap.self, try encode(withNavigatesTo)), Self.catalogMap)
		XCTAssertEqual(try decode(NavigationMap.self, try encode(file)), Self.catalogMap)
	}

	func testAnRC2PeerReadsUndeclaredEntriesOfANewMapResult() async throws {
		let response = await undeclaredApp().send(.map)
		XCTAssertTrue(response.ok, String(describing: response.error))
		let old = try decode(RC2Response.self, try encode(response))
		let result = try XCTUnwrap(old.result?.objectValue)
		XCTAssertEqual(result["undeclared"], .array([["action": "wander", "to": "nowhere"]]))
		XCTAssertEqual(result["current"], "home")
		let routes = try XCTUnwrap(result["routes"])
		let map = try decode(RC2NavigationMap.self, try encode(JSONValue.object(["routes": routes])))
		XCTAssertEqual(map.routes.map { edges($0.transitions).map(\.description) }, [["<app> -> drawer [Sometimes.]"], []],
			"no catalog: the map holds app moves only")
		XCTAssertEqual(old.actions.first { $0.name == "open" }?.navigatesTo, "drawer")
		XCTAssertEqual(old.actions.first { $0.name == "wander" }?.navigatesTo, "nowhere")
	}

	// MARK: - Step reports

	/// rc.2's report reads with neither new field, and this build writes that report byte for byte:
	/// the new fields are absent when nil.
	func testAnRC2ScenarioReportReadsWithoutActionOrErrorCodeAndIsWrittenTheSame() throws {
		let file = try fixture("scenario-report.json")
		let step = try XCTUnwrap(try decode([ScenarioReport].self, file).first?.steps.first)
		XCTAssertNil(step.action)
		XCTAssertNil(step.errorCode)
		let rebuilt = [ScenarioReport(
			scenario: "s",
			setupFailure: nil,
			steps: [StepReport(
				phase: "steps", index: 0, name: nil, installation: nil, command: "perform", route: "drawer", failures: [],
				execution: HeadlessExecution(action: "open-drawer", origin: "home", milliseconds: 0)
			)],
			teardown: [],
			completedAllSteps: true,
			durationSeconds: 1
		)]
		XCTAssertEqual(String(decoding: try encodePretty(rebuilt), as: UTF8.self), String(decoding: file, as: UTF8.self))
	}

	func testAnRC2PeerReadsAReportWithActionAndErrorCode() throws {
		let report = ScenarioReport(
			scenario: "s",
			setupFailure: nil,
			steps: [StepReport(
				phase: "steps", index: 0, name: "count", installation: "a", command: "perform", route: "home",
				failures: ["expected error 'unknownAction', got 'invalidArgument'"], action: "count", errorCode: "invalidArgument"
			)],
			teardown: [StepReport(
				phase: "teardown", index: 0, name: nil, installation: "a", command: "perform", route: "home", failures: [],
				skipped: true, action: "close"
			)],
			completedAllSteps: true,
			durationSeconds: 0.5
		)
		let data = try encode([report])
		let written = try XCTUnwrap(try decode(JSONValue.self, data).arrayValue?.first?.objectValue)
		let step = try XCTUnwrap(written["steps"]?.arrayValue?.first?.objectValue)
		XCTAssertEqual(step["action"], "count")
		XCTAssertEqual(step["errorCode"], "invalidArgument")
		XCTAssertNil(written["teardown"]?.arrayValue?.first?.objectValue?["errorCode"], "absent when nil")
		XCTAssertEqual(try decode([ScenarioReport].self, data), [report])

		let old = try XCTUnwrap(try decode([RC2ScenarioReport].self, data).first)
		XCTAssertEqual(old.steps.map(\.command), ["perform"])
		XCTAssertEqual(old.steps.first?.route, "home")
		XCTAssertEqual(old.steps.first?.failures, report.steps.first?.failures)
		XCTAssertEqual(old.teardown.first?.skipped, true)
	}

	// MARK: - exec formats

	#if os(macOS)
	/// `exec --format dot map` against an rc.2 app draws its edges, live marks included.
	func testAnRC2MapResultRendersAsDot() throws {
		let result = try XCTUnwrap(try decode(Response.self, try fixture("response-map-drawer.json")).result)
		let edges = try HeadlessMapDot.render(result).components(separatedBy: "\n").filter { $0.contains(" -> ") }
		XCTAssertEqual(edges.count, 6, "\(edges)")
		XCTAssertTrue(edges[0].hasPrefix(#"\#t"home" -> "drawer" [label="open-drawer", "#), edges[0])
		XCTAssertTrue(edges[2].hasPrefix(#"\#t"drawer" -> "home" [label="close (open)", color="forestgreen""#), edges[2])
		XCTAssertTrue(edges[5].hasPrefix(#"\#t"drawer" -> "profile" [label="profile (open)""#), edges[5])
	}

	/// A catalog app's `map` result writes its catalog back as the map file it came from, and draws
	/// its projected transitions: catalog moves (an outcome among several is `available`) and app
	/// moves; a staying action is no edge.
	func testANewMapResultWritesItsCatalogAndDrawsItsTransitions() async throws {
		let response = await catalogApp().send(.map)
		XCTAssertTrue(response.ok, String(describing: response.error))
		let result = try XCTUnwrap(response.result)

		let declaration = try HeadlessExecFormat.declaration(of: result)
		XCTAssertEqual(declaration, String(decoding: try encodePretty(Self.catalogMap), as: UTF8.self))
		let map = try decode(NavigationMap.self, Data(declaration.utf8))
		XCTAssertEqual(map, Self.catalogMap)
		XCTAssertTrue(map.hasCatalog)
		XCTAssertEqual(map.declaration(for: "home")?.actions?.first { $0.name == "rate" }?.parameters.first?.maximum, 5)

		let edges = try HeadlessMapDot.render(result).components(separatedBy: "\n").filter { $0.contains(" -> ") }
		XCTAssertEqual(edges.map { $0.components(separatedBy: " [").first ?? "" }, [
			#"\#t"home" -> "drawer""#,
			#"\#t"home" -> "left""#,
			#"\#t"home" -> "right""#,
			#"\#t"home" -> "left""#,
			#"\#t"home" -> "prompt""#,
			#"\#t"drawer" -> "home""#,
			#"\#t"prompt" -> "home""#
		])
		XCTAssertTrue(edges[0].contains(#"label="open (open)""#), edges[0])
		XCTAssertTrue(edges[1].contains(#"label="choose (available)""#), edges[1])
		XCTAssertTrue(edges[3].contains(#"label="rate (available)""#), edges[3])
		XCTAssertTrue(edges[4].contains(#"label="on its own""#), edges[4])
		XCTAssertFalse(edges.contains { $0.contains("refresh") }, "a staying action is no edge")
	}
	#endif
}
