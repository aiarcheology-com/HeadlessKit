//
//  HeadlessCommandLineTests.swift
//  HeadlessKitTests
//

#if os(macOS)
import Foundation
import XCTest
import HeadlessKit
@testable import HeadlessSimulatorLauncher

final class HeadlessCommandLineTests: XCTestCase {

	func testCommands() throws {
		XCTAssertEqual(try HeadlessCommandLine.parse(["state"]), .state)
		XCTAssertEqual(try HeadlessCommandLine.parse(["actions"]), .state, "every response lists the actions")
		XCTAssertEqual(try HeadlessCommandLine.parse(["help"]), .help)
		XCTAssertEqual(try HeadlessCommandLine.parse(["goto", "drawer"]), .goto("drawer"))
		XCTAssertEqual(try HeadlessCommandLine.parse(["perform", "enable", "id=abc"]), .perform(action: "enable", arguments: ["id": "abc"]))
		XCTAssertEqual(
			try HeadlessCommandLine.parse(["wait", "loaded", "id=abc", "timeout=60"]),
			.wait(condition: "loaded", arguments: ["id": "abc"], timeout: 60)
		)
		XCTAssertEqual(try HeadlessCommandLine.parse(["perform", "note", "text=a=b"]), .perform(action: "note", arguments: ["text": "a=b"]))
	}

	/// `wait route <name>` is `wait route route=<name>`: the built-in condition's one parameter needs
	/// no name. Only for `route`, and only for a first word without `=`.
	func testWaitRouteTakesTheRouteWithoutItsName() throws {
		let named = Command.wait(condition: "route", arguments: ["route": "home"], timeout: nil)
		XCTAssertEqual(try HeadlessCommandLine.parse(["wait", "route", "home"]), named)
		XCTAssertEqual(try HeadlessCommandLine.parse(["wait", "route", "route=home"]), named, "the named form still reads")
		XCTAssertEqual(
			try HeadlessCommandLine.parse(["wait", "route", "home", "timeout=5"]),
			.wait(condition: "route", arguments: ["route": "home"], timeout: 5)
		)
		XCTAssertEqual(try HeadlessCommandLine.parse(["wait", "route", "timeout=5"]), .wait(condition: "route", arguments: [:], timeout: 5), "no route: the app says so")
		XCTAssertEqual(rejection(["wait", "route", "home", "route=drawer"]), "wait route: the route is given twice, as 'home' and as route=…")
		XCTAssertEqual(rejection(["wait", "route", "home", "drawer"]), "expected name=value, got 'drawer'")
		XCTAssertEqual(rejection(["wait", "loaded", "abc"]), "expected name=value, got 'abc'", "another condition's parameters keep their names")
	}

	/// `name=` is the empty string, as a scenario's `""`; a word without a name, or without `=`, is
	/// still refused.
	func testAnEmptyValueIsTheEmptyString() throws {
		XCTAssertEqual(try HeadlessCommandLine.parse(["perform", "search", "text="]), .perform(action: "search", arguments: ["text": ""]))
		XCTAssertEqual(
			try HeadlessCommandLine.parse(["wait", "loaded", "id=", "timeout=5"]),
			.wait(condition: "loaded", arguments: ["id": ""], timeout: 5)
		)
		XCTAssertEqual(rejection(["perform", "search", "=x"]), "expected name=value, got '=x'")
		XCTAssertEqual(rejection(["perform", "search", "="]), "expected name=value, got '='")
		XCTAssertEqual(rejection(["perform", "search", "text"]), "expected name=value, got 'text'")
		XCTAssertEqual(rejection(["wait", "loaded", "timeout="]), "timeout must be a number of seconds")
	}

	func testMistakesAreErrors() {
		for words in [[], ["teleport"], ["goto"], ["goto", "a", "b"], ["state", "x"], ["perform"], ["perform", "a", "b"], ["wait", "c", "timeout=soon"], ["map", "x"]] {
			XCTAssertThrowsError(try HeadlessCommandLine.parse(words), "\(words)")
		}
	}

	func testATimeoutIsAFiniteNonNegativeNumberOfSeconds() throws {
		for timeout in ["nan", "inf", "-inf", "-1"] {
			XCTAssertThrowsError(try HeadlessCommandLine.parse(["wait", "c", "timeout=\(timeout)"]), timeout) { error in
				XCTAssertEqual("\(error)", "timeout must be a number of seconds", timeout)
			}
		}
		XCTAssertEqual(try HeadlessCommandLine.parse(["wait", "c", "timeout=0"]), .wait(condition: "c", arguments: [:], timeout: 0))
	}

