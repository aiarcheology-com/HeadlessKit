//
//  AdapterConveniencesTests.swift
//  HeadlessKitTests
//

import Foundation
import XCTest
import HeadlessKit

/// The shorter adapter: actions whose body takes nothing and returns nothing, and state from Swift
/// values or an `Encodable` struct. End to end through a real session.
@MainActor
final class AdapterConveniencesTests: XCTestCase {

	@MainActor
	final class Model {
		var count = 0
		var step = 1
		var name = "counter"
		var isOn = false
	}

	/// A screen written with the conveniences only.
	struct InlineScreen: HeadlessScreen {
		let model: Model
		var route: Route { "counter" }

		struct Snapshot: Encodable {
			let count: Int
			let step: Int
			let tags: [String]
		}

		func state() -> JSONValue {
			[
				"count": JSONValue(model.count),
				"ratio": JSONValue(Float(0.5)),
				"name": JSONValue(model.name),
				"isOn": JSONValue(model.isOn),
				"snapshot": (try? JSONValue(encoding: Snapshot(count: model.count, step: model.step, tags: ["a"]))) ?? .null
			]
		}

		func actions() -> [HeadlessAction] {
			[
				HeadlessAction("increment", summary: "Add the step.") { [model] in model.count += model.step },
				HeadlessAction("settings", summary: "Open the settings.", outcomes: [.route("settings")]) { [model] in model.step = 2 },
				// The existing form still compiles beside it, the trailing closure taking the arguments.
				HeadlessAction("reset", summary: "Back to zero.") { [model] _ in model.count = 0; return nil }
			]
		}
	}

	final class InlineApp: HeadlessApplication {
		let model = Model()
		func currentScreen() -> any HeadlessScreen { InlineScreen(model: model) }
	}

	func testANoArgumentActionRunsAndReturnsNoResult() async throws {
		let app = InlineApp()
		let driver = InProcessDriver(session: HeadlessSession(application: app, pollInterval: .milliseconds(5)))
		let response = try await driver.send(.perform(action: "increment", arguments: [:]))
		XCTAssertTrue(response.ok, "\(String(describing: response.error))")
		XCTAssertNil(response.result)
		XCTAssertEqual(app.model.count, 1)
		XCTAssertEqual(response.state.value(at: "/count"), 1)
		XCTAssertEqual(response.state.value(at: "/snapshot"), ["count": 1, "step": 1, "tags": ["a"]])
		XCTAssertEqual(response.state.value(at: "/ratio"), 0.5)
		XCTAssertEqual(response.state.value(at: "/name"), "counter")
		XCTAssertEqual(response.state.value(at: "/isOn"), false)
		XCTAssertTrue(response.actions.contains { $0.name == "settings" && $0.outcomes == [.route("settings")] }, "\(response.actions)")
		let reset = try await driver.send(.perform(action: "reset", arguments: [:]))
		XCTAssertTrue(reset.ok)
		XCTAssertEqual(app.model.count, 0)
	}

	func testEncodingAnEncodableGivesPlainJSON() throws {
		struct Item: Encodable { let id: Int; let title: String?; let price: Double }
		XCTAssertEqual(try JSONValue(encoding: Item(id: 7, title: nil, price: 1.25)), ["id": 7, "price": 1.25])
		XCTAssertEqual(try JSONValue(encoding: [1, 2]), [1, 2])
		XCTAssertEqual(try JSONValue(encoding: "plain"), "plain")
		XCTAssertThrowsError(try JSONValue(encoding: Double.nan))
	}

	func testCatalogActionCanRunWithoutArguments() async throws {
		let model = Model()
		let action = HeadlessAction("increment") { model.count += 1 }
		let result = try await action.handler(Arguments())
		XCTAssertNil(result)
		XCTAssertEqual(model.count, 1)
	}

	func testScalarInitializersMatchTheCases() {
		XCTAssertEqual(JSONValue(3), .number(3))
		XCTAssertEqual(JSONValue(UInt8(200)), .number(200))
		XCTAssertEqual(JSONValue(2.5), .number(2.5))
		XCTAssertEqual(JSONValue(true), .bool(true))
		XCTAssertEqual(JSONValue("text"), .string("text"))
	}
}
