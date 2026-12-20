//
//  HeadlessLauncherSupportTests.swift
//  HeadlessKitTests
//

#if os(macOS)
import Foundation
import XCTest
import HeadlessScenario
@testable import HeadlessSimulatorLauncher

final class HeadlessReportTextTests: XCTestCase {

	func testEachOutcomeHasItsOwnMarkAndASkipIsNeitherAPassNorAWarning() {
		func step(failures: [String] = [], bestEffort: Bool = false, skipped: Bool = false) -> StepReport {
			StepReport(phase: "teardown", index: 0, name: nil, installation: "a", command: "perform", route: "home",
				failures: failures, bestEffort: bestEffort, skipped: skipped)
		}
		XCTAssertEqual(HeadlessReportText.mark(for: step()), "✓")
		XCTAssertEqual(HeadlessReportText.mark(for: step(skipped: true)), "–")
		XCTAssertEqual(HeadlessReportText.mark(for: step(bestEffort: true, skipped: true)), "–")
		XCTAssertEqual(HeadlessReportText.mark(for: step(failures: ["x"], bestEffort: true)), "⚠︎")
		XCTAssertEqual(HeadlessReportText.mark(for: step(failures: ["x"])), "✗")
	}

	func testEveryLineOfAMultiLineMessageIsIndented() {
		XCTAssertEqual(
			HeadlessReportText.indented(["setup: the scenario names routes the app does not declare:\nsteps[0]: a\nsteps[1]: b", "one line"], by: "   "),
			[
				"   setup: the scenario names routes the app does not declare:",
				"     steps[0]: a",
				"     steps[1]: b",
				"   one line"
			]
		)
	}
}

final class SimulatorSettlingTests: XCTestCase {

	private struct Flake: Error, Equatable {
		let attempt: Int
	}

	func testASucceedingStepRunsOnce() async throws {
		var calls = 0
		var retries: [Int] = []
		let value = try await SimulatorSettling.retrying(attempts: 5, delay: .zero, onRetry: { attempt, _ in retries.append(attempt) }) {
			calls += 1
			return "ok"
		}
		XCTAssertEqual(value, "ok")
		XCTAssertEqual(calls, 1)
		XCTAssertEqual(retries, [])
	}

	func testAStepIsRetriedUntilItSucceedsAndEachFailureIsReported() async throws {
		var calls = 0
		var retries: [Int] = []
		let value = try await SimulatorSettling.retrying(attempts: 5, delay: .zero, onRetry: { attempt, error in
			XCTAssertEqual(error as? Flake, Flake(attempt: attempt))
			retries.append(attempt)
		}) {
			calls += 1
			if calls < 3 { throw Flake(attempt: calls) }
			return calls
		}
		XCTAssertEqual(value, 3)
		XCTAssertEqual(retries, [1, 2])
	}

	func testTheLastAttemptsErrorIsThrownAfterTheBound() async {
		var calls = 0
		var retries: [Int] = []
		do {
			_ = try await SimulatorSettling.retrying(attempts: 3, delay: .zero, onRetry: { attempt, _ in retries.append(attempt) }) { () async throws -> Int in
				calls += 1
				throw Flake(attempt: calls)
			}
			XCTFail("expected the step's error")
		} catch {
			XCTAssertEqual(error as? Flake, Flake(attempt: 3))
		}
		XCTAssertEqual(calls, 3)
		XCTAssertEqual(retries, [1, 2], "the last failure is thrown, not reported as a retry")
	}
}

final class HeadlessSimulatorChoiceTests: XCTestCase {

	private let runtimes = Data(#"""
	{ "runtimes": [
	  { "identifier": "rt.iOS-28-0", "version": "28.0", "platform": "iOS", "isAvailable": true,
	    "supportedDeviceTypes": [ { "identifier": "dt.iPhone-19", "productFamily": "iPhone", "minRuntimeVersion": 1835008 } ] },
	  { "identifier": "rt.iOS-27-0", "version": "27.0", "platform": "iOS", "isAvailable": true,
	    "supportedDeviceTypes": [
	      { "identifier": "dt.iPhone-6s", "productFamily": "iPhone", "minRuntimeVersion": 589824 },
	      { "identifier": "dt.iPhone-18-Pro", "productFamily": "iPhone", "minRuntimeVersion": 1769472 },
	      { "identifier": "dt.iPad-Pro", "productFamily": "iPad", "minRuntimeVersion": 1900000 }
	    ] },
	  { "identifier": "rt.watchOS-12-0", "version": "12.0", "platform": "watchOS", "isAvailable": true, "supportedDeviceTypes": [] },
	  { "identifier": "rt.iOS-26-0", "version": "26.0", "platform": "iOS", "isAvailable": false, "supportedDeviceTypes": [] }
	] }
	"""#.utf8)

	func testTheNewestDrivableRuntimeAndItsNewestIPhone() throws {
		let choice = try HeadlessSimulatorChoice.choose(runtimesJSON: runtimes, sdkVersion: "27.2")
		XCTAssertEqual(choice, .init(runtimeIdentifier: "rt.iOS-27-0", deviceTypeIdentifier: "dt.iPhone-18-Pro"))
	}

	func testNoDrivableRuntimeIsAnError() {
		XCTAssertThrowsError(try HeadlessSimulatorChoice.choose(runtimesJSON: runtimes, sdkVersion: "25.0"))
	}

	func testAPatchRuntimeRunsUnderItsSDKAndTheNewestPatchWins() throws {
		let patches = Data(#"""
		{ "runtimes": [
		  { "identifier": "rt.iOS-26-1", "version": "26.1", "platform": "iOS", "isAvailable": true,
		    "supportedDeviceTypes": [ { "identifier": "dt.iPhone-B", "productFamily": "iPhone", "minRuntimeVersion": 1 } ] },
		  { "identifier": "rt.iOS-26-0-1", "version": "26.0.1", "platform": "iOS", "isAvailable": true,
		    "supportedDeviceTypes": [ { "identifier": "dt.iPhone-A", "productFamily": "iPhone", "minRuntimeVersion": 1 } ] },
		  { "identifier": "rt.iOS-26-0", "version": "26.0", "platform": "iOS", "isAvailable": true,
		    "supportedDeviceTypes": [ { "identifier": "dt.iPhone-A", "productFamily": "iPhone", "minRuntimeVersion": 1 } ] }
		] }
		"""#.utf8)
		let choice = try HeadlessSimulatorChoice.choose(runtimesJSON: patches, sdkVersion: "26.0")
		XCTAssertEqual(choice, .init(runtimeIdentifier: "rt.iOS-26-0-1", deviceTypeIdentifier: "dt.iPhone-A"), "26.1 stays beyond SDK 26.0")
	}
}
#endif
