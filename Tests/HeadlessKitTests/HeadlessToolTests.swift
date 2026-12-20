//
//  HeadlessToolTests.swift
//  HeadlessKitTests
//

#if os(macOS) && canImport(Network)
import Foundation
import XCTest
import HeadlessKit
import HeadlessKitTransport
import HeadlessScenario
@testable import HeadlessSimulatorLauncher

// MARK: - Fakes

/// Answers every process the tool runs and records it; never runs anything. Tests use it so no
/// simulator is ever touched.
final class FakeProcesses: ProcessRunning, @unchecked Sendable {
	// @unchecked: every access to `recorded` holds `lock`.
	private let lock = NSLock()
	private var recorded: [[String]] = []
	private var recordedEnvironments: [[String: String]] = []
	private let respond: @Sendable (_ arguments: [String]) throws -> Data

	init(_ respond: @escaping @Sendable (_ arguments: [String]) throws -> Data = { _ in Data() }) {
		self.respond = respond
	}

	func run(executable: String, arguments: [String], environment: [String: String]) throws -> Data {
		lock.withLock {
			recorded.append([executable] + arguments)
			recordedEnvironments.append(environment)
		}
		return try respond(arguments)
	}

	var calls: [[String]] { lock.withLock { recorded } }

	/// The environment each call added to the tool's own, call by call.
	var environments: [[String: String]] { lock.withLock { recordedEnvironments } }


	/// The `simctl` calls, without `xcrun simctl`.
	var simctl: [[String]] {
		calls.filter { $0.count > 1 && $0[1] == "simctl" }.map { Array($0.dropFirst(2)) }
	}
}

/// Collects what the tool prints.
final class OutputLines: @unchecked Sendable {
	// @unchecked: every access to `stored` holds `lock`.
	private let lock = NSLock()
	private var stored: [String] = []

	func write(_ line: String) { lock.withLock { stored.append(line) } }
	var lines: [String] { lock.withLock { stored } }
}

struct ToolTestProject: HeadlessProject {
	var app: URL
	var bundleIdentifier: String { ToolTestProject.bundle }
	var devicePrefix = "headless-"
	var upOptions: [HeadlessUpOption] = []
	var scenariosDirectory = URL(fileURLWithPath: "/nonexistent/HeadlessScenarios")
	var navigationMap: URL?
	var stepTimeout = HeadlessProjectDefaults.stepTimeout
	var refusal: (any Error & Sendable)?
	var workingDirectoryError: (any Error & Sendable)?
	var buildBody: @Sendable (_ destination: () async throws -> String) async throws -> Void = { _ in }
	/// Staged on every launch when set.
	var stage: (@Sendable (_ dataContainer: URL) throws -> Void)?

	static let bundle = "com.example.headless-test"

	func prepareLaunch(_ options: JSONValue) throws -> HeadlessLaunchPreparation {
		var preparation = try HeadlessProjectDefaults.prepareLaunch(options)
		preparation.stage = stage
		return preparation
	}

	func validateWorkingDirectory() throws {
		if let workingDirectoryError { throw workingDirectoryError }
	}

	func build(destination: () async throws -> String) async throws {
		try await buildBody(destination)
	}

	func accept(_ hello: ServerHello, appMoves: AppMoves) throws {
		if let refusal { throw refusal }
	}
}

private struct Refused: Error, Equatable {}

/// An app with one action and one wait condition that never answer: `hang`'s handler waits until
/// the test lets it go, so the command stays unanswered on an open connection. (A main thread that
/// is really blocked cannot be staged in the test's own process; `SilentPeer` stands for one.)
@MainActor
private final class HungApp: HeadlessApplication {

	private var waiting: [CheckedContinuation<Void, Never>] = []
	/// What the screen holds; a test makes it long.
	var state: JSONValue = .object([:])

	func currentScreen() -> any HeadlessScreen { Screen(app: self) }

	func waitConditions() -> [WaitCondition] {
		[WaitCondition("never", summary: "Does not hold.") { _ in false }]
	}

	/// Lets every `hang` return: a test's teardown, so no handler outlives it.
	func release() {
		waiting.forEach { $0.resume() }
		waiting = []
	}

	struct Screen: HeadlessScreen {
		let app: HungApp
		var route: Route { "home" }

		func state() -> JSONValue { app.state }

		func actions() -> [HeadlessAction] {
			[HeadlessAction("hang", summary: "Never answers.") { [app] _ in
				await withCheckedContinuation { app.waiting.append($0) }
				return nil
			}]
		}
	}
}

