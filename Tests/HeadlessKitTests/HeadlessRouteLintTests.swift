//
//  HeadlessRouteLintTests.swift
//  HeadlessKitTests
//

import Foundation
import XCTest
import HeadlessKit
@testable import HeadlessScenario
@testable import HeadlessSimulatorLauncher

final class HeadlessRouteLintTests: XCTestCase {

	private let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("HeadlessRouteLintTests-\(UUID().uuidString)")

	override func tearDownWithError() throws {
		try? FileManager.default.removeItem(at: scratch) // Some tests never create it.
	}

	private func write(_ text: String, to path: String) throws -> URL {
		let file = scratch.appendingPathComponent(path)
		try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
		try Data(text.utf8).write(to: file)
		return file
	}

	/// The reason `init(mapFile:)` refuses `file`, or `nil` when it loads.
	private func mapRejection(_ file: URL) -> String? {
		do {
			_ = try HeadlessRouteLint(mapFile: file)
			return nil
		} catch let error as HeadlessRouteLint.MapUnavailable {
			return error.description
		} catch {
			return "unexpected \(error)"
		}
	}

	func testATypoIsCaughtWithTheClosestRoute() throws {
		let map = try write(#"""
		{"routes": [
		  {"route": "home", "summary": "Home.", "transitions": []},
		  {"route": "settings", "summary": "Settings.", "transitions": []}
		]}
		"""#, to: "map/navigation-map.json")
		let lint = try HeadlessRouteLint(mapFile: map)
		XCTAssertEqual(lint.map.routeNames, ["home", "settings"])
		let file = try write(#"""
		{
		  "schemaVersion": 1, "name": "typo",
		  "installations": { "a": {} },
		  "steps": [ { "name": "wait for home", "wait": { "condition": "route", "arguments": { "route": "hme" } } } ],
		  "teardown": []
		}
		"""#, to: "typo.json")
		let outcomes = lint.check([file])
		guard case .checked(_, let scenario, let failures) = try XCTUnwrap(outcomes.first) else {
			return XCTFail("the scenario should load: \(outcomes)")
		}
		XCTAssertEqual(scenario.name, "typo")
		XCTAssertEqual(failures.count, 1)
		XCTAssertTrue(
			failures.first?.hasPrefix(#"steps[0] "wait for home": wait route 'hme' is not a route of this app; did you mean 'home'? (known: "#) == true,
			"\(failures)"
		)
		XCTAssertFalse(outcomes[0].passed)
	}

	func testAFileThatDoesNotLoadFails() throws {
		let lint = HeadlessRouteLint(map: NavigationMap(routes: [RouteDeclaration(route: "home", summary: "Home.")]))
		let file = try write(#"{"schemaVersion": 1, "name": "x", "installations": {"a": {}}, "stepz": []}"#, to: "bad.json")
		let outcome = try XCTUnwrap(lint.check([file]).first)
		guard case .unreadable(let failed, _) = outcome else { return XCTFail("\(outcome)") }
		XCTAssertEqual(failed, file)
		XCTAssertFalse(outcome.passed)
		XCTAssertEqual(outcome.name, "bad.json")
		XCTAssertEqual(outcome.failures.count, 1)
		XCTAssertTrue(outcome.failures[0].hasPrefix("unknown key 'stepz' (expected "), "\(outcome.failures)")
	}

	// MARK: - Beyond routes

	/// The lint's list is the response document's own keys: a key added to `Response` must be added
	/// to the lint, or a pointer to it would be refused.
	func testThePointerRootsAreTheResponseDocumentsKeys() throws {
		let response = Response(
			id: "1",
			route: "home",
			state: .object([:]),
			actions: [ActionSpec("open", summary: "Open.")],
			context: .object([:]),
			result: .object([:]),
			error: HeadlessError(.unreachable, "no"),
			execution: HeadlessExecution(action: "open", origin: "home", milliseconds: 1)
		)
		guard case .object(let members) = response.document else { return XCTFail("\(response.document)") }
		XCTAssertEqual(Set(members.keys), Set(ScenarioLint.responseKeys))
		XCTAssertEqual(ScenarioLint.responseKeys.count, Set(ScenarioLint.responseKeys).count)
	}

	func testEveryPointerMustStartWithAResponseKey() {
		let scenario = Scenario(
			name: "pointers",
			installations: ["a": Installation()],
			steps: [
				Step(name: "good", expect: [
					.equals(pointer: "/state/count", value: 1), .exists(pointer: ""), .absent(pointer: "/error/code"),
					.matches(pointer: "/context/title", regex: "x"), .exists(pointer: "/execution/action"), .exists(pointer: "/state/a~1b")
				], capture: ["id": "/result/id", "all": ""]),
				Step(expect: [.exists(pointer: "/states/x"), .absent(pointer: "/results")], capture: ["id": "/stat"]),
				Step(expect: [.equals(pointer: "state", value: 1), .matches(pointer: "/state/${x}", regex: "y"), .exists(pointer: "/st~1ate")])
			],
			teardown: [
				Step(perform: Perform(action: "close"), unless: [.absent(pointer: "/errors")])
			]
		)
		let roots = "(id, ok, route, state, actions, context, result, error, execution)"
		XCTAssertEqual(HeadlessRouteLint(map: .empty).failures(in: scenario), [
			"steps[1]: expect exists: pointer '/states/x' starts with 'states', which is not a key of the response \(roots)",
			"steps[1]: expect absent: pointer '/results' starts with 'results', which is not a key of the response \(roots)",
			"steps[1]: capture 'id': pointer '/stat' starts with 'stat', which is not a key of the response \(roots)",
			"steps[2]: expect equals: 'state' is not a JSON pointer (it must be empty or start with /)",
			"steps[2]: expect matches: pointer '/state/${x}' contains '${': pointers are never substituted",
			"steps[2]: expect exists: pointer '/st~1ate' starts with 'st/ate', which is not a key of the response \(roots)",
			"teardown[0]: unless absent: pointer '/errors' starts with 'errors', which is not a key of the response \(roots)"
		])
	}

	/// RFC 6901 allows `~` only as `~0` or `~1`: any other `~` addresses nothing, so `absent` would
	/// always hold. `Scenario.load` accepts such a pointer; the lint refuses it.
	func testATildeMustBeAnEscape() {
		let scenario = Scenario(
			name: "tildes",
			installations: ["a": Installation()],
			steps: [
				Step(expect: [.exists(pointer: "/state/a~0b~1c"), .absent(pointer: "/state/~01"), .exists(pointer: "/state/a~2b")], capture: ["end": "/state/x~"])
			]
		)
		XCTAssertEqual(HeadlessRouteLint(map: .empty).failures(in: scenario), [
			"steps[0]: expect exists: pointer '/state/a~2b' has a '~' that is not '~0' or '~1'",
			"steps[0]: capture 'end': pointer '/state/x~' has a '~' that is not '~0' or '~1'"
		])
	}

	func testEveryPlaceholderMustBeCapturedByAnEarlierStep() {
		let scenario = Scenario(
			name: "captures",
			installations: ["a": Installation()],
			steps: [
				Step(name: "too early", perform: Perform(action: "open", arguments: ["ids": .array([.object(["id": "${model}"])])])),
				Step(name: "same step", expect: [.matches(pointer: "/state/id", regex: "^${model}$")], capture: ["model": "/state/id"]),
				Step(goto: "${model}", expect: [.equals(pointer: "/state/id", value: "${model}")]),
				Step(wait: Wait(condition: "${env:CONDITION}", arguments: ["route": "${env:ROUTE}"]))
			],
			teardown: [
				Step(perform: Perform(action: "delete", arguments: ["id": "${model}"]), unless: [.notRoute("${other}")]),
				Step(perform: Perform(action: "${finding}"))
			]
		)
		XCTAssertEqual(HeadlessRouteLint(map: .empty).failures(in: scenario), [
			#"steps[0] "too early": '${model}' is never captured before this step"#,
			#"steps[1] "same step": '${model}' is never captured before this step"#,
			"teardown[0]: '${other}' is never captured before this step",
			"teardown[1]: '${finding}' is never captured before this step"
		], "a use after the capturing step, teardown's included, and ${env:…} pass")
	}

	/// A4-12: a pointer `Scenario.validate()` rejects used to make the whole file "unreadable", under
	/// the file's name and with only that one line. Every finding is reported in one pass, under the
	/// scenario's name, each at its `steps[i]`.
	func testEveryFindingOfAFileIsReportedAtOnce() throws {
		let file = try write(#"""
		{ "schemaVersion": 1, "name": "lint-bad", "installations": { "a": {} }, "steps": [
		  { "perform": { "action": "frobnicate" } },
		  { "perform": { "action": "setTitle", "arguments": { "tilte": "x" } } },
		  { "perform": { "action": "setMinutes", "arguments": { "minutes": "5" } } },
		  { "expect": [ { "route": "list" } ] },
		  { "perform": { "action": "next" } },
		  { "goto": "nowhere" },
		  { "perform": { "action": "rename", "arguments": { "name": "${nope}" } } },
		  { "name": "count", "expect": [ { "equals": { "pointer": "state/count", "value": 1 } } ] }
		] }
		"""#, to: "lint-bad.json")
		let outcome = try XCTUnwrap(HeadlessRouteLint(map: ActionLintTests.map).check([file]).first)
		guard case .checked = outcome else { return XCTFail("a file that decodes is checked: \(outcome)") }
		XCTAssertEqual(outcome.name, "lint-bad", "the scenario's name, not the file's")
		XCTAssertEqual(outcome.failures, [
			"steps[0]: unknown action 'frobnicate' (no route declares it)",
			"steps[1]: 'setTitle' does not take tilte (parameters: title)",
			#"steps[2]: 'setMinutes': 'minutes' must be integer, got a string"#,
			"steps[4]: 'next' is declared on record, but this step can only start on list",
			"steps[5]: goto route 'nowhere' is not a route of this app (known: list, detail, form, record, alert, end, denied)",
			"steps[6]: '${nope}' is never captured before this step",
			#"steps[7] "count": expect equals: 'state/count' is not a JSON pointer (it must be empty or start with /)"#
		])
		XCTAssertFalse(outcome.passed)
		XCTAssertThrowsError(try Scenario.load(contentsOf: file), "the runner still refuses it") { error in
			XCTAssertEqual("\(error)", "'lint-bad' steps[7]: 'state/count' is not a JSON pointer (it must start with /)")
		}
	}

	/// What only `validate()` rejects is reported like every other finding, all of it: no pointer
	/// twice, and the scenario's own problem without a step.
	func testWhatValidateRejectsIsReportedWithTheRest() throws {
		let lint = HeadlessRouteLint(map: .empty)
		func failures(_ json: String) throws -> [String] {
			let outcome = try XCTUnwrap(lint.check([try write(json, to: "\(UUID().uuidString).json")]).first)
			guard case .checked = outcome else { XCTFail("\(outcome)"); return [] }
			XCTAssertEqual(outcome.name, "x")
			return outcome.failures
		}
		XCTAssertEqual(try failures(#"""
		{ "schemaVersion": 1, "name": "x", "installations": { "a": {} }, "steps": [
		  { "goto": "home", "relaunch": true, "on": "b", "expect": [ { "matches": { "pointer": "/state/name", "regex": "(" } } ] },
		  { "capture": { "id": "state/id" } } ],
		  "teardown": [ { "unless": [ { "error": "unreachable" }, { "absent": "/state/${id}" } ], "capture": { "k": "/state/k" } } ] }
		"""#), [
			"steps[0]: a step does at most one of goto, perform, wait, relaunch, openURL",
			"steps[0]: unknown installation 'b'",
			"steps[0]: invalid regular expression (",
			"steps[1]: capture 'id': 'state/id' is not a JSON pointer (it must be empty or start with /)",
			"teardown[0]: unless is only allowed on a perform step",
			"teardown[0]: a step with unless cannot capture",
			"teardown[0]: unless cannot expect an error: the state it reads never is one",
			"teardown[0]: unless absent: pointer '/state/${id}' contains '${': pointers are never substituted"
		])
		XCTAssertEqual(try failures(#"{"schemaVersion": 2, "name": "x", "installations": {"a": {}}, "steps": []}"#),
			["schemaVersion 2 is not supported (expected 1)"])
		XCTAssertEqual(try failures(#"{"schemaVersion": 1, "name": "x", "installations": {}, "steps": [{"goto": "home"}]}"#),
			["declares no installations"])
	}

	/// A teardown-only key on a step is a finding like any other: under the scenario's name, at its
	/// step, beside the file's other findings. The runner still refuses the scenario.
	func testATeardownOnlyKeyOnAStepIsReportedWithTheRest() throws {
		let file = try write(#"""
		{ "schemaVersion": 1, "name": "lint-phase", "installations": { "a": {} }, "steps": [
		  { "goto": "home", "relaunch": true },
		  { "expect": [ { "equals": { "pointer": "/stat/count", "value": 1 } } ] },
		  { "perform": { "action": "rename", "arguments": { "name": "${id}" } } },
		  { "on": "b" },
		  { "expect": [ { "matches": { "pointer": "/state/name", "regex": "(" } } ] },
		  { "perform": { "action": "increment" }, "unless": [ { "notRoute": "home" } ] },
		  { "perform": { "action": "increment" }, "bestEffort": true } ] }
		"""#, to: "lint-phase.json")
		let outcome = try XCTUnwrap(HeadlessRouteLint(map: .empty).check([file]).first)
		guard case .checked = outcome else { return XCTFail("reported alone, as a file that does not decode: \(outcome.failures)") }
		let roots = "(\(ScenarioLint.responseKeys.joined(separator: ", ")))"
		XCTAssertEqual(outcome.name, "lint-phase", "under the scenario's name, not the file's")
		XCTAssertEqual(outcome.failures, [
			"steps[0]: a step does at most one of goto, perform, wait, relaunch, openURL",
			"steps[1]: expect equals: pointer '/stat/count' starts with 'stat', which is not a key of the response \(roots)",
			"steps[2]: '${id}' is never captured before this step",
			"steps[3]: unknown installation 'b'",
			"steps[4]: invalid regular expression (",
			"steps[5]: unless is only allowed in teardown",
			"steps[6]: bestEffort is only allowed in teardown"
		])
		XCTAssertFalse(outcome.passed)

		func refused(_ step: String, as message: String, line: UInt = #line) throws {
			let file = try write(#"{ "schemaVersion": 1, "name": "x", "installations": { "a": {} }, "steps": [ { "goto": "home" }, \#(step) ] }"#, to: "\(UUID().uuidString).json")
			XCTAssertThrowsError(try Scenario.load(contentsOf: file), "the runner still refuses it", line: line) { error in
				XCTAssertEqual("\(error)", message, line: line)
			}
		}
		try refused(#"{ "perform": { "action": "increment" }, "bestEffort": true }"#, as: "'x' steps[1]: bestEffort is only allowed in teardown")
		try refused(#"{ "perform": { "action": "increment" }, "unless": [ { "notRoute": "home" } ] }"#, as: "'x' steps[1]: unless is only allowed in teardown")
	}

	func testASchemaErrorIsOneReadableLine() throws {
		let lint = HeadlessRouteLint(map: .empty)
		func failure(_ json: String) throws -> String {
			let outcome = try XCTUnwrap(lint.check([try write(json, to: "\(UUID().uuidString).json")]).first)
			guard case .unreadable = outcome else { XCTFail("\(outcome)"); return "" }
			XCTAssertEqual(outcome.failures.count, 1)
			return outcome.failures[0]
		}
		let misspelt = try failure(#"{"schemaVersion": 1, "name": "x", "installations": {"a": {}}, "steps": [{"perfrom": {"action": "open"}}]}"#)
		XCTAssertTrue(misspelt.hasPrefix("steps[0]: unknown key 'perfrom' (expected "), misspelt)
		XCTAssertFalse(misspelt.contains("DecodingError"), misspelt)
		XCTAssertEqual(
			try failure(#"{"schemaVersion": 1, "name": "x", "installations": {"a": {}}, "steps": [{"perform": {"action": "open", "args": {}}}]}"#),
			"steps[0].perform: unknown key 'args' (expected action, arguments)"
		)
		XCTAssertEqual(try failure(#"{"schemaVersion": 1, "installations": {"a": {}}, "steps": []}"#), "missing 'name'")
		XCTAssertEqual(
			try failure(#"{"schemaVersion": 1, "name": "x", "installations": {"a": {}}, "steps": [{"goto": 3}]}"#),
			"steps[0].goto: expected a string"
		)
		let invalid = try failure("{ not json")
		XCTAssertTrue(invalid.hasPrefix("invalid JSON: "), invalid)
		XCTAssertFalse(invalid.contains("DecodingError"), invalid)
	}

	func testAMissingMapFailsNamingTheFile() throws {
		let missing = scratch.appendingPathComponent("no-such-map.json")
		let reason = try XCTUnwrap(mapRejection(missing), "a missing map must not load")
		XCTAssertTrue(reason.hasPrefix("cannot read the navigation map \(missing.path):"), reason)
	}

	func testAnUndecodableOrEmptyMapFailsNamingTheFile() throws {
		let undecodable = try write(#"{"routes": "#, to: "undecodable.json")
		let reason = try XCTUnwrap(mapRejection(undecodable), "an undecodable map must not load")
		XCTAssertTrue(reason.hasPrefix("cannot read the navigation map \(undecodable.path):"), reason)
		// An empty map would pass every scenario unchecked.
		let empty = try write(#"{"routes": []}"#, to: "empty.json")
		XCTAssertEqual(mapRejection(empty), "the navigation map \(empty.path) declares no routes")
	}

	#if os(macOS)
	/// A file that does not load and one that names an undeclared route are both rejected, and the
	/// others still run, in order.
	func testOneFailingFileDoesNotStopTheOthers() throws {
		let lint = HeadlessRouteLint(map: NavigationMap(routes: [RouteDeclaration(route: "home", summary: "Home.")]))
		func scenario(_ name: String, route: String) throws -> URL {
			try write(#"""
			{ "schemaVersion": 1, "name": "\#(name)", "installations": { "a": {} }, "steps": [ { "goto": "\#(route)" } ] }
			"""#, to: "\(name).json")
		}
		let files = [
			try scenario("first", route: "home"),
			try write(#"{"schemaVersion": 1, "name": "x", "installations": {"a": {}}, "stepz": []}"#, to: "bad.json"),
			try scenario("typo", route: "hme"),
			try scenario("last", route: "home")
		]
		let plan = HeadlessTestPlan(lint.check(files))
		XCTAssertEqual(plan.runnable.map(\.name), ["first", "last"])
		XCTAssertEqual(plan.rejected.map(\.name), ["bad.json", "typo"])
		XCTAssertEqual(plan.rejected.map(\.failures.count), [1, 1], "each rejection carries its lines")
		XCTAssertTrue(plan.rejected[1].failures[0].contains("goto route 'hme' is not a route of this app"), "\(plan.rejected[1].failures)")

		let nothingLeft = HeadlessTestPlan(lint.check([files[1], files[2]]))
		XCTAssertTrue(nothingLeft.runnable.isEmpty, "nothing to build for")
		XCTAssertEqual(nothingLeft.rejected.count, 2)
	}
	#endif
}
