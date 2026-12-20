//
//  HeadlessSimulatorTemplateTests.swift
//  HeadlessKitTests
//

#if os(macOS) && canImport(Network)
import Foundation
import XCTest
import HeadlessKit
@testable import HeadlessSimulatorLauncher

/// A `simctl` that keeps devices: what is created, cloned, booted, renamed and deleted.
private final class FakeSimulators: @unchecked Sendable {
	// @unchecked: every access holds `lock`.
	struct Device {
		var name: String
		var state = "Shutdown"
		var isAvailable = true
		let deviceType: String
		let runtime: String
	}

	private let lock = NSLock()
	private var devices: [String: Device] = [:]
	private(set) var boots: [String: Int] = [:]
	var refuseClone = false
	var refuseRename = false
	/// Runs inside each `clone`, on the devices, as something outside the tool acting meanwhile.
	var cloneHook: ((inout [String: Device]) -> Void)?
	/// Devices whose `delete` fails, and what else happens when it does.
	var refuseDelete: Set<String> = []
	var onRefusedDelete: (() -> Void)?
	var beforeDelete: (() -> Void)?
	/// A clone is listed, but not available.
	var cloneUnavailable = false
	/// How many listings to fail right after a clone.
	var failListingsAfterClone = 0
	/// What `clone` prints in place of the new device's UDID, the device still made.
	var cloneOutput: String?
	/// How many listings to fail right after a rename.
	var failListingsAfterRename = 0
	private var renamed = false
	/// Runs right after each successful `rename`, on the devices, as something outside the tool.
	var renameHook: ((inout [String: Device]) -> Void)?
	private(set) var erased: [String] = []
	func erases() -> [String] { lock.withLock { erased } }
	private(set) var clones: Set<String> = []
	func wasCloned(_ udid: String) -> Bool { lock.withLock { clones.contains(udid) } }

	func add(_ name: String, udid: String, deviceType: String = "D-phone", runtime: String = "R-27") {
		lock.withLock { devices[udid] = Device(name: name, deviceType: deviceType, runtime: runtime) }
	}

	func udids(named name: String) -> [String] {
		lock.withLock { devices.filter { $0.value.name == name }.map(\.key).sorted() }
	}

	func device(_ udid: String) -> Device? { lock.withLock { devices[udid] } }

	var allNames: [String] { lock.withLock { devices.values.map(\.name).sorted() } }

	func bootCount(_ udid: String) -> Int { lock.withLock { boots[udid] ?? 0 } }

	struct Refused: Error {}

	var processes: FakeProcesses {
		FakeProcesses { [self] arguments in try respond(arguments) }
	}

	private func respond(_ arguments: [String]) throws -> Data {
		try lock.withLock {
			switch Array(arguments.prefix(3)) {
			case ["xcodebuild", "-version", "-sdk"]:
				return Data("27.0\n".utf8)
			case ["simctl", "list", "runtimes"]:
				return Data(#"{"runtimes":[{"identifier":"R-27","version":"27.0","platform":"iOS","isAvailable":true,"supportedDeviceTypes":[{"identifier":"D-phone","productFamily":"iPhone","minRuntimeVersion":1}]}]}"#.utf8)
			case ["simctl", "list", "devices"]:
				if failListingsAfterClone > 0, clones.isEmpty == false {
					failListingsAfterClone -= 1
					throw Refused()
				}
				if failListingsAfterRename > 0, renamed {
					failListingsAfterRename -= 1
					throw Refused()
				}
				var byRuntime: [String: [[String: Any]]] = [:]
				for (udid, device) in devices {
					byRuntime[device.runtime, default: []].append([
						"name": device.name, "udid": udid, "state": device.state, "isAvailable": device.isAvailable,
						"deviceTypeIdentifier": device.deviceType
					])
				}
				return try JSONSerialization.data(withJSONObject: ["devices": byRuntime])
			default:
				break
			}
			guard arguments.first == "simctl", arguments.count >= 3 else { return Data() }
			let verb = arguments[1], target = arguments[2]
			switch verb {
			case "create":
				let udid = UUID().uuidString
				devices[udid] = Device(name: target, deviceType: arguments[3], runtime: arguments[4])
				return Data("\(udid)\n".utf8)
			case "clone":
				guard refuseClone == false, let source = devices[target], source.state == "Shutdown" else { throw Refused() }
				let udid = UUID().uuidString
				devices[udid] = Device(name: arguments[3], isAvailable: cloneUnavailable == false, deviceType: source.deviceType, runtime: source.runtime)
				clones.insert(udid)
				cloneHook?(&devices)
				return Data("\(cloneOutput ?? udid)\n".utf8)
			case "boot":
				guard devices[target] != nil else { throw Refused() }
				devices[target]?.state = "Booted"
				boots[target, default: 0] += 1
			case "shutdown":
				guard devices[target]?.state == "Booted" else { throw Refused() }
				devices[target]?.state = "Shutdown"
			case "delete":
				if refuseDelete.contains(target) {
					onRefusedDelete?()
					throw Refused()
				}
				beforeDelete?()
				guard devices.removeValue(forKey: target) != nil else { throw Refused() }
			case "rename":
				guard refuseRename == false, devices[target] != nil else { throw Refused() }
				devices[target]?.name = arguments[3]
				renamed = true
				renameHook?(&devices)
			case "erase":
				guard devices[target] != nil else { throw Refused() }
				erased.append(target)
			default:
				break
			}
			return Data()
		}
	}
}

@MainActor
final class HeadlessSimulatorTemplateTests: XCTestCase {

