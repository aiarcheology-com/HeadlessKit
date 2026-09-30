//
//  HeadlessLaunchTests.swift
//  HeadlessKitTests
//

import HeadlessKit
import XCTest

final class HeadlessLaunchTests: XCTestCase {

	private func launch(_ arguments: [String], environment: [String: String] = [:]) throws(HeadlessRefusal) -> HeadlessLaunch {
		try HeadlessLaunch(arguments: ["/path/App"] + arguments, environment: environment)
	}

	private func assertRefused(_ arguments: [String], environment: [String: String] = [:], file: StaticString = #filePath, line: UInt = #line) {
		XCTAssertThrowsError(try launch(arguments, environment: environment), file: file, line: line)
	}

	func testNoInterfaceOrUIIsTheApp() throws {
		XCTAssertEqual(try launch([]), HeadlessLaunch(isRequested: false))
		XCTAssertEqual(try launch(["-interface", "ui"]), HeadlessLaunch(isRequested: false))
	}

	func testHeadlessIsRequestedWithTheOneHopRuleByDefault() throws {
		XCTAssertEqual(try launch(["-interface", "headless"]), HeadlessLaunch(isRequested: true, appMoves: .oneHop))
	}

	func testTheLastInterfaceWinsAndOnlyItIsChecked() throws {
		XCTAssertEqual(try launch(["-interface", "headless", "-interface", "ui"]).isRequested, false)
		XCTAssertEqual(try launch(["-interface", "ui", "-interface", "headless"]).isRequested, true)
		XCTAssertEqual(try launch(["-interface", "cli", "-interface", "ui"]).isRequested, false)
		XCTAssertEqual(try launch(["-interface", "-interface", "headless"]).isRequested, true)
	}

	func testAMalformedFinalInterfaceIsRefused() {
		assertRefused(["-interface"])
		assertRefused(["-interface", "-headlessAppMoves", "off"])
		assertRefused(["-interface", "Headless"])
		assertRefused(["-interface", "cli"])
		assertRefused(["-interface", "ui", "-interface", "cli"])
	}

	func testHeadlessInATestHostIsRefused_butTheUIIsNot() throws {
		assertRefused(["-interface", "headless"], environment: ["XCTestConfigurationFilePath": "/tmp/x"])
		XCTAssertEqual(try launch(["-interface", "ui"], environment: ["XCTestConfigurationFilePath": "/tmp/x"]).isRequested, false)
	}

	func testReadsTheAppMovesSwitchInHeadlessMode() throws {
		XCTAssertEqual(try launch(["-interface", "headless", "-headlessAppMoves", "off"]).appMoves, .off)
		XCTAssertEqual(try launch(["-headlessAppMoves", "off", "-interface", "headless"]).appMoves, .off)
		XCTAssertEqual(try launch(["-interface", "headless", "-headlessAppMoves", "oneHop"]).appMoves, .oneHop)
		assertRefused(["-interface", "headless", "-headlessAppMoves", "sometimes"])
		assertRefused(["-interface", "headless", "-headlessAppMoves"])
	}

	func testAUILaunchNeverReadsTheAppMovesSwitch() throws {
		XCTAssertEqual(try launch(["-headlessAppMoves", "sometimes"]), HeadlessLaunch(isRequested: false))
		XCTAssertEqual(try launch(["-interface", "ui", "-headlessAppMoves"]), HeadlessLaunch(isRequested: false))
	}

	func testArgumentsReadBackAsTheSameLaunch() throws {
		for expected in [HeadlessLaunch(isRequested: true, appMoves: .oneHop), HeadlessLaunch(isRequested: true, appMoves: .off), HeadlessLaunch(isRequested: false)] {
			XCTAssertEqual(try launch(expected.arguments), expected)
		}
		XCTAssertEqual(HeadlessLaunch(isRequested: true).arguments, ["-interface", "headless"], "the default rule needs no argument")
		XCTAssertEqual(HeadlessLaunch(isRequested: true, appMoves: .off).arguments, ["-interface", "headless", "-headlessAppMoves", "off"])
	}
}