private func deviceList(_ devices: [(name: String, udid: String)]) -> Data {
	let entries = devices.map { #"{"name":"\#($0.name)","udid":"\#($0.udid)","state":"Shutdown","isAvailable":true}"# }
	return Data(#"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[\#(entries.joined(separator: ","))]}}"#.utf8)
}

private func temporaryDirectory() throws -> URL {
	let directory = FileManager.default.temporaryDirectory.appendingPathComponent("HeadlessToolTests-\(UUID().uuidString)", isDirectory: true)
	try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
	return directory
}

// MARK: - Grammar

final class HeadlessToolCommandTests: XCTestCase {

	private func parse(_ words: [String], upOptions: [HeadlessUpOption] = []) throws -> HeadlessToolCommand {
		try HeadlessToolCommand.parse(words, upOptions: upOptions)
	}

	private func assertUsageError(_ words: [String], upOptions: [HeadlessUpOption] = [], containing text: String, file: StaticString = #filePath, line: UInt = #line) {
		XCTAssertThrowsError(try parse(words, upOptions: upOptions), file: file, line: line) { error in
			XCTAssertTrue(error is HeadlessUsageError, "\(words): \(error)", file: file, line: line)
			XCTAssertTrue("\(error)".contains(text), "\(error)", file: file, line: line)
		}
	}

	private static let flag = HeadlessUpOption("flag", help: "Pin a flag, key=true|false.", repeatable: true) { launch, value in
		launch["flags", default: .array([])] = .array((launch["flags"]?.arrayValue ?? []) + [.string(value)])
	}

	private static let mode = HeadlessUpOption("mode", help: "One mode.") { launch, value in
		guard value != "bad" else { throw HeadlessUsageError("--mode refuses bad") }
		launch["mode"] = .string(value)
	}

	func testBothOptionFormsAndTheDefaults() throws {
		XCTAssertEqual(try parse(["up"]), .up(installation: "a", appMoves: .oneHop, launchFile: nil, values: [:]))
		XCTAssertEqual(try parse(["up", "--state", "b", "--app-moves", "off"]), .up(installation: "b", appMoves: .off, launchFile: nil, values: [:]))
		XCTAssertEqual(try parse(["up", "--state=b", "--app-moves=off"]), .up(installation: "b", appMoves: .off, launchFile: nil, values: [:]))
		XCTAssertEqual(try parse(["down", "--state=c"]), .down(installation: "c"))
		XCTAssertEqual(try parse(["reset"]), .reset(installation: "a"))
		XCTAssertEqual(try parse(["build"]), .build)
	}

	func testOpenTakesOneURLWithASchemeAndTheInstallation() throws {
		let url = try XCTUnwrap(URL(string: "shell://reset-password?token=abc"))
		XCTAssertEqual(try parse(["open", "shell://reset-password?token=abc"]), .open(installation: "a", url: url))
		XCTAssertEqual(try parse(["open", "--state", "b", "shell://reset-password?token=abc"]), .open(installation: "b", url: url))
		XCTAssertEqual(try parse(["open", "shell://reset-password?token=abc", "--state=b"]), .open(installation: "b", url: url))
		XCTAssertEqual(try parse(["open", "--help"]), .help)
		assertUsageError(["open"], containing: "usage: open <url> [--state <name>]")
		assertUsageError(["open", "a://b", "c://d"], containing: "usage: open <url>")
		assertUsageError(["open", "reset-password?token=s3cret"], containing: "open expects a URL with a scheme, such as myapp://settings; got 'reset-password?token=…'")
		assertUsageError(["open", "a://b", "--format", "dot"], containing: "unknown option '--format'")
		assertUsageError(["teleport"], containing: "use init, doctor, build, up, exec, open, down, reset, test or help")
	}

	func testUnknownOptionsMissingValuesAndStrayArgumentsAreUsageErrors() {
		assertUsageError(["down", "--bogus"], containing: "unknown option '--bogus'")
		assertUsageError(["down", "--bogus=1"], containing: "unknown option '--bogus'")
		assertUsageError(["down", "-x"], containing: "unknown option '-x'")
		assertUsageError(["down", "--state"], containing: "--state expects a value")
		assertUsageError(["down", "--state", "--app-moves"], containing: "--state expects a value")
		assertUsageError(["down", "extra"], containing: "unexpected argument 'extra'")
		assertUsageError(["build", "--", "extra"], containing: "unexpected argument 'extra'")
		assertUsageError(["up", "--app-moves", "sideways"], containing: "--app-moves expects oneHop or off")
		assertUsageError(["test", "--no-build=yes"], containing: "--no-build takes no value")
		assertUsageError(["frobnicate"], containing: "unknown command 'frobnicate'")
		assertUsageError(["down", "--state", "a", "--state", "b"], containing: "--state given more than once")
	}

	func testRepeatableUpOptionsAccumulateAndOthersRefuseASecondValue() throws {
		let options = [Self.flag, Self.mode]
		let values = ["flag": ["x=true", "y=false"], "mode": ["m"]]
		XCTAssertEqual(
			try parse(["up", "--flag", "x=true", "--mode=m", "--flag=y=false"], upOptions: options),
			.up(installation: "a", appMoves: .oneHop, launchFile: nil, values: values)
		)
		XCTAssertEqual(
			try HeadlessToolCommand.launchBlock(base: [:], values: values, upOptions: options),
			["flags": ["x=true", "y=false"], "mode": "m"]
		)
		assertUsageError(["up", "--mode", "m", "--mode", "n"], upOptions: options, containing: "--mode given more than once")
		// `parse` applies nothing: a value an option refuses is the runner's error.
		XCTAssertEqual(
			try parse(["up", "--mode", "bad"], upOptions: options),
			.up(installation: "a", appMoves: .oneHop, launchFile: nil, values: ["mode": ["bad"]])
		)
		XCTAssertThrowsError(try HeadlessToolCommand.launchBlock(base: [:], values: ["mode": ["bad"]], upOptions: options)) { error in
			XCTAssertTrue(error is HeadlessUsageError, "\(error)")
			XCTAssertEqual("\(error)", "--mode refuses bad")
		}
		assertUsageError(["up", "--flag", "x"], containing: "unknown option '--flag'")
	}

	/// `parse` reads no file: it carries the name, and the project's options as given.
	func testUpLaunchCarriesTheFileUnreadBesideTheProjectsOptions() throws {
		XCTAssertEqual(
			try parse(["up", "--launch", "/nonexistent/launch.json", "--state=b", "--mode", "m"], upOptions: [Self.mode]),
			.up(installation: "b", appMoves: .oneHop, launchFile: "/nonexistent/launch.json", values: ["mode": ["m"]])
		)
		assertUsageError(["up", "--launch", "a.json", "--launch", "b.json"], containing: "--launch given more than once")
		assertUsageError(["up", "--launch"], containing: "--launch expects a value")
	}

	/// `test` carries its `--launch` file unread too, and both `test` and `exec` a step timeout in
	/// seconds.
	func testTestTakesALaunchFileAndTestAndExecAStepTimeout() throws {
		XCTAssertEqual(
			try parse(["test", "--launch", "live.json", "x.json", "--step-timeout", "20"]),
			.test(noBuild: false, lint: false, coverage: false, appMoves: .oneHop, report: nil, files: ["x.json"], launchFile: "live.json", stepTimeout: .seconds(20))
		)
		XCTAssertEqual(
			try parse(["test", "--step-timeout=0.25"]),
			.test(noBuild: false, lint: false, coverage: false, appMoves: .oneHop, report: nil, files: [], launchFile: nil, stepTimeout: .milliseconds(250))
		)
		XCTAssertEqual(
			try parse(["exec", "--step-timeout", "5", "perform", "save", "timeout=3"]),
			.exec(installation: "a", format: .json, noActions: false, command: .perform(action: "save", arguments: ["timeout": "3"]), stepTimeout: .seconds(5)),
			"after the command, everything is the app's"
		)
		XCTAssertEqual(try parse(["exec", "state"]), .exec(installation: "a", format: .json, noActions: false, command: .state, stepTimeout: nil))
		// A project's own `up` option named `launch` is `up`'s alone: `test` keeps the tool's.
		let own = HeadlessUpOption("launch", help: "The project's own.") { _, _ in }
		XCTAssertEqual(
			try parse(["test", "--launch", "live.json"], upOptions: [own]),
			.test(noBuild: false, lint: false, coverage: false, appMoves: .oneHop, report: nil, files: [], launchFile: "live.json", stepTimeout: nil)
		)
		assertUsageError(["test", "--launch", "a.json", "--launch", "b.json"], containing: "--launch given more than once")
		assertUsageError(["test", "--launch"], containing: "--launch expects a value")
		assertUsageError(["test", "--lint", "--launch", "a.json"], containing: "--launch says how a run launches, and --lint runs nothing")
		assertUsageError(["test", "--lint", "--step-timeout", "5"], containing: "--step-timeout bounds a run's steps, and --lint runs nothing")
		for value in ["0", "-1", "soon", "nan", "inf", "86401", ""] {
			assertUsageError(["test", "--step-timeout=\(value)"], containing: "--step-timeout expects seconds, a number above 0 and at most 86400, got '\(value)'")
			assertUsageError(["exec", "--step-timeout=\(value)", "state"], containing: "--step-timeout expects seconds")
		}
		assertUsageError(["up", "--step-timeout", "5"], containing: "unknown option '--step-timeout'")
		let usage = HeadlessToolCommand.usage(invocation: "tool", upOptions: [])
		XCTAssertTrue(usage.contains("--step-timeout <s>    How long to wait for the app to answer one command, in seconds"), usage)
		XCTAssertTrue(usage.contains(#"(headless.json "stepTimeout"; default 660 s)"#), usage)
		XCTAssertTrue(usage.contains("--launch <file>       Run with the launch block in <file>"), usage)
	}

	/// `test --launch` takes the block itself: a scenario names one block per installation, and a
	/// run launches every installation of every scenario.
	func testATestLaunchFileIsTheBlockItselfAndAScenarioIsRefused() throws {
		let directory = try temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) } // Best-effort cleanup of a temp directory.
		func file(_ json: String) throws -> String {
			let file = directory.appendingPathComponent("\(UUID().uuidString).json")
			try Data(json.utf8).write(to: file)
			return file.path
		}
		func assertRefused(_ path: String, containing text: String, line: UInt = #line) {
			XCTAssertThrowsError(try HeadlessToolCommand.launchBlock(forTestInFile: path), line: line) { error in
				XCTAssertEqual(HeadlessTool.exitCode(for: error), 64, line: line)
				XCTAssertTrue("\(error)".contains(text), "\(error)", line: line)
			}
		}
		XCTAssertEqual(
			try HeadlessToolCommand.launchBlock(forTestInFile: try file(#"{ "arguments": ["-x"], "anything": 1 }"#)),
			["arguments": ["-x"], "anything": 1],
			"whatever its keys: the project judges them"
		)
		XCTAssertEqual(try HeadlessToolCommand.launchBlock(forTestInFile: try file("{}")), [:])
		assertRefused(try file(#"{ "schemaVersion": 1, "name": "s", "steps": [], "installations": { "a": {} } }"#), containing: "is a scenario; test --launch takes a JSON file that is the launch block itself")
		assertRefused(try file("[1]"), containing: "must hold a JSON object: a launch block")
		assertRefused(try file("{ nope"), containing: "cannot read")
		assertRefused(directory.appendingPathComponent("missing.json").path, containing: "cannot read")
	}

	/// Not a reserved name: a project that has its own `--launch` keeps it, and the tool's is hidden.
	func testAProjectOptionNamedLaunchReplacesTheToolsOwn() throws {
		let own = HeadlessUpOption("launch", help: "The project's own.", repeatable: true) { launch, value in
			launch["own"] = .array((launch["own"]?.arrayValue ?? []) + [.string(value)])
		}
		XCTAssertEqual(
			try parse(["up", "--launch", "x", "--launch=y"], upOptions: [own]),
			.up(installation: "a", appMoves: .oneHop, launchFile: nil, values: ["launch": ["x", "y"]]),
			"the project's option took the values, twice: the tool's own takes one"
		)
		let usage = HeadlessToolCommand.usage(invocation: "tool", upOptions: [own])
		XCTAssertTrue(usage.contains("    note: this project's own --launch replaces the tool's --launch <file>"), usage)
		XCTAssertFalse(usage.contains("--launch <file>       Start from"), usage)
		XCTAssertTrue(usage.contains("--launch <value>      The project's own. (repeatable)"), usage)
		let plain = HeadlessToolCommand.usage(invocation: "tool", upOptions: [Self.mode])
		XCTAssertTrue(plain.contains("--launch <file>       Start from a launch block in <file>"), plain)
		XCTAssertFalse(plain.contains("note:"), plain)
		XCTAssertTrue(HeadlessToolCommand.usage(invocation: "tool", upOptions: []).contains("--launch <file>"), "listed without any project option")
	}

	func testALaunchFileIsAScenarioOrABareBlock() throws {
		let directory = try temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) } // Best-effort cleanup of a temp directory.
		func file(_ json: String) throws -> String {
			let file = directory.appendingPathComponent("\(UUID().uuidString).json")
			try Data(json.utf8).write(to: file)
			return file.path
		}
		func assertRefused(_ path: String, _ installation: String = "a", containing text: String, line: UInt = #line) {
			XCTAssertThrowsError(try HeadlessToolCommand.launchBlock(inFile: path, installation: installation), line: line) { error in
				XCTAssertEqual(HeadlessTool.exitCode(for: error), 64, line: line)
				XCTAssertTrue("\(error)".contains(text), "\(error)", line: line)
			}
		}
		let scenario = try file(#"""
			{ "schemaVersion": 1, "name": "two", "steps": [],
			  "installations": { "a": { "launch": { "arguments": ["-a"] } }, "b": { "launch": { "arguments": ["-b"], "stage": { "x": "y" } } }, "c": {} } }
			"""#)
		XCTAssertEqual(try HeadlessToolCommand.launchBlock(inFile: scenario, installation: "a"), ["arguments": ["-a"]])
		XCTAssertEqual(try HeadlessToolCommand.launchBlock(inFile: scenario, installation: "b"), ["arguments": ["-b"], "stage": ["x": "y"]])
		XCTAssertEqual(try HeadlessToolCommand.launchBlock(inFile: scenario, installation: "c"), [:], "an installation without a launch block")
		assertRefused(scenario, "d", containing: "has no installation 'd'; it has a, b, c")
		// Any other object is the block itself, whatever its keys: the project judges them.
		let bare = try file(#"{ "arguments": ["-x"], "environment": { "K": "v" }, "anything": 1 }"#)
		XCTAssertEqual(try HeadlessToolCommand.launchBlock(inFile: bare, installation: "b"), ["arguments": ["-x"], "environment": ["K": "v"], "anything": 1])
		assertRefused(try file("[1]"), containing: "must hold a JSON object")
		assertRefused(try file("{ nope"), containing: "cannot read")
		assertRefused(directory.appendingPathComponent("missing.json").path, containing: "cannot read")
		assertRefused(try file(#"{ "installations": [] }"#), containing: #""installations" must be an object"#)
		assertRefused(try file(#"{ "installations": { "a": { "launch": [] } } }"#), containing: #"whose "launch" is an object"#)
	}

	func testExecJSONOrdersTheTopLevelForAReader() throws {
		let document: JSONValue = [
			"id": "7", "actions": [["name": "b/c", "a": 1]], "context": ["z": 1, "a": 2], "state": ["b": 1, "a": 2], "route": "home",
			"ok": false, "error": ["code": "x"], "result": 3, "execution": ["action": "go"], "zeta": 1, "al\"pha": 2
		]
		let line = HeadlessExecFormat.orderedJSON(document)
		XCTAssertEqual(
			line,
			#"{"ok":false,"error":{"code":"x"},"route":"home","state":{"a":2,"b":1},"result":3,"execution":{"action":"go"},"context":{"a":2,"z":1},"al\"pha":2,"zeta":1,"id":"7","actions":[{"a":1,"name":"b/c"}]}"#
		)
		XCTAssertEqual(try HeadlessCoding.makeDecoder().decode(JSONValue.self, from: Data(line.utf8)), document, "the same object")
		// Absent members are left out, not printed as null.
		XCTAssertEqual(HeadlessExecFormat.orderedJSON(["actions": [], "id": "1", "ok": true, "route": "r"]), #"{"ok":true,"route":"r","id":"1","actions":[]}"#)
		XCTAssertEqual(HeadlessExecFormat.orderedJSON([1, 2]), "[1,2]")
	}

	func testTestTakesFlagsOptionsAndFilesInAnyOrderAndEverythingAfterDoubleDashAsFiles() throws {
		XCTAssertEqual(
			try parse(["test", "x.json", "--no-build", "y.json", "--app-moves", "off", "--lint", "--", "--z.json"]),
			.test(noBuild: true, lint: true, coverage: false, appMoves: .off, report: nil, files: ["x.json", "y.json", "--z.json"])
		)
		XCTAssertEqual(try parse(["test"]), .test(noBuild: false, lint: false, coverage: false, appMoves: .oneHop, report: nil, files: []))
		XCTAssertEqual(
			try parse(["test", "x.json", "--report", "out.json", "--no-build"]),
			.test(noBuild: true, lint: false, coverage: false, appMoves: .oneHop, report: "out.json", files: ["x.json"])
		)
		XCTAssertEqual(
			try parse(["test", "--coverage", "x.json"]),
			.test(noBuild: false, lint: false, coverage: true, appMoves: .oneHop, report: nil, files: ["x.json"])
		)
		assertUsageError(["test", "--report", "a.json", "--report=b.json"], containing: "--report given more than once")
		assertUsageError(["test", "--report"], containing: "--report expects a value")
	}

	/// `--lint` runs nothing, so there is nothing to measure either.
	func testCoverageWithLintIsAUsageError() {
		assertUsageError(["test", "--lint", "--coverage"], containing: "--coverage reports what a run executed, and --lint runs nothing")
		assertUsageError(["test", "--coverage", "--coverage"], containing: "--coverage given more than once")
		XCTAssertThrowsError(try parse(["test", "x.json", "--coverage", "--lint"])) { error in
			XCTAssertEqual(HeadlessTool.exitCode(for: error), 64)
		}
	}

	/// `--lint` runs nothing, so there is no run to report.
	func testReportWithLintIsAUsageError() {
		assertUsageError(["test", "--lint", "--report", "out.json"], containing: "--report records a run, and --lint runs nothing")
		XCTAssertThrowsError(try parse(["test", "--report=out.json", "x.json", "--lint"])) { error in
			XCTAssertEqual(HeadlessTool.exitCode(for: error), 64)
		}
	}

	func testExecPassesEverythingFromTheCommandOnToTheCommandParser() throws {
		XCTAssertEqual(
			try parse(["exec", "--state", "b", "perform", "go", "x=1"]),
			.exec(installation: "b", format: .json, noActions: false, command: .perform(action: "go", arguments: ["x": "1"]))
		)
		XCTAssertEqual(try parse(["exec", "--format=dot", "map"]), .exec(installation: "a", format: .dot, noActions: false, command: .map))
		XCTAssertEqual(try parse(["exec", "--", "state"]), .exec(installation: "a", format: .json, noActions: false, command: .state))
		XCTAssertThrowsError(try parse(["exec", "--state", "a", "map", "--format", "dot"])) { error in
			XCTAssertTrue(error is HeadlessCommandLine.Invalid, "\(error)")
			XCTAssertTrue("\(error)".contains("'map' takes no arguments"), "\(error)")
		}
		XCTAssertThrowsError(try parse(["exec", "--format", "dot", "state"])) { error in
			XCTAssertTrue(error is HeadlessExecFormat.Invalid, "\(error)")
		}
		XCTAssertEqual(try parse(["exec", "--format", "declaration", "map"]), .exec(installation: "a", format: .declaration, noActions: false, command: .map))
		for words in [["exec", "--format", "declaration", "state"], ["exec", "--format=declaration", "goto", "home"]] {
			XCTAssertThrowsError(try parse(words), "\(words)") { error in
				XCTAssertTrue(error is HeadlessExecFormat.Invalid, "\(error)")
				XCTAssertEqual("\(error)", "--format declaration renders only the map command: exec --format declaration map")
			}
		}
		XCTAssertThrowsError(try parse(["exec", "map", "--format", "declaration"]), "options precede the command") { error in
			XCTAssertTrue("\(error)".contains("'map' takes no arguments"), "\(error)")
		}
		assertUsageError(["exec", "--format", "xml", "map"], containing: "--format expects json, dot or declaration, got 'xml'")
	}

	/// `--no-actions` is an option of `exec`, before the command; it applies to the JSON line only.
	func testExecNoActionsIsAFlagOfTheJSONFormat() throws {
		XCTAssertEqual(try parse(["exec", "--no-actions", "state"]), .exec(installation: "a", format: .json, noActions: true, command: .state))
		XCTAssertEqual(
			try parse(["exec", "--state=b", "--format", "json", "--no-actions", "goto", "home"]),
			.exec(installation: "b", format: .json, noActions: true, command: .goto("home"))
		)
		assertUsageError(["exec", "--no-actions", "--format", "dot", "map"], containing: "--no-actions leaves a member out of the JSON response; --format dot prints none")
		assertUsageError(["exec", "--format=declaration", "--no-actions", "map"], containing: "--format declaration prints none")
		assertUsageError(["exec", "--no-actions=1", "state"], containing: "--no-actions takes no value")
		XCTAssertThrowsError(try parse(["exec", "state", "--no-actions"]), "options precede the command") { error in
			XCTAssertTrue(error is HeadlessCommandLine.Invalid, "\(error)")
		}
		XCTAssertTrue(HeadlessToolCommand.usage(invocation: "headless", upOptions: []).contains("    --no-actions "))
	}

	func testDeclarationDropsTheLiveFieldsAndLeavesSlashesUnescaped() throws {
		let result: JSONValue = [
			"guarantee": "possible",
			"current": "home",
			"routes": [
				["route": "home", "summary": "Home/start.", "current": true, "transitions": [
					["action": "go", "to": "list", "condition": "Always.", "open": true],
					["to": "list", "condition": "On its own."]
				]],
				["route": "list", "summary": "", "current": false, "transitions": []]
			],
			"undeclared": [["action": "x", "to": "list"]]
		]
		let text = try HeadlessExecFormat.declaration(of: result)
		// A map from before catalogs: its action edge is kept as a legacy edge, which no authored
		// declaration produces, so the expected value is decoded from the same shape.
		let expected = try HeadlessCoding.makeDecoder().decode(NavigationMap.self, from: Data(#"""
			{"routes": [
				{"route": "home", "summary": "Home/start.", "transitions": [
					{"action": "go", "to": "list", "condition": "Always."},
					{"to": "list", "condition": "On its own."}
				]},
				{"route": "list", "summary": "", "transitions": []}
			]}
			"""#.utf8))
		XCTAssertEqual(expected.routes.first?.appMoves, [.route("list", when: "On its own.")])
		XCTAssertEqual(expected.routes.first?.transitions, [
			TransitionDeclaration(action: "go", to: "list", condition: "Always."),
			TransitionDeclaration(action: nil, to: "list", condition: "On its own.")
		])
		XCTAssertEqual(try HeadlessCoding.makeDecoder().decode(NavigationMap.self, from: Data(text.utf8)), expected)
		XCTAssertTrue(text.contains("Home/start."), text)
		for live in ["current", "open", "available", "undeclared", "guarantee"] {
			XCTAssertFalse(text.contains("\"\(live)\""), "\(live): \(text)")
		}
		XCTAssertThrowsError(try HeadlessExecFormat.declaration(of: ["current": "home", "routes": []])) { error in
			XCTAssertEqual("\(error)", "the app declares no navigation map; there is nothing to write")
		}
	}

	func testHelpInEveryFormListsTheProjectsUpOptions() throws {
		for words in [[], ["help"], ["-h"], ["--help"], ["up", "--help"], ["test", "x.json", "-h"]] {
			XCTAssertEqual(try parse(words), .help, "\(words)")
		}
		let usage = HeadlessToolCommand.usage(invocation: "tool", upOptions: [Self.flag, Self.mode])
		XCTAssertTrue(usage.hasPrefix("USAGE: tool <command>"), usage)
		XCTAssertTrue(usage.contains("--flag <value>        Pin a flag, key=true|false. (repeatable)"), usage)
		XCTAssertTrue(usage.contains("--mode <value>        One mode."), usage)
		XCTAssertTrue(usage.contains("--report <file>"), usage)
		XCTAssertTrue(usage.contains("--coverage            After the run, print"), usage)
		XCTAssertTrue(usage.contains("exec --format declaration map > HeadlessMap.json"), usage)
	}

	func testHelpNeedsNoWorkingProject() async throws {
		let output = OutputLines()
		var project = ToolTestProject(app: URL(fileURLWithPath: "/nonexistent.app"))
		project.workingDirectoryError = HeadlessUsageError("not here")
		let processes = FakeProcesses()
		let environment = HeadlessToolEnvironment(processes: processes, isProcessRunning: { _ in true }, write: output.write)
		try await HeadlessTool.run(["--help"], project: project, environment: environment)
		XCTAssertTrue(output.lines.first?.hasPrefix("USAGE: headless") == true, "\(output.lines)")
		do {
			try await HeadlessTool.run(["down"], project: project, environment: environment)
			XCTFail("down ran outside the working directory")
		} catch {
			XCTAssertEqual("\(error)", "not here")
		}
		XCTAssertEqual(processes.calls, [], "the working directory is checked before anything runs")
	}

	func testHelpPrintsWhenTheProjectDoesNotLoadAndEveryOtherCommandThrowsItsFailure() async throws {
		let processes = FakeProcesses()
		func unloadable() throws -> ToolTestProject { throw HeadlessUsageError("no headless.json here") }
		for words in [[], ["help"], ["-h"], ["up", "--help"]] {
			let output = OutputLines()
			let environment = HeadlessToolEnvironment(processes: processes, isProcessRunning: { _ in true }, write: output.write)
			try await HeadlessTool.run(words, project: try unloadable(), environment: environment)
			XCTAssertTrue(output.lines.first?.hasPrefix("USAGE: headless") == true, "\(words): \(output.lines)")
		}
		// A project that loads lists its up options.
		var project = ToolTestProject(app: URL(fileURLWithPath: "/nonexistent.app"))
		project.upOptions = [HeadlessUpOption("flag", help: "A flag.") { _, _ in }]
		let output = OutputLines()
		let environment = HeadlessToolEnvironment(processes: processes, isProcessRunning: { _ in true }, write: output.write)
		try await HeadlessTool.run(["help"], project: project, environment: environment)
		XCTAssertTrue(output.lines.joined(separator: "\n").contains("--flag <value>"), "\(output.lines)")
		do {
			try await HeadlessTool.run(["down"], project: try unloadable(), environment: environment)
			XCTFail("down ran without a project")
		} catch {
			XCTAssertEqual("\(error)", "no headless.json here")
			XCTAssertEqual(HeadlessTool.exitCode(for: error), 64)
		}
		XCTAssertEqual(processes.calls, [])
	}

	func testExitCodesAndWhichErrorsAreAlreadyReported() {
		XCTAssertEqual(HeadlessTool.exitCode(for: HeadlessUsageError("x")), 64)
		XCTAssertEqual(HeadlessTool.message(for: HeadlessUsageError("x")), "x")
		XCTAssertEqual(HeadlessTool.exitCode(for: Refused()), 1)
		XCTAssertNotNil(HeadlessTool.message(for: Refused()))
		XCTAssertEqual(HeadlessTool.exitCode(for: HeadlessTool.Reported()), 1)
		XCTAssertNil(HeadlessTool.message(for: HeadlessTool.Reported()), "a failure the command printed is not printed again")
	}
}

// MARK: - Project file and defaults

final class HeadlessProjectFileTests: XCTestCase {

	private var directory: URL!

	override func setUpWithError() throws {
		directory = try temporaryDirectory()
	}

	override func tearDownWithError() throws {
		try? FileManager.default.removeItem(at: directory) // Best-effort cleanup of a temp directory.
	}

	private func write(_ json: String) throws {
		try Data(json.utf8).write(to: directory.appendingPathComponent(HeadlessProjectFile.fileName))
	}

	private func assertUsageError(file: StaticString = #filePath, line: UInt = #line, containing text: String) {
		XCTAssertThrowsError(try HeadlessProjectFile.load(from: directory), file: file, line: line) { error in
			XCTAssertTrue(error is HeadlessUsageError, "\(error)", file: file, line: line)
			XCTAssertTrue("\(error)".contains(text), "\(error)", file: file, line: line)
		}
	}

	func testEveryKeyDecodesAndPathsResolveAgainstTheFilesDirectory() throws {
		try write(#"""
		{ "app": "build/App.app", "build": ["make", "id={destination}"], "bundleIdentifier": "com.example.app",
		  "devicePrefix": "demo-", "scenarios": "Scenarios", "map": "/abs/map.json" }
		"""#)
		let project = try HeadlessProjectFile.load(from: directory)
		XCTAssertEqual(project.app.path, directory.appendingPathComponent("build/App.app").standardizedFileURL.path)
		XCTAssertEqual(try project.bundleIdentifier, "com.example.app")
		XCTAssertEqual(project.devicePrefix, "demo-")
		XCTAssertEqual(project.scenariosDirectory.path, directory.appendingPathComponent("Scenarios").standardizedFileURL.path)
		XCTAssertEqual(project.navigationMap?.path, "/abs/map.json")
		XCTAssertEqual(project.invocation, "headless")
	}

	func testDefaultsForAbsentKeys() throws {
		try write(#"{ "app": "App.app" }"#)
		let project = try HeadlessProjectFile.load(from: directory)
		XCTAssertEqual(project.devicePrefix, "headless-")
		XCTAssertEqual(project.scenariosDirectory.lastPathComponent, "HeadlessScenarios")
		XCTAssertNil(project.navigationMap)
		XCTAssertThrowsError(try project.bundleIdentifier, "no Info.plist to read it from")
	}

	func testUnknownKeysMissingAppAndMissingFileAreUsageErrors() throws {
		assertUsageError(containing: "no headless.json in")
		try write(#"{ "app": "App.app", "scheme": "x" }"#)
		assertUsageError(containing: "unknown key(s) scheme")
		try write(#"{ "build": ["make"] }"#)
		assertUsageError(containing: "\"app\" is required")
		try write(#"{ "app": "App.app", "build": [] }"#)
		assertUsageError(containing: "\"build\" must name a program")
		try write(#"{ "app": 3 }"#)
		assertUsageError(containing: "is not a usable headless.json")
	}

	/// "stepTimeout" is seconds; absent, a `wait` at the session's ceiling still answers in the app.
	func testTheStepTimeoutIsSecondsAndDefaultsToTheLongestWaitAndAMinute() throws {
		try write(#"{ "app": "App.app" }"#)
		XCTAssertEqual(try HeadlessProjectFile.load(from: directory).stepTimeout, .seconds(660))
		XCTAssertEqual(HeadlessProjectDefaults.stepTimeout, HeadlessSession.maximumWaitTimeout + .seconds(60))
		XCTAssertEqual(ToolTestDefaultProject(app: directory).stepTimeout, .seconds(660), "the protocol's default")
		try write(#"{ "app": "App.app", "stepTimeout": 45 }"#)
		XCTAssertEqual(try HeadlessProjectFile.load(from: directory).stepTimeout, .seconds(45))
		try write(#"{ "app": "App.app", "stepTimeout": 0.5 }"#)
		XCTAssertEqual(try HeadlessProjectFile.load(from: directory).stepTimeout, .milliseconds(500))
		for value in ["0", "-3", #""30""#, "true", "null", "86401", "[30]"] {
			try write(#"{ "app": "App.app", "stepTimeout": \#(value) }"#)
			assertUsageError(containing: #""stepTimeout" must be a number of seconds above 0 and at most 86400"#)
		}
		XCTAssertEqual(HeadlessProjectDefaults.seconds(.seconds(660)), "660 s")
		XCTAssertEqual(HeadlessProjectDefaults.seconds(.milliseconds(300)), "0.3 s")
	}

	// MARK: Project-wide launch block

	private func writeFixture() throws {
		try FileManager.default.createDirectory(at: directory.appendingPathComponent("Fixtures"), withIntermediateDirectories: true)
		try Data("fixture".utf8).write(to: directory.appendingPathComponent("Fixtures/items.json"))
	}

	/// A field the scenario leaves out is the project's; one it has replaces the project's whole.
	func testALaunchFieldIsInheritedWhenAbsentAndReplacedWholeWhenPresent() throws {
		try writeFixture()
		try write(#"""
		{ "app": "App.app",
		  "launch": { "arguments": ["-backend", "fixture"], "environment": { "MODE": "fixture", "REGION": "eu" },
		              "stage": { "Documents/items.json": "Fixtures/items.json" } } }
		"""#)
		let project = try HeadlessProjectFile.load(from: directory)

		let inherited = try project.prepareLaunch([:])
		XCTAssertEqual(inherited.arguments, ["-backend", "fixture"])
		XCTAssertEqual(inherited.environment, ["MODE": "fixture", "REGION": "eu"])
		XCTAssertNotNil(inherited.stage)

		// Whole: the scenario's one variable is the environment, not an addition to the project's two.
		let replaced = try project.prepareLaunch(["arguments": ["-verbose"], "environment": ["MODE": "live"]])
		XCTAssertEqual(replaced.arguments, ["-verbose"])
		XCTAssertEqual(replaced.environment, ["MODE": "live"])
		XCTAssertNotNil(replaced.stage, "a field the scenario leaves out is still the project's")

		// Empty is present: how a scenario opts out.
		let cleared = try project.prepareLaunch(["arguments": [], "environment": [:], "stage": [:]])
		XCTAssertEqual(cleared.arguments, [])
		XCTAssertEqual(cleared.environment, [:])
		XCTAssertNil(cleared.stage, "an empty stage stages nothing")

		XCTAssertEqual(project.effectiveLaunch(["stage": [:]]), [
			"arguments": ["-backend", "fixture"], "environment": ["MODE": "fixture", "REGION": "eu"], "stage": [:]
		])
	}

	func testWithoutAProjectBlockAScenariosBlockIsTheWholeBlock() throws {
		try write(#"{ "app": "App.app" }"#)
		let project = try HeadlessProjectFile.load(from: directory)
		XCTAssertEqual(project.effectiveLaunch(["arguments": ["-a"]]), ["arguments": ["-a"]])
		XCTAssertNil(project.printedLaunch([:]), "nothing to print")
	}

	/// What `up` prints never holds a variable's value.
	func testThePrintedBlockNamesTheEnvironmentWithoutItsValues() throws {
		try write(#"{ "app": "App.app", "launch": { "arguments": ["-a"], "environment": { "TOKEN": "s3cret", "API_URL": "http://localhost:1" } } }"#)
		let project = try HeadlessProjectFile.load(from: directory)
		let printed = try XCTUnwrap(project.printedLaunch([:]))
		XCTAssertEqual(printed, ["arguments": ["-a"], "environment": ["API_URL", "TOKEN"]])
		XCTAssertFalse(printed.jsonString.contains("s3cret"), printed.jsonString)
		XCTAssertEqual(project.printedLaunch(["environment": ["OTHER": "x"]]), ["arguments": ["-a"], "environment": ["OTHER"]])
	}

	/// A launch block holds an environment's values, so no message about a malformed one quotes
	/// what it was given: it names the field and what was found there.
	func testAMalformedLaunchBlockIsReportedWithoutItsValues() throws {
		try FileManager.default.createDirectory(at: directory.appendingPathComponent("Fixtures"), withIntermediateDirectories: true)
		let blocks = [
			#"[ { "environment": { "API_TOKEN": "s3cret" } } ]"#,
			#""s3cret""#,
			#"{ "environment": [ "API_TOKEN=s3cret" ] }"#,
			#"{ "environment": "API_TOKEN=s3cret" }"#,
			#"{ "environment": { "API_TOKEN": [ "s3cret" ] } }"#,
			#"{ "environment": { "API_TOKEN": { "value": "s3cret" } } }"#,
			#"{ "environment": { "API_TOKEN=s3cret": "" } }"#,
			#"{ "environment": { "API_TOKEN": "s3cret\u0000" } }"#,
			#"{ "arguments": "-token s3cret" }"#,
			#"{ "arguments": [ "-token", [ "s3cret" ] ] }"#,
			#"{ "arguments": [ "-token", "s3cret\u0000" ] }"#,
			#"{ "privacy": "s3cret" }"#,
			#"{ "privacy": [ { "s3cret": true } ] }"#,
			#"{ "privacy": [ "-s3cret" ] }"#,
			#"{ "stage": "s3cret" }"#,
			#"{ "stage": [ "s3cret" ] }"#,
			#"{ "stage": { "Documents/a.json": [ "s3cret" ] } }"#
		]
		for block in blocks {
			try write(#"{ "app": "App.app", "launch": \#(block) }"#)
			XCTAssertThrowsError(try HeadlessProjectFile.load(from: directory), block) { error in
				XCTAssertTrue(error is HeadlessUsageError, "\(block): \(error)")
				XCTAssertTrue("\(error)".contains(#""launch""#), "names the key: \(error)")
				XCTAssertFalse("\(error)".contains("s3cret"), "\(block): \(error)")
			}
			// The same block as a scenario's, read at launch.
			try write(#"{ "app": "App.app" }"#)
			let options = try HeadlessCoding.makeDecoder().decode(JSONValue.self, from: Data(block.utf8))
			XCTAssertThrowsError(try HeadlessProjectFile.load(from: directory).prepareLaunch(options), block) { error in
				XCTAssertFalse("\(error)".contains("s3cret"), "\(block): \(error)")
			}
		}
		try write(#"{ "app": "App.app", "launch": [ { "environment": { "API_TOKEN": "s3cret" } } ] }"#)
		assertUsageError(containing: #""launch" must be an object: the launch block every launch starts from, got an array"#)
		try write(#"{ "app": "App.app", "launch": { "environment": { "MODE": "x", "API_TOKEN": 5 } } }"#)
		assertUsageError(containing: #""launch": environment: the value of API_TOKEN must be a string, got a number"#)
		try write(#"{ "app": "App.app", "launch": { "stage": { "Documents/a.json": 5 } } }"#)
		assertUsageError(containing: "the source must be a string")
	}

	/// `privacy` in the project's block is every launch's, and `[]` is how a scenario opts out.
	func testAProjectWidePrivacyListIsInheritedAndReplacedWhole() throws {
		try write(#"{ "app": "App.app", "launch": { "privacy": ["location", "photos"] } }"#)
		let project = try HeadlessProjectFile.load(from: directory)
		XCTAssertEqual(try project.prepareLaunch([:]).privacy, ["location", "photos"])
		XCTAssertEqual(try project.prepareLaunch(["arguments": ["-a"]]).privacy, ["location", "photos"])
		XCTAssertEqual(try project.prepareLaunch(["privacy": ["contacts"]]).privacy, ["contacts"], "whole, not one more")
		XCTAssertEqual(try project.prepareLaunch(["privacy": []]).privacy, [])
		XCTAssertEqual(project.printedLaunch([:]), ["privacy": ["location", "photos"]])
		try write(#"{ "app": "App.app", "launch": { "privacy": ["-all"] } }"#)
		assertUsageError(containing: #""launch": privacy[0] is not a service name"#)
	}

	/// The defaults are checked when the file is read: before a build, not at the first launch.
	func testAProjectBlockThatCannotBeUsedIsAUsageErrorAtLoad() throws {
		try write(#"{ "app": "App.app", "launch": ["-a"] }"#)
		assertUsageError(containing: #""launch" must be an object"#)
		try write(#"{ "app": "App.app", "launch": { "flags": {} } }"#)
		assertUsageError(containing: #""launch": unknown launch option(s): flags"#)
		try write(#"{ "app": "App.app", "launch": { "arguments": "-a" } }"#)
		assertUsageError(containing: #""launch": arguments must be an array of strings"#)
		try write(#"{ "app": "App.app", "launch": { "environment": { "A=B": "x" } } }"#)
		assertUsageError(containing: #""launch": environment: a variable's name must be non-empty"#)
		try write(#"{ "app": "App.app", "launch": { "stage": { "Documents/items.json": "Fixtures/missing.json" } } }"#)
		assertUsageError(containing: #""launch": launch stage: "Documents/items.json": the source"#)
		try write(#"{ "app": "App.app", "launch": { "arguments": ["-interface", "gui"] } }"#)
		assertUsageError(containing: "launch arguments must not include -interface")
	}

	func testTheDestinationPlaceholderIsReplacedInEveryElement() {
		XCTAssertEqual(
			HeadlessProjectFile.substitute(["xcodebuild", "-destination", "id={destination}", "{destination}{destination}"], destination: "U-1"),
			["xcodebuild", "-destination", "id=U-1", "U-1U-1"]
		)
	}

	func testTheBuildInheritsTheEnvironmentButNotTheHostsSysrootAndPaths() {
		let inherited = ["PATH": "/usr/bin", "HOME": "/Users/me", "SDKROOT": "/macOS.sdk", "CPATH": "/inc", "LIBRARY_PATH": "/lib", "DEVELOPER_DIR": "/X.app"]
		XCTAssertEqual(
			HeadlessProjectFile.buildEnvironment(from: inherited),
			["PATH": "/usr/bin", "HOME": "/Users/me", "DEVELOPER_DIR": "/X.app"]
		)
		XCTAssertEqual(HeadlessProjectFile.buildEnvironment(from: ["PATH": "/usr/bin"]), ["PATH": "/usr/bin"])
	}

	func testBuildRunsTheCommandAndResolvesTheDestinationOnlyWhenNamed() async throws {
		try write(#"{ "app": "App.app", "build": ["sh", "-c", "test \"$0\" = U-1 || exit 9; exit 3", "{destination}"] }"#)
		var asked = 0
		do {
			try await HeadlessProjectFile.load(from: directory).build(destination: { asked += 1; return "U-1" })
			XCTFail("a failing build succeeded")
		} catch {
			XCTAssertEqual("\(error)", "build failed with exit code 3", "the UDID reached the command")
		}
		XCTAssertEqual(asked, 1)

		try write(#"{ "app": "App.app", "build": ["true"] }"#)
		try await HeadlessProjectFile.load(from: directory).build(destination: { XCTFail("resolved a destination nothing uses"); return "" })

		try write(#"{ "app": "App.app" }"#)
		do {
			try await HeadlessProjectFile.load(from: directory).build(destination: { "" })
			XCTFail("built without a build command")
		} catch {
			XCTAssertTrue(error is HeadlessUsageError, "\(error)")
		}
	}

	func testDefaultBundleIdentifierIsReadFromTheAppsInfoPlist() throws {
		let app = directory.appendingPathComponent("App.app", isDirectory: true)
		try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
		let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.example.fromplist"], format: .xml, options: 0)
		try plist.write(to: app.appendingPathComponent("Info.plist"))
		XCTAssertEqual(try ToolTestDefaultProject(app: app).bundleIdentifier, "com.example.fromplist")
		XCTAssertThrowsError(try ToolTestDefaultProject(app: directory.appendingPathComponent("Missing.app")).bundleIdentifier)
	}

	func testDefaultPrepareLaunchAcceptsOnlyArguments() throws {
		let project = ToolTestDefaultProject(app: directory)
		XCTAssertEqual(try project.prepareLaunch([:]).arguments, [])
		XCTAssertNil(try project.prepareLaunch([:]).stage, "nothing to stage: the container is never looked up")
		XCTAssertEqual(try project.prepareLaunch(["arguments": ["-a", "1"]]).arguments, ["-a", "1"])
		XCTAssertThrowsError(try project.prepareLaunch(["arguments": ["-a", 1]]))
		XCTAssertThrowsError(try project.prepareLaunch(["arguments": "-a"]))
		XCTAssertThrowsError(try project.prepareLaunch(["flags": [:]]))
		XCTAssertThrowsError(try project.prepareLaunch(["-a"]))
	}

	func testDefaultPrepareLaunchAcceptsAnEnvironmentOfStrings() throws {
		let project = ToolTestDefaultProject(app: directory)
		let preparation = try project.prepareLaunch(["arguments": ["-a"], "environment": ["API_URL": "http://localhost:1", "EMPTY": ""]])
		XCTAssertEqual(preparation.environment, ["API_URL": "http://localhost:1", "EMPTY": ""])
		XCTAssertEqual(preparation.arguments, ["-a"])
		XCTAssertEqual(try project.prepareLaunch([:]).environment, [:])
		XCTAssertEqual(HeadlessLaunchPreparation(arguments: ["-a"]).environment, [:])
		XCTAssertEqual(HeadlessLaunchPreparation(environment: ["A": "1"]).environment, ["A": "1"])
		func assertRefused(_ options: JSONValue, containing text: String, line: UInt = #line) {
			XCTAssertThrowsError(try project.prepareLaunch(options), line: line) { error in
				XCTAssertTrue("\(error)".contains(text), "\(error)", line: line)
			}
		}
		assertRefused(["environment": ["A": 1]], containing: "environment: the value of A must be a string, got a number")
		assertRefused(["environment": ["A": ["x"]]], containing: "environment: the value of A must be a string, got an array")
		assertRefused(["environment": ["A=B"]], containing: "environment must be an object")
		assertRefused(["environment": ["": "x"]], containing: "environment: a variable's name must be non-empty")
		assertRefused(["environment": ["A=B": "x"]], containing: #"a variable's name must be non-empty and must not contain "=""#)
		assertRefused(["flags": [:]], containing: #"only "arguments", "environment" and "privacy" are accepted"#)
		// A NUL ends a name, a value and an argument where the process receives them.
		assertRefused(["environment": ["A\0B": "x"]], containing: #"must not contain "=" or a NUL character"#)
		assertRefused(["environment": ["A": "x\0y"]], containing: "environment: the value of A must not contain a NUL character")
		assertRefused(["arguments": ["-a", "x\0y"]], containing: "arguments[1] must not contain a NUL character")
		assertRefused(["arguments": ["-a", 1]], containing: "arguments[1] must be a string, got a number")
		assertRefused(["arguments": "-a"], containing: "arguments must be an array of strings, got a string")
		assertRefused(["arguments": ["x\0y"]], containing: "must not contain a NUL character")
	}

	/// `privacy` is a list of `simctl`'s service names; only its shape is judged here.
	func testDefaultPrepareLaunchAcceptsPrivacyServicesByShape() throws {
		let project = ToolTestDefaultProject(app: directory)
		XCTAssertEqual(try project.prepareLaunch([:]).privacy, [])
		XCTAssertEqual(try project.prepareLaunch(["privacy": ["location", "photos-add"]]).privacy, ["location", "photos-add"])
		XCTAssertEqual(try project.prepareLaunch(["privacy": []]).privacy, [])
		XCTAssertEqual(try project.prepareLaunch(["privacy": ["teleport"]]).privacy, ["teleport"], "whether it is a service is simctl's to say")
		XCTAssertEqual(HeadlessLaunchPreparation(arguments: ["-a"]).privacy, [])
		func assertRefused(_ options: JSONValue, containing text: String, line: UInt = #line) {
			XCTAssertThrowsError(try project.prepareLaunch(options), line: line) { error in
				XCTAssertTrue("\(error)".contains(text), "\(error)", line: line)
			}
		}
		assertRefused(["privacy": "location"], containing: #"privacy must be an array of service names, such as ["location"], got a string"#)
		assertRefused(["privacy": ["location": true]], containing: "privacy must be an array of service names")
		assertRefused(["privacy": [1]], containing: "privacy[0] must be a string, got a number")
		assertRefused(["privacy": [""]], containing: "privacy[0] is not a service name")
		assertRefused(["privacy": ["location", "--help"]], containing: "privacy[1] is not a service name")
		assertRefused(["privacy": ["loc\0ation"]], containing: "is not a service name")
	}
}

/// A project that relies on every default.
private struct ToolTestDefaultProject: HeadlessProject {
	let app: URL
	/// Set where the bundle has no Info.plist to read it from.
	var bundle: String?

	var bundleIdentifier: String {
		get throws { try bundle ?? HeadlessProjectDefaults.bundleIdentifier(of: app) }
	}
}

// MARK: - Quiet builds

/// `test` keeps a `headless.json` build quiet unless it fails; `build` passes it through.
@MainActor
final class HeadlessQuietBuildTests: XCTestCase {

	private var directory: URL!

	override func setUp() async throws {
		directory = try temporaryDirectory()
	}

	override func tearDown() async throws {
		try? FileManager.default.removeItem(at: directory) // Best-effort cleanup of a temp directory.
	}

	private func write(_ json: String) throws {
		try Data(json.utf8).write(to: directory.appendingPathComponent(HeadlessProjectFile.fileName))
	}

	/// Runs `body` with this process's standard output — which a child inherits — sent to a file,
	/// and returns what was written there.
	private func capturingStandardOutput(_ body: () async throws -> Void) async throws -> String {
		let file = directory.appendingPathComponent("stdout-\(UUID().uuidString).txt")
		XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: nil))
		let handle = try FileHandle(forWritingTo: file)
		fflush(stdout)
		let saved = dup(STDOUT_FILENO)
		dup2(handle.fileDescriptor, STDOUT_FILENO)
		defer {
			fflush(stdout)
			dup2(saved, STDOUT_FILENO)
			close(saved)
			try? handle.close()
		}
		try await body()
		fflush(stdout)
		return String(decoding: try Data(contentsOf: file), as: UTF8.self)
	}

	private func writeScenario() throws -> String {
		let file = directory.appendingPathComponent("good.json")
		try Data(#"{ "schemaVersion": 1, "name": "good", "installations": { "a": {} }, "steps": [ { "perform": { "action": "increment" } } ] }"#.utf8).write(to: file)
		return file.path
	}

	private func toolEnvironment(_ output: OutputLines) -> HeadlessToolEnvironment {
		var environment = HeadlessToolEnvironment(processes: FakeProcesses { _ in deviceList([]) }, isProcessRunning: { _ in true }, write: output.write)
		environment.scenarioLauncher = FakeLauncher()
		return environment
	}

	func testTestKeepsASuccessfulBuildQuietAndBuildStaysVerbose() async throws {
		try write(#"{ "app": "App.app", "build": ["sh", "-c", "echo build-says-out; echo build-says-err >&2"] }"#)
		let scenario = try writeScenario()
		let project = try HeadlessProjectFile.load(from: directory)
		let output = OutputLines()
		let environment = toolEnvironment(output)
		let passedThrough = try await capturingStandardOutput {
			try await HeadlessTool.run(["test", scenario], project: project, environment: environment)
		}
		XCTAssertFalse(passedThrough.contains("build-says"), "the build's output went to a file: \(passedThrough)")
		XCTAssertTrue(output.lines.contains("Building…"), "\(output.lines)")
		XCTAssertFalse(output.lines.contains { $0.contains("build-says") }, "a build that succeeds prints nothing: \(output.lines)")
		XCTAssertEqual(output.lines.last, "All 1 scenario(s) passed.")

		let verbose = OutputLines()
		let verboseEnvironment = toolEnvironment(verbose)
		let shown = try await capturingStandardOutput {
			try await HeadlessTool.run(["build"], project: project, environment: verboseEnvironment)
		}
		XCTAssertTrue(shown.contains("build-says-out"), "`build` passes its output through: \(shown)")
		XCTAssertEqual(verbose.lines, [], "and announces nothing")
	}

	/// Real git repositories under `checkouts`: `Clean` (one untracked file, which does not count),
	/// `Rewritten` (two tracked files changed), and `NoGit`, not a checkout of its own.
	private func plantCheckouts(in checkouts: URL) throws {
		func git(_ arguments: String..., in checkout: URL) throws {
			_ = try SystemProcesses().run(executable: "/usr/bin/git", arguments: ["-C", checkout.path] + arguments)
		}
		for name in ["Clean", "Rewritten"] {
			let checkout = checkouts.appendingPathComponent(name, isDirectory: true)
			try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
			try Data("let a = 1\n".utf8).write(to: checkout.appendingPathComponent("A.swift"))
			try Data("let b = 1\n".utf8).write(to: checkout.appendingPathComponent("B.swift"))
			try git("init", "-q", in: checkout)
			try git("add", ".", in: checkout)
			try git("-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "x", in: checkout)
		}
		try Data("let a = 2\n".utf8).write(to: checkouts.appendingPathComponent("Rewritten/A.swift"))
		try Data("let b = 2\n".utf8).write(to: checkouts.appendingPathComponent("Rewritten/B.swift"))
		try Data("untracked\n".utf8).write(to: checkouts.appendingPathComponent("Clean/New.swift"))
		// Not a checkout of its own: git would read an enclosing repository.
		try FileManager.default.createDirectory(at: checkouts.appendingPathComponent("NoGit"), withIntermediateDirectories: true)
	}

	/// The warning for `plantCheckouts`' `Rewritten`.
	private func rewrittenWarning(in checkouts: URL) -> String {
		let checkout = checkouts.appendingPathComponent("Rewritten").standardizedFileURL.path
		return "warning: the package checkout Rewritten has 2 modified files, which the build uses as they are: "
			+ "a build phase may have rewritten the checkout (a lint or format step such as `swiftlint --fix` that does not exclude \(checkouts.standardizedFileURL.path)). "
			+ "`git -C \(checkout) status` lists the changes; `git -C \(checkout) checkout .` undoes them"
	}

	/// A package checkout in the build's own derived data that something rewrote is named before
	/// the build, by `build` and by `test`; a clean one, and a directory without its own `.git`,
	/// are not. The checkouts are real git repositories, read by real git.
	func testABuildWarnsOfModifiedPackageCheckoutsFirst() async throws {
		let checkouts = directory.appendingPathComponent("dd/SourcePackages/checkouts", isDirectory: true)
		try plantCheckouts(in: checkouts)
		try write(#"{ "app": "App.app", "build": ["sh", "-c", "echo built", "-derivedDataPath", "dd"] }"#)
		let scenario = try writeScenario()
		let project = try HeadlessProjectFile.load(from: directory)
		let warning = rewrittenWarning(in: checkouts)
		func environment(_ output: OutputLines) -> HeadlessToolEnvironment {
			var environment = HeadlessToolEnvironment(processes: FakeProcesses { _ in deviceList([]) }, isProcessRunning: { _ in true }, write: output.write)
			environment.scenarioLauncher = FakeLauncher()
			return environment
		}

		let built = OutputLines()
		_ = try await capturingStandardOutput {
			try await HeadlessTool.run(["build"], project: project, environment: environment(built))
		}
		XCTAssertEqual(built.lines, [warning])

		let tested = OutputLines()
		_ = try await capturingStandardOutput {
			try await HeadlessTool.run(["test", scenario], project: project, environment: environment(tested))
		}
		let building = try XCTUnwrap(tested.lines.firstIndex(of: "Building…"), "\(tested.lines)")
		XCTAssertEqual(tested.lines.filter { $0.hasPrefix("warning:") }, [warning])
		XCTAssertEqual(tested.lines.firstIndex(of: warning), building - 1, "just before the build")

		// The cloned packages' own directory, when the build names one, is where the checkouts are.
		XCTAssertEqual(
			HeadlessProjectFile.checkoutsDirectory(of: ["xcodebuild", "-derivedDataPath", "dd", "-clonedSourcePackagesDirPath", "/tmp/sp"], in: directory)?.path,
			"/tmp/sp/checkouts"
		)
		XCTAssertNil(HeadlessProjectFile.checkoutsDirectory(of: ["xcodebuild", "build"], in: directory), "Xcode's shared DerivedData is not the tool's")
		XCTAssertNil(HeadlessProjectFile.checkoutsDirectory(of: ["xcodebuild", "-derivedDataPath"], in: directory))
	}

	/// The scan reads the argv the build runs: a `-derivedDataPath` that names `{destination}` is
	/// looked at under the device's UDID, and the destination is resolved once for both.
	func testTheCheckoutScanReadsTheBuildsResolvedArguments() async throws {
		let checkouts = directory.appendingPathComponent(".build/U-1/SourcePackages/checkouts", isDirectory: true)
		try plantCheckouts(in: checkouts)
		try write(#"{ "app": "App.app", "build": ["sh", "-c", "echo built", "-derivedDataPath", ".build/{destination}"] }"#)
		let project = try HeadlessProjectFile.load(from: directory)
		let processes = FakeProcesses { arguments in
			arguments.dropFirst().first == "list" ? deviceList([("headless-a", "U-1")]) : Data()
		}
		let output = OutputLines()
		let shown = try await capturingStandardOutput {
			try await HeadlessTool.run(["build"], project: project, environment: HeadlessToolEnvironment(processes: processes, isProcessRunning: { _ in true }, write: output.write))
		}
		XCTAssertEqual(output.lines, [rewrittenWarning(in: checkouts)])
		XCTAssertTrue(shown.contains("built"), "the build ran: \(shown)")
		XCTAssertEqual(processes.simctl.filter { $0.first == "list" }.count, 1, "the destination, resolved once: \(processes.simctl)")
	}

	/// A `git` that does not answer holds the build up for the scan's budget only: it is
	/// terminated, the build goes ahead, and a line says what was not looked at. It is asked with
	/// `--no-optional-locks`. The stand-in is a script that records its arguments and sleeps.
	func testTheCheckoutScanHasABudgetAndNeverStopsTheBuild() async throws {
		let checkouts = directory.appendingPathComponent("dd/SourcePackages/checkouts", isDirectory: true)
		try plantCheckouts(in: checkouts)
		let stalled = directory.appendingPathComponent("stalled-git")
		let pidFile = directory.appendingPathComponent("git.pid")
		let argumentsFile = directory.appendingPathComponent("git.arguments")
		try Data("#!/bin/sh\necho \"$@\" > '\(argumentsFile.path)'\necho $$ > '\(pidFile.path)'\nexec sleep 30\n".utf8).write(to: stalled)
		try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stalled.path)
		try write(#"{ "app": "App.app", "build": ["sh", "-c", "echo built", "-derivedDataPath", "dd"] }"#)
		let project = try HeadlessProjectFile.load(from: directory)
		let output = OutputLines()
		var environment = HeadlessToolEnvironment(processes: FakeProcesses { _ in deviceList([]) }, isProcessRunning: { _ in true }, write: output.write)
		environment.checkoutScan = CheckoutScan(git: stalled.path, budget: .milliseconds(300))
		let clock = ContinuousClock()
		let started = clock.now
		let shown = try await capturingStandardOutput {
			try await HeadlessTool.run(["build"], project: project, environment: environment)
		}
		XCTAssertLessThan(clock.now - started, .seconds(5), "the build did not wait for git")
		XCTAssertTrue(shown.contains("built"), "the build ran: \(shown)")
		XCTAssertEqual(output.lines, ["warning: 3 of 3 package checkouts in \(checkouts.standardizedFileURL.path) were not looked at for modified files within 0.3 seconds; the build goes ahead"])
		let pid = try XCTUnwrap(Int32(String(decoding: Data(contentsOf: pidFile), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
		XCTAssertTrue(kill(pid, 0) != 0 && errno == ESRCH, "the overdue git was terminated")
		XCTAssertTrue(String(decoding: try Data(contentsOf: argumentsFile), as: UTF8.self).hasPrefix("--no-optional-locks -C "))
	}

	func testTestPrintsTheWholeBuildOutputWhenTheBuildFails() async throws {
		try write(#"{ "app": "App.app", "build": ["sh", "-c", "echo build-says-out; echo build-says-err >&2; exit 3"] }"#)
		let scenario = try writeScenario()
		let project = try HeadlessProjectFile.load(from: directory)
		let output = OutputLines()
		let environment = toolEnvironment(output)
		let passedThrough = try await capturingStandardOutput {
			do {
				try await HeadlessTool.run(["test", scenario], project: project, environment: environment)
				XCTFail("a failing build ran the scenarios")
			} catch {
				XCTAssertEqual(HeadlessTool.message(for: error), "build failed with exit code 3")
			}
		}
		XCTAssertFalse(passedThrough.contains("build-says"), passedThrough)
		XCTAssertEqual(Array(output.lines.suffix(2)), ["Building…", "build-says-out\nbuild-says-err"], "the output, whole, then the failure is thrown")
	}

	/// A project with its own `build` is its own code: nothing is announced or captured for it.
	func testTestLeavesACustomProjectsBuildAsItIs() async throws {
		let scenario = try writeScenario()
		let output = OutputLines()
		let environment = toolEnvironment(output)
		try await HeadlessTool.run(["test", scenario], project: ToolTestProject(app: directory), environment: environment)
		XCTAssertFalse(output.lines.contains("Building…"), "\(output.lines)")
		XCTAssertEqual(output.lines.last, "All 1 scenario(s) passed.")
	}
}

// MARK: - Devices and launching

@MainActor
final class HeadlessSimulatorTests: XCTestCase {

	private var directory: URL!
	private var server: HeadlessServer?

	override func setUp() async throws {
		directory = try temporaryDirectory()
	}

	override func tearDown() async throws {
		// A handler still waiting must not outlive its test.
		hung?.release()
		hung = nil
		peer?.stop()
		peer = nil
		server?.stop()
		server = nil
		try? FileManager.default.removeItem(at: directory) // Best-effort cleanup of a temp directory.
	}

	private func environment(_ processes: FakeProcesses, _ output: OutputLines = OutputLines()) -> HeadlessToolEnvironment {
		HeadlessToolEnvironment(processes: processes, isProcessRunning: { _ in true }, write: output.write, settlingDelay: .zero)
	}

	func testDevicePrefixMustBeNonEmptyAndEndWithADash() {
		for prefix in ["", "headless", "-x"] {
			XCTAssertThrowsError(try HeadlessSimulator.checkedPrefix(prefix)) { XCTAssertTrue($0 is HeadlessUsageError, "\($0)") }
		}
		var project = ToolTestProject(app: directory)
		project.devicePrefix = "demo"
		XCTAssertThrowsError(try HeadlessSimulator(installation: "a", project: project, environment: environment(FakeProcesses()))) {
			XCTAssertTrue($0 is HeadlessUsageError, "\($0)")
		}
	}

	func testDeviceNamesArePrefixPlusAValidInstallation() throws {
		XCTAssertEqual(try HeadlessSimulator.deviceName(for: "a", prefix: "demo-"), "demo-a")
		XCTAssertEqual(try HeadlessSimulator.deviceName(for: "run-2", prefix: "headless-"), "headless-run-2")
		for invalid in ["", "-a", "A", "a b", "a_b", String(repeating: "a", count: 41)] {
			XCTAssertThrowsError(try HeadlessSimulator.deviceName(for: invalid, prefix: "headless-"), invalid) {
				XCTAssertTrue($0 is HeadlessSimulator.InvalidName, "\($0)")
			}
		}
		XCTAssertTrue(HeadlessSimulator.isToolDevice(named: "headless-a", prefix: "headless-"))
		XCTAssertFalse(HeadlessSimulator.isToolDevice(named: "headless-", prefix: "headless-"))
		XCTAssertFalse(HeadlessSimulator.isToolDevice(named: "other-a", prefix: "headless-"))
	}

	func testABuildThatFailsBeforeAskingForItsDestinationTouchesNoDevice() async throws {
		let processes = FakeProcesses { _ in deviceList([("headless-a", "UDID-A")]) }
		var project = ToolTestProject(app: directory)
		project.buildBody = { _ in throw Refused() }
		do {
			try await HeadlessTool.run(["build"], project: project, environment: environment(processes))
			XCTFail("the build succeeded")
		} catch {
			XCTAssertEqual(error as? Refused, Refused())
		}
		XCTAssertEqual(processes.calls, [], "no simctl call before the build asks for its destination")

		let destination = Destination()
		project.buildBody = { resolve in await destination.set(try await resolve()) }
		try await HeadlessTool.run(["build"], project: project, environment: environment(processes))
		let udid = await destination.value
		XCTAssertEqual(udid, "UDID-A")
		XCTAssertEqual(processes.simctl, [["list", "devices", "-j"]])
	}

	private nonisolated static let runtimes = #"{"runtimes":[{"identifier":"R-27","version":"27.0","platform":"iOS","isAvailable":true,"supportedDeviceTypes":[{"identifier":"D-phone","productFamily":"iPhone","minRuntimeVersion":1}]}]}"#

	func testDevicesResolveByExactNameAndAMissingOneIsCreatedUnderIt() async throws {
		let processes = FakeProcesses { arguments in
			switch Array(arguments.prefix(3)) {
			case ["simctl", "list", "devices"]: deviceList([("other-a", "OTHER"), ("headless-ab", "AB"), ("Headless-A", "CAPS")])
			case ["simctl", "list", "runtimes"]: Data(Self.runtimes.utf8)
			case ["xcodebuild", "-version", "-sdk"]: Data("27.0\n".utf8)
			case ["simctl", "create", "headless-a"]: Data("NEW-UDID\n".utf8)
			default: Data()
			}
		}
		let output = OutputLines()
		var environment = environment(processes)
		environment.writeError = output.write
		let simulator = try HeadlessSimulator(installation: "a", project: ToolTestProject(app: directory), environment: environment)
		XCTAssertEqual(try simulator.buildDestination(), "NEW-UDID")
		XCTAssertEqual(processes.simctl.last, ["create", "headless-a", "D-phone", "R-27"])
		XCTAssertEqual(output.lines, ["Created headless-a (NEW-UDID)"])

		// Shutting down finds none of the similarly named devices, and so touches none.
		try simulator.shutdown()
		XCTAssertFalse(processes.simctl.contains { $0.first == "shutdown" }, "\(processes.simctl)")
	}

	// MARK: Launching against a live server

	private nonisolated static let udid = "UDID-A"

	/// A fake `simctl` for installation `a`, whose `launch` publishes a live in-process server's
	/// endpoint in the fake data container, as the app would.
	private func launchingProcesses(_ application: any HeadlessApplication = CounterApp()) async throws -> (FakeProcesses, URL) {
		let server = HeadlessServer(session: HeadlessSession(application: application, pollInterval: .milliseconds(5)))
		self.server = server
		let endpoint = try await server.start()
		let published = try HeadlessCoding.makeEncoder().encode(endpoint)
		let container = directory.appendingPathComponent("container", isDirectory: true)
		try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
		let endpointFile = container.appendingPathComponent(HeadlessEndpoint.containerPath)
		let processes = FakeProcesses { arguments in
			switch arguments.dropFirst().first {
			case "list": return deviceList([("headless-a", Self.udid), ("headless-b", "UDID-B"), ("other-a", "OTHER")])
			case "get_app_container": return Data((container.path + "\n").utf8)
			case "launch":
				try FileManager.default.createDirectory(at: endpointFile.deletingLastPathComponent(), withIntermediateDirectories: true)
				try published.write(to: endpointFile)
				return Data("\(ToolTestProject.bundle): 4242\n".utf8)
			default: return Data()
			}
		}
		return (processes, directory.appendingPathComponent("App.app"))
	}

	private func makeApp(_ app: URL) throws {
		try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
	}

	func testInvalidInstallationDoesNotPreventOtherScenariosOrTheirReports() async throws {
		let (processes, app) = try await launchingProcesses()
		try makeApp(app)
		let reports = directory.appendingPathComponent("reports.json")
		var args = ["test", "--no-build", "--report", reports.path]
		for (name, installation) in [("invalid", "A"), ("valid", "a")] {
			let url = directory.appendingPathComponent(name + ".json")
			let scenario = Scenario(name: name, installations: [installation: Installation()], steps: [Step(expect: [.route("home")])])
			try JSONEncoder().encode(scenario).write(to: url)
			args.append(url.path)
		}
		do {
			try await HeadlessTool.run(args, project: ToolTestProject(app: app), environment: environment(processes))
			XCTFail("the invalid installation passed")
		} catch is HeadlessTool.Reported {}
		let results = try JSONDecoder().decode([ScenarioReport].self, from: Data(contentsOf: reports))
		XCTAssertEqual(results.map(\.scenario), ["invalid", "valid"])
		XCTAssertTrue(results.first?.setupFailure?.contains("not a usable installation name") == true)
		XCTAssertEqual(results.last?.passed, true)
	}

	func testUpKeepsDeviceReplacementMessagesOutOfItsJSON() async throws {
		let (launch, app) = try await launchingProcesses()
		try makeApp(app)
		let processes = FakeProcesses { arguments in
			switch Array(arguments.prefix(3)) {
			case ["simctl", "list", "devices"]:
				return Data(#"{"devices":{"old":[{"name":"headless-a","udid":"OLD","state":"Shutdown","isAvailable":false}]}}"#.utf8)
			case ["simctl", "list", "runtimes"]: return Data(Self.runtimes.utf8)
			case ["xcodebuild", "-version", "-sdk"]: return Data("27.0\n".utf8)
			case ["simctl", "create", "headless-a"]: return Data(Self.udid.utf8)
			default: return try launch.run(executable: "/usr/bin/xcrun", arguments: arguments)
			}
		}
		let output = OutputLines()
		let errors = OutputLines()
		var environment = environment(processes, output)
		environment.writeError = errors.write
		try await HeadlessTool.run(["up"], project: ToolTestProject(app: app), environment: environment)
		let stdout = Data(output.lines.joined(separator: "\n").utf8)
		XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: stdout).value(at: "/device"), "headless-a")
		XCTAssertEqual(errors.lines.map { $0.split(separator: " ").first }, ["Deleted", "Created"])
	}

	func testUpLaunchesWithTheProjectsArgumentsAndPrintsWhereTheAppIsWithoutItsToken() async throws {
		let (processes, app) = try await launchingProcesses()
		try makeApp(app)
		var project = ToolTestProject(app: app)
		project.upOptions = [HeadlessUpOption("arg", help: "An argument.", repeatable: true) { launch, value in
			launch["arguments"] = .array((launch["arguments"]?.arrayValue ?? []) + [.string(value)])
		}]
		let output = OutputLines()
		try await HeadlessTool.run(["up", "--arg", "-one", "--arg=1"], project: project, environment: environment(processes, output))
		XCTAssertEqual(output.lines.count, 1, "one JSON object: \(output.lines)")
		let line = try XCTUnwrap(output.lines.first)
		let printed = try HeadlessCoding.makeDecoder().decode(JSONValue.self, from: Data(line.utf8))
		let endpoint = try XCTUnwrap(server?.endpoint)
		XCTAssertEqual(printed, [
			"device": "headless-a",
			"endpoint": .string("\(endpoint.host):\(endpoint.port)"),
			"protocolVersion": .number(Double(HeadlessProtocol.version)),
			"routes": .number(Double(CounterApp.declaredMap.routes.count)),
			"metadata": ["app": "counter"]
		])
		XCTAssertEqual(line, printed.jsonString, "one line, keys sorted")
		XCTAssertFalse(line.contains(endpoint.token), "the token never leaves the tool: \(line)")
		let launch = try XCTUnwrap(processes.simctl.first { $0.first == "launch" })
		XCTAssertEqual(launch, ["launch", "--terminate-running-process", Self.udid, ToolTestProject.bundle]
			+ HeadlessLaunch(isRequested: true).arguments + ["-one", "1"])
		XCTAssertTrue(processes.simctl.contains(["install", Self.udid, app.path]))
		XCTAssertFalse(processes.simctl.contains { $0.first == "erase" }, "up keeps the installation's data")
		XCTAssertFalse(processes.calls.contains { $0.contains("OTHER") }, "another device is never touched")
	}

	// MARK: Project-wide launch block

	/// `headless.json` in the test's directory with `launch` as its project-wide block, a fixture to
	/// stage beside it, and an app that answers; the container the fake `simctl` reports.
	private func sharedLaunchProject(_ launch: String) async throws -> (project: HeadlessProjectFile, processes: FakeProcesses, container: URL) {
		let (processes, app) = try await launchingProcesses()
		try makeApp(app)
		try FileManager.default.createDirectory(at: directory.appendingPathComponent("Fixtures"), withIntermediateDirectories: true)
		try Data("fixture".utf8).write(to: directory.appendingPathComponent("Fixtures/items.json"))
		try Data(#"{ "app": "App.app", "bundleIdentifier": "\#(ToolTestProject.bundle)", "launch": \#(launch) }"#.utf8)
			.write(to: directory.appendingPathComponent(HeadlessProjectFile.fileName))
		return (try HeadlessProjectFile.load(from: directory), processes, directory.appendingPathComponent("container"))
	}

	private static let sharedLaunch = #"""
		{ "arguments": ["-backend", "fixture"], "environment": { "API_TOKEN": "s3cret" },
		  "stage": { "Documents/items.json": "Fixtures/items.json" } }
		"""#

	/// A bare `up` launches with the project's block, and prints it with the environment's names only.
	func testUpLaunchesWithTheProjectsBlockAndPrintsItWithoutEnvironmentValues() async throws {
		let (project, processes, container) = try await sharedLaunchProject(Self.sharedLaunch)
		let output = OutputLines()
		try await HeadlessTool.run(["up"], project: project, environment: environment(processes, output))
		XCTAssertEqual(try launchArguments(processes), ["-backend", "fixture"])
		XCTAssertEqual(processes.environments[try XCTUnwrap(processes.calls.lastIndex { $0.dropFirst(2).first == "launch" })], ["SIMCTL_CHILD_API_TOKEN": "s3cret"])
		XCTAssertEqual(try String(contentsOf: container.appendingPathComponent("Documents/items.json"), encoding: .utf8), "fixture")
		let line = try XCTUnwrap(output.lines.last)
		let printed = try HeadlessCoding.makeDecoder().decode(JSONValue.self, from: Data(line.utf8))
		XCTAssertEqual(printed.objectValue?["launch"], [
			"arguments": ["-backend", "fixture"], "environment": ["API_TOKEN"], "stage": ["Documents/items.json": "Fixtures/items.json"]
		])
		XCTAssertFalse(output.lines.joined().contains("s3cret"), "a variable's value is never printed: \(output.lines)")
	}

	/// `up --launch <file>` lays the file's block over the project's, field by field.
	func testUpLaunchFileReplacesOnlyTheFieldsItHas() async throws {
		let (project, processes, _) = try await sharedLaunchProject(Self.sharedLaunch)
		let file = try writeLaunchFile(#"{ "arguments": ["-verbose"] }"#)
		try await HeadlessTool.run(["up", "--launch", file], project: project, environment: environment(processes))
		XCTAssertEqual(try launchArguments(processes), ["-verbose"])
		XCTAssertEqual(processes.environments[try XCTUnwrap(processes.calls.lastIndex { $0.dropFirst(2).first == "launch" })], ["SIMCTL_CHILD_API_TOKEN": "s3cret"])
	}

	/// The simulator launcher, closing its client when it terminates an installation: the fake
	/// `simctl terminate` ends no process, and the one server here takes one controller at a time.
	private actor ClosingLauncher: InstallationLauncher {
		let base: SimulatorLauncher
		private var drivers: [String: any HeadlessDriving] = [:]

		init(base: SimulatorLauncher) {
			self.base = base
		}

		func launch(installation: String, options: JSONValue, relaunch: Bool) async throws -> any HeadlessDriving {
			let driver = try await base.launch(installation: installation, options: options, relaunch: relaunch)
			drivers[installation] = driver
			return driver
		}

		func terminate(installation: String) async throws {
			await (drivers.removeValue(forKey: installation) as? SimulatorAppDriver)?.client.close()
			try await base.terminate(installation: installation)
		}

		func openURL(_ url: URL, installation: String) async throws {
			try await base.openURL(url, installation: installation)
		}
	}

	/// Two scenarios with no `launch` of their own run on the project's block, a relaunch included;
	/// one with `"stage": {}` gets no fixture and keeps the rest.
	func testScenariosInheritTheProjectsBlockAndAnEmptyStageOptsOut() async throws {
		let (project, processes, container) = try await sharedLaunchProject(Self.sharedLaunch)
		func scenario(_ name: String, installation: String, steps: String) throws -> String {
			let file = directory.appendingPathComponent("\(name).json")
			try Data(#"{ "schemaVersion": 1, "name": "\#(name)", "installations": { "a": \#(installation) }, "steps": \#(steps) }"#.utf8).write(to: file)
			return file.path
		}
		let staged = container.appendingPathComponent("Documents/items.json")
		let first = try scenario("first", installation: "{}", steps: #"[ { "expect": [ { "route": "home" } ] } ]"#)
		let second = try scenario("second", installation: "{}", steps: #"[ { "relaunch": true } ]"#)
		let output = OutputLines()
		var environment = environment(processes, output)
		environment.scenarioLauncher = ClosingLauncher(base: SimulatorLauncher(project: project, environment: environment, appMoves: .oneHop))
		try await HeadlessTool.run(["test", "--no-build", first, second], project: project, environment: environment)
		XCTAssertEqual(output.lines.last, "All 2 scenario(s) passed.")
		let launches = zip(processes.calls, processes.environments).filter { $0.0.dropFirst(2).first == "launch" }
		XCTAssertEqual(launches.count, 3, "two first launches and a relaunch")
		let own = 6 + HeadlessLaunch(isRequested: true).arguments.count
		for (call, variables) in launches {
			XCTAssertEqual(Array(call.dropFirst(own)), ["-backend", "fixture"], "\(call)")
			XCTAssertEqual(variables, ["SIMCTL_CHILD_API_TOKEN": "s3cret"])
		}
		XCTAssertEqual(try String(contentsOf: staged, encoding: .utf8), "fixture")

		// The fake device keeps its container across an erase: removed, so only a new copy is seen.
		try FileManager.default.removeItem(at: staged)
		let optOut = try scenario("opt-out", installation: #"{ "launch": { "stage": {} } }"#, steps: "[]")
		try await HeadlessTool.run(["test", "--no-build", optOut], project: project, environment: environment)
		XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path), "an empty stage copies nothing")
		XCTAssertEqual(try launchArguments(processes), ["-backend", "fixture"], "the fields it leaves out are still the project's")
	}

	// MARK: test --launch

	/// One launch shows the three layers: the file's `arguments` replace the project's, the
	/// installation's own `environment` replaces the file's, and `stage`, which neither has, is the
	/// project's. The field the file could not reach is named.
	func testTestLaunchLaysItsBlockOverTheProjectsAndUnderTheScenarios() async throws {
		let (project, processes, container) = try await sharedLaunchProject(Self.sharedLaunch)
		let file = try writeLaunchFile(#"{ "arguments": ["-headlessViews", "live"], "environment": { "MODE": "file" } }"#)
		let scenario = directory.appendingPathComponent("layers.json")
		try Data(#"""
			{ "schemaVersion": 1, "name": "layers", "installations": { "a": { "launch": { "environment": { "MODE": "own" } } } },
			  "steps": [ { "expect": [ { "route": "home" } ] } ] }
			"""#.utf8).write(to: scenario)
		let output = OutputLines()
		try await HeadlessTool.run(["test", "--no-build", "--launch", file, scenario.path], project: project, environment: environment(processes, output))
		XCTAssertEqual(output.lines.last, "All 1 scenario(s) passed.")
		XCTAssertEqual(try launchArguments(processes), ["-headlessViews", "live"], "the file's, in place of the project's whole")
		XCTAssertEqual(
			processes.environments[try XCTUnwrap(processes.calls.lastIndex { $0.dropFirst(2).first == "launch" })],
			["SIMCTL_CHILD_MODE": "own"],
			"the installation's own, in place of the file's whole"
		)
		XCTAssertEqual(try String(contentsOf: container.appendingPathComponent("Documents/items.json"), encoding: .utf8), "fixture", "the project's, which neither replaced")
		XCTAssertTrue(output.lines.contains("   note: installation 'a' states its own environment; --launch's is not used there"), "\(output.lines)")
	}

	/// The layering itself, without a launch: an installation with no block of its own runs on the
	/// file's, `[]` and `{}` replace as any value does, and a note names each shadowed field.
	func testAnInstallationsOwnFieldReplacesTheLaunchFilesWhole() throws {
		var launcher = SimulatorLauncher(project: ToolTestProject(app: directory), environment: environment(FakeProcesses()), appMoves: .oneHop)
		XCTAssertEqual(launcher.launchOptions(["arguments": ["-own"]]), ["arguments": ["-own"]], "without --launch, the block as it is")
		launcher.launchOverride = ["arguments": ["-file"], "environment": ["MODE": "file"]]
		XCTAssertEqual(launcher.launchOptions([:]), ["arguments": ["-file"], "environment": ["MODE": "file"]])
		XCTAssertEqual(launcher.launchOptions(["arguments": []]), ["arguments": [], "environment": ["MODE": "file"]])
		XCTAssertEqual(launcher.launchOptions(["stage": [:]]), ["arguments": ["-file"], "environment": ["MODE": "file"], "stage": [:]])
		XCTAssertEqual(launcher.launchOptions("not a block"), "not a block", "left for the project to refuse")

		let scenario = try JSONDecoder().decode(Scenario.self, from: Data(#"""
			{ "schemaVersion": 1, "name": "s", "steps": [ { "on": "a" } ],
			  "installations": { "a": {}, "b": { "launch": { "environment": {}, "arguments": [], "stage": {} } }, "c": { "launch": { "stage": {} } } } }
			"""#.utf8))
		XCTAssertEqual(
			HeadlessTool.shadowedLaunchFields(of: scenario, under: launcher.launchOverride),
			["installation 'b' states its own arguments, environment; --launch's are not used there"]
		)
		XCTAssertEqual(HeadlessTool.shadowedLaunchFields(of: scenario, under: [:]), [])
	}

	/// A file that cannot be used is a usage error naming it, before the build and before any device.
	func testATestLaunchFileThatCannotBeUsedIsRefusedBeforeTheBuild() async throws {
		let (project, processes, _) = try await sharedLaunchProject(Self.sharedLaunch)
		let scenario = directory.appendingPathComponent("plain.json")
		try Data(#"{ "schemaVersion": 1, "name": "plain", "installations": { "a": {} }, "steps": [] }"#.utf8).write(to: scenario)
		for (block, expected) in [
			(#"{ "argumets": ["-x"] }"#, #"unknown launch option(s): argumets"#),
			(#"{ "arguments": ["-interface", "ui"] }"#, "launch arguments must not include -interface"),
			(#"{ "stage": { "Documents/x.json": "Fixtures/missing.json" } }"#, "does not exist"),
			(#"{ "schemaVersion": 1, "name": "s", "steps": [], "installations": { "a": {} } }"#, "is a scenario")
		] {
			let file = try writeLaunchFile(block)
			do {
				// No `--no-build`: this project has no build, and saying so would come first if the file were read late.
				try await HeadlessTool.run(["test", "--launch", file, scenario.path], project: project, environment: environment(processes))
				XCTFail("\(block) ran")
			} catch {
				XCTAssertEqual(HeadlessTool.exitCode(for: error), 64, "\(error)")
				XCTAssertTrue("\(error)".hasPrefix("--launch: \(file)"), "\(error)")
				XCTAssertTrue("\(error)".contains(expected), "\(error)")
			}
		}
		XCTAssertEqual(processes.calls, [], "nothing was built, and no device was touched")
	}

	// MARK: An app that does not answer

	private var hung: HungApp?

	/// `headless.json` with `stepTimeout`, an app that is installed (its executable named), and the
	/// fake `simctl` whose launch publishes a server on a `HungApp`.
	private func hungProject(_ keys: String) async throws -> (project: HeadlessProjectFile, processes: FakeProcesses) {
		let application = HungApp()
		hung = application
		let (processes, app) = try await launchingProcesses(application)
		try makeApp(app)
		try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Demo"], format: .xml, options: 0)
			.write(to: app.appendingPathComponent("Info.plist"))
		try Data(#"{ "app": "App.app", "bundleIdentifier": "\#(ToolTestProject.bundle)"\#(keys) }"#.utf8)
			.write(to: directory.appendingPathComponent(HeadlessProjectFile.fileName))
		return (try HeadlessProjectFile.load(from: directory), processes)
	}

	private func writeScenario(_ name: String, steps: String) throws -> String {
		let file = directory.appendingPathComponent("\(name).json")
		try Data(#"{ "schemaVersion": 1, "name": "\#(name)", "installations": { "a": {} }, "steps": \#(steps) }"#.utf8).write(to: file)
		return file.path
	}

	/// A step the app never answers fails once the project's step timeout has passed, not after the
	/// client's 660 s, and says what an open, silent connection means and how to look.
	func testAStepTheAppDoesNotAnswerFailsAfterTheStepTimeoutAndSaysHowToLook() async throws {
		let (project, processes) = try await hungProject(#", "stepTimeout": 0.3"#)
		let scenario = try writeScenario("hang", steps: #"[ { "expect": [ { "route": "home" } ] }, { "perform": { "action": "hang" } } ]"#)
		let output = OutputLines()
		let clock = ContinuousClock()
		let started = clock.now
		do {
			try await HeadlessTool.run(["test", "--no-build", scenario], project: project, environment: environment(processes, output))
			XCTFail("a step that was never answered passed")
		} catch {
			XCTAssertNil(HeadlessTool.message(for: error), "\(error)")
		}
		XCTAssertLessThan(clock.now - started, .seconds(60), "the step timeout, not the client's default")
		let lines = output.lines
		XCTAssertTrue(lines.contains("  ✓ steps[0] state → home"), "an answered step is as before: \(lines)")
		let failure = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("   steps[1]: the app on headless-a did not answer") }, "\(lines)")
		XCTAssertEqual(Array(lines[failure..<(failure + 3)]), [
			"   steps[1]: the app on headless-a did not answer `perform hang` within 0.3 s, and the connection stayed open: the process is running. Either its main thread is blocked (a deadlock, a synchronous wait, a loop that does not end), or the command is still waiting in the app for something that has not happened (a handler's `await` that does not return)",
			"     to see which, sample the process while it is still running: sample 4242 3",
			"     a blocked main thread shows in `com.apple.main-thread`, the first in the call graph; one that is idle there means something else is being waited for. `headless test` terminates the app when the scenario ends: to keep it, run `headless up`, send the command with `headless exec`, then sample"
		])
		XCTAssertFalse(lines.contains { $0.contains("a `wait` that lasts longer") }, "not a wait: \(lines)")
		XCTAssertEqual(lines.last, "1 of 1 scenario(s) failed: hang")
		hung?.release()
	}

	/// `--step-timeout` replaces the project's for the run, and a `wait` that may simply be longer
	/// than it is told so.
	func testTheStepTimeoutOptionReplacesTheProjectsAndAWaitIsToldItMayBeTooShort() async throws {
		let (project, processes) = try await hungProject(#", "stepTimeout": 600"#)
		let scenario = try writeScenario("wait", steps: #"[ { "wait": { "condition": "never" } } ]"#)
		let output = OutputLines()
		do {
			try await HeadlessTool.run(["test", "--no-build", "--step-timeout", "0.3", scenario], project: project, environment: environment(processes, output))
			XCTFail("a wait that was never answered passed")
		} catch {
			XCTAssertNil(HeadlessTool.message(for: error), "\(error)")
		}
		let lines = output.lines
		XCTAssertTrue(lines.contains { $0.contains("did not answer `wait never` within 0.3 s, and the connection stayed open") }, "\(lines)")
		XCTAssertTrue(lines.contains(#"     a `wait` that lasts longer than the step timeout ends this way too: raise --step-timeout, or "stepTimeout" in headless.json, above its timeout"#), "\(lines)")
	}

	/// `exec` did not launch the app, so it names the process by the device and the executable.
	func testExecAgainstAnAppThatDoesNotAnswerFailsAfterItsStepTimeout() async throws {
		let (project, processes) = try await hungProject("")
		_ = try processes.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "launch"])
		let output = OutputLines()
		do {
			try await HeadlessTool.run(["exec", "--step-timeout", "0.3", "perform", "hang"], project: project, environment: environment(processes, output))
			XCTFail("a command that was never answered succeeded")
		} catch {
			let message = try XCTUnwrap(HeadlessTool.message(for: error))
			XCTAssertEqual(HeadlessTool.exitCode(for: error), 1)
			XCTAssertTrue(message.hasPrefix("the app on headless-a did not answer `perform hang` within 0.3 s, and the connection stayed open"), message)
			XCTAssertTrue(message.contains(#"sample $(pgrep -f '\#(Self.udid)/.*\.app/Demo( |$)') 3"#), message)
		}
		XCTAssertEqual(SilentApp.pattern(for: "My App+ (it's new).v2"), #"My App\+ \(it.s new\)\.v2"#)
		XCTAssertEqual(output.lines, [], "nothing was answered, so nothing is printed")
		hung?.release()
	}

	// MARK: An app that is silent from the start

	private var peer: SilentPeer?

	/// A fake `simctl` whose launched app publishes the endpoint of a peer that accepts a
	/// connection and never answers the hello: a process alive, its main thread blocked since launch.
	private func silentFromTheStart() async throws -> FakeProcesses {
		let peer = try await SilentPeer(.atTheHello, hello: HeadlessSession(application: CounterApp()).serverHello)
		self.peer = peer
		let published = try HeadlessCoding.makeEncoder().encode(peer.endpoint)
		return runningProcesses { container in
			let file = container.appendingPathComponent(HeadlessEndpoint.containerPath)
			try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
			try published.write(to: file)
		}
	}

	/// The hello has what is left of the launch's deadline, not the client's 660 s and not the step
	/// timeout, and the failure says the process is there and how to look at it.
	func testALaunchWhoseHelloIsNeverAnsweredEndsAtTheLaunchDeadline() async throws {
		let app = directory.appendingPathComponent("App.app")
		try makeApp(app)
		var environment = environment(try await silentFromTheStart())
		environment.connectTimeout = .seconds(1)
		var project = ToolTestProject(app: app)
		project.stepTimeout = .seconds(600) // Not the launch's limit: a step's.
		let clock = ContinuousClock()
		let started = clock.now
		do {
			try await HeadlessTool.run(["up"], project: project, environment: environment)
			XCTFail("an app that never answered the hello launched")
		} catch {
			let lines = (HeadlessTool.message(for: error) ?? "").components(separatedBy: "\n")
			XCTAssertEqual(lines.first, "the app on headless-a published its endpoint and accepted a connection, but did not answer the hello within the 1 s a launch has: the process is running, and its main thread may be blocked since it started (a deadlock, a synchronous wait, a loop that does not end), since the app answers the hello there")
			XCTAssertEqual(lines.dropFirst().first, "  to see where, sample the process, which the failed launch left running: sample 4242 3", "\(lines)")
			XCTAssertEqual(HeadlessTool.exitCode(for: error), 1)
		}
		XCTAssertLessThan(clock.now - started, .seconds(30), "the launch's deadline, not the client's default")
	}

	/// `exec` and `open` reach an app that accepts and never answers the hello: neither sent its
	/// command, both say so, and with no executable to name they print no pattern that could
	/// match another app on the device.
	func testExecAndOpenSayTheHelloWasNotAnsweredAndNameNoProcessTheyCannotTell() async throws {
		let app = directory.appendingPathComponent("App.app")
		try makeApp(app)
		let processes = try await silentFromTheStart()
		_ = try processes.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "launch"])
		for words in [["exec", "--step-timeout", "0.3", "state"], ["open", "demo://x"]] {
			var project = ToolTestProject(app: app)
			project.stepTimeout = .milliseconds(300)
			do {
				try await HeadlessTool.run(words, project: project, environment: environment(processes))
				XCTFail("\(words): a hello nobody answered was answered")
			} catch {
				let message = try XCTUnwrap(HeadlessTool.message(for: error), "\(words)")
				XCTAssertEqual(HeadlessTool.exitCode(for: error), 1, "\(words): not a usage error: the app is there")
				XCTAssertTrue(message.hasPrefix("the app on headless-a accepted a connection but did not answer the hello within 0.3 s, so `state` was not sent: the process is running, and its main thread may be blocked"), message)
				XCTAssertTrue(message.contains("find the app's process on headless-a (`pgrep -fl UDID-A` lists the device's) and run `sample <pid> 3`"), message)
				XCTAssertFalse(message.contains("$(pgrep"), "no pattern without the executable's name: \(message)")
			}
		}
		XCTAssertFalse(processes.simctl.contains { $0.first == "openurl" }, "the link was not handed over")
	}

	/// Each wait the client can be stopped in has its own first line; only a wait for the response
	/// says the command was not answered.
	func testASilentAppIsDescribedByWhatWasBeingWaitedFor() {
		let app = SilentApp(deviceName: "headless-a", udid: "U", pid: 7, executable: nil, stepTimeout: .seconds(5), invocation: "tool")
		let connecting = app.description(of: .state, stoppedWhile: .connecting)
		XCTAssertEqual(connecting, "no connection to the app on headless-a was made within 5 s, so `state` was not sent: nothing refused the connection and nothing accepted it; if the app is not running, `tool up` starts it")
		let sending = app.description(of: .goto("settings"), stoppedWhile: .sending)
		XCTAssertTrue(sending.hasPrefix("the app on headless-a stopped reading: `goto settings` could not be sent whole within 5 s"), sending)
		XCTAssertTrue(sending.contains("sample 7 3"), sending)
		for phase in [HeadlessTransportError.Phase.connecting, .handshake, .sending] {
			XCTAssertFalse(app.description(of: .wait(condition: "never", arguments: [:], timeout: nil), stoppedWhile: phase).contains("a `wait` that lasts longer"), "\(phase)")
		}
		XCTAssertNil(SilentApp(deviceName: "d", udid: "U", pid: nil, executable: nil, stepTimeout: .seconds(5), invocation: "tool").sampleCommand)
	}

	/// A `wait` that is given longer than the step timeout is named before the scenario runs.
	func testAWaitLongerThanTheStepTimeoutIsNotedBeforeTheRun() throws {
		let scenario = try JSONDecoder().decode(Scenario.self, from: Data(#"""
			{ "schemaVersion": 1, "name": "s", "installations": { "a": {} },
			  "steps": [ { "wait": { "condition": "loaded", "timeout": 30 } }, { "wait": { "condition": "loaded" } }, { "wait": { "condition": "loaded", "timeout": 90 } } ],
			  "teardown": [ { "wait": { "condition": "loaded", "timeout": 60 } } ] }
			"""#.utf8))
		XCTAssertEqual(HeadlessTool.waitsOutlasting(.seconds(60), in: scenario), [
			"steps[2] waits up to 90.0 s, and the step timeout is 60 s: the step fails as unanswered when that passes; raise --step-timeout above the wait",
			"teardown[0] waits up to 60.0 s, and the step timeout is 60 s: the step fails as unanswered when that passes; raise --step-timeout above the wait"
		])
		XCTAssertEqual(HeadlessTool.waitsOutlasting(.seconds(660), in: scenario), [])
	}

	/// A project of its own may return any duration: one that could never be met is refused.
	func testAProjectsStepTimeoutMustBeAboveZero() throws {
		var project = ToolTestProject(app: directory)
		project.stepTimeout = .zero
		XCTAssertThrowsError(try HeadlessSimulator(installation: "a", project: project, environment: environment(FakeProcesses()))) {
			XCTAssertTrue($0 is HeadlessUsageError, "\($0)")
		}
		XCTAssertEqual(try HeadlessSimulator(installation: "a", project: project, environment: environment(FakeProcesses()), stepTimeout: .seconds(2)).stepTimeout, .seconds(2), "the run's own replaces it")
		project.stepTimeout = .seconds(90)
		XCTAssertEqual(try HeadlessSimulator(installation: "a", project: project, environment: environment(FakeProcesses())).stepTimeout, .seconds(90))
	}

	func testResourcesArePreparedOnceAndRequirementsCheckedOnRelaunch() async throws {
		let (processes, app) = try await launchingProcesses()
		try makeApp(app)
		try Data([0]).write(to: directory.appendingPathComponent("cat.jpg"))
		let config = #"{"app":"App.app","bundleIdentifier":"example.app","launch":{"resources":{"photos":["cat.jpg"],"locale":"de_DE"}}}"#
		try Data(config.utf8).write(to: directory.appendingPathComponent("headless.json"))
		let project = try HeadlessProjectFile.load(from: directory)
		let launcher = ClosingLauncher(base: SimulatorLauncher(project: project, environment: environment(processes), appMoves: .oneHop))
		_ = try await launcher.launch(installation: "a", options: [:], relaunch: false)
		try await launcher.terminate(installation: "a")
		do {
			_ = try await launcher.launch(installation: "a", options: ["requires": ["camera"]], relaunch: true)
			XCTFail("relaunch ignored the missing capability")
		} catch let error as HeadlessUsageError {
			XCTAssertTrue(error.description.contains("camera"))
		}
		let calls = processes.simctl
		XCTAssertEqual(calls.filter { $0.first == "addmedia" }.count, 1)
		XCTAssertLessThan(try XCTUnwrap(calls.firstIndex { $0.first == "addmedia" }),
						  try XCTUnwrap(calls.firstIndex { $0.first == "install" }))
		XCTAssertEqual(calls.filter { $0.first == "launch" && $0.suffix(2) == ["-AppleLocale", "de_DE"] }.count, 2)
		XCTAssertEqual(calls.last, ["terminate", Self.udid, "example.app"])
	}

	// MARK: Privacy grants

	/// Each service is granted to the app on the installation's device, after the install and
	/// before anything is staged or launched; a relaunch grants again and installs nothing.
	func testPrivacyServicesAreGrantedAfterTheInstallAndBeforeTheLaunch() async throws {
		let (processes, app) = try await launchingProcesses()
		try makeApp(app)
		var project = ToolTestProject(app: app)
		let staged = SimctlSnapshot()
		project.stage = { _ in staged.set(processes.simctl) }
		let launcher = ClosingLauncher(base: SimulatorLauncher(project: project, environment: environment(processes), appMoves: .oneHop))
		let options: JSONValue = ["privacy": ["location", "photos"]]
		let grants = [
			["privacy", Self.udid, "grant", "location", ToolTestProject.bundle],
			["privacy", Self.udid, "grant", "photos", ToolTestProject.bundle]
		]

		_ = try await launcher.launch(installation: "a", options: options, relaunch: false)
		let first = processes.simctl
		let install = try XCTUnwrap(first.firstIndex { $0.first == "install" })
		let launch = try XCTUnwrap(first.firstIndex { $0.first == "launch" })
		XCTAssertEqual(Array(first[(install + 1)...(install + 2)]), grants, "straight after the install, in the order written: \(first)")
		XCTAssertLessThan(install + 2, launch)
		XCTAssertEqual(staged.value?.filter { $0.first == "privacy" }, grants, "granted before anything is staged")
		XCTAssertFalse(processes.calls.contains { $0.contains("OTHER") || $0.contains("UDID-B") }, "another device is never touched")

		try await launcher.terminate(installation: "a")
		_ = try await launcher.launch(installation: "a", options: options, relaunch: true)
		let relaunch = Array(processes.simctl.dropFirst(first.count))
		XCTAssertEqual(relaunch.filter { $0.first == "privacy" }, grants)
		XCTAssertFalse(relaunch.contains { $0.first == "install" }, "\(relaunch)")
		let granted = try XCTUnwrap(relaunch.lastIndex { $0.first == "privacy" })
		XCTAssertLessThan(granted, try XCTUnwrap(relaunch.firstIndex { $0.first == "launch" }))

		try await launcher.terminate(installation: "a")
		_ = try await launcher.launch(installation: "a", options: [:], relaunch: false)
		XCTAssertEqual(processes.simctl.filter { $0.first == "privacy" }.count, 4, "none without the key")
	}

	/// A service `simctl` does not know fails the launch with `simctl`'s own words, once, and the
	/// app is not launched.
	func testAnUnknownPrivacyServiceFailsTheLaunchWithSimctlsError() async throws {
		let (launching, app) = try await launchingProcesses()
		try makeApp(app)
		let processes = FakeProcesses { arguments in
			guard arguments.dropFirst().first == "privacy", arguments.contains("teleport") else {
				return try launching.run(executable: "/usr/bin/xcrun", arguments: arguments)
			}
			throw SystemProcesses.Failed(description: "/usr/bin/xcrun \(arguments.joined(separator: " ")) failed: Invalid service name: teleport")
		}
		let file = try writeLaunchFile(#"{ "privacy": ["location", "teleport", "photos"] }"#)
		do {
			try await HeadlessTool.run(["up", "--launch", file], project: ToolTestProject(app: app), environment: environment(processes))
			XCTFail("an unknown service launched")
		} catch {
			XCTAssertEqual("\(error)", #"launch privacy: granting "teleport" to \#(ToolTestProject.bundle) on headless-a failed (is it a service `xcrun simctl privacy` lists?): /usr/bin/xcrun simctl privacy UDID-A grant teleport \#(ToolTestProject.bundle) failed: Invalid service name: teleport"#)
		}
		XCTAssertEqual(processes.simctl.filter { $0.first == "privacy" }.map { $0[3] }, ["location", "teleport"], "not retried, and nothing after it")
		XCTAssertFalse(processes.simctl.contains { $0.first == "launch" }, "\(processes.simctl)")
	}

	/// A malformed name is refused before any device is touched.
	func testAMalformedPrivacyServiceIsRefusedBeforeTouchingADevice() async throws {
		let processes = FakeProcesses()
		let app = directory.appendingPathComponent("App.app")
		try makeApp(app)
		let file = try writeLaunchFile(#"{ "privacy": ["--help"] }"#)
		do {
			try await HeadlessTool.run(["up", "--launch", file], project: ToolTestProject(app: app), environment: environment(processes))
			XCTFail("a malformed service launched")
		} catch {
			XCTAssertTrue("\(error)".contains("privacy[0] is not a service name"), "\(error)")
		}
		XCTAssertEqual(processes.calls, [])
	}

	// MARK: Environment

	private struct EnvironmentProject: HeadlessProject {
		var app: URL
		var bundleIdentifier: String { ToolTestProject.bundle }
		var variables: [String: String]
		var arguments: [String] = []

		func prepareLaunch(_ options: JSONValue) throws -> HeadlessLaunchPreparation {
			HeadlessLaunchPreparation(arguments: arguments, environment: variables)
		}
	}

	/// Each variable is handed to `simctl launch` alone, as `SIMCTL_CHILD_<name>`: no other call
	/// carries it, and a relaunch sends it again.
	func testTheLaunchBlocksEnvironmentReachesOnlyTheLaunchCall() async throws {
		let (processes, app) = try await launchingProcesses()
		try makeApp(app)
		let launcher = SimulatorLauncher(project: ToolTestDefaultProject(app: app, bundle: ToolTestProject.bundle), environment: environment(processes), appMoves: .oneHop)
		let options: JSONValue = ["environment": ["API_URL": "http://localhost:1", "MODE": ""]]
		for relaunch in [false, true] {
			let before = processes.calls.count
			let driver = try await launcher.launch(installation: "a", options: options, relaunch: relaunch)
			await (driver as? SimulatorAppDriver)?.client.close()
			let calls = Array(zip(processes.calls, processes.environments).dropFirst(before))
			XCTAssertGreaterThan(calls.count, 2, "relaunch \(relaunch): \(calls)")
			for (call, environment) in calls {
				if call.dropFirst(2).first == "launch" {
					XCTAssertEqual(environment, ["SIMCTL_CHILD_API_URL": "http://localhost:1", "SIMCTL_CHILD_MODE": ""], "relaunch \(relaunch)")
				} else {
					XCTAssertEqual(environment, [:], "relaunch \(relaunch): \(call)")
				}
			}
			XCTAssertEqual(calls.filter { $0.0.dropFirst(2).first == "launch" }.count, 1)
		}
		XCTAssertNil(ProcessInfo.processInfo.environment["SIMCTL_CHILD_API_URL"], "the tool's own environment is never changed")
	}

	/// The real runner adds the variables to the child alone.
	func testSystemProcessesAddTheEnvironmentToTheChildOnly() throws {
		let processes = SystemProcesses()
		let seen = try processes.run(executable: "/bin/sh", arguments: ["-c", "printf '%s|%s' \"$HEADLESS_TEST_ONLY\" \"${PATH:+path}\""], environment: ["HEADLESS_TEST_ONLY": "a b=c"])
		XCTAssertEqual(String(decoding: seen, as: UTF8.self), "a b=c|path", "added to the inherited environment, not replacing it")
		XCTAssertNil(getenv("HEADLESS_TEST_ONLY"))
		let without = try processes.run(executable: "/bin/sh", arguments: ["-c", "printf '%s' \"$HEADLESS_TEST_ONLY\""])
		XCTAssertEqual(String(decoding: without, as: UTF8.self), "")
	}

	/// A project's own `prepareLaunch` is checked too, before any device is touched.
	func testAMalformedEnvironmentNameIsRefusedBeforeTouchingADevice() async throws {
		let (processes, app) = try await launchingProcesses()
		try makeApp(app)
		for name in ["", "A=B"] {
			do {
				try await HeadlessTool.run(["up"], project: EnvironmentProject(app: app, variables: [name: "x"]), environment: environment(processes))
				XCTFail("launched with the variable '\(name)'")
			} catch {
				XCTAssertTrue("\(error)".contains("must be non-empty and must not contain"), "\(error)")
			}
		}
		XCTAssertEqual(processes.simctl, [], "refused before any simctl call")
	}

	/// A NUL would cut a name, a value or an argument short where the app receives it.
	func testANulCharacterInTheEnvironmentOrAnArgumentIsRefusedBeforeTouchingADevice() async throws {
		let (processes, app) = try await launchingProcesses()
		try makeApp(app)
		let projects = [
			EnvironmentProject(app: app, variables: ["A\0B": "x"]),
			EnvironmentProject(app: app, variables: ["A": "x\0y"]),
			EnvironmentProject(app: app, variables: [:], arguments: ["-a", "x\0y"])
		]
		for project in projects {
			do {
				try await HeadlessTool.run(["up"], project: project, environment: environment(processes))
				XCTFail("launched with \(project.variables) \(project.arguments)")
			} catch {
				XCTAssertTrue("\(error)".contains("NUL character"), "\(error)")
			}
		}
		XCTAssertEqual(processes.simctl, [], "refused before any simctl call")
	}

	// MARK: up --launch

	private static let arg = HeadlessUpOption("arg", help: "An argument.", repeatable: true) { launch, value in
		launch["arguments"] = .array((launch["arguments"]?.arrayValue ?? []) + [.string(value)])
	}

	private func launchArguments(_ processes: FakeProcesses) throws -> [String] {
		let launch = try XCTUnwrap(processes.simctl.last { $0.first == "launch" })
		return Array(launch.dropFirst(4 + HeadlessLaunch(isRequested: true).arguments.count))
	}

	private func writeLaunchFile(_ json: String) throws -> String {
		let file = directory.appendingPathComponent("launch-\(UUID().uuidString).json")
		try Data(json.utf8).write(to: file)
		return file.path
	}

	private static let twoInstallations = #"""
		{ "schemaVersion": 1, "name": "two", "steps": [],
		  "installations": { "a": { "launch": { "arguments": ["-from", "a"], "environment": { "WHO": "a" } } },
		                     "b": { "launch": { "arguments": ["-from", "b"], "environment": { "WHO": "b" } } } } }
		"""#

	func testUpLaunchTakesTheBlockOfTheScenarioInstallationStateNames() async throws {
		let (processes, app) = try await launchingProcesses()
		try makeApp(app)
		let scenario = try writeLaunchFile(Self.twoInstallations)
		var project = ToolTestProject(app: app)
		project.upOptions = [Self.arg]
		for (words, device, expected) in [([String](), Self.udid, "a"), (["--state", "b"], "UDID-B", "b")] {
			try await HeadlessTool.run(["up", "--launch", scenario] + words, project: project, environment: environment(processes))
			let launch = try XCTUnwrap(processes.simctl.last { $0.first == "launch" })
			XCTAssertEqual(launch[2], device)
			XCTAssertEqual(try launchArguments(processes), ["-from", expected])
			XCTAssertEqual(processes.environments[try XCTUnwrap(processes.calls.lastIndex { $0.dropFirst(2).first == "launch" })], ["SIMCTL_CHILD_WHO": expected])
		}
	}

	func testUpLaunchAppliesTheProjectsOptionsOnTopOfTheFilesBlock() async throws {
		let (processes, app) = try await launchingProcesses()
		try makeApp(app)
		var project = ToolTestProject(app: app)
		project.upOptions = [Self.arg]
		let bare = try writeLaunchFile(#"{ "arguments": ["-from", "file"] }"#)
		try await HeadlessTool.run(["up", "--arg", "-extra", "--launch", bare, "--arg=1"], project: project, environment: environment(processes))
		XCTAssertEqual(try launchArguments(processes), ["-from", "file", "-extra", "1"], "the file's block, then the options in the order given")
		// Without the file, the options alone, as before.
		try await HeadlessTool.run(["up", "--arg", "-only"], project: project, environment: environment(processes))
		XCTAssertEqual(try launchArguments(processes), ["-only"])
	}

	/// Counts the calls of an option's `apply`.
	private final class Applied: @unchecked Sendable {
		// @unchecked: every access to `stored` holds `lock`.
		private let lock = NSLock()
		private var stored: [String] = []

		func record(_ value: String) { lock.withLock { stored.append(value) } }
		var values: [String] { lock.withLock { stored } }
	}

	/// `apply` runs once per value, on the block `--launch` supplies: an option that needs a field
	/// of the file is accepted, and a side effect of `apply` happens once.
	func testAnUpOptionIsAppliedOncePerValueOnTheFilesBlock() async throws {
		let (processes, app) = try await launchingProcesses()
		try makeApp(app)
		let applied = Applied()
		var project = ToolTestProject(app: app)
		project.upOptions = [HeadlessUpOption("after", help: "An argument after the file's.", repeatable: true) { launch, value in
			applied.record(value)
			guard let arguments = launch["arguments"]?.arrayValue else {
				throw HeadlessUsageError("--after needs a launch block with arguments (--launch <file>)")
			}
			launch["arguments"] = .array(arguments + [.string(value)])
		}]
		let bare = try writeLaunchFile(#"{ "arguments": ["-from", "file"] }"#)
		try await HeadlessTool.run(["up", "--after", "1", "--launch", bare, "--after=2"], project: project, environment: environment(processes))
		XCTAssertEqual(applied.values, ["1", "2"], "once per value")
		XCTAssertEqual(try launchArguments(processes), ["-from", "file", "1", "2"])
	}

	/// A value an option refuses is a usage error from the run, before any simulator operation.
	func testAValueAnUpOptionRefusesIsAUsageErrorBeforeTouchingADevice() async throws {
		let (processes, app) = try await launchingProcesses()
		try makeApp(app)
		let applied = Applied()
		var project = ToolTestProject(app: app)
		project.upOptions = [HeadlessUpOption("mode", help: "One mode.") { _, value in
			applied.record(value)
			throw HeadlessUsageError("--mode refuses \(value)")
		}]
		do {
			try await HeadlessTool.run(["up", "--mode", "bad"], project: project, environment: environment(processes))
			XCTFail("launched with a value the option refuses")
		} catch {
			XCTAssertEqual(HeadlessTool.exitCode(for: error), 64)
			XCTAssertEqual("\(error)", "--mode refuses bad")
		}
		XCTAssertEqual(applied.values, ["bad"], "once")
		XCTAssertEqual(processes.simctl, [], "refused before any simctl call")
		XCTAssertEqual(processes.calls, [], "and before any other process")
	}

	func testUpLaunchRefusesAScenarioWithoutTheInstallationBeforeTouchingADevice() async throws {
		let (processes, app) = try await launchingProcesses()
		try makeApp(app)
		let scenario = try writeLaunchFile(Self.twoInstallations)
		do {
			try await HeadlessTool.run(["up", "--launch", scenario, "--state", "c"], project: ToolTestProject(app: app), environment: environment(processes))
			XCTFail("launched an installation the scenario does not have")
		} catch {
			XCTAssertEqual(HeadlessTool.exitCode(for: error), 64)
			XCTAssertTrue("\(error)".contains("has no installation 'c'; it has a, b"), "\(error)")
		}
		XCTAssertEqual(processes.simctl, [])
	}

	/// The project's `--launch` takes the value; the tool's is hidden, and says so on standard
	/// error, so `up` still prints one JSON object.
	func testAProjectsOwnLaunchOptionReceivesTheValueAndUpSaysSo() async throws {
		let (processes, app) = try await launchingProcesses()
		try makeApp(app)
		var project = ToolTestProject(app: app)
		project.upOptions = [HeadlessUpOption("launch", help: "The project's own.") { launch, value in
			launch["arguments"] = ["-own", .string(value)]
		}]
		// A file the tool's own `--launch` would read; the project's option gets its name instead.
		let file = try writeLaunchFile(#"{ "arguments": ["-from", "file"] }"#)
		let output = OutputLines()
		let notes = OutputLines()
		var environment = environment(processes, output)
		environment.writeError = notes.write
		try await HeadlessTool.run(["up", "--launch", file], project: project, environment: environment)
		XCTAssertEqual(try launchArguments(processes), ["-own", file])
		XCTAssertEqual(notes.lines, ["note: this project's own --launch replaces the tool's --launch <file>"])
		XCTAssertEqual(output.lines.count, 1, "up's output is still one JSON object: \(output.lines)")
		try await HeadlessTool.run(["up"], project: project, environment: environment)
		XCTAssertEqual(notes.lines.count, 1, "said only when --launch is given")
		try await HeadlessTool.run(["help"], project: project, environment: environment)
		XCTAssertTrue(output.lines.last?.contains("note: this project's own --launch replaces the tool's --launch <file>") == true)
	}

	// MARK: A launch that exits

	/// The device's data directory on the host, as `simctl list` reports it.
	private var deviceData: URL { directory.appendingPathComponent("device-data", isDirectory: true) }

	/// A fake `simctl` whose launched app writes `stderr` where `--stderr=` says — a path in the
	/// device's data, appended to as `simctl` does — then is gone.
	private func exitingProcesses(stderr: String) -> FakeProcesses {
		let container = directory.appendingPathComponent("container", isDirectory: true)
		let deviceData = deviceData
		return FakeProcesses { arguments in
			switch arguments.dropFirst().first {
			case "list":
				return Data(#"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[{"name":"headless-a","udid":"\#(Self.udid)","state":"Booted","isAvailable":true,"dataPath":"\#(deviceData.path)"}]}}"#.utf8)
			case "get_app_container": return Data((container.path + "\n").utf8)
			case "launch":
				if let path = arguments.first(where: { $0.hasPrefix("--stderr=") })?.dropFirst("--stderr=".count) {
					let file = deviceData.appendingPathComponent(String(path))
					try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
					let earlier = (try? Data(contentsOf: file)) ?? Data()
					try (earlier + Data(stderr.utf8)).write(to: file)
				}
				return Data("\(ToolTestProject.bundle): 4242\n".utf8)
			default: return Data()
			}
		}
	}

	private func exitedEnvironment(_ processes: FakeProcesses) -> HeadlessToolEnvironment {
		var environment = environment(processes)
		environment.isProcessRunning = { _ in false }
		environment.diagnosticReports = directory.appendingPathComponent("reports", isDirectory: true)
		environment.crashReportWait = .zero
		return environment
	}

	private func upFailure(_ app: URL, _ environment: HeadlessToolEnvironment) async -> String {
		do {
			try await HeadlessTool.run(["up"], project: ToolTestProject(app: app), environment: environment)
			XCTFail("an app that exited launched")
			return ""
		} catch {
			return HeadlessTool.message(for: error) ?? ""
		}
	}

	func testALaunchThatExitsSaysWhatItsStandardErrorAndCrashReportSay() async throws {
		let app = directory.appendingPathComponent("App.app")
		try makeApp(app)
		try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Counter"], format: .xml, options: 0)
			.write(to: app.appendingPathComponent("Info.plist"))
		let noise = (1...30).map { "line \($0)\n\n" }.joined()
		let processes = exitingProcesses(stderr: noise + "Counter/App.swift:12: Fatal error: HeadlessLaunch refused\n")
		let environment = exitedEnvironment(processes)
		let reports = environment.diagnosticReports
		try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
		func report(_ name: String, fatal: String, modified: Date? = nil) throws -> URL {
			let file = reports.appendingPathComponent(name)
			try Data(("""
				{"app_name":"Counter","timestamp":"2026-10-02 10:10:10.00 +0200","bug_type":"309","name":"Counter"}
				{
				  "pid" : 4242,
				  "exception" : {"codes":"0x0000000000000001, 0x00000001a2b3c4d5","type":"EXC_BREAKPOINT","signal":"SIGTRAP"},
				  "termination" : {"flags":0,"code":5,"namespace":"SIGNAL","indicator":"Trace/BPT trap: 5","byProc":"exc handler","byPid":4242},
				  "asi" : {"libswiftCore.dylib":["Fatal error: \(fatal)"]},
				  "threads" : []
				}
				""").utf8).write(to: file)
			if let modified {
				try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
			}
			return file
		}
		_ = try report("Counter-2026-10-01-090000.ips", fatal: "an earlier launch", modified: Date().addingTimeInterval(-3600))
		_ = try report("CounterWidgets-2026-10-02-101010.ips", fatal: "another executable")
		_ = try report("Counter-2026-10-02-101010.crash", fatal: "another format")
		let expected = try report("Counter-2026-10-02-101010.ips", fatal: "HeadlessLaunch refused")

		// What an earlier launch left: `simctl` would append to it, so the tool removes it first.
		let stderrFile = deviceData.appendingPathComponent("tmp/headless-launch/stderr.log")
		try FileManager.default.createDirectory(at: stderrFile.deletingLastPathComponent(), withIntermediateDirectories: true)
		try Data("an earlier launch's last words\n".utf8).write(to: stderrFile)

		let message = await upFailure(app, environment)
		XCTAssertEqual(message.components(separatedBy: "\n"), [
			"the app on headless-a exited during launch:",
			"  reason:",
			"    Counter/App.swift:12: Fatal error: HeadlessLaunch refused",
			"  its standard error ended (\(stderrFile.path)):"
		] + (12...30).map { "    line \($0)" } + [
			"    Counter/App.swift:12: Fatal error: HeadlessLaunch refused",
			"  crash report: \(expected.path)",
			"    exception: EXC_BREAKPOINT (SIGTRAP)",
			"    termination: SIGNAL, code 5, Trace/BPT trap: 5",
			"    libswiftCore.dylib: Fatal error: HeadlessLaunch refused",
			"  if that does not explain it, check its launch arguments (an unknown one can stop it) and the device log"
		])
		let launch = try XCTUnwrap(processes.simctl.first { $0.first == "launch" })
		XCTAssertEqual(Array(launch[2...3]), ["--stderr=/tmp/headless-launch/stderr.log", Self.udid], "a path in the device, before the device's name; standard output is left alone")
		XCTAssertFalse(launch.contains { $0.hasPrefix("--stdout") })
		XCTAssertEqual(processes.simctl.filter { $0.first == "list" }.count, 1, "the listing that found the device gave its data directory too")
	}

	/// Only the end of a large file is read, and a line the bound cut is left out.
	func testOnlyABoundedTailOfStandardErrorIsRead() throws {
		let file = directory.appendingPathComponent("stderr.log")
		let line = String(repeating: "x", count: 99) + "\n"
		let count = Int(HeadlessCrashReport.tailBytes) / line.utf8.count * 3
		try Data(("first\n" + String(repeating: line, count: count) + "partial line then\nlast\n\n").utf8).write(to: file)
		let tail = HeadlessCrashReport.lastLines(of: file, count: 1000)
		XCTAssertLessThanOrEqual(tail.map { $0.utf8.count + 1 }.reduce(0, +), Int(HeadlessCrashReport.tailBytes))
		XCTAssertEqual(tail.suffix(2), ["partial line then", "last"])
		XCTAssertTrue(tail.dropLast(2).allSatisfy { $0.utf8.count == 99 }, "no line cut short: \(tail.first ?? "")")
		XCTAssertEqual(HeadlessCrashReport.lastLines(of: file, count: 2), ["partial line then", "last"])
		try Data("a\n\n b \n".utf8).write(to: file)
		XCTAssertEqual(HeadlessCrashReport.lastLines(of: file, count: 20), ["a", "b"], "a small file is read whole")
		XCTAssertEqual(HeadlessCrashReport.lastLines(of: directory.appendingPathComponent("missing.log"), count: 20), [])
	}

	/// `<executable>-YYYY-MM-DD-HHMMSS.ips`, exactly: another executable whose name starts the same
	/// way is not this one's report.
	func testACrashReportIsNamedAfterTheExecutableExactly() throws {
		for name in ["Counter-2026-10-02-101010.ips"] {
			XCTAssertTrue(HeadlessCrashReport.isReportName(name, executable: "Counter"), name)
		}
		for name in ["Counter-Helper-2026-10-02-101010.ips", "CounterWidgets-2026-10-02-101010.ips", "Counter-2026-10-02-101010.crash",
					 "Counter-2026-10-02-10101.ips", "Counter-2026-10-02-1010100.ips", "Counter-2026_10-02-101010.ips", "Counter-.ips", "Counter.ips",
					 "Counter-2026-10-02-10101a.ips"] {
			XCTAssertFalse(HeadlessCrashReport.isReportName(name, executable: "Counter"), name)
		}
		XCTAssertTrue(HeadlessCrashReport.isReportName("Counter-Helper-2026-10-02-101010.ips", executable: "Counter-Helper"))

		let reports = directory.appendingPathComponent("reports", isDirectory: true)
		try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
		let since = Date().addingTimeInterval(-1)
		try Data("{}\n{\"pid\":4242}".utf8).write(to: reports.appendingPathComponent("Counter-Helper-2026-10-02-101010.ips"))
		XCTAssertNil(HeadlessCrashReport.newest(in: reports, executable: "Counter", since: since, pid: 4242))
		XCTAssertNotNil(HeadlessCrashReport.newest(in: reports, executable: "Counter-Helper", since: since, pid: 4242))
	}

	/// A report that names another process is passed over, however new; one that names none is taken
	/// by its time, as every report is when the launched pid is unknown.
	func testACrashReportOfAnotherProcessIsPassedOver() throws {
		let reports = directory.appendingPathComponent("reports", isDirectory: true)
		try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
		let now = Date()
		func report(_ name: String, body: String, age: TimeInterval) throws -> URL {
			let file = reports.appendingPathComponent(name)
			try Data("{\"app_name\":\"Counter\"}\n\(body)".utf8).write(to: file)
			try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: file.path)
			return file
		}
		let since = now.addingTimeInterval(-60)
		let other = try report("Counter-2026-10-02-101012.ips", body: #"{"pid":777}"#, age: 0)
		XCTAssertEqual(HeadlessCrashReport.processIdentifier(in: other), 777)
		XCTAssertNil(HeadlessCrashReport.newest(in: reports, executable: "Counter", since: since, pid: 4242), "the wait goes on")
		XCTAssertEqual(HeadlessCrashReport.newest(in: reports, executable: "Counter", since: since)?.lastPathComponent, other.lastPathComponent, "pid unknown: the time rule")
		let ours = try report("Counter-2026-10-02-101010.ips", body: #"{"pid":4242}"#, age: 20)
		XCTAssertEqual(HeadlessCrashReport.newest(in: reports, executable: "Counter", since: since, pid: 4242)?.lastPathComponent, ours.lastPathComponent)
		let silent = try report("Counter-2026-10-02-101011.ips", body: "{}", age: 10)
		XCTAssertNil(HeadlessCrashReport.processIdentifier(in: silent))
		XCTAssertEqual(HeadlessCrashReport.newest(in: reports, executable: "Counter", since: since, pid: 4242)?.lastPathComponent, ours.lastPathComponent, "one that names no process is not known to be this launch's")
		try FileManager.default.removeItem(at: ours)
		XCTAssertNil(HeadlessCrashReport.newest(in: reports, executable: "Counter", since: since, pid: 4242), "a report without a process does not end the wait")
	}

	/// The same through a launch: the fake launches pid 4242, and the newest report is another's.
	func testALaunchThatExitsShowsTheReportOfItsOwnProcess() async throws {
		let app = directory.appendingPathComponent("App.app")
		try makeApp(app)
		try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Counter"], format: .xml, options: 0)
			.write(to: app.appendingPathComponent("Info.plist"))
		let environment = exitedEnvironment(exitingProcesses(stderr: ""))
		let reports = environment.diagnosticReports
		try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
		let ours = reports.appendingPathComponent("Counter-2026-10-02-101010.ips")
		try Data(#"""
			{"app_name":"Counter"}
			{"pid":4242,"exception":{"type":"EXC_CRASH","signal":"SIGABRT"}}
			"""#.utf8).write(to: ours)
		let other = reports.appendingPathComponent("Counter-2026-10-02-101011.ips")
		try Data(#"""
			{"app_name":"Counter"}
			{"pid":777,"exception":{"type":"EXC_BAD_ACCESS","signal":"SIGSEGV"}}
			"""#.utf8).write(to: other)
		try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: other.path)
		let message = await upFailure(app, environment)
		XCTAssertEqual(message.components(separatedBy: "\n"), [
			"the app on headless-a exited during launch:",
			"  crash report: \(ours.path)",
			"    exception: EXC_CRASH (SIGABRT)",
			"  if that does not explain it, check its launch arguments (an unknown one can stop it) and the device log"
		])
	}

	/// A launch that fails with the redirection, and not as a settling device fails, is tried once
	/// without it; a settling failure is retried as it was.
	func testALaunchThatFailsWithTheRedirectIsRetriedOnceWithoutIt() async throws {
		struct LaunchFailed: Error, CustomStringConvertible { let description: String }
		let (launching, app) = try await launchingProcesses()
		try makeApp(app)
		let deviceData = deviceData
		for (failure, expected) in [
			("Invalid device path for --stderr", [true, false]),
			// Another code of a settling domain is not the device settling.
			("An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=2)", [true, false]),
			("An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=13)", [true, false]),
			("An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=3)", [true, true])
		] {
			let failed = SimctlSnapshot()
			let processes = FakeProcesses { arguments in
				switch arguments.dropFirst().first {
				case "list":
					return Data(#"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[{"name":"headless-a","udid":"\#(Self.udid)","state":"Booted","isAvailable":true,"dataPath":"\#(deviceData.path)"}]}}"#.utf8)
				case "launch" where arguments.contains { $0.hasPrefix("--stderr=") } && failed.value == nil:
					failed.set([["failed"]])
					throw LaunchFailed(description: failure)
				default:
					return try launching.run(executable: "/usr/bin/xcrun", arguments: arguments)
				}
			}
			let output = OutputLines()
			let notes = OutputLines()
			var environment = environment(processes, output)
			environment.writeError = notes.write
			try await HeadlessTool.run(["up"], project: ToolTestProject(app: app), environment: environment)
			let launches = processes.simctl.filter { $0.first == "launch" }
			XCTAssertEqual(launches.map { $0.contains("--stderr=/tmp/headless-launch/stderr.log") }, expected, failure)
			// On stderr: `up` prints one JSON object on stdout.
			XCTAssertEqual(notes.lines.filter { $0.contains("trying without") }.count, expected == [true, false] ? 1 : 0, "\(notes.lines)")
			XCTAssertEqual(output.lines.filter { $0.contains("trying without") }.count, 0, "\(output.lines)")
			// A retry is one line, on stderr too, and it does not quote `simctl`'s paragraph.
			XCTAssertEqual(output.lines.filter { $0.contains("retrying") }.count, 0, "\(output.lines)")
			XCTAssertEqual(
				notes.lines.filter { $0.contains("retrying") },
				expected == [true, true] ? ["  launch on headless-a: attempt 1 failed (the device is still settling); retrying"] : [],
				failure
			)
			// `up` keeps the data it finds: a retried launch reinstalls nothing.
			XCTAssertFalse(processes.simctl.contains { $0.first == "uninstall" }, "\(processes.simctl)")
		}
	}

	/// Nothing found is never a failure of its own: the hint alone, as before.
	func testALaunchThatExitsWithoutATraceKeepsTheHint() async throws {
		let app = directory.appendingPathComponent("App.app")
		try makeApp(app)
		let hint = "the app on headless-a exited during launch; check its launch arguments (an unknown one can stop it) and the device log"
		// No Info.plist, empty stderr, no reports directory.
		var message = await upFailure(app, exitedEnvironment(exitingProcesses(stderr: "\n \n")))
		XCTAssertEqual(message, hint)
		// An executable name, a reports directory, but only a report this launch did not write, and one
		// that is not an .ips at all.
		try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Counter"], format: .xml, options: 0)
			.write(to: app.appendingPathComponent("Info.plist"))
		let environment = exitedEnvironment(exitingProcesses(stderr: ""))
		try FileManager.default.createDirectory(at: environment.diagnosticReports, withIntermediateDirectories: true)
		let old = environment.diagnosticReports.appendingPathComponent("Counter-2026-10-01-090000.ips")
		try Data("{}\n{}".utf8).write(to: old)
		try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: old.path)
		message = await upFailure(app, environment)
		XCTAssertEqual(message, hint)
		// A report that cannot be read is not known to be this launch's: its process is known, and
		// the report does not name it.
		let unreadable = environment.diagnosticReports.appendingPathComponent("Counter-2026-10-02-101010.ips")
		try Data("not a report".utf8).write(to: unreadable)
		message = await upFailure(app, environment)
		XCTAssertEqual(message, hint)
	}

	// MARK: An app that will not serve

	/// A fake `simctl` whose launched app keeps running, writes `stderr` where `--stderr=` says and
	/// then does `launched` with its data container, in place of publishing an endpoint.
	private func runningProcesses(stderr: String = "", launched: @escaping @Sendable (_ container: URL) throws -> Void = { _ in }) -> FakeProcesses {
		let container = directory.appendingPathComponent("container", isDirectory: true)
		let exiting = exitingProcesses(stderr: stderr)
		return FakeProcesses { arguments in
			let answer = try exiting.run(executable: "/usr/bin/xcrun", arguments: arguments)
			if arguments.dropFirst().first == "launch" { try launched(container) }
			return answer
		}
	}

	private nonisolated static func publish(_ status: String, in container: URL) throws {
		let file = HeadlessEndpoint.statusFile(beside: container.appendingPathComponent(HeadlessEndpoint.containerPath))
		try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
		try Data(status.utf8).write(to: file)
	}

	/// The app's own word ends the wait: no deadline, no rebuild hint, and the app is terminated.
	func testAnAppThatWillNotServeEndsTheWaitAtOnceWithItsReason() async throws {
		let app = directory.appendingPathComponent("App.app")
		try makeApp(app)
		for (status, expected) in [
			(#"{"status":"refused","reason":"no fixtures staged"}"#, "the app on headless-a refused to serve: no fixtures staged"),
			(#"{"reason":"the server did not start: EADDRINUSE","status":"failed"}"#, "the app on headless-a failed to start headless mode: the server did not start: EADDRINUSE")
		] {
			let processes = runningProcesses(stderr: "noise\n") { try Self.publish(status, in: $0) }
			var environment = environment(processes)
			// Long enough that a wait for it fails the test's own bound below.
			environment.connectTimeout = .seconds(20)
			let started = ContinuousClock.now
			let message = await upFailure(app, environment)
			XCTAssertEqual(message, expected)
			XCTAssertLessThan(ContinuousClock.now - started, .seconds(10), "the wait ended on the status, not on the deadline")
			XCTAssertEqual(processes.simctl.last, ["terminate", Self.udid, ToolTestProject.bundle], "an app that will not serve is not left running")
		}
	}

	/// A status file a launch finds must be its own: what an earlier one left is removed before
	/// the launch, and a file that is not a status is not one.
	func testAStatusAnEarlierLaunchLeftIsRemovedBeforeTheLaunch() async throws {
		let (launching, app) = try await launchingProcesses()
		try makeApp(app)
		let container = directory.appendingPathComponent("container", isDirectory: true)
		try Self.publish(#"{"status":"refused","reason":"an earlier launch's"}"#, in: container)
		let statusFile = HeadlessEndpoint.statusFile(beside: container.appendingPathComponent(HeadlessEndpoint.containerPath))
		XCTAssertEqual(statusFile.lastPathComponent, "status.json")
		XCTAssertEqual(statusFile.deletingLastPathComponent(), container.appendingPathComponent(HeadlessEndpoint.containerPath).deletingLastPathComponent())
		let output = OutputLines()
		try await HeadlessTool.run(["up"], project: ToolTestProject(app: app), environment: environment(launching, output))
		XCTAssertEqual(output.lines.count, 1, "the launch went ahead: \(output.lines)")
		XCTAssertFalse(FileManager.default.fileExists(atPath: statusFile.path))

		XCTAssertNil(HeadlessPublishedStatus.read(from: statusFile))
		try Self.publish(#"{"status":"listening","reason":""}"#, in: container)
		XCTAssertNil(HeadlessPublishedStatus.read(from: statusFile), "only a refusal or a failure is a status")
	}

	/// An app that runs and never publishes anything: the deadline's message, then what it wrote to
	/// its standard error.
	func testATimeoutShowsTheEndOfStandardError() async throws {
		let app = directory.appendingPathComponent("App.app")
		try makeApp(app)
		var environment = environment(runningProcesses(stderr: "fixtures: nothing staged\nstill waiting\n"))
		environment.connectTimeout = .seconds(1)
		let message = await upFailure(app, environment)
		let stderrFile = deviceData.appendingPathComponent("tmp/headless-launch/stderr.log")
		XCTAssertEqual(message.components(separatedBy: "\n"), [
			"the app on headless-a did not accept a connection within 1 s (no endpoint published); is it a Debug build that serves headless mode? Rebuild with `headless build`",
			"  its standard error so far (\(stderrFile.path)):",
			"    fixtures: nothing staged",
			"    still waiting"
		])
		// Nothing written: the message alone, as before.
		environment = self.environment(runningProcesses())
		environment.connectTimeout = .zero
		let silent = await upFailure(app, environment)
		XCTAssertEqual(silent, "the app on headless-a did not accept a connection within 0 s (no endpoint published); is it a Debug build that serves headless mode? Rebuild with `headless build`")
	}

	// MARK: The launch's standard error

	/// The live-server fake, on a device whose listing gives its data directory.
	private func launchingProcessesWithDeviceData() async throws -> (FakeProcesses, URL) {
		let (launching, app) = try await launchingProcesses()
		let listing = exitingProcesses(stderr: "")
		let processes = FakeProcesses { arguments in
			try (arguments.dropFirst().first == "list" ? listing : launching).run(executable: "/usr/bin/xcrun", arguments: arguments)
		}
		return (processes, app)
	}

	private var keptLogs: URL { directory.appendingPathComponent("kept", isDirectory: true) }

	private func writeDeviceLog(_ text: String) throws -> URL {
		let file = deviceData.appendingPathComponent("tmp/headless-launch/stderr.log")
		try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
		try Data(text.utf8).write(to: file)
		return file
	}

	/// `up` says where the app's standard error goes, on the host, beside what it printed before.
	func testUpPrintsTheHostPathOfStandardError() async throws {
		let (processes, app) = try await launchingProcessesWithDeviceData()
		try makeApp(app)
		let output = OutputLines()
		try await HeadlessTool.run(["up"], project: ToolTestProject(app: app), environment: environment(processes, output))
		XCTAssertEqual(output.lines.count, 1, "one JSON object: \(output.lines)")
		let printed = try XCTUnwrap(try HeadlessCoding.makeDecoder().decode(JSONValue.self, from: Data(output.lines[0].utf8)).objectValue)
		XCTAssertEqual(printed["stderr"], .string(deviceData.appendingPathComponent("tmp/headless-launch/stderr.log").path))
		XCTAssertEqual(printed.keys.sorted(), ["device", "endpoint", "metadata", "protocolVersion", "routes", "stderr"])
		XCTAssertTrue(processes.simctl.contains { $0.first == "launch" && $0.contains("--stderr=/tmp/headless-launch/stderr.log") })
	}

	/// The app an earlier launch left running is terminated before its endpoint and status files are
	/// removed: still running, it could publish its status again and have it read as this launch's.
	func testALaunchTerminatesTheRunningAppBeforeItRemovesItsFiles() async throws {
		let (processes, app) = try await launchingProcessesWithDeviceData()
		try makeApp(app)
		try await HeadlessTool.run(["up"], project: ToolTestProject(app: app), environment: environment(processes))
		let verbs = processes.simctl.compactMap(\.first)
		let launch = try XCTUnwrap(verbs.firstIndex(of: "launch"))
		// terminate, then the container lookup that finds the files to remove, then the launch.
		XCTAssertEqual(Array(verbs[(launch - 2)...launch]), ["terminate", "get_app_container", "launch"], "\(verbs)")
	}

	/// `down` copies the log out of the device before shutting it down, over an older copy, and
	/// says where; an empty or absent log is not copied.
	func testDownKeepsACopyOfStandardError() async throws {
		let processes = exitingProcesses(stderr: "")
		let output = OutputLines()
		var environment = environment(processes, output)
		environment.keptLogs = keptLogs
		let copy = keptLogs.appendingPathComponent("headless-a.stderr.log")

		try await HeadlessTool.run(["down"], project: ToolTestProject(app: directory), environment: environment)
		XCTAssertEqual(output.lines, [], "no log, nothing kept")
		_ = try writeDeviceLog("")
		try await HeadlessTool.run(["down"], project: ToolTestProject(app: directory), environment: environment)
		XCTAssertEqual(output.lines, [], "an empty log is not kept")
		XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))

		try FileManager.default.createDirectory(at: keptLogs, withIntermediateDirectories: true)
		try Data("an older copy\n".utf8).write(to: copy)
		_ = try writeDeviceLog("fixtures: no fixture for GET /timeline\n")
		try await HeadlessTool.run(["down"], project: ToolTestProject(app: directory), environment: environment)
		XCTAssertEqual(output.lines, ["The app's standard error on headless-a is kept at \(copy.path)"])
		XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "fixtures: no fixture for GET /timeline\n")
		XCTAssertEqual(processes.simctl.last, ["shutdown", Self.udid], "copied before the device is shut down")
	}

	/// `test` keeps the log of each installation of a failed scenario, named under its failure
	/// lines; a passing scenario keeps nothing.
	func testTestKeepsStandardErrorOfAFailedScenarioOnly() async throws {
		func scenario(_ name: String, step: String) throws -> String {
			let file = directory.appendingPathComponent("\(name).json")
			try Data(#"{ "schemaVersion": 1, "name": "\#(name)", "installations": { "a": {}, "b": {} }, "steps": [ { "on": "a", \#(step) } ] }"#.utf8).write(to: file)
			return file.path
		}
		let passing = try scenario("passing", step: #""goto": "drawer""#)
		let failing = try scenario("failing", step: #""goto": "settings""#)
		let log = try writeDeviceLog("fixtures: no fixture for GET /timeline\n")
		// Written "after" every run below begins, whatever second the clock is in: the fake launcher
		// writes nothing, and a log older than its scenario is not kept (checked at the end).
		try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(600)], ofItemAtPath: log.path)
		// Named after the scenario, with a checksum of its name: a second failure on the same device
		// does not replace this copy, and two names that clean to the same text stay apart.
		let checksum = "failing".utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
		let copy = keptLogs.appendingPathComponent("headless-a.failing-\(String(checksum, radix: 16)).stderr.log")
		func run(_ files: [String]) async -> [String] {
			let output = OutputLines()
			var environment = environment(exitingProcesses(stderr: ""), output)
			environment.keptLogs = keptLogs
			environment.scenarioLauncher = FakeLauncher()
			try? await HeadlessTool.run(["test", "--no-build"] + files, project: ToolTestProject(app: directory), environment: environment)
			return output.lines
		}

		var lines = await run([passing])
		XCTAssertEqual(lines.last, "All 1 scenario(s) passed.")
		XCTAssertFalse(lines.contains { $0.contains("standard error") }, "\(lines)")
		XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path), "a passing run keeps nothing")

		lines = await run([failing, passing])
		let failure = try XCTUnwrap(lines.firstIndex(of: "❌ failing"), "\(lines)")
		let next = try XCTUnwrap(lines.firstIndex(of: "▶︎ passing"), "\(lines)")
		// Installation b has no device in this listing, so nothing of its to keep.
		XCTAssertEqual(lines[(failure + 1)..<next].filter { $0.contains("standard error") }, ["   the app's standard error on headless-a: \(copy.path)"], "\(lines)")
		XCTAssertEqual(lines[next - 1], "   the app's standard error on headless-a: \(copy.path)", "under the scenario's failure lines")
		XCTAssertEqual(lines.filter { $0.contains("standard error") }.count, 1, "the passing scenario keeps nothing: \(lines)")
		XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "fixtures: no fixture for GET /timeline\n")

		// A log last written before the scenario began is another launch's: not this failure's.
		try FileManager.default.removeItem(at: copy)
		try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: log.path)
		lines = await run([failing])
		XCTAssertFalse(lines.contains { $0.contains("standard error") }, "\(lines)")
		XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
	}

	/// The default (`--format json`) line: the same object, ordered for a reader.
	func testExecPrintsTheResponseOrderedForAReader() async throws {
		let (processes, app) = try await launchingProcesses()
		_ = try processes.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "launch"])
		let output = OutputLines()
		try await HeadlessTool.run(["exec", "state"], project: ToolTestProject(app: app), environment: environment(processes, output))
		XCTAssertEqual(output.lines.count, 1)
		let line = try XCTUnwrap(output.lines.first)
		XCTAssertFalse(line.contains("\n"), "one line")
		let document = try HeadlessCoding.makeDecoder().decode(JSONValue.self, from: Data(line.utf8))
		let response = try HeadlessCoding.makeDecoder().decode(Response.self, from: Data(line.utf8))
		XCTAssertEqual(document, response.document, "the same members as before")
		XCTAssertEqual(Data(line.utf8).count, Data(document.jsonString.utf8).count, "and nothing but their order differs")
		let order = ["\"ok\":", "\"route\":", "\"state\":", "\"context\":", "\"id\":", "\"actions\":"].map { key in
			line.range(of: key)?.lowerBound
		}
		XCTAssertEqual(order.compactMap { $0 }.count, order.count, line)
		XCTAssertEqual(order.compactMap { $0 }, order.compactMap { $0 }.sorted(), line)
		XCTAssertTrue(line.hasPrefix(#"{"ok":true,"route":"#), line)
	}

	/// `--no-actions` prints the same line without its `actions` member, for a failed response too.
	func testExecNoActionsLeavesOnlyTheActionsOut() async throws {
		let (processes, app) = try await launchingProcesses()
		_ = try processes.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "launch"])
		let output = OutputLines()
		let environment = environment(processes, output)
		try await HeadlessTool.run(["exec", "state"], project: ToolTestProject(app: app), environment: environment)
		try await HeadlessTool.run(["exec", "--no-actions", "state"], project: ToolTestProject(app: app), environment: environment)
		do {
			try await HeadlessTool.run(["exec", "--no-actions", "goto", "nowhere"], project: ToolTestProject(app: app), environment: environment)
			XCTFail("a failed response exited 0")
		} catch {
			XCTAssertNil(HeadlessTool.message(for: error), "\(error)")
		}
		XCTAssertEqual(output.lines.count, 3)
		let documents = try output.lines.map { try XCTUnwrap(try HeadlessCoding.makeDecoder().decode(JSONValue.self, from: Data($0.utf8)).objectValue) }
		XCTAssertNotNil(documents[0]["actions"], "the default output is unchanged")
		XCTAssertFalse(documents[0]["actions"]?.arrayValue?.isEmpty ?? true, output.lines[0])
		var expected = documents[0]
		expected["actions"] = nil
		expected["id"] = documents[1]["id"]
		XCTAssertEqual(documents[1], expected, "everything but actions (and the request's id) is as without the flag")
		XCTAssertNil(documents[2]["actions"], output.lines[2])
		XCTAssertEqual(documents[2]["ok"], false)
		XCTAssertNotNil(documents[2]["error"])
	}

	func testUpRefusesArgumentsThatWouldOverrideTheRunsRuleBeforeTouchingADevice() async throws {
		let (processes, app) = try await launchingProcesses()
		try makeApp(app)
		var project = ToolTestProject(app: app)
		project.upOptions = [HeadlessUpOption("arg", help: "An argument.", repeatable: true) { launch, value in
			launch["arguments"] = .array((launch["arguments"]?.arrayValue ?? []) + [.string(value)])
		}]
		do {
			try await HeadlessTool.run(["up", "--app-moves", "off", "--arg=-headlessAppMoves", "--arg=oneHop"], project: project, environment: environment(processes))
			XCTFail("the launch went ahead")
		} catch {
			XCTAssertEqual(HeadlessTool.exitCode(for: error), 64)
		}
		XCTAssertEqual(processes.simctl, [], "refused before any simctl call")
	}

	func testARefusedHandshakeTerminatesTheAppOnFirstLaunchAndOnRelaunch() async throws {
		let (processes, app) = try await launchingProcesses()
		try makeApp(app)
		var project = ToolTestProject(app: app)
		project.refusal = Refused()
		let launcher = SimulatorLauncher(project: project, environment: environment(processes), appMoves: .oneHop)
		let terminate = ["terminate", Self.udid, ToolTestProject.bundle]

		do {
			_ = try await launcher.launch(installation: "a", options: [:], relaunch: false)
			XCTFail("a refused handshake launched")
		} catch {
			XCTAssertEqual(error as? Refused, Refused())
		}
		XCTAssertEqual(processes.simctl.last, terminate)
		XCTAssertTrue(processes.simctl.contains(["erase", Self.udid]), "a first launch is fresh")

		let before = processes.simctl.count
		do {
			_ = try await launcher.launch(installation: "a", options: [:], relaunch: true)
			XCTFail("a refused handshake relaunched")
		} catch {
			XCTAssertEqual(error as? Refused, Refused())
		}
		let relaunch = Array(processes.simctl.dropFirst(before))
		XCTAssertEqual(relaunch.last, terminate)
		XCTAssertFalse(relaunch.contains { ["erase", "install"].contains($0.first) }, "a relaunch keeps the installation: \(relaunch)")
	}

	func testARefusalIsReportedEvenWhenTerminatingTheAppFails() async throws {
		struct ListFailed: Error {}
		let (launching, app) = try await launchingProcesses()
		try makeApp(app)
		// Every device lookup after the launch fails, so terminating the refused app fails too.
		let processes = FakeProcesses { arguments in
			if arguments.dropFirst().first == "list", launching.simctl.contains(where: { $0.first == "launch" }) {
				throw ListFailed()
			}
			return try launching.run(executable: "/usr/bin/xcrun", arguments: arguments)
		}
		var project = ToolTestProject(app: app)
		project.refusal = Refused()
		let launcher = SimulatorLauncher(project: project, environment: environment(processes), appMoves: .oneHop)
		do {
			_ = try await launcher.launch(installation: "a", options: [:], relaunch: false)
			XCTFail("a refused handshake launched")
		} catch {
			XCTAssertEqual(error as? Refused, Refused(), "\(error)")
		}
		XCTAssertEqual(processes.simctl.last?.first, "list", "the terminate was attempted: \(processes.simctl)")
	}

	func testExecPrintsANonOkResponseAndFailsWithoutAnotherMessage() async throws {
		let (processes, app) = try await launchingProcesses()
		// The endpoint `up` would have left behind.
		_ = try processes.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "launch"])
		let output = OutputLines()
		do {
			try await HeadlessTool.run(["exec", "goto", "nowhere"], project: ToolTestProject(app: app), environment: environment(processes, output))
			XCTFail("a non-ok response succeeded")
		} catch {
			XCTAssertEqual(HeadlessTool.exitCode(for: error), 1)
			XCTAssertNil(HeadlessTool.message(for: error), "the response is the report")
		}
		let document = try XCTUnwrap(output.lines.first)
		XCTAssertTrue(document.contains(#""ok":false"#), document)
	}

	func testExecFormatDeclarationPrintsTheMapAsAMapFile() async throws {
		let (processes, app) = try await launchingProcesses()
		_ = try processes.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "launch"])
		let output = OutputLines()
		try await HeadlessTool.run(["exec", "--format", "declaration", "map"], project: ToolTestProject(app: app), environment: environment(processes, output))
		XCTAssertEqual(output.lines.count, 1, "one write; print ends it with a newline")
		let text = try XCTUnwrap(output.lines.first)
		XCTAssertEqual(try HeadlessCoding.makeDecoder().decode(NavigationMap.self, from: Data(text.utf8)), CounterApp.declaredMap)
		for live in [#""current""#, #""open""#, #""available""#, #""undeclared""#, #""guarantee""#] {
			XCTAssertFalse(text.contains(live), "\(live) describes the screen now, not the declaration: \(text)")
		}
		XCTAssertTrue(text.hasPrefix("{\n  \"routes\" : ["), "pretty-printed: \(text)")
	}

	func testExecFormatDeclarationRefusesAnAppWithoutAMap() async throws {
		let application = CounterApp()
		application.navigationMap = .empty
		let (processes, app) = try await launchingProcesses(application)
		_ = try processes.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "launch"])
		let output = OutputLines()
		do {
			try await HeadlessTool.run(["exec", "--format", "declaration", "map"], project: ToolTestProject(app: app), environment: environment(processes, output))
			XCTFail("wrote an empty declaration")
		} catch {
			XCTAssertEqual(HeadlessTool.exitCode(for: error), 1)
			XCTAssertEqual(HeadlessTool.message(for: error), "the app declares no navigation map; there is nothing to write")
		}
		XCTAssertEqual(output.lines, [])
	}

	/// After `down` the device is shut down and `simctl get_app_container` fails: the app is not
	/// running, which is a usage error, not simctl's failure.
	func testExecAgainstAShutDownDeviceSaysTheAppIsNotRunning() async throws {
		struct NoContainer: Error {}
		let processes = FakeProcesses { arguments in
			switch arguments.dropFirst().first {
			case "list": return deviceList([("headless-a", Self.udid)])
			case "get_app_container": throw NoContainer()
			default: return Data()
			}
		}
		do {
			try await HeadlessTool.run(["exec", "state"], project: ToolTestProject(app: directory), environment: environment(processes))
			XCTFail("exec reached an app that is not running")
		} catch {
			XCTAssertEqual(HeadlessTool.exitCode(for: error), 64, "\(error)")
			XCTAssertEqual(HeadlessTool.message(for: error), "the app on headless-a is not running; run `headless up` first")
		}
	}

	// MARK: Deep links

	/// `open` hands the URL to the installation's own device, once the app has answered.
	func testOpenHandsTheURLToTheInstallationsDeviceOnceTheAppAnswers() async throws {
		let (processes, app) = try await launchingProcesses()
		_ = try processes.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "launch"])
		let output = OutputLines()
		try await HeadlessTool.run(["open", "counter://drawer?from=test"], project: ToolTestProject(app: app), environment: environment(processes, output))
		XCTAssertEqual(Array(processes.simctl.suffix(2)), [
			["spawn", Self.udid, "defaults", "write", "com.apple.launchservices.schemeapproval",
			 "com.apple.CoreSimulator.CoreSimulatorBridge-->counter", ToolTestProject.bundle],
			["openurl", Self.udid, "counter://drawer?from=test"]
		], "the scheme is approved for the app first, or the Simulator holds the link behind an alert")
		XCTAssertEqual(output.lines, [], "nothing to print: the app acts on the link afterwards")
		XCTAssertFalse(processes.calls.contains { $0.contains("OTHER") || $0.contains("UDID-B") }, "another device is never touched")
		// The connection `open` checked with is closed again: the app takes the next client.
		try await HeadlessTool.run(["exec", "state"], project: ToolTestProject(app: app), environment: environment(processes, output))
	}

	/// The approval is for a custom scheme, keyed as the link spells it (the Simulator asks under
	/// that spelling) and, when that differs, lowercased as well; a web link asks for none.
	func testOnlyACustomSchemeIsApprovedAndByItsNameAsWritten() async throws {
		let (processes, app) = try await launchingProcesses()
		_ = try processes.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "launch"])
		func approvals() -> [String] {
			processes.simctl.filter { $0.first == "spawn" }.map { $0[5] }
		}
		for link in ["https://example.com/reset?token=abc", "HTTP://example.com/"] {
			try await HeadlessTool.run(["open", link], project: ToolTestProject(app: app), environment: environment(processes))
			XCTAssertEqual(processes.simctl.last, ["openurl", Self.udid, link])
		}
		XCTAssertEqual(approvals(), [], "\(processes.simctl)")
		try await HeadlessTool.run(["open", "Counter://drawer"], project: ToolTestProject(app: app), environment: environment(processes))
		XCTAssertEqual(approvals(), [
			"com.apple.CoreSimulator.CoreSimulatorBridge-->Counter",
			"com.apple.CoreSimulator.CoreSimulatorBridge-->counter"
		], "as written first: a lowercased key alone leaves the alert up")
		XCTAssertEqual(processes.simctl.last, ["openurl", Self.udid, "Counter://drawer"], "the link itself is opened as written")
		try await HeadlessTool.run(["open", "counter://drawer"], project: ToolTestProject(app: app), environment: environment(processes))
		XCTAssertEqual(approvals().count, 3, "one spelling, one approval")
	}

	/// An approval that cannot be written fails the command: the link is not opened into an alert.
	func testAnApprovalThatFailsStopsBeforeTheLinkIsOpened() async throws {
		let (launching, app) = try await launchingProcesses()
		_ = try launching.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "launch"])
		let processes = FakeProcesses { arguments in
			guard arguments.dropFirst().first == "spawn" else { return try launching.run(executable: "/usr/bin/xcrun", arguments: arguments) }
			throw SystemProcesses.Failed(description: "/usr/bin/xcrun \(arguments.joined(separator: " ")) failed: Unable to spawn")
		}
		do {
			try await HeadlessTool.run(["open", "counter://drawer?token=s3cret"], project: ToolTestProject(app: app), environment: environment(processes))
			XCTFail("opened without the approval")
		} catch {
			XCTAssertTrue("\(error)".hasPrefix("headless-a could not open counter://drawer?token=…: /usr/bin/xcrun simctl spawn UDID-A defaults write"), "\(error)")
			XCTAssertFalse("\(error)".contains("s3cret"), "\(error)")
		}
		XCTAssertFalse(processes.simctl.contains { $0.first == "openurl" })
	}

	/// A link would start a stopped app without headless mode, so `open` refuses before the device
	/// sees it: a device that is gone, an app never launched, and an app that no longer answers.
	func testOpenRefusesAnAppThatIsNotRunningWithoutTouchingTheLink() async throws {
		func refusal(_ processes: FakeProcesses, project: ToolTestProject) async -> String {
			do {
				try await HeadlessTool.run(["open", "counter://drawer?token=s3cret"], project: project, environment: environment(processes))
				XCTFail("open reached an app that is not running")
				return ""
			} catch {
				XCTAssertEqual(HeadlessTool.exitCode(for: error), 64, "\(error)")
				XCTAssertFalse(processes.simctl.contains { $0.first == "openurl" }, "\(processes.simctl)")
				return "\(error)"
			}
		}
		let missing = await refusal(FakeProcesses { _ in deviceList([]) }, project: ToolTestProject(app: directory))
		XCTAssertEqual(missing, "headless-a does not exist; run `headless up` first")

		let (processes, app) = try await launchingProcesses()
		let neverLaunched = await refusal(processes, project: ToolTestProject(app: app))
		XCTAssertEqual(neverLaunched, "the app on headless-a is not running; run `headless up` first")

		_ = try processes.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "launch"])
		server?.stop()
		server = nil
		let gone = await refusal(processes, project: ToolTestProject(app: app))
		XCTAssertTrue(gone.hasPrefix("the app on headless-a did not answer ("), gone)
		XCTAssertTrue(gone.hasSuffix("`open` delivers a URL only to a running headless app, and a link that starts the app is not supported: run `headless up` first"), gone)
		XCTAssertFalse(gone.contains("s3cret"), gone)
	}

	/// The check and the delivery are two steps: an app that goes away between them is found by
	/// asking again on the same connection, and what the link may have started is terminated.
	func testAnAppThatStopsWhileTheLinkIsDeliveredFailsTheCommandAndIsTerminated() async throws {
		let (launching, app) = try await launchingProcesses()
		_ = try launching.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "launch"])
		let serving = try XCTUnwrap(server)
		let processes = FakeProcesses { arguments in
			if arguments.dropFirst().first == "openurl" {
				// The server is the main actor's; the tool calls this from wherever it runs.
				if Thread.isMainThread {
					MainActor.assumeIsolated { serving.stop() }
				} else {
					DispatchQueue.main.sync { serving.stop() }
				}
			}
			return try launching.run(executable: "/usr/bin/xcrun", arguments: arguments)
		}
		do {
			try await HeadlessTool.run(["open", "counter://drawer?token=s3cret"], project: ToolTestProject(app: app), environment: environment(processes))
			XCTFail("the link was reported as delivered to an app that is gone")
		} catch {
			XCTAssertEqual(HeadlessTool.exitCode(for: error), 1)
			XCTAssertTrue("\(error)".hasPrefix("the app on headless-a stopped answering while the link was delivered ("), "\(error)")
			XCTAssertTrue("\(error)".hasSuffix("so it was terminated: run `headless up` and open the link again"), "\(error)")
			XCTAssertFalse("\(error)".contains("s3cret"), "\(error)")
		}
		XCTAssertEqual(Array(processes.simctl.filter { ["openurl", "terminate"].contains($0.first) }.suffix(2)), [
			["openurl", Self.udid, "counter://drawer?token=s3cret"],
			["terminate", Self.udid, ToolTestProject.bundle]
		])
	}

	/// `simctl`'s failure names its whole command line, the link included: its query values are
	/// left out of what the tool reports.
	func testAFailedOpenReportsSimctlsErrorWithoutTheLinksQueryValues() async throws {
		let (launching, app) = try await launchingProcesses()
		_ = try launching.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "launch"])
		let processes = FakeProcesses { arguments in
			guard arguments.dropFirst().first == "openurl" else { return try launching.run(executable: "/usr/bin/xcrun", arguments: arguments) }
			throw SystemProcesses.Failed(description: "/usr/bin/xcrun \(arguments.joined(separator: " ")) failed: The operation couldn’t be completed. (OSStatus error -10814.)")
		}
		do {
			try await HeadlessTool.run(["open", "nobody://reset?token=s3cret#frag"], project: ToolTestProject(app: app), environment: environment(processes))
			XCTFail("a failed openurl passed")
		} catch {
			XCTAssertEqual(HeadlessTool.exitCode(for: error), 1)
			XCTAssertEqual("\(error)", "headless-a could not open nobody://reset?token=…#…: /usr/bin/xcrun simctl openurl UDID-A nobody://reset?token=…#… failed: The operation couldn’t be completed. (OSStatus error -10814.)")
		}
	}

	/// A scenario's `openURL` reaches the simulator launcher's device, and prints without its values.
	func testAScenariosOpenURLRunsOnItsInstallationsDeviceAndPrintsRedacted() async throws {
		let (processes, app) = try await launchingProcesses()
		try makeApp(app)
		let file = directory.appendingPathComponent("link.json")
		try Data(#"""
		{ "schemaVersion": 1, "name": "link", "installations": { "a": {} },
		  "steps": [ { "name": "reset link", "openURL": "counter://reset?token=s3cret" } ] }
		"""#.utf8).write(to: file)
		let output = OutputLines()
		var environment = environment(processes, output)
		environment.scenarioLauncher = ClosingLauncher(base: SimulatorLauncher(project: ToolTestProject(app: app), environment: environment, appMoves: .oneHop))
		try await HeadlessTool.run(["test", "--no-build", file.path], project: ToolTestProject(app: app), environment: environment)
		XCTAssertEqual(processes.simctl.filter { $0.first == "openurl" }, [["openurl", Self.udid, "counter://reset?token=s3cret"]])
		XCTAssertEqual(output.lines.filter { $0.hasPrefix("  ") && $0.hasPrefix("   time: ") == false }, [#"  ✓ steps[0] "reset link" openURL counter://reset?token=… → home"#])
		XCTAssertFalse(output.lines.joined().contains("s3cret"), "\(output.lines)")
	}

	/// On a booted device a failed container lookup is not "not running": its own error is reported.
	func testExecOnABootedDeviceReportsAFailedContainerLookupAsItIs() async throws {
		struct ServiceDown: Error, CustomStringConvertible { var description: String { "CoreSimulator is not available" } }
		let booted = Data(String(decoding: deviceList([("headless-a", Self.udid)]), as: UTF8.self)
			.replacingOccurrences(of: "Shutdown", with: "Booted").utf8)
		let processes = FakeProcesses { arguments in
			switch arguments.dropFirst().first {
			case "list": return booted
			case "get_app_container": throw ServiceDown()
			default: return Data()
			}
		}
		do {
			try await HeadlessTool.run(["exec", "state"], project: ToolTestProject(app: directory), environment: environment(processes))
			XCTFail("exec went on without a container")
		} catch {
			XCTAssertEqual(HeadlessTool.exitCode(for: error), 1, "\(error)")
			XCTAssertEqual(HeadlessTool.message(for: error), "CoreSimulator is not available")
		}
	}

	/// A launch that stages files stops the app `up` left running first, so it cannot write over
	/// them as it quits; an app that is not running (terminate fails) is fine.
	func testALaunchThatStagesTerminatesTheAppBeforeStaging() async throws {
		let (launching, app) = try await launchingProcesses()
		try makeApp(app)
		struct NotRunning: Error {}
		for terminateFails in [false, true] {
			let processes = FakeProcesses { arguments in
				if terminateFails, arguments.dropFirst().first == "terminate" { throw NotRunning() }
				return try launching.run(executable: "/usr/bin/xcrun", arguments: arguments)
			}
			let staged = SimctlSnapshot()
			var project = ToolTestProject(app: app)
			project.stage = { _ in staged.set(processes.simctl) }
			try await HeadlessTool.run(["up"], project: project, environment: environment(processes))
			let before = try XCTUnwrap(staged.value, "staged (terminate fails: \(terminateFails))")
			XCTAssertEqual(Array(before.suffix(2)), [
				["terminate", Self.udid, ToolTestProject.bundle],
				["get_app_container", Self.udid, ToolTestProject.bundle, "data"]
			], "terminate fails: \(terminateFails): \(before)")
		}
	}

	// MARK: Scenarios

	func testTestWithoutAMapRunsWhatLoadsAndReportsTheRestAsFailed() async throws {
		let good = directory.appendingPathComponent("good.json")
		try Data(#"{ "schemaVersion": 1, "name": "good", "installations": { "a": {} }, "steps": [ { "expect": [ { "route": "home" } ] } ] }"#.utf8).write(to: good)
		let broken = directory.appendingPathComponent("broken.json")
		try Data("{ not json".utf8).write(to: broken)
		var environment = environment(FakeProcesses { _ in deviceList([]) })
		let output = OutputLines()
		environment.write = output.write
		environment.scenarioLauncher = FakeLauncher()

		do {
			try await HeadlessTool.run(["test", "--no-build", broken.path, good.path], project: ToolTestProject(app: directory), environment: environment)
			XCTFail("a run with an unreadable scenario passed")
		} catch {
			XCTAssertNil(HeadlessTool.message(for: error), "the summary is the report")
			XCTAssertEqual(HeadlessTool.exitCode(for: error), 1)
		}
		let lines = output.lines
		XCTAssertEqual(lines.first, "❌ broken.json")
		XCTAssertTrue(lines[1].hasPrefix("   invalid JSON: "), "one readable line: \(lines)")
		XCTAssertTrue(lines.contains("1 of 2 scenario(s) failed the check and will not run; running the other 1."), "\(lines)")
		XCTAssertFalse(lines.contains { $0.hasPrefix("Route check") }, "no map, no route check: \(lines)")
		XCTAssertTrue(lines.contains("▶︎ good"), "\(lines)")
		XCTAssertTrue(lines.contains { $0.hasPrefix("✅ good (") }, "\(lines)")
		XCTAssertEqual(lines.last, "1 of 2 scenario(s) failed: broken.json")
	}

	func testTestWithAMapPrintsTheRouteCheckAndSkipsWhatFailsIt() async throws {
		let map = directory.appendingPathComponent("map.json")
		try HeadlessCoding.makeEncoder().encode(CounterApp.declaredMap).write(to: map)
		let good = directory.appendingPathComponent("good.json")
		try Data(#"{ "schemaVersion": 1, "name": "good", "installations": { "a": {} }, "steps": [ { "goto": "drawer" } ] }"#.utf8).write(to: good)
		let stray = directory.appendingPathComponent("stray.json")
		try Data(#"{ "schemaVersion": 1, "name": "stray", "installations": { "a": {} }, "steps": [ { "goto": "nowhere" } ] }"#.utf8).write(to: stray)
		var project = ToolTestProject(app: directory)
		project.navigationMap = map
		func run(_ words: [String]) async -> (lines: [String], error: (any Error)?) {
			var environment = environment(FakeProcesses { _ in deviceList([]) })
			let output = OutputLines()
			environment.write = output.write
			environment.scenarioLauncher = FakeLauncher()
			do {
				try await HeadlessTool.run(words, project: project, environment: environment)
				return (output.lines, nil)
			} catch {
				return (output.lines, error)
			}
		}

		let mixed = await run(["test", "--no-build", stray.path, good.path])
		XCTAssertNil(mixed.error.flatMap(HeadlessTool.message(for:)), "the summary is the report")
		XCTAssertEqual(mixed.lines.first, "❌ stray")
		XCTAssertTrue(mixed.lines.contains("1 of 2 scenario(s) failed the check and will not run; running the other 1."), "\(mixed.lines)")
		XCTAssertTrue(mixed.lines.contains("▶︎ good"), "\(mixed.lines)")
		XCTAssertEqual(mixed.lines.last, "1 of 2 scenario(s) failed: stray")

		let clean = await run(["test", "--no-build", good.path])
		XCTAssertNil(clean.error)
		XCTAssertEqual(clean.lines.first, "All 1 scenario(s) passed the check.")
		XCTAssertEqual(clean.lines.last, "All 1 scenario(s) passed.")

		let rejected = await run(["test", stray.path])
		XCTAssertNotNil(rejected.error)
		XCTAssertEqual(rejected.lines.last, "1 of 1 scenario(s) failed the check; nothing was built or launched.")

		let lint = await run(["test", "--lint", good.path])
		XCTAssertNil(lint.error)
		XCTAssertEqual(lint.lines, ["✓ good", "All 1 scenario(s) passed the check."])

		let lintedStray = await run(["test", "--lint", stray.path])
		XCTAssertEqual(lintedStray.error.map(HeadlessTool.exitCode(for:)), 1)
		XCTAssertEqual(lintedStray.lines.count, 3, "the failure once, then the summary: \(lintedStray.lines)")
		XCTAssertEqual(lintedStray.lines.last, "1 of 1 scenario(s) failed the check.")
	}

	/// Without a map, `--lint` checks everything but routes and says so.
	func testLintWithoutAMapChecksAllButRoutes() async throws {
		let good = directory.appendingPathComponent("good.json")
		try Data(#"{ "schemaVersion": 1, "name": "good", "installations": { "a": {} }, "steps": [ { "goto": "nowhere", "capture": { "id": "/state/id" } } ] }"#.utf8).write(to: good)
		let bad = directory.appendingPathComponent("bad.json")
		try Data(#"{ "schemaVersion": 1, "name": "bad", "installations": { "a": {} }, "steps": [ { "expect": [ { "exists": "/states/id" } ] } ] }"#.utf8).write(to: bad)
		let skipped = #"Route and action checks skipped: no navigation map is configured (headless.json "map")."#
		func lint(_ file: URL) async -> (lines: [String], error: (any Error)?, calls: [[String]]) {
			let processes = FakeProcesses()
			let output = OutputLines()
			do {
				try await HeadlessTool.run(["test", "--lint", file.path], project: ToolTestProject(app: directory), environment: environment(processes, output))
				return (output.lines, nil, processes.calls)
			} catch {
				return (output.lines, error, processes.calls)
			}
		}

		let passed = await lint(good)
		XCTAssertNil(passed.error, "an undeclared route is not checked without a map")
		XCTAssertEqual(passed.lines, ["✓ good", skipped, "All 1 scenario(s) passed the check."])
		XCTAssertEqual(passed.calls, [])

		let failed = await lint(bad)
		let error = try XCTUnwrap(failed.error, "a pointer outside the response passed")
		XCTAssertEqual(HeadlessTool.exitCode(for: error), 1)
		XCTAssertNil(HeadlessTool.message(for: error), "the summary is the report")
		XCTAssertEqual(failed.lines.count, 4, "\(failed.lines)")
		XCTAssertEqual(failed.lines.first, "✗ bad")
		XCTAssertTrue(failed.lines[1].hasPrefix("   steps[0]: expect exists: pointer '/states/id' starts with 'states'"), "\(failed.lines)")
		XCTAssertEqual(Array(failed.lines.suffix(2)), [skipped, "1 of 1 scenario(s) failed the check."])
		XCTAssertEqual(failed.calls, [])
	}

	/// Without a map, `test` runs the same check first: a file that fails it is reported and nothing
	/// is built for it.
	func testTestWithoutAMapRefusesAFileThatFailsTheCheckWithoutBuilding() async throws {
		let bad = directory.appendingPathComponent("bad.json")
		try Data(#"{ "schemaVersion": 1, "name": "bad", "installations": { "a": {} }, "steps": [ { "perform": { "action": "open", "arguments": { "id": "${id}" } } } ] }"#.utf8).write(to: bad)
		let processes = FakeProcesses()
		let output = OutputLines()
		var project = ToolTestProject(app: directory)
		project.buildBody = { _ in throw Refused() }
		var environment = environment(processes, output)
		environment.scenarioLauncher = FakeLauncher()
		do {
			try await HeadlessTool.run(["test", bad.path], project: project, environment: environment)
			XCTFail("a scenario that fails the check ran")
		} catch {
			XCTAssertNil(HeadlessTool.message(for: error), "the summary is the report, not the refused build: \(error)")
			XCTAssertEqual(HeadlessTool.exitCode(for: error), 1)
		}
		XCTAssertEqual(output.lines, [
			"❌ bad",
			"   steps[0]: '${id}' is never captured before this step",
			"1 of 1 scenario(s) failed the check; nothing was built or launched."
		])
		XCTAssertEqual(processes.calls, [])
	}

	/// Each step line says what the step did: its command as written, where the handler started,
	/// and where the app was after.
	func testTestPrintsWhatEachStepDid() async throws {
		let file = directory.appendingPathComponent("lines.json")
		try Data(#"""
		{ "schemaVersion": 1, "name": "lines", "installations": { "a": {} },
		  "steps": [
		    { "perform": { "action": "increment" }, "capture": { "here": "/route" } },
		    { "name": "open", "goto": "drawer" },
		    { "wait": { "condition": "route", "arguments": { "route": "drawer" } } },
		    { "expect": [ { "route": "drawer" } ] },
		    { "goto": "${here}" }
		  ],
		  "teardown": [
		    { "perform": { "action": "increment" } },
		    { "name": "again", "perform": { "action": "close" }, "unless": [ { "route": "home" } ] }
		  ] }
		"""#.utf8).write(to: file)
		var environment = environment(FakeProcesses { _ in deviceList([]) })
		let output = OutputLines()
		environment.write = output.write
		environment.scenarioLauncher = FakeLauncher()
		try await HeadlessTool.run(["test", "--no-build", file.path], project: ToolTestProject(app: directory), environment: environment)
		let steps = output.lines.filter { $0.hasPrefix("  ") && $0.hasPrefix("   time: ") == false }
		XCTAssertEqual(steps, [
			"  ✓ steps[0] perform increment: home → home",
			#"  ✓ steps[1] "open" goto drawer via open-drawer: home → drawer"#,
			"  ✓ steps[2] wait route → drawer",
			"  ✓ steps[3] state → drawer",
			"  ✓ steps[4] goto ${here} via close: drawer → home",
			"  ✓ teardown[0] perform increment: home → home",
			#"  – teardown[1] "again" perform close (skipped: unless held) → home"#
		], "\(output.lines)")
	}

	// MARK: Actions and coverage

	/// Runs `words` with `map` (encoded to a file) as the project's map; what was printed, the error,
	/// and every process call.
	private func runTool(_ words: [String], map: NavigationMap?) async throws -> (lines: [String], error: (any Error)?, calls: [[String]]) {
		var project = ToolTestProject(app: directory)
		if let map {
			let file = directory.appendingPathComponent("map.json")
			try HeadlessCoding.makeEncoder().encode(map).write(to: file)
			project.navigationMap = file
		}
		let processes = FakeProcesses { _ in deviceList([]) }
		let output = OutputLines()
		var environment = environment(processes, output)
		environment.scenarioLauncher = FakeLauncher()
		do {
			try await HeadlessTool.run(words, project: project, environment: environment)
			return (output.lines, nil, processes.calls)
		} catch {
			return (output.lines, error, processes.calls)
		}
	}

	private func scenarioFile(_ name: String, steps: String) throws -> String {
		let file = directory.appendingPathComponent("\(name).json")
		try Data(#"{ "schemaVersion": 1, "name": "\#(name)", "installations": { "a": {} }, "steps": \#(steps) }"#.utf8).write(to: file)
		return file.path
	}

	func testLintChecksActionsAgainstTheCatalog() async throws {
		let typo = try scenarioFile("typo", steps: #"[ { "perform": { "action": "incremnt" } } ]"#)
		let linted = try await runTool(["test", "--lint", typo], map: CounterApp.declaredMap)
		XCTAssertEqual(linted.error.map(HeadlessTool.exitCode(for:)), 1)
		XCTAssertEqual(linted.lines, [
			"✗ typo",
			"   steps[0]: unknown action 'incremnt' (no route declares it)",
			"1 of 1 scenario(s) failed the check."
		])
		XCTAssertEqual(linted.calls, [])
	}

	/// A map without a catalog says so, in one line beside the summary.
	func testLintWithAMapWithoutACatalogSaysActionChecksAreSkipped() async throws {
		let good = try scenarioFile("good", steps: #"[ { "perform": { "action": "anything" }, "expect": [ { "route": "home" } ] } ]"#)
		let map = NavigationMap(routes: [RouteDeclaration(route: "home", summary: "Home.")])
		let linted = try await runTool(["test", "--lint", good], map: map)
		XCTAssertNil(linted.error)
		XCTAssertEqual(linted.lines, ["✓ good", "Action checks skipped: the map has no catalog.", "All 1 scenario(s) passed the check."])
		let withCatalog = try await runTool(["test", "--lint", try scenarioFile("good2", steps: "[]")], map: CounterApp.declaredMap)
		XCTAssertEqual(withCatalog.lines, ["✓ good2", "All 1 scenario(s) passed the check."])
	}

	/// A map with problems is refused before any scenario is checked, with or without `--lint`.
	func testAMapWithProblemsIsRefusedBeforeAnyScenario() async throws {
		let good = try scenarioFile("good", steps: "[]")
		let invalid = NavigationMap(routes: [
			RouteDeclaration(route: "home", summary: "", actions: []),
			RouteDeclaration(route: "drawer", summary: "")
		])
		let path = directory.appendingPathComponent("map.json").path
		for words in [["test", "--lint", good], ["test", good]] {
			let result = try await runTool(words, map: invalid)
			XCTAssertEqual(result.error.map(HeadlessTool.exitCode(for:)), 1, "\(words)")
			XCTAssertNil(result.error.flatMap(HeadlessTool.message(for:)), "printed, not thrown: \(words)")
			XCTAssertEqual(result.lines, invalid.problems.map { "\(path): \($0)" } + [
				"The navigation map has 1 problem(s); fix the adapter's declaration and regenerate the map file. No scenario was checked."
			], "\(words)")
			XCTAssertEqual(result.calls, [], "\(words)")
		}
	}

	/// The map's problems come before anything else that is wrong with the invocation: a map without
	/// a catalog under `--coverage`, and no scenario to run.
	func testAMapWithProblemsIsRefusedBeforeCoverageAndBeforeLookingForScenarios() async throws {
		let good = try scenarioFile("good", steps: "[]")
		// No catalog, and a route declared twice.
		let invalid = NavigationMap(routes: [
			RouteDeclaration(route: "home", summary: ""),
			RouteDeclaration(route: "home", summary: "")
		])
		XCTAssertFalse(invalid.hasCatalog)
		XCTAssertFalse(invalid.problems.isEmpty)
		let path = directory.appendingPathComponent("map.json").path
		let refusal = invalid.problems.map { "\(path): \($0)" } + [
			"The navigation map has \(invalid.problems.count) problem(s); fix the adapter's declaration and regenerate the map file. No scenario was checked."
		]
		// `--no-build` and no file: the project's scenarios directory does not exist, so there are none.
		for words in [["test", "--coverage", good], ["test", "--no-build"], ["test", "--lint"]] {
			let result = try await runTool(words, map: invalid)
			XCTAssertEqual(result.error.map(HeadlessTool.exitCode(for:)), 1, "reported, not a usage error: \(words)")
			XCTAssertNil(result.error.flatMap(HeadlessTool.message(for:)), "printed, not thrown: \(words)")
			XCTAssertEqual(result.lines, refusal, "\(words)")
			XCTAssertEqual(result.calls, [], "\(words)")
		}
	}

	func testCoverageNeedsAMapWithACatalog() async throws {
		let good = try scenarioFile("good", steps: "[]")
		let withoutMap = try await runTool(["test", "--coverage", good], map: nil)
		XCTAssertEqual(withoutMap.error.map(HeadlessTool.exitCode(for:)), 64)
		XCTAssertEqual(withoutMap.error.flatMap(HeadlessTool.message(for:)),
			#"--coverage needs a navigation map with a catalog; none is configured (headless.json "map")"#)
		let withoutCatalog = try await runTool(["test", "--coverage", good], map: NavigationMap(routes: [RouteDeclaration(route: "home", summary: "")]))
		XCTAssertEqual(withoutCatalog.error.map(HeadlessTool.exitCode(for:)), 64)
		XCTAssertTrue(withoutCatalog.error.flatMap(HeadlessTool.message(for:))?.contains("the configured map has none") == true,
			"\(String(describing: withoutCatalog.error))")
		XCTAssertEqual(withoutMap.lines + withoutCatalog.lines, [], "refused before anything runs")
		XCTAssertEqual(withoutMap.calls + withoutCatalog.calls, [])
	}

	/// After the summary, passing or failing; the exit status is the run's.
	func testCoverageIsPrintedAfterTheSummaryAndLeavesTheExitStatus() async throws {
		let steps = #"""
		[ { "perform": { "action": "increment" } },
		  { "perform": { "action": "rename" }, "expect": [ { "error": "invalidArgument" } ] },
		  { "goto": "drawer" },
		  { "perform": { "action": "close" } } ]
		"""#
		let coverage = [
			"Adapter action coverage: 3 of 12 declared pairs executed.",
			"  never executed: home increment-later, home increment-slowly, home broken-transition, home reject, home crash, "
				+ "drawer settings-from-header, drawer settings-from-footer, drawer profile",
			"  rejected only: home rename (invalidArgument)"
		]
		// The error the scenario expects never reached a handler: the step is named, with the check.
		func refused(_ scenario: String) -> String {
			"\n  expected errors refused before a handler ran: a missing required value (\(scenario) steps[1])"
				+ " (the session's check answered, not the app: such a step is no evidence about the app)"
		}
		let passing = try await runTool(["test", "--no-build", "--coverage", try scenarioFile("pass", steps: steps)], map: CounterApp.declaredMap)
		XCTAssertNil(passing.error)
		XCTAssertEqual(Array(passing.lines.suffix(2)), ["All 1 scenario(s) passed.", coverage.joined(separator: "\n") + refused("pass")], "\(passing.lines)")

		let failingSteps = steps.replacingOccurrences(of: #"{ "action": "close" } }"#, with: #"{ "action": "close" }, "expect": [ { "equals": { "pointer": "/state/count", "value": 99 } } ] }"#)
		let failing = try await runTool(["test", "--no-build", "--coverage", try scenarioFile("fail", steps: failingSteps)], map: CounterApp.declaredMap)
		XCTAssertEqual(failing.error.map(HeadlessTool.exitCode(for:)), 1)
		XCTAssertEqual(Array(failing.lines.suffix(2)), ["1 of 1 scenario(s) failed: fail", coverage.joined(separator: "\n") + refused("fail")], "\(failing.lines)")

		let without = try await runTool(["test", "--no-build", try scenarioFile("plain", steps: steps)], map: CounterApp.declaredMap)
		XCTAssertNil(without.error)
		XCTAssertEqual(without.lines.last, "All 1 scenario(s) passed.", "no coverage unless asked")
	}

	/// The run's own `terminate` is numbered after the teardown steps that ran, so its index can
	/// name a declared step; it is printed as what it is.
	func testTheRunsOwnTerminatePrintsAsItself() throws {
		let scenario = try HeadlessCoding.makeDecoder().decode(Scenario.self, from: Data(#"""
		{ "schemaVersion": 1, "name": "t", "installations": { "a": {} }, "steps": [],
		  "teardown": [ { "perform": { "action": "close" } } ] }
		"""#.utf8))
		let terminate = StepReport(phase: "teardown", index: 0, name: "terminate", installation: "a", command: "terminate", route: nil, failures: ["x"])
		XCTAssertEqual(HeadlessReportText.line(for: terminate, in: scenario), #"  ✗ teardown[0] "terminate" terminate"#)
	}

	/// A step that passed on the error it expects says so on its line; one that failed on an error,
	/// expected or not, keeps its line and its failure lines.
	func testAStepThatGotTheErrorItExpectsSaysSoOnItsLine() async throws {
		let file = directory.appendingPathComponent("errors.json")
		try Data(#"""
		{ "schemaVersion": 1, "name": "errors", "installations": { "a": {} },
		  "steps": [
		    { "name": "refused", "goto": "settings", "expect": [ { "error": "unreachable" }, { "route": "home" } ] },
		    { "perform": { "action": "increment" } },
		    { "goto": "settings" }
		  ] }
		"""#.utf8).write(to: file)
		var environment = environment(FakeProcesses { _ in deviceList([]) })
		let output = OutputLines()
		environment.write = output.write
		environment.scenarioLauncher = FakeLauncher()
		do {
			try await HeadlessTool.run(["test", "--no-build", file.path], project: ToolTestProject(app: directory), environment: environment)
			XCTFail("an unexpected error passed")
		} catch {
			XCTAssertNil(HeadlessTool.message(for: error), "\(error)")
		}
		let steps = output.lines.filter { $0.hasPrefix("  ") && $0.hasPrefix("   ") == false }
		XCTAssertEqual(steps, [
			#"  ✓ steps[0] "refused" goto settings → home (unreachable, as expected)"#,
			"  ✓ steps[1] perform increment: home → home",
			"  ✗ steps[2] goto settings → home"
		], "\(output.lines)")
		XCTAssertTrue(output.lines.contains { $0.hasPrefix("   steps[2]: ") && $0.contains("unreachable") }, "the failure keeps its lines: \(output.lines)")

		let scenario = try HeadlessCoding.makeDecoder().decode(Scenario.self, from: Data(contentsOf: file))
		func line(failures: [String], skipped: Bool = false, errorCode: String?) -> String {
			HeadlessReportText.line(for: StepReport(
				phase: "steps", index: 0, name: nil, installation: "a", command: "goto", route: "home",
				failures: failures, skipped: skipped, errorCode: errorCode
			), in: scenario)
		}
		XCTAssertEqual(line(failures: [], errorCode: "actionFailed"), "  ✓ steps[0] goto settings → home (actionFailed, as expected)")
		XCTAssertEqual(line(failures: ["x"], errorCode: "actionFailed"), "  ✗ steps[0] goto settings → home")
		XCTAssertEqual(line(failures: [], errorCode: nil), "  ✓ steps[0] goto settings → home")
	}

	/// `--report` writes every scenario's report — rejected ones as setup failures — and the run
	/// still fails as it would without it.
	func testTestReportWritesEveryScenarioIncludingRejectedOnes() async throws {
		let good = directory.appendingPathComponent("good.json")
		try Data(#"{ "schemaVersion": 1, "name": "good", "installations": { "a": {} }, "steps": [ { "perform": { "action": "increment" } } ] }"#.utf8).write(to: good)
		let broken = directory.appendingPathComponent("broken.json")
		try Data("{ not json".utf8).write(to: broken)
		let reports = directory.appendingPathComponent("out/reports.json")
		try FileManager.default.createDirectory(at: reports.deletingLastPathComponent(), withIntermediateDirectories: true)
		try Data("stale".utf8).write(to: reports)
		var environment = environment(FakeProcesses { _ in deviceList([]) })
		environment.scenarioLauncher = FakeLauncher()
		do {
			try await HeadlessTool.run(["test", "--no-build", "--report", reports.path, broken.path, good.path], project: ToolTestProject(app: directory), environment: environment)
			XCTFail("a run with an unreadable scenario passed")
		} catch {
			XCTAssertNil(HeadlessTool.message(for: error), "the summary is the report: \(error)")
			XCTAssertEqual(HeadlessTool.exitCode(for: error), 1)
		}
		let written = try HeadlessCoding.makeDecoder().decode([ScenarioReport].self, from: Data(contentsOf: reports))
		XCTAssertEqual(written.map(\.scenario), ["broken.json", "good"])
		XCTAssertEqual(written[0].steps, [])
		XCTAssertFalse(written[0].completedAllSteps)
		XCTAssertTrue(written[0].setupFailure?.hasPrefix("invalid JSON: ") == true, "\(written[0])")
		XCTAssertTrue(written[1].passed)
		XCTAssertEqual(written[1].steps.map(\.command), ["perform"])
		XCTAssertEqual(written[1].steps.first?.execution?.action, "increment")
		XCTAssertEqual(
			try FileManager.default.contentsOfDirectory(atPath: reports.deletingLastPathComponent().path),
			["reports.json"],
			"replaced in place, no temporary file left beside it"
		)
	}

	func testTestReportIsWrittenWhenEveryScenarioIsRejectedAndNothingIsBuilt() async throws {
		let bad = directory.appendingPathComponent("bad.json")
		try Data(#"{ "schemaVersion": 1, "name": "bad", "installations": { "a": {} }, "steps": [ { "perform": { "action": "open", "arguments": { "id": "${id}" } } } ] }"#.utf8).write(to: bad)
		let reports = directory.appendingPathComponent("reports.json")
		var project = ToolTestProject(app: directory)
		project.buildBody = { _ in throw Refused() }
		var environment = environment(FakeProcesses())
		environment.scenarioLauncher = FakeLauncher()
		do {
			try await HeadlessTool.run(["test", "--report=\(reports.path)", bad.path], project: project, environment: environment)
			XCTFail("a scenario that fails the check ran")
		} catch {
			XCTAssertNil(HeadlessTool.message(for: error), "the summary is the report, not the refused build: \(error)")
		}
		let written = try HeadlessCoding.makeDecoder().decode([ScenarioReport].self, from: Data(contentsOf: reports))
		XCTAssertEqual(written, [ScenarioReport(
			scenario: "bad",
			setupFailure: "steps[0]: '${id}' is never captured before this step",
			steps: [],
			teardown: [],
			completedAllSteps: false,
			durationSeconds: 0
		)])
	}

	/// A failed build still replaces the report: the rejected scenarios, then every runnable one as
	/// not run, so it never keeps describing an earlier run. The command fails with the build's error.
	func testTestReportIsWrittenWhenTheBuildFails() async throws {
		let good = directory.appendingPathComponent("good.json")
		try Data(#"{ "schemaVersion": 1, "name": "good", "installations": { "a": {} }, "steps": [ { "perform": { "action": "increment" } } ] }"#.utf8).write(to: good)
		let broken = directory.appendingPathComponent("broken.json")
		try Data("{ not json".utf8).write(to: broken)
		let reports = directory.appendingPathComponent("reports.json")
		try Data("stale".utf8).write(to: reports)
		var project = ToolTestProject(app: directory)
		project.buildBody = { _ in throw Refused() }
		var environment = environment(FakeProcesses())
		environment.scenarioLauncher = FakeLauncher()
		do {
			try await HeadlessTool.run(["test", "--report", reports.path, broken.path, good.path], project: project, environment: environment)
			XCTFail("ran without a build")
		} catch {
			XCTAssertEqual(error as? Refused, Refused(), "the build's own error: \(error)")
		}
		let written = try HeadlessCoding.makeDecoder().decode([ScenarioReport].self, from: Data(contentsOf: reports))
		XCTAssertEqual(written.map(\.scenario), ["broken.json", "good"])
		XCTAssertTrue(written[0].setupFailure?.hasPrefix("invalid JSON: ") == true, "\(written[0])")
		XCTAssertTrue(written[1].setupFailure?.hasPrefix("not run: the build failed") == true, "\(written[1])")
		XCTAssertEqual(written[1].steps, [])
		XCTAssertFalse(written[1].completedAllSteps)
	}

	/// The summary is printed before the report is written, so a report that cannot be written does
	/// not hide it; the run then fails with the write's error.
	func testTheSummaryIsPrintedWhenTheReportCannotBeWritten() async throws {
		let good = directory.appendingPathComponent("good.json")
		try Data(#"{ "schemaVersion": 1, "name": "good", "installations": { "a": {} }, "steps": [ { "perform": { "action": "increment" } } ] }"#.utf8).write(to: good)
		let broken = directory.appendingPathComponent("broken.json")
		try Data("{ not json".utf8).write(to: broken)
		let reports = directory.appendingPathComponent("missing/reports.json")
		for (files, summary) in [([broken, good], "1 of 2 scenario(s) failed: broken.json"), ([good], "All 1 scenario(s) passed.")] {
			let output = OutputLines()
			var environment = environment(FakeProcesses { _ in deviceList([]) }, output)
			environment.scenarioLauncher = FakeLauncher()
			do {
				try await HeadlessTool.run(["test", "--no-build", "--report", reports.path] + files.map(\.path), project: ToolTestProject(app: directory), environment: environment)
				XCTFail("wrote a report into a missing directory")
			} catch {
				XCTAssertTrue(HeadlessTool.message(for: error)?.hasPrefix("could not write the report to \(reports.path)") == true, "\(error)")
			}
			XCTAssertEqual(output.lines.last, summary, "\(output.lines)")
		}
	}

	func testNoScenariosIsAUsageError() async throws {
		do {
			try await HeadlessTool.run(["test", "--no-build"], project: ToolTestProject(app: directory), environment: environment(FakeProcesses()))
			XCTFail("ran no scenarios")
		} catch {
			XCTAssertEqual(HeadlessTool.exitCode(for: error), 64)
			XCTAssertEqual("\(error)", "no scenarios found")
		}
	}
}

/// Holds what a sendable closure resolved.
private actor Destination {
	private(set) var value: String?
	func set(_ value: String) { self.value = value }
}

/// The `simctl` calls made so far, as a synchronous sendable closure saw them.
private final class SimctlSnapshot: @unchecked Sendable {
	// @unchecked: every access to `stored` holds `lock`.
	private let lock = NSLock()
	private var stored: [[String]]?

	func set(_ calls: [[String]]) { lock.withLock { stored = calls } }
	var value: [[String]]? { lock.withLock { stored } }
}

// MARK: - What the blind adoptions found

extension HeadlessSimulatorTests {

	/// A fake `simctl` whose first `launch` fails as a settling device's does, after the app has
	/// (as on a real device) started: the app's once-only state is then in its containers.
	private func settlingProcesses() async throws -> (FakeProcesses, URL) {
		struct Settling: Error, CustomStringConvertible {
			let description = """
				/usr/bin/xcrun simctl launch failed: An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=3):
				Simulator device failed to launch com.example.headless-test.
				No such process
				"""
		}
		let (launching, app) = try await launchingProcesses()
		try makeApp(app)
		let failed = SimctlSnapshot()
		let processes = FakeProcesses { arguments in
			if arguments.dropFirst().first == "launch", failed.value == nil {
				failed.set([])
				throw Settling()
			}
			return try launching.run(executable: "/usr/bin/xcrun", arguments: arguments)
		}
		return (processes, app)
	}

	/// A device as `simctl` behaves for one app: the app is on it or not, its data container goes
	/// with it, and a launch runs the app, which writes a once-only marker into the container, as
	/// a first-launch default is written. The first launch then reports the settling failure,
	/// after the app has run; later ones publish the endpoint as `launchingProcesses` does.
	private final class StatefulDevice: @unchecked Sendable {
		// @unchecked: every access to the stored state holds `lock`.
		private let lock = NSLock()
		private var installed: Bool
		private var failedOnce = false
		private var seen: [Bool] = []
		/// What the lookup that asks whether the app is installed fails with, once, when set.
		private var lookupFailure: String?
		let container: URL
		var marker: URL { container.appendingPathComponent("Library/Preferences/launched-before") }

		init(container: URL, installed: Bool, lookupFailure: String? = nil) {
			self.container = container
			self.installed = installed
			self.lookupFailure = lookupFailure
		}

		/// Whether the once-only marker was already there at the start of each launch, in order.
		var markerSeenAtLaunch: [Bool] { lock.withLock { seen } }

		struct Failure: Error, CustomStringConvertible { let description: String }
		static let notInstalled = "An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=2):\nThe operation couldn’t be completed. No such file or directory"
		static let settling = "An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=3):\nSimulator device failed to launch.\nNo such process"

		func processes(over launching: FakeProcesses) -> FakeProcesses {
			FakeProcesses { [self] arguments in
				let manager = FileManager.default
				switch arguments.dropFirst().first {
				case "get_app_container":
					if arguments.last == "app", let failure = lock.withLock({ () -> String? in defer { lookupFailure = nil }; return lookupFailure }) {
						throw Failure(description: failure)
					}
					guard lock.withLock({ installed }) else { throw Failure(description: Self.notInstalled) }
				case "install":
					lock.withLock { installed = true }
					try manager.createDirectory(at: container, withIntermediateDirectories: true)
					return Data()
				case "uninstall", "erase":
					lock.withLock { installed = false }
					try? manager.removeItem(at: container) // Absent is fine: nothing was installed.
					return Data()
				case "launch":
					lock.withLock { seen.append(manager.fileExists(atPath: marker.path)) }
					try manager.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
					try Data("true".utf8).write(to: marker)
					if lock.withLock({ () -> Bool in defer { failedOnce = true }; return failedOnce == false }) {
						throw Failure(description: Self.settling)
					}
				default:
					break
				}
				return try launching.run(executable: "/usr/bin/xcrun", arguments: arguments)
			}
		}
	}

	/// The same for `up`, whose call never erases: on a device without the app (a new one, or one
	/// `reset` erased) the retry starts from a pristine container; over an installed app its
	/// data stays, as it does when the tool cannot tell whether the app is installed.
	func testARetriedUpStartsPristineOnlyWhereNothingWasInstalled() async throws {
		func up(_ device: StatefulDevice, _ app: URL, _ launching: FakeProcesses, arguments: [String] = ["up"]) async throws -> FakeProcesses {
			let processes = device.processes(over: launching)
			var environment = environment(processes)
			environment.writeError = { _ in }
			try await HeadlessTool.run(arguments, project: ToolTestProject(app: app), environment: environment)
			return processes
		}
		let (launching, app) = try await launchingProcesses()
		try makeApp(app)
		let container = directory.appendingPathComponent("container", isDirectory: true)
		try FileManager.default.removeItem(at: container)

		// After `reset`, or on a device just created: the app is not there.
		let erased = StatefulDevice(container: container, installed: false)
		var processes = try await up(erased, app, launching)
		XCTAssertEqual(erased.markerSeenAtLaunch, [false, false], "attempt 2 is a first launch too: \(processes.simctl)")
		XCTAssertTrue(processes.simctl.contains(["uninstall", Self.udid, ToolTestProject.bundle]))
		XCTAssertFalse(processes.simctl.contains { $0.first == "erase" || $0.first == "keychain" }, "up erases nothing, and the Keychain is the device's: \(processes.simctl)")

		// The same with `--launch`: which block the launch uses changes nothing.
		try FileManager.default.removeItem(at: container)
		let block = directory.appendingPathComponent("block.json")
		try Data(#"{ "arguments": ["-mode", "fast"] }"#.utf8).write(to: block)
		let launched = StatefulDevice(container: container, installed: false)
		_ = try await up(launched, app, launching, arguments: ["up", "--launch", block.path])
		XCTAssertEqual(launched.markerSeenAtLaunch, [false, false])

		// Over an installed app: what it wrote before, and what attempt 1 wrote, stays.
		let kept = container.appendingPathComponent("Documents/kept.txt")
		try FileManager.default.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
		try Data("mine".utf8).write(to: kept)
		let existing = StatefulDevice(container: container, installed: true)
		processes = try await up(existing, app, launching)
		XCTAssertEqual(existing.markerSeenAtLaunch, [true, true], "the marker of the earlier test's launch, kept")
		XCTAssertEqual(try String(contentsOf: kept, encoding: .utf8), "mine")
		XCTAssertFalse(processes.simctl.contains { $0.first == "uninstall" }, "\(processes.simctl)")

		// A lookup that fails some other way says nothing about the app: its data is kept.
		let unknown = StatefulDevice(container: container, installed: true, lookupFailure: "CoreSimulator is not available (domain=NSPOSIXErrorDomain, code=22)")
		processes = try await up(unknown, app, launching)
		XCTAssertEqual(try String(contentsOf: kept, encoding: .utf8), "mine")
		XCTAssertFalse(processes.simctl.contains { $0.first == "uninstall" }, "\(processes.simctl)")
	}

	/// A scenario's first launch and its relaunch, on the same stateful device.
	func testARetriedFirstLaunchSeesAPristineContainerAndARelaunchKeepsIt() async throws {
		let (launching, app) = try await launchingProcesses()
		try makeApp(app)
		let container = directory.appendingPathComponent("container", isDirectory: true)
		let device = StatefulDevice(container: container, installed: true)
		let processes = device.processes(over: launching)
		var environment = environment(processes)
		environment.writeError = { _ in }
		let launcher = SimulatorLauncher(project: ToolTestProject(app: app), environment: environment, appMoves: .oneHop)
		var driver = try await launcher.launch(installation: "a", options: [:], relaunch: false)
		await (driver as? SimulatorAppDriver)?.client.close()
		XCTAssertEqual(device.markerSeenAtLaunch, [false, false], "\(processes.simctl)")
		try await launcher.terminate(installation: "a")
		driver = try await launcher.launch(installation: "a", options: [:], relaunch: true)
		await (driver as? SimulatorAppDriver)?.client.close()
		XCTAssertEqual(device.markerSeenAtLaunch, [false, false, true], "a relaunch finds what the first launch wrote")
	}

	/// The read after an unanswered command has one deadline, its new connection and handshake
	/// included: a hello that takes most of it leaves the answer only the rest.
	func testTheReadAfterATimeoutHasOneDeadlineForItsWholeExchange() async throws {
		let peer = try await SilentPeer(.afterTheHello, hello: HeadlessSession(application: CounterApp()).serverHello, helloDelay: .milliseconds(600))
		defer { peer.stop() }
		let app = SilentApp(deviceName: "headless-a", udid: Self.udid, pid: 4242, executable: nil, stepTimeout: .seconds(1), invocation: "headless")
		let driver = SimulatorAppDriver(client: HeadlessClient(endpoint: peer.endpoint), app: app)
		let clock = ContinuousClock()
		let started = clock.now
		do {
			_ = try await driver.send(.state)
			XCTFail("a silent peer answered")
		} catch {
			let lines = "\(error)".components(separatedBy: "\n")
			XCTAssertTrue(lines[0].hasPrefix("the app on headless-a did not answer `state` within 1 s"), "the original failure, whole: \(error)")
			XCTAssertEqual(lines.last, "asked for its state after the timeout, the app did not answer within 1 s either")
		}
		// 0.6 s hello + 1 s unanswered, then 1 s for the read in all; a limit per wait would add 0.6 s.
		XCTAssertLessThan(clock.now - started, .milliseconds(2900))
		await driver.client.close()
	}

	/// The verbs of the `simctl` calls between the first `launch` and the second.
	private func betweenLaunches(_ processes: FakeProcesses) -> [String] {
		let verbs = processes.simctl.compactMap(\.first)
		guard let first = verbs.firstIndex(of: "launch"), let second = verbs[(first + 1)...].firstIndex(of: "launch") else { return [] }
		return Array(verbs[(first + 1)..<second])
	}

	/// A launch that `simctl` reports as failed may have started the app, which then wrote what it
	/// writes once. On a fresh install the retry starts from a fresh install again: the app and
	/// its containers go, the Keychain is reset, and the app is installed and staged once more.
	func testARetriedFreshLaunchStartsFromAFreshInstallAgain() async throws {
		let (processes, app) = try await settlingProcesses()
		let staged = OutputLines()
		var project = ToolTestProject(app: app)
		project.stage = { _ in staged.write("staged") }
		let notes = OutputLines()
		let output = OutputLines()
		var environment = environment(processes, output)
		environment.writeError = notes.write
		let launcher = SimulatorLauncher(project: project, environment: environment, appMoves: .oneHop)
		let driver = try await launcher.launch(installation: "a", options: [:], relaunch: false)
		let simulatorDriver = try XCTUnwrap(driver as? SimulatorAppDriver)
		await simulatorDriver.client.close()

		let between = betweenLaunches(processes)
		XCTAssertEqual(between.filter { ["uninstall", "keychain", "install"].contains($0) }, ["uninstall", "keychain", "install"], "\(processes.simctl)")
		XCTAssertTrue(processes.simctl.contains(["uninstall", Self.udid, ToolTestProject.bundle]))
		XCTAssertEqual(staged.lines, ["staged", "staged"], "staged again into the new container")
		XCTAssertEqual(processes.simctl.filter { $0.first == "erase" }.count, 1, "the device is not erased again: it would settle again")
		XCTAssertEqual(notes.lines, ["  launch on headless-a: attempt 1 failed (the device is still settling); retrying"], "one quiet line")
		XCTAssertEqual(output.lines, [], "and none of it on standard output")
		XCTAssertEqual(simulatorDriver.launchRetries, 1)
		XCTAssertEqual(simulatorDriver.launchPhases.map(\.name), ["boot", "install", "launch", "connect"])
	}

	/// A relaunch and `up` keep the data they find: a retried launch there removes nothing.
	func testARetriedLaunchThatKeepsItsDataRemovesNothing() async throws {
		let (relaunching, app) = try await settlingProcesses()
		let launcher = SimulatorLauncher(project: ToolTestProject(app: app), environment: environment(relaunching), appMoves: .oneHop)
		let driver = try await launcher.launch(installation: "a", options: [:], relaunch: true)
		await (driver as? SimulatorAppDriver)?.client.close()
		XCTAssertEqual(relaunching.simctl.filter { $0.first == "launch" }.count, 2, "it was retried")
		XCTAssertFalse(relaunching.simctl.contains { ["uninstall", "erase", "install", "keychain"].contains($0.first ?? "") }, "\(relaunching.simctl)")
		server?.stop()

		let (processes, upApp) = try await settlingProcesses()
		var environment = environment(processes)
		environment.writeError = { _ in }
		try await HeadlessTool.run(["up"], project: ToolTestProject(app: upApp), environment: environment)
		XCTAssertEqual(processes.simctl.filter { $0.first == "launch" }.count, 2, "it was retried")
		XCTAssertFalse(processes.simctl.contains { ["uninstall", "erase", "keychain"].contains($0.first ?? "") }, "\(processes.simctl)")
		XCTAssertEqual(betweenLaunches(processes).filter { $0 == "install" }, [], "up installed once, before the first attempt")
	}

	/// An Objective-C exception's reason stands above its call stack, which fills the last lines of
	/// standard error: the reason is printed first, from `*** Terminating app` to the stack.
	func testALaunchThatRaisedSaysItsReasonAndNotOnlyItsLastFrames() async throws {
		let app = directory.appendingPathComponent("App.app")
		try makeApp(app)
		let frames = (0..<40).map { "\t\($0)   CoreFoundation   0x00000001804b9c3c __exceptionPreprocess + 172\n" }.joined()
		let stderr = "2026-10-02 10:10:10.123 Chess[4242:1] started\n"
			+ "*** Terminating app due to uncaught exception 'NSInternalInconsistencyException', reason: 'Could not load NIB in bundle'\n"
			+ "*** First throw call stack:\n(\n" + frames + ")\nlibc++abi: terminating due to uncaught exception of type NSException\n"
		let message = await upFailure(app, exitedEnvironment(exitingProcesses(stderr: stderr)))
		let lines = message.components(separatedBy: "\n")
		XCTAssertEqual(Array(lines.prefix(3)), [
			"the app on headless-a exited during launch:",
			"  reason:",
			"    *** Terminating app due to uncaught exception 'NSInternalInconsistencyException', reason: 'Could not load NIB in bundle'"
		])
		XCTAssertEqual(lines.filter { $0.contains("Terminating app") }.count, 1, "the tail is the last 20 lines, all frames: \(lines)")

		let file = directory.appendingPathComponent("stderr.log")
		try Data("noise\nApp/Model.swift:9: Fatal error: first\nmore\nApp/Model.swift:12: Fatal error: Unexpectedly found nil\nlast\n".utf8).write(to: file)
		XCTAssertEqual(HeadlessCrashReport.terminationReason(in: file), ["App/Model.swift:12: Fatal error: Unexpectedly found nil"], "a Swift trap: its last line")
		try Data(("*** Terminating app due to uncaught exception 'E', reason: '" + String(repeating: "x", count: 5_000) + "'\nsecond line\n*** First throw call stack:\n(\n").utf8).write(to: file)
		let long = HeadlessCrashReport.terminationReason(in: file)
		XCTAssertEqual(long.count, 2, "up to the call stack: \(long.map(\.count))")
		XCTAssertEqual(long.first?.count, HeadlessCrashReport.reasonLineLength + 1, "a long line is cut")
		try Data("nothing of the kind\n".utf8).write(to: file)
		XCTAssertEqual(HeadlessCrashReport.terminationReason(in: file), [])
	}

	/// The shape a Simulator report has on iOS 27.0 (keys as written there, the rest left out): no
	/// `asi`, so no reason; the exception's own backtrace, or the crashed thread, names the app's
	/// source line.
	func testACrashReportSaysWhereInTheAppsSourceItEnded() throws {
		func report(_ body: String) throws -> URL {
			let file = directory.appendingPathComponent("Counter-2026-10-02-214801.ips")
			try Data(("{\"app_name\":\"Counter\",\"bug_type\":\"309\"}\n" + body).utf8).write(to: file)
			return file
		}
		let system = #"{"imageOffset":1302296,"symbol":"__exceptionPreprocess","symbolLocation":160,"imageIndex":11}"#
		let own = #"{"imageOffset":11620,"sourceLine":29,"sourceFile":"CounterApp.swift","symbol":"Counter.init()","symbolLocation":520,"imageIndex":1}"#
		let raised = try report(#"""
			{"pid":4242,"faultingThread":0,
			 "exception":{"codes":"0x0000000000000000, 0x0000000000000000","rawCodes":[0,0],"type":"EXC_CRASH","signal":"SIGABRT"},
			 "termination":{"flags":0,"code":6,"namespace":"SIGNAL","indicator":"Abort trap: 6","byProc":"Counter","byPid":4242},
			 "lastExceptionBacktrace":[\#(system),\#(own)],
			 "threads":[{"triggered":true,"frames":[\#(system)]}]}
			"""#)
		XCTAssertEqual(HeadlessCrashReport.summary(of: raised), [
			"exception: EXC_CRASH (SIGABRT)",
			"termination: SIGNAL, code 6, Abort trap: 6",
			"raised at CounterApp.swift:29 in Counter.init()"
		])
		let trapped = try report(#"""
			{"pid":4242,"faultingThread":1,
			 "exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP"},
			 "threads":[{"frames":[\#(own)]},{"triggered":true,"frames":[\#(system),{"sourceFile":"Model.swift","symbol":"Model.load()"}]}]}
			"""#)
		XCTAssertEqual(HeadlessCrashReport.summary(of: trapped), ["exception: EXC_BREAKPOINT (SIGTRAP)", "crashed at Model.swift in Model.load()"], "the thread that crashed, not the first")
		let nowhere = try report(#"{"pid":4242,"faultingThread":7,"exception":{"type":"EXC_BAD_ACCESS"},"threads":[{"frames":[\#(system)]}]}"#)
		XCTAssertEqual(HeadlessCrashReport.summary(of: nowhere), ["exception: EXC_BAD_ACCESS"], "no frame of the app's: nothing is guessed")
	}

	/// A crash report is written seconds after the process ends: the wait for it is long enough,
	/// and ends as soon as the report is there.
	func testALaunchThatExitedWaitsForACrashReportThatComesLater() async throws {
		XCTAssertGreaterThanOrEqual(HeadlessToolEnvironment.system.crashReportWait, .seconds(15), "reports were seen 11 s after the exit")
		let app = directory.appendingPathComponent("App.app")
		try makeApp(app)
		try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Counter"], format: .xml, options: 0)
			.write(to: app.appendingPathComponent("Info.plist"))
		var environment = exitedEnvironment(exitingProcesses(stderr: ""))
		environment.crashReportWait = .seconds(20)
		let reports = environment.diagnosticReports
		try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
		let late = Task {
			try await Task.sleep(for: .milliseconds(600))
			try Data(#"""
				{"app_name":"Counter"}
				{"pid":4242,"exception":{"type":"EXC_CRASH","signal":"SIGABRT"}}
				"""#.utf8).write(to: reports.appendingPathComponent("Counter-2026-10-02-101010.ips"))
		}
		let clock = ContinuousClock()
		let started = clock.now
		let message = await upFailure(app, environment)
		try await late.value
		XCTAssertTrue(message.contains("    exception: EXC_CRASH (SIGABRT)"), message)
		XCTAssertLessThan(clock.now - started, .seconds(10), "it stops waiting once the report is there")
	}

	/// A command the app answers too late: the failure says where the app was when asked again.
	func testAStepAnsweredTooLateSaysWhereTheAppIsAfterwards() async throws {
		let application = HungApp()
		application.state = ["text": .string(String(repeating: "x", count: 3_000))]
		hung = application
		let (processes, app) = try await launchingProcesses(application)
		try makeApp(app)
		var project = ToolTestProject(app: app)
		project.stepTimeout = .milliseconds(300)
		let simulator = try HeadlessSimulator(installation: "a", project: project, environment: environment(processes))
		_ = try processes.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "launch"])
		let driver = try simulator.runningApp()
		// The handler is let go after the step timeout has passed, so the state read that follows is answered.
		let release = Task { @MainActor in
			try await Task.sleep(for: .milliseconds(450))
			application.release()
		}
		do {
			_ = try await driver.send(.perform(action: "hang", arguments: [:]))
			XCTFail("an unanswered command returned")
		} catch {
			let lines = "\(error)".components(separatedBy: "\n")
			XCTAssertTrue(lines[0].hasPrefix("the app on headless-a did not answer `perform hang` within 0.3 s"), "\(error)")
			let last = try XCTUnwrap(lines.last)
			XCTAssertTrue(last.hasPrefix(#"asked for its state after the timeout, the app answered: it was on 'home'; state: {"text":"xxx"#), last)
			// This answer is in no report, so the cut state does not send the reader to one.
			XCTAssertTrue(last.hasSuffix("xxx… (cut)"), String(last.suffix(60)))
		}
		try await release.value
		await driver.client.close()
	}

	/// `--lint` warns on a step that asserts nothing and still passes the file.
	func testLintWarnsOnAnEmptyExpectWithoutFailing() async throws {
		let file = directory.appendingPathComponent("empty.json")
		try Data(#"""
		{ "schemaVersion": 1, "name": "empty", "installations": { "a": {} },
		  "steps": [ { "perform": { "action": "increment" }, "expect": [] }, { "expect": [ { "route": "home" } ] } ] }
		"""#.utf8).write(to: file)
		let output = OutputLines()
		try await HeadlessTool.run(["test", "--lint", file.path], project: ToolTestProject(app: directory), environment: environment(FakeProcesses(), output))
		XCTAssertEqual(output.lines, [
			"✓ empty",
			"   warning: steps[0]: expect is empty, so the step asserts nothing: say what must hold, or leave expect out",
			#"Route and action checks skipped: no navigation map is configured (headless.json "map")."#,
			"All 1 scenario(s) passed the check. 1 warning."
		])
	}

	/// `--lint` reads the configured map's catalog for its warnings too: a `goto` only an action
	/// with two targets can take passes the check, with a warning.
	func testLintWarnsOnAGotoOnlyAnActionWithTwoTargetsCanTake() async throws {
		let map = NavigationMap(routes: [
			RouteDeclaration(route: "home", summary: "", actions: [ActionSpec("open", summary: "", outcomes: [.route("detail"), .route("denied")])]),
			RouteDeclaration(route: "detail", summary: "", actions: []),
			RouteDeclaration(route: "denied", summary: "", actions: [])
		])
		let mapFile = directory.appendingPathComponent("map.json")
		try HeadlessCoding.makeEncoder().encode(map).write(to: mapFile)
		let file = directory.appendingPathComponent("open.json")
		try Data(#"""
		{ "schemaVersion": 1, "name": "open", "installations": { "a": {} },
		  "steps": [ { "expect": [ { "route": "home" } ] }, { "goto": "detail", "expect": [ { "route": "detail" } ] } ] }
		"""#.utf8).write(to: file)
		let output = OutputLines()
		var project = ToolTestProject(app: directory)
		project.navigationMap = mapFile
		try await HeadlessTool.run(["test", "--lint", file.path], project: project, environment: environment(FakeProcesses(), output))
		XCTAssertEqual(output.lines, [
			"✓ open",
			"   warning: steps[1]: goto 'detail' can only take 'open', which can also land elsewhere: goto takes it only while the screen narrows it to 'detail' (narrowedTo:), and is refused as unreachable otherwise; narrow it in the adapter, or use perform",
			"All 1 scenario(s) passed the check. 1 warning."
		])
	}

	/// A run prints where each scenario's time went, and the report holds the same numbers.
	func testARunSaysWhereItsTimeWent() async throws {
		let (processes, app) = try await launchingProcesses()
		try makeApp(app)
		let scenario = try writeScenario("timed", steps: #"[ { "perform": { "action": "increment" } }, { "relaunch": true, "expect": [ { "route": "home" } ] } ]"#)
		let reportFile = directory.appendingPathComponent("report.json")
		let output = OutputLines()
		var environment = environment(processes, output)
		environment.scenarioLauncher = ClosingLauncher(base: SimulatorLauncher(project: ToolTestProject(app: app), environment: environment, appMoves: .oneHop))
		try await HeadlessTool.run(["test", "--no-build", "--report", reportFile.path, scenario], project: ToolTestProject(app: app), environment: environment)
		let line = try XCTUnwrap(output.lines.first { $0.hasPrefix("   time: ") }, "\(output.lines)")
		XCTAssertNotNil(line.range(of: #"^   time: launch a \d+\.\d s \(boot \d+\.\d, install \d+\.\d, launch \d+\.\d, connect \d+\.\d\); relaunch a \d+\.\d s \(.*\); steps \d+\.\d s$"#, options: .regularExpression), line)
		XCTAssertEqual(output.lines.last { $0.hasPrefix("   time: ") || $0.hasPrefix("✅") }.map { String($0.prefix(1)) }, "✅", "the line stands above the verdict")

		func step(_ index: Int, _ seconds: Double?) -> StepReport {
			StepReport(phase: "steps", index: index, name: nil, installation: "a", command: "state", route: "home", failures: [], rejectedBy: nil, durationSeconds: seconds)
		}
		let slow = ScenarioReport(
			scenario: "s", setupFailure: nil, steps: [step(0, 0.25), step(1, 12.04)], teardown: [step(0, 0.1)], completedAllSteps: true, durationSeconds: 40,
			launches: [
				LaunchReport(installation: "a", relaunch: false, seconds: 25.94, phases: [.init(name: "boot", seconds: 12.1), .init(name: "launch", seconds: 4.2)], retries: 2),
				LaunchReport(installation: "b", relaunch: false, seconds: 3, phases: [.init(name: "launch", seconds: 1)], retries: 1)
			]
		)
		XCTAssertEqual(HeadlessReportText.timing(for: slow),
			"time: launch a 25.9 s (boot 12.1, launch 4.2 after 2 retries); launch b 3.0 s (launch 1.0 after 1 retry); steps 12.3 s; teardown 0.1 s; slowest steps[1] 12.0 s")
		let untimed = ScenarioReport(scenario: "s", setupFailure: "not run", steps: [], teardown: [], completedAllSteps: false, durationSeconds: 0)
		XCTAssertNil(HeadlessReportText.timing(for: untimed), "a report without timings prints no line")
		let reports = try HeadlessCoding.makeDecoder().decode([ScenarioReport].self, from: Data(contentsOf: reportFile))
		let report = try XCTUnwrap(reports.first)
		XCTAssertEqual(report.launches?.map(\.relaunch), [false, true])
		XCTAssertEqual(report.launches?.first?.phases.map(\.name), ["boot", "install", "launch", "connect"])
		XCTAssertEqual(report.launches?.map(\.retries), [0, 0])
		XCTAssertTrue(report.steps.allSatisfy { ($0.durationSeconds ?? -1) >= 0 }, "\(report.steps)")
		let relaunch = try XCTUnwrap(report.steps.last?.durationSeconds)
		XCTAssertGreaterThanOrEqual(relaunch, report.launches?.last?.seconds ?? .infinity, "a relaunch step's time includes its launch")
	}
}

// MARK: - What a project may not declare

final class HeadlessProjectLimitsTests: XCTestCase {

	/// A project's own arguments cannot override the run's headless mode or `--app-moves`: the app
	/// reads the last occurrence, so `test --app-moves off` would otherwise audit nothing.
	func testLaunchArgumentsMayNotSetWhatTheToolSets() throws {
		XCTAssertEqual(HeadlessSimulator.reservedArguments, ["-interface", "-headlessAppMoves"])
		XCTAssertNoThrow(try HeadlessSimulator.refuseReservedArguments(["-mode", "fast"]))
		// The views mode is the project's to pass: `"launch": {"arguments": ["-headlessViews", "live"]}`.
		XCTAssertNoThrow(try HeadlessSimulator.refuseReservedArguments(["-headlessViews", "live"]))
		for arguments in [["-headlessAppMoves", "oneHop"], ["-x", "1", "-interface", "ui"]] {
			XCTAssertThrowsError(try HeadlessSimulator.refuseReservedArguments(arguments), "\(arguments)") { error in
				XCTAssertEqual(HeadlessTool.exitCode(for: error), 64)
			}
		}
	}

	func testUpOptionsMayNotShadowTheToolsOwnOrEachOther() {
		func option(_ name: String) -> HeadlessUpOption {
			HeadlessUpOption(name, help: "") { _, _ in }
		}
		XCTAssertNoThrow(try HeadlessToolCommand.parse(["up"], upOptions: [option("flag"), option("free-access-2")]))
		for options in [[option("state")], [option("app-moves")], [option("help")], [option("flag"), option("flag")], [option("--flag")], [option("Flag")], [option("")]] {
			XCTAssertThrowsError(try HeadlessToolCommand.parse(["up"], upOptions: options), "\(options.map(\.name))") { error in
				XCTAssertTrue(error is HeadlessUsageError)
			}
		}
	}
}
#endif