	private var directory: URL!
	private let templateName = "headless-template.R-27.D-phone"

	override func setUp() async throws {
		directory = FileManager.default.temporaryDirectory.appendingPathComponent("TemplateTests-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
	}

	override func tearDown() async throws {
		try? FileManager.default.removeItem(at: directory)
	}

	private func simulator(_ installation: String, _ simulators: FakeSimulators, _ output: OutputLines = OutputLines()) throws -> HeadlessSimulator {
		var environment = HeadlessToolEnvironment(processes: simulators.processes, isProcessRunning: { _ in true }, write: { _ in }, settlingDelay: .zero)
		environment.writeError = output.write
		environment.simulatorTemplates = true
		environment.simulatorTemplateDirectory = directory.appendingPathComponent("templates", isDirectory: true)
		return try HeadlessSimulator(installation: installation, project: ToolTestProject(app: directory), environment: environment)
	}

	private var records: HeadlessSimulatorTemplates.Records {
		HeadlessSimulatorTemplates.Records(directory: directory.appendingPathComponent("templates", isDirectory: true))
	}

	func testTheTemplateIsNamedApartFromEveryInstallation() {
		XCTAssertEqual(
			HeadlessSimulatorTemplates.name(prefix: "headless-", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-3", deviceType: "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"),
			"headless-template.iOS-27-3.iPhone-17-Pro"
		)
		// An installation name is letters, digits and '-': none can be a template's.
		XCTAssertThrowsError(try HeadlessSimulator.deviceName(for: "template.iOS-27-3.iPhone-17-Pro", prefix: "headless-"))
		XCTAssertTrue(HeadlessSimulator.isToolDevice(named: "headless-template.iOS-27-3.iPhone-17-Pro", prefix: "headless-"))
	}

	func testRecordsHoldANameAndOnlyForAUDID() throws {
		let udid = UUID().uuidString
		try records.mark(.template, udid, name: "headless-template.R-27.D-phone")
		XCTAssertTrue(records.has(.template, udid, name: "headless-template.R-27.D-phone"))
		XCTAssertFalse(records.has(.template, udid, name: "headless-other"), "a record counts only under its name")
		XCTAssertFalse(records.has(.ready, udid, name: "headless-template.R-27.D-phone"))
		XCTAssertThrowsError(try records.mark(.template, "../escape", name: "x"))
		records.forget(udid)
		XCTAssertFalse(records.has(.template, udid, name: "headless-template.R-27.D-phone"))
	}

	func testNewDevicesAreClonedFromATemplatePreparedOnce() throws {
		let simulators = FakeSimulators()
		let output = OutputLines()
		let a = try simulator("a", simulators, output).buildDestination()

		let templates = simulators.udids(named: templateName)
		XCTAssertEqual(templates.count, 1)
		let template = try XCTUnwrap(templates.first)
		XCTAssertTrue(records.has(.template, template, name: templateName))
		XCTAssertTrue(records.has(.ready, template, name: templateName))
		XCTAssertEqual(simulators.bootCount(template), 1, "booted once, to the end of first boot")
		XCTAssertEqual(simulators.device(template)?.state, "Shutdown")
		XCTAssertEqual(simulators.udids(named: "headless-a"), [a])
		XCTAssertTrue(simulators.wasCloned(a))
		XCTAssertEqual(output.lines.last, "Created headless-a (\(a)) from a template")

		// The next device reuses it: no second first boot.
		let b = try simulator("b", simulators).buildDestination()
		XCTAssertTrue(simulators.wasCloned(b))
		XCTAssertEqual(simulators.udids(named: templateName), [template])
		XCTAssertEqual(simulators.bootCount(template), 1)
	}

	func testATemplateMadeButNotReadyFinishesItsFirstBoot() throws {
		let simulators = FakeSimulators()
		let template = UUID().uuidString
		simulators.add(templateName, udid: template)
		try records.mark(.template, template, name: templateName)
		_ = try simulator("a", simulators).buildDestination()
		XCTAssertEqual(simulators.bootCount(template), 1)
		XCTAssertTrue(records.has(.ready, template, name: templateName))
		_ = try simulator("b", simulators).buildDestination()
		XCTAssertEqual(simulators.bootCount(template), 1, "recorded ready the first time")
	}

	/// Review: a device that only carries the template's name (another runtime and type) was used.
	func testADeviceUnderTheTemplatesNameThatTheToolDidNotMakeIsLeftAlone() throws {
		let simulators = FakeSimulators()
		simulators.add(templateName, udid: "FOREIGN", deviceType: "D-tablet", runtime: "R-26")
		let output = OutputLines()
		let a = try simulator("a", simulators, output).buildDestination()
		XCTAssertFalse(simulators.wasCloned(a), "created the slow way")
		XCTAssertEqual(simulators.device(a)?.deviceType, "D-phone")
		XCTAssertEqual(simulators.bootCount("FOREIGN"), 0, "never booted")
		XCTAssertNotNil(simulators.device("FOREIGN"), "never deleted")
		XCTAssertTrue(output.lines.contains { $0.contains("did not record making") }, "\(output.lines)")
	}

	/// Review: with two same-name devices and no records, one was deleted and the other adopted.
	func testSeveralUnrecordedDevicesUnderTheTemplatesNameAreLeftAlone() throws {
		let simulators = FakeSimulators()
		simulators.add(templateName, udid: "ONE")
		simulators.add(templateName, udid: "TWO")
		let a = try simulator("a", simulators).buildDestination()
		XCTAssertFalse(simulators.wasCloned(a))
		XCTAssertEqual(simulators.udids(named: templateName), ["ONE", "TWO"])
		XCTAssertEqual(simulators.bootCount("ONE") + simulators.bootCount("TWO"), 0)
	}

	func testARecordedTemplateOfAnotherKindIsNotCloned() throws {
		let simulators = FakeSimulators()
		let template = UUID().uuidString
		simulators.add(templateName, udid: template, deviceType: "D-tablet", runtime: "R-26")
		try records.mark(.template, template, name: templateName)
		try records.mark(.ready, template, name: templateName)
		let a = try simulator("a", simulators).buildDestination()
		XCTAssertFalse(simulators.wasCloned(a), "a tablet on R-26 is not the phone template")
	}

	func testACloneThatFailsFallsBackToCreating() throws {
		let simulators = FakeSimulators()
		simulators.refuseClone = true
		let output = OutputLines()
		let a = try simulator("a", simulators, output).buildDestination()
		XCTAssertFalse(simulators.wasCloned(a))
		XCTAssertEqual(simulators.udids(named: "headless-a"), [a])
		XCTAssertTrue(output.lines.contains { $0.hasPrefix("Simulator template unavailable") }, "\(output.lines)")
		XCTAssertEqual(output.lines.last, "Created headless-a (\(a))")
	}

	func testAFreshLaunchReplacesTheDeviceWithANewClone() throws {
		let simulators = FakeSimulators()
		simulators.add("headless-a", udid: "USED")
		let replacement = try XCTUnwrap(try simulator("a", simulators).replaceWithFreshClone("USED"))
		XCTAssertEqual(simulators.udids(named: "headless-a"), [replacement])
		XCTAssertTrue(simulators.wasCloned(replacement))
		XCTAssertNil(simulators.device("USED"), "the used device is deleted")
		XCTAssertEqual(records.all(.staging).count, 0, "the staging record goes with the rename")
	}

	func testAnInterruptedRunsRecordedStagingCloneIsRemoved() throws {
		let simulators = FakeSimulators()
		simulators.add("headless-a", udid: "USED")
		let leftover = UUID().uuidString
		simulators.add("headless-a.next.0badf00d", udid: leftover)
		try records.mark(.staging, leftover, name: "headless-a.next.0badf00d")
		_ = try simulator("a", simulators).replaceWithFreshClone("USED")
		XCTAssertNil(simulators.device(leftover))
		XCTAssertTrue(records.all(.staging).isEmpty)
	}

	/// Review: a different device named like a staging clone was deleted before the clone failed.
	func testAnUnrecordedDeviceNamedLikeAStagingCloneIsLeftAlone() throws {
		let simulators = FakeSimulators()
		simulators.add("headless-a", udid: "USED")
		simulators.add("headless-a.next", udid: "OTHER", runtime: "R-26")
		simulators.add("headless-a.next.0badf00d", udid: "OTHER-2")
		simulators.refuseClone = true
		XCTAssertNil(try simulator("a", simulators).replaceWithFreshClone("USED"))
		XCTAssertNotNil(simulators.device("OTHER"))
		XCTAssertNotNil(simulators.device("OTHER-2"))
		XCTAssertEqual(simulators.udids(named: "headless-a"), ["USED"], "untouched: the launch erases it as before")
	}

	/// Review: `clone` succeeding with empty output let the original be deleted.
	func testAReplacementIsVerifiedBeforeTheOriginalIsDeleted() throws {
		let simulators = FakeSimulators()
		let used = UUID().uuidString
		simulators.add("headless-a", udid: used)
		simulators.cloneOutput = ""
		XCTAssertNil(try simulator("a", simulators).replaceWithFreshClone(used))
		XCTAssertNotNil(simulators.device(used), "kept, for erasing")

		simulators.cloneOutput = used // A real UDID, but not the clone's: rejected, and nothing deleted.
		XCTAssertNil(try simulator("a", simulators).replaceWithFreshClone(used))
		XCTAssertNotNil(simulators.device(used))
		XCTAssertEqual(simulators.udids(named: "headless-a"), [used])
	}

	func testAReplacementKeepsTheDevicesOwnTypeAndRuntime() throws {
		let simulators = FakeSimulators()
		simulators.add("headless-a", udid: "TABLET", deviceType: "D-tablet", runtime: "R-26")
		let replacement = try XCTUnwrap(try simulator("a", simulators).replaceWithFreshClone("TABLET"))
		XCTAssertEqual(simulators.device(replacement)?.deviceType, "D-tablet", "an iPad someone made under the name stays an iPad")
		XCTAssertEqual(simulators.device(replacement)?.runtime, "R-26")
		XCTAssertEqual(simulators.udids(named: "headless-template.R-26.D-tablet").count, 1)
	}

	/// An automatic session's simulator for installation `a`, and its ownership file.
	private func automatic(_ simulators: FakeSimulators) throws -> (HeadlessSimulator, URL) {
		let session = UUID().uuidString
		var environment = HeadlessToolEnvironment(processes: simulators.processes, isProcessRunning: { _ in true }, write: { _ in }, settlingDelay: .zero)
		environment.writeError = { _ in }
		environment.session = session
		environment.automaticSession = true
		environment.simulatorTemplates = true
		environment.simulatorTemplateDirectory = directory.appendingPathComponent("templates", isDirectory: true)
		let file = FileManager.default.temporaryDirectory.appendingPathComponent("headless-auto-\(session)-a")
		addTeardownBlock { try? FileManager.default.removeItem(at: file) }
		return (try HeadlessSimulator(installation: "a", project: ToolTestProject(app: directory), environment: environment), file)
	}

	/// Review 2: a listed but unavailable clone passed, and the working device was deleted.
	func testAnUnavailableCloneIsDeletedAndTheDeviceKept() throws {
		let simulators = FakeSimulators()
		simulators.add("headless-a", udid: "USED")
		simulators.cloneUnavailable = true
		XCTAssertNil(try simulator("a", simulators).replaceWithFreshClone("USED"))
		XCTAssertNotNil(simulators.device("USED"), "kept, for erasing")
		XCTAssertTrue(simulators.udids(named: "headless-a").count == 1)
		XCTAssertFalse(simulators.allNames.contains { $0.hasPrefix("headless-a.next.") }, "the verified clone is deleted")
		XCTAssertTrue(records.all(.staging).isEmpty)
	}

	/// Review 2: an uncertain clone on a first allocation, then `create`, left two `headless-a`.
	func testAnUncertainCloneNeverLeavesASecondDeviceUnderTheName() throws {
		for uncertain in [{ (s: FakeSimulators) in s.cloneOutput = "" }, { (s: FakeSimulators) in s.failListingsAfterClone = 3 }] {
			let simulators = FakeSimulators()
			uncertain(simulators)
			let a = try simulator("a", simulators).buildDestination()
			XCTAssertEqual(simulators.udids(named: "headless-a"), [a], "one device under the name")
			simulators.cloneOutput = nil
			XCTAssertEqual(try simulator("a", simulators).buildDestination(), a, "and the next lookup finds it")
		}
	}

	/// Review 2: the session's record could not be written after the rename.
	func testAReplacementTheSessionCannotRecordLeavesTheDeviceInPlace() throws {
		let simulators = FakeSimulators()
		let (a, file) = try automatic(simulators)
		let used = try a.buildDestination()
		// The record cannot be replaced: a directory where its file goes.
		try FileManager.default.removeItem(at: file)
		try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
		XCTAssertNil(try a.replaceWithFreshClone(used))
		XCTAssertEqual(simulators.udids(named: a.deviceName), [used])
		XCTAssertNotNil(simulators.device(used), "nothing deleted before the record named the clone")
		XCTAssertFalse(simulators.allNames.contains { $0.contains(".next.") }, "the clone is deleted")
	}

	/// Review 2: a failed rename in a disposable session left the staging clone and its record.
	func testAFailedRenameDeletesTheStagingCloneAtOnce() throws {
		let simulators = FakeSimulators()
		let (a, _) = try automatic(simulators)
		let used = try a.buildDestination()
		simulators.refuseRename = true
		XCTAssertThrowsError(try a.replaceWithFreshClone(used))
		XCTAssertFalse(simulators.allNames.contains { $0.contains(".next.") }, "\(simulators.allNames)")
		XCTAssertTrue(records.all(.staging).isEmpty)
		// The session goes on: its next launch creates the device again.
		simulators.refuseRename = false
		XCTAssertNotNil(try a.buildDestination())
		a.cleanUpAutomaticDevice()
		XCTAssertEqual(simulators.allNames.filter { $0.hasPrefix("headless-session.") }, [])
	}

	/// Review 3: the device was renamed while its replacement was prepared, then deleted anyway.
	func testADeviceRenamedDuringTheCloneIsNeitherDeletedNorErased() throws {
		let simulators = FakeSimulators()
		simulators.add("headless-a", udid: "USED")
		simulators.cloneHook = { devices in devices["USED"]?.name = "Personal" }
		XCTAssertThrowsError(try simulator("a", simulators).replaceWithFreshClone("USED"), "throws: nil would erase it")
		XCTAssertEqual(simulators.device("USED")?.name, "Personal", "kept")
		XCTAssertFalse(simulators.allNames.contains { $0.contains(".next.") })
	}

	/// Review 3: a device appeared under the name during a successful clone, and both kept it.
	func testANewDevicesCloneNeverTakesANameAnotherDeviceHolds() throws {
		let simulators = FakeSimulators()
		simulators.cloneHook = { devices in
			devices["ARRIVAL"] = FakeSimulators.Device(name: "headless-a", deviceType: "D-phone", runtime: "R-27")
		}
		XCTAssertThrowsError(try simulator("a", simulators).buildDestination())
		XCTAssertEqual(simulators.udids(named: "headless-a"), ["ARRIVAL"], "the new arrival is untouched")
		XCTAssertFalse(simulators.allNames.contains { $0.contains(".next.") }, "our clone is deleted")
	}

	/// Review 3: one failed listing after a clone abandoned it, unrecorded, past cleanup.
	func testAFailedListingAfterACloneIsRetriedAndCleanedUp() throws {
		let simulators = FakeSimulators()
		simulators.failListingsAfterClone = 1
		let (a, _) = try automatic(simulators)
		let device = try a.buildDestination()
		XCTAssertTrue(simulators.wasCloned(device), "the retried lookup verified it")
		a.cleanUpAutomaticDevice()
		XCTAssertNil(simulators.device(device))
		XCTAssertFalse(simulators.allNames.contains { $0.contains(".next.") }, "\(simulators.allNames)")
		XCTAssertTrue(records.all(.staging).isEmpty)

		// Every lookup failing: created as before, and the recorded clone is still removed.
		let unlucky = FakeSimulators()
		unlucky.failListingsAfterClone = 3
		let (b, _) = try automatic(unlucky)
		let created = try b.buildDestination()
		XCTAssertFalse(unlucky.wasCloned(created))
		XCTAssertTrue(unlucky.allNames.contains { $0.contains(".next.") }, "left by the failed verification")
		b.cleanUpAutomaticDevice()
		XCTAssertFalse(unlucky.allNames.contains { $0.contains(".next.") }, "\(unlucky.allNames)")
	}

	/// Review 3: a failed ownership rollback was swallowed, and the original was left behind.
	func testAFailedOwnershipRollbackFailsTheLaunchAndIsRecovered() throws {
		let simulators = FakeSimulators()
		let (a, file) = try automatic(simulators)
		let used = try a.buildDestination()
		simulators.refuseDelete = [used]
		simulators.onRefusedDelete = {
			try? FileManager.default.removeItem(at: file)
			try? FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
		}
		simulators.beforeDelete = { [records, name = a.deviceName] in
			XCTAssertTrue(records.has(.original, used, name: name), "recoverable before deleting the clone")
		}
		XCTAssertThrowsError(try a.replaceWithFreshClone(used))
		simulators.beforeDelete = nil
		XCTAssertNotNil(simulators.device(used), "kept")
		XCTAssertTrue(records.has(.original, used, name: a.deviceName), "recorded for recovery")
		XCTAssertFalse(simulators.allNames.contains { $0.contains(".next.") })

		// The record can be written again: the next launch finds the device and owns it again.
		try FileManager.default.removeItem(at: file)
		simulators.refuseDelete = []
		XCTAssertEqual(try a.buildDestination(), used)
		XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), used)
		XCTAssertFalse(records.has(.original, used, name: a.deviceName))
		a.cleanUpAutomaticDevice()
		XCTAssertNil(simulators.device(used), "and cleanup removes it")
	}

