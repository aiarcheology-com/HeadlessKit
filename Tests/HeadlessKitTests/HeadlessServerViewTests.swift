//
//  HeadlessServerViewTests.swift
//  HeadlessKitTests
//

#if canImport(SwiftUI) && canImport(Network)
import Foundation
import HeadlessKit
import HeadlessKitTransport
@testable import HeadlessKitUI
import XCTest

/// The controller behind `HeadlessServerView`: one server per process, started once.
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

	private func counter() -> any HeadlessApplication {
		made += 1
		return CounterApp()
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

	func testStartsOnce_whenStartedAgainOrConcurrently() async throws {
		let first = Task { await controller.start(configuration(counter)) }
		let second = Task { await controller.start(configuration(counter)) }
		await first.value
		await second.value
		let server = try XCTUnwrap(controller.server)
		await controller.start(configuration(counter))

		XCTAssertEqual(made, 1, "the application is made once")
		XCTAssertTrue(controller.server === server, "no second server")
		XCTAssertEqual(statuses.count, 2, "starting and listening, once")
	}

	func testARefusalIsFinal() async {
		await controller.start(configuration { throw HeadlessRefusal("not now") })
		await controller.start(configuration(counter))

		XCTAssertEqual(controller.status, .refused("not now"))
		XCTAssertEqual(made, 0)
	}
}
#endif