	private func rejection(_ words: [String]) -> String? {
		do {
			_ = try HeadlessCommandLine.parse(words)
			return nil
		} catch {
			return "\(error)"
		}
	}

	func testMapTakesNoArgumentsAndNamesTheOptionOrder() throws {
		XCTAssertEqual(try HeadlessCommandLine.parse(["map"]), .map)
		// `exec map --format dot`: exec passes the words after the command through verbatim.
		XCTAssertEqual(rejection(["map", "--format", "dot"]), "'map' takes no arguments; options go before the command: exec --format dot map")
		XCTAssertEqual(rejection([]), "expected a command: help, state, actions, map, goto, perform, wait")
	}

	func testDotRendersOnlyTheMap() throws {
		XCTAssertNoThrow(try HeadlessExecFormat.dot.check(.map))
		XCTAssertNoThrow(try HeadlessExecFormat.json.check(.state))
		XCTAssertNoThrow(try HeadlessExecFormat.json.check(.map))
		XCTAssertThrowsError(try HeadlessExecFormat.dot.check(.state)) { error in
			XCTAssertEqual("\(error)", "--format dot renders only the map command: exec --format dot map")
		}
		XCTAssertEqual(HeadlessExecFormat(rawValue: "dot"), .dot)
		XCTAssertNil(HeadlessExecFormat(rawValue: "svg"))
	}
}

final class HeadlessMapDotTests: XCTestCase {

	/// A small `map` result: home is current, with an open, an available, a plain and an
	/// action-less edge, one undeclared live transition to a declared route and one to an unknown one.
	private let result: JSONValue = [
		"guarantee": "possible",
		"current": "home",
		"routes": [
			["route": "launching", "summary": "Starting up.", "current": false, "transitions": [
				["to": "home", "condition": "ready"]
			]],
			["route": "home", "summary": "The \"app\" proper\\main.", "current": true, "transitions": [
				["action": "open-drawer", "to": "drawer", "condition": "always", "open": true],
				["action": "continue", "to": "checkout", "condition": "an item\nis held", "available": true],
				["action": "sign-out", "to": "launching", "condition": "signed in"]
			]],
			["route": "drawer", "summary": "The menu.", "current": false, "transitions": []],
			["route": "checkout", "summary": "Pay.", "current": false, "transitions": []]
		],
		"undeclared": [
			["action": "open-settings", "to": "drawer"],
			["action": "teleport", "to": "no-such-route"]
		]
	]

	func testTheGraphMarksCurrentOpenAvailableActionlessAndUndeclared() throws {
		XCTAssertEqual(try HeadlessMapDot.render(result), #"""
		digraph "navigation map" {
			label="Possible transitions, not guaranteed; current: home";
			labelloc=t;
			rankdir=LR;
			node [shape=box, style=rounded, fontname="Helvetica"];
			edge [fontname="Helvetica", fontsize=10];
			"launching" [tooltip="Starting up."];
			"home" [tooltip="The \"app\" proper\\main.", style="rounded,filled,bold", fillcolor="gold"];
			"drawer" [tooltip="The menu."];
			"checkout" [tooltip="Pay."];
			"no-such-route" [color="red", fontcolor="red", tooltip="not a declared route"];
			"launching" -> "home" [label="on its own", style="dashed", fontname="Helvetica-Oblique", tooltip="ready"];
			"home" -> "drawer" [label="open-drawer (open)", color="forestgreen", fontcolor="forestgreen", penwidth="2.5", tooltip="always"];
			"home" -> "checkout" [label="continue (available)", color="royalblue", fontcolor="royalblue", penwidth="2", tooltip="an item\nis held"];
			"home" -> "launching" [label="sign-out", tooltip="signed in"];
			"home" -> "drawer" [label="open-settings (undeclared)", color="red", fontcolor="red", style="dashed"];
			"home" -> "no-such-route" [label="teleport (undeclared)", color="red", fontcolor="red", style="dashed"];
		}
		"""#)
	}

	func testTheSameResultRendersTheSameText() throws {
		XCTAssertEqual(try HeadlessMapDot.render(result), try HeadlessMapDot.render(result))
	}

	func testSomethingElseIsNotAMap() {
		for value: JSONValue in [["route": "home"], "map", ["routes": [["summary": "no name"]]], ["routes": [], "undeclared": [["action": "x", "to": "y"]]]] {
			XCTAssertThrowsError(try HeadlessMapDot.render(value), value.jsonString) { error in
				XCTAssertTrue("\(error)".hasPrefix("not a map result"), "\(error)")
			}
		}
	}
}
#endif