	/// Review 4: a failed clone's erase fallback erased a device renamed meanwhile.
	func testTheEraseFallbackNeverErasesADeviceRenamedMeanwhile() throws {
		let simulators = FakeSimulators()
		simulators.add("headless-a", udid: "USED")
		simulators.cloneHook = { devices in devices["USED"]?.name = "Personal" }
		simulators.cloneUnavailable = true
		XCTAssertThrowsError(try simulator("a", simulators).freshen("USED", cloned: false))
		XCTAssertEqual(simulators.erases(), [], "nothing erased")
		XCTAssertEqual(simulators.device("USED")?.name, "Personal", "kept")
	}

	func testTheEraseFallbackStillErasesTheInstallationsOwnDevice() throws {
		let simulators = FakeSimulators()
		simulators.add("headless-a", udid: "USED")
		simulators.cloneUnavailable = true
		XCTAssertNil(try simulator("a", simulators).freshen("USED", cloned: false))
		XCTAssertEqual(simulators.erases(), ["USED"])
	}

	/// Review 4: a failed listing after the rename threw before ownership, and cleanup lost the clone.
	func testAnUnconfirmedNamingIsRecordedAndCleanedUp() throws {
		let simulators = FakeSimulators()
		simulators.failListingsAfterRename = 3
		let (a, _) = try automatic(simulators)
		XCTAssertThrowsError(try a.buildDestination())
		XCTAssertEqual(simulators.udids(named: a.deviceName).count, 1, "named, but not confirmed")
		a.cleanUpAutomaticDevice()
		XCTAssertEqual(simulators.udids(named: a.deviceName), [], "\(simulators.allNames)")
		XCTAssertTrue(records.all(.promoting).isEmpty)
	}

	func testOneFailedListingAfterTheRenameIsRetried() throws {
		let simulators = FakeSimulators()
		simulators.failListingsAfterRename = 1
		let (a, file) = try automatic(simulators)
		let device = try a.buildDestination()
		XCTAssertTrue(simulators.wasCloned(device))
		XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), device)
		XCTAssertTrue(records.all(.promoting).isEmpty)
	}

	/// Review 4: a clone renamed outside the tool before confirmation was deleted by UDID alone.
	func testANewCloneRenamedBeforeConfirmationIsLeftAlone() throws {
		let simulators = FakeSimulators()
		simulators.renameHook = { devices in
			for (udid, device) in devices where device.name == "headless-a" { devices[udid]?.name = "Personal" }
		}
		XCTAssertThrowsError(try simulator("a", simulators).buildDestination())
		XCTAssertEqual(simulators.udids(named: "Personal").count, 1, "left alone")
		XCTAssertTrue(records.all(.promoting).isEmpty, "and no longer recorded as ours")
	}

	/// Review 4: cleanup needed the session's record before it would use the recovery record.
	func testCleanupRemovesARecoveredOriginalWithoutTheSessionRecord() throws {
		let simulators = FakeSimulators()
		let (a, file) = try automatic(simulators)
		let used = try a.buildDestination()
		simulators.refuseDelete = [used]
		simulators.onRefusedDelete = {
			try? FileManager.default.removeItem(at: file)
			try? FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
		}
		XCTAssertThrowsError(try a.replaceWithFreshClone(used))
		try FileManager.default.removeItem(at: file)
		simulators.refuseDelete = []
		a.cleanUpAutomaticDevice()
		XCTAssertNil(simulators.device(used), "removed by its recovery record")
		XCTAssertFalse(records.has(.original, used, name: a.deviceName))
	}

	func testExplicitSessionRetryRestoresOwnershipBeforeDown() throws {
		let sims = FakeSimulators()
		let (a, file) = try automatic(sims)
		let used = try a.buildDestination()
		try records.mark(.original, used, name: a.deviceName)
		try FileManager.default.removeItem(at: file)
		var environment = a.environment
		environment.automaticSession = false
		let retry = try HeadlessSimulator(installation: "a", project: a.project, environment: environment)
		XCTAssertEqual(try retry.buildDestination(), used)
		XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), used)
		try retry.shutdown()
		XCTAssertNil(sims.device(used))
	}

	func testOriginalRemainsRecoverableWhileOwnershipNamesTheReplacement() throws {
		let sims = FakeSimulators()
		let (a, file) = try automatic(sims)
		let used = try a.buildDestination()
		sims.beforeDelete = { [records, name = a.deviceName] in
			XCTAssertNotEqual(try? String(contentsOf: file, encoding: .utf8), used)
			XCTAssertTrue(records.has(.original, used, name: name))
		}
		let replacement = try XCTUnwrap(a.replaceWithFreshClone(used))
		sims.beforeDelete = nil
		XCTAssertFalse(records.has(.original, used, name: a.deviceName))
		XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), replacement)
		a.cleanUpAutomaticDevice()
	}

	func testFailedRecoveryRecordStillRollsBackTheClone() throws {
		let sims = FakeSimulators()
		let (a, file) = try automatic(sims)
		let used = try a.buildDestination()
		let recovery = records.directory.appendingPathComponent("\(HeadlessSimulatorTemplates.Records.Kind.original.rawValue)-\(used)")
		try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: false)
		XCTAssertNil(try a.replaceWithFreshClone(used))
		XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), used)
		XCTAssertNotNil(sims.device(used))
		XCTAssertFalse(sims.allNames.contains { $0.contains(".next.") })
	}

	/// Block an atomic record write by putting a directory at its destination.
	private func blockRecord(_ kind: HeadlessSimulatorTemplates.Records.Kind, in simulators: FakeSimulators) {
		let directory = records.directory
		simulators.cloneHook = { devices in
			for (id, device) in devices where device.name.contains(".next.") {
				let destination = directory.appendingPathComponent("\(kind.rawValue)-\(id)")
				do { try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false) }
				catch { XCTFail("Could not block record write: \(error)") }
			}
		}
	}

	func testPromotionNeedsARecordBeforeRenaming() throws {
		let sims = FakeSimulators()
		blockRecord(.promoting, in: sims)
		let a = try simulator("a", sims)
		let id = try a.buildDestination()
		XCTAssertFalse(sims.wasCloned(id))
		XCTAssertEqual(sims.allNames, ["headless-a", templateName])
	}

	func testUnrecordedStagingCloneIsDiscardedBeforeFallback() throws {
		let sims = FakeSimulators()
		blockRecord(.staging, in: sims)
		let id = try simulator("a", sims).buildDestination()
		XCTAssertFalse(sims.wasCloned(id))
		XCTAssertEqual(sims.allNames, ["headless-a", templateName])
	}

	func testUnrecordedCloneThatCannotBeCheckedStopsAllocation() throws {
		let sims = FakeSimulators()
		blockRecord(.staging, in: sims)
		sims.failListingsAfterClone = 3
		XCTAssertThrowsError(try simulator("a", sims).buildDestination()) { error in
			XCTAssertTrue(String(describing: error).contains("headless-a.next."))
		}
		XCTAssertTrue(sims.udids(named: "headless-a").isEmpty)
	}

	func testFailedOwnershipAndDeleteStillAllowAutomaticCleanup() throws {
		let sims = FakeSimulators()
		let (a, file) = try automatic(sims)
		try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
		sims.cloneHook = { [weak sims] devices in
			sims?.refuseDelete = Set(devices.keys)
		}
		XCTAssertThrowsError(try a.buildDestination())
		let id = try XCTUnwrap(sims.udids(named: a.deviceName).first)
		XCTAssertTrue(records.has(.promoting, id, name: a.deviceName))
		sims.refuseDelete = []
		try FileManager.default.removeItem(at: file)
		a.cleanUpAutomaticDevice()
		XCTAssertNil(sims.device(id))
		XCTAssertTrue(records.all(.promoting).isEmpty)
	}

	func testReplacementRenamedOutsideTheToolStopsLaunch() throws {
		let sims = FakeSimulators()
		sims.add("headless-a", udid: "USED")
		sims.renameHook = { devices in
			for (id, device) in devices where device.name == "headless-a" { devices[id]?.name = "Personal" }
		}
		XCTAssertThrowsError(try simulator("a", sims).freshen("USED", cloned: false))
		XCTAssertEqual(sims.udids(named: "Personal").count, 1)
		XCTAssertTrue(sims.erases().isEmpty)
	}

	func testReplacementCollisionAfterRenameOnlyRemovesOurClone() throws {
		let sims = FakeSimulators()
		sims.add("headless-a", udid: "USED")
		sims.renameHook = { devices in
			devices["ARRIVAL"] = FakeSimulators.Device(name: "headless-a", deviceType: "D-phone", runtime: "R-27")
		}
		XCTAssertThrowsError(try simulator("a", sims).freshen("USED", cloned: false))
		XCTAssertEqual(sims.udids(named: "headless-a"), ["ARRIVAL"])
		XCTAssertTrue(sims.erases().isEmpty)
	}

	func testReplacementUnavailableAfterRenameStopsLaunch() throws {
		let sims = FakeSimulators()
		sims.add("headless-a", udid: "USED")
		sims.renameHook = { devices in
			for (id, device) in devices where device.name == "headless-a" { devices[id]?.isAvailable = false }
		}
		XCTAssertThrowsError(try simulator("a", sims).freshen("USED", cloned: false))
		XCTAssertTrue(sims.udids(named: "headless-a").isEmpty)
		XCTAssertTrue(sims.erases().isEmpty)
	}

	func testUnconfirmedReplacementKeepsRecoveryUntilCleanup() throws {
		let sims = FakeSimulators()
		let (a, _) = try automatic(sims)
		let original = try a.buildDestination()
		sims.renameHook = { [weak sims] _ in sims?.failListingsAfterRename = 3 }
		XCTAssertThrowsError(try a.replaceWithFreshClone(original))
		let id = try XCTUnwrap(sims.udids(named: a.deviceName).first)
		XCTAssertTrue(records.has(.promoting, id, name: a.deviceName))
		a.cleanUpAutomaticDevice()
		XCTAssertNil(sims.device(id))
		XCTAssertTrue(records.all(.promoting).isEmpty)
	}

	func testDoctorListsTemplatesApartFromTheDevicesItErases() throws {
		let simulators = FakeSimulators()
		simulators.add(templateName, udid: "T")
		simulators.add("headless-a", udid: "A")
		let doctor = HeadlessDoctor(directory: directory, processes: simulators.processes, project: .success(ToolTestProject(app: directory)))
		let texts = doctor.projectFile().map(\.text)
		XCTAssertTrue(texts.contains("simulator templates, which new devices are cloned from: \(templateName)"), "\(texts)")
		XCTAssertTrue(texts.contains("existing devices under that prefix, which test and reset erase: headless-a"), "\(texts)")
	}
}
#endif
