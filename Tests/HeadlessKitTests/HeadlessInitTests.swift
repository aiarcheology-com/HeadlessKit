//
//  HeadlessInitTests.swift
//  HeadlessKitTests
//

#if os(macOS)
import Foundation
import XCTest
import HeadlessScenario
@testable import HeadlessSimulatorLauncher

final class HeadlessInitTests: XCTestCase {

	// MARK: - Choosing

	func testChoosesTheOnlyWorkspaceElseTheOnlyProject() throws {
		XCTAssertEqual(try HeadlessInit.container(in: ["App.xcodeproj", "App", "README.md"], chosen: nil), "App.xcodeproj")
		XCTAssertEqual(try HeadlessInit.container(in: ["App.xcodeproj", "App.xcworkspace", "Pods"], chosen: nil), "App.xcworkspace")
		XCTAssertEqual(try HeadlessInit.container(in: ["A.xcodeproj", "B.xcodeproj"], chosen: "B.xcodeproj"), "B.xcodeproj")
		XCTAssertThrowsError(try HeadlessInit.container(in: ["A.xcodeproj", "B.xcodeproj"], chosen: nil)) { error in
			XCTAssertTrue("\(error)".contains("--project"), "\(error)")
		}
		XCTAssertThrowsError(try HeadlessInit.container(in: ["README.md"], chosen: nil))
		XCTAssertThrowsError(try HeadlessInit.container(in: ["A.xcodeproj"], chosen: "B.xcodeproj"))
		XCTAssertThrowsError(try HeadlessInit.container(in: ["A.xcodeproj"], chosen: "A"))
	}

	func testChoosesTheScheme() throws {
		XCTAssertEqual(try HeadlessInit.scheme(from: ["App"], chosen: nil, container: "Other.xcodeproj"), "App")
		XCTAssertEqual(try HeadlessInit.scheme(from: ["AppKit", "App", "Widget"], chosen: nil, container: "App.xcodeproj"), "App")
		XCTAssertEqual(try HeadlessInit.scheme(from: ["App", "Widget"], chosen: "Widget", container: "App.xcodeproj"), "Widget")
		XCTAssertThrowsError(try HeadlessInit.scheme(from: ["One", "Two"], chosen: nil, container: "App.xcodeproj")) { error in
			XCTAssertTrue("\(error)".contains("--scheme"), "\(error)")
		}
		XCTAssertThrowsError(try HeadlessInit.scheme(from: ["App"], chosen: "Nope", container: "App.xcodeproj"))
		XCTAssertThrowsError(try HeadlessInit.scheme(from: [], chosen: nil, container: "App.xcodeproj"))
	}

	func testReadsXcodebuildAnswersPastLeadingWarnings() {
		let list = Data("2026-12-18 note: [package resolution] completed {cached}\n{\"project\": {\"name\": \"App\", \"schemes\": [\"App\", \"Widget\"]}}".utf8)
		XCTAssertEqual(HeadlessInit.schemes(fromList: list), ["App", "Widget"])
		XCTAssertEqual(HeadlessInit.schemes(fromList: Data(#"{"workspace": {"schemes": ["App"]}}"#.utf8)), ["App"])
		let settings = Data(#"""
		[{"target": "Kit", "buildSettings": {"WRAPPER_EXTENSION": "framework", "FULL_PRODUCT_NAME": "Kit.framework"}},
		 {"target": "App", "buildSettings": {"WRAPPER_EXTENSION": "app", "FULL_PRODUCT_NAME": "My App.app"}}]
		"""#.utf8)
		XCTAssertEqual(HeadlessInit.productName(fromSettings: settings), "My App.app")
		XCTAssertNil(HeadlessInit.productName(fromSettings: Data("error".utf8)))
	}

	func testMakesADevicePrefixFromTheScheme() {
		XCTAssertEqual(HeadlessInit.devicePrefix(for: "CounterApp"), "headless-counterapp-")
		XCTAssertEqual(HeadlessInit.devicePrefix(for: "My App (Dev)"), "headless-my-app-dev-")
		XCTAssertEqual(HeadlessInit.devicePrefix(for: "日本"), "headless-app-")
		XCTAssertNoThrow(try HeadlessSimulator.checkedPrefix(HeadlessInit.devicePrefix(for: "My App")))
	}

	// MARK: - Files

	func testTheProjectFileReadsBack() throws {
		let directory = try temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let plan = HeadlessInit.Plan(container: "My App.xcworkspace", scheme: "My App", product: "My App.app", devicePrefix: "headless-my-app-")
		try Data(HeadlessInit.projectFileText(plan).utf8).write(to: directory.appendingPathComponent("headless.json"))
		let project = try HeadlessProjectFile.load(from: directory)
		XCTAssertEqual(project.devicePrefix, "headless-my-app-")
		XCTAssertEqual(project.app.lastPathComponent, "My App.app")
		XCTAssertTrue(HeadlessInit.projectFileText(plan).contains(#""-workspace", "My App.xcworkspace""#))
	}

	func testTheSmokeScenarioDecodes() throws {
		let directory = try temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let file = directory.appendingPathComponent("smoke.json")
		try Data(HeadlessInit.smokeScenario.utf8).write(to: file)
		XCTAssertEqual(try Scenario.load(contentsOf: file).name, "smoke")
	}

	func testTheStarterAdapterIsGated() {
		XCTAssertNil(HeadlessDoctor.kitUseOutsideDebug(HeadlessInit.starterAdapter))
		XCTAssertTrue(HeadlessInit.starterAdapter.contains("#if DEBUG\nimport HeadlessKit\n"))
	}

	func testAddsBuildToGitignoreOnce() {
		XCTAssertEqual(HeadlessInit.ignoringBuild(""), ".build/\n")
		XCTAssertEqual(HeadlessInit.ignoringBuild("DerivedData"), "DerivedData\n.build/\n")
		XCTAssertNil(HeadlessInit.ignoringBuild("xcuserdata/\n.build\n"))
		XCTAssertEqual(HeadlessInit.ignoringBuild(".build/\n!.build/\n"), ".build/\n!.build/\n.build/\n")
		XCTAssertNil(HeadlessInit.ignoringBuild("!.build/\n.build/\n"))
	}

	func testAlwaysVerifiesAdapterMembership() {
		let plan = HeadlessInit.Plan(container: "App.xcodeproj", scheme: "App", product: "App.app", devicePrefix: "headless-app-")
		let steps = HeadlessInit.nextSteps(plan: plan, adapterPath: "App/HeadlessAdapter.swift", interface: .swiftUI)
		XCTAssertTrue(steps.contains { $0.contains("Verify App/HeadlessAdapter.swift belongs to the app target") })
	}

	// MARK: - The command

	func testParsesTheCommand() throws {
		XCTAssertEqual(try HeadlessToolCommand.parse(["init"], upOptions: []), .setUp(.init()))
		XCTAssertEqual(
			try HeadlessToolCommand.parse(["init", "--project", "App.xcodeproj", "--scheme=App", "--force"], upOptions: []),
			.setUp(.init(container: "App.xcodeproj", scheme: "App", force: true))
		)
		XCTAssertThrowsError(try HeadlessToolCommand.parse(["init", "App.xcodeproj"], upOptions: []))
	}

	func testWritesEverythingAndKeepsWhatExists() throws {
		let directory = try temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let manager = FileManager.default
		try manager.createDirectory(at: directory.appendingPathComponent("App.xcodeproj"), withIntermediateDirectories: true)
		try manager.createDirectory(at: directory.appendingPathComponent("App"), withIntermediateDirectories: true)
		try "import SwiftUI\n@main\nstruct MyApp: App {\n}\n".write(to: directory.appendingPathComponent("App/MyApp.swift"), atomically: true, encoding: .utf8)
		let processes = FakeProcesses { arguments in
			if arguments.contains("-list") { return Data(#"{"project": {"schemes": ["App"]}}"#.utf8) }
			if arguments.contains("-showBuildSettings") {
				return Data(#"[{"target": "App", "buildSettings": {"WRAPPER_EXTENSION": "app", "FULL_PRODUCT_NAME": "App.app"}}]"#.utf8)
			}
			return Data()
		}
		let output = OutputLines()
		try HeadlessInit(directory: directory, processes: processes, options: .init()).run(write: output.write)

		let project = try HeadlessProjectFile.load(from: directory)
		XCTAssertTrue(project.devicePrefix.hasPrefix("headless-app-"))
		XCTAssertTrue(output.lines.contains("       headless test --session auto"))
		XCTAssertTrue(manager.fileExists(atPath: directory.appendingPathComponent("HeadlessScenarios/smoke.json").path))
		XCTAssertTrue(manager.fileExists(atPath: directory.appendingPathComponent("App/HeadlessAdapter.swift").path))
		XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent(".gitignore"), encoding: .utf8), ".build/\n")
		XCTAssertTrue(output.lines.contains("       ContentView().headless { HeadlessStarter.shared }"), "\(output.lines)")
		XCTAssertTrue(processes.calls.allSatisfy { $0.first == "/usr/bin/xcrun" && $0.dropFirst().first == "xcodebuild" }, "\(processes.calls)")

		// Again: headless.json is refused without --force, and with it nothing else is replaced.
		XCTAssertThrowsError(try HeadlessInit(directory: directory, processes: processes, options: .init()).run(write: { _ in })) { error in
			XCTAssertTrue(error is HeadlessUsageError, "\(error)")
		}
		try "// mine\n".write(to: directory.appendingPathComponent("App/HeadlessAdapter.swift"), atomically: true, encoding: .utf8)
		let again = OutputLines()
		try HeadlessInit(directory: directory, processes: processes, options: .init(force: true)).run(write: again.write)
		XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("App/HeadlessAdapter.swift"), encoding: .utf8), "// mine\n")
		XCTAssertTrue(again.lines.contains("kept App/HeadlessAdapter.swift, which exists"), "\(again.lines)")
		XCTAssertFalse(again.lines.contains("added .build/ to .gitignore"), "\(again.lines)")
	}

	func testInvalidIgnoreIsPreservedBeforeScaffolding() throws {
		let directory = try temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		try FileManager.default.createDirectory(at: directory.appendingPathComponent("App.xcodeproj"), withIntermediateDirectories: true)
		let ignore = directory.appendingPathComponent(".gitignore")
		let original = Data("private.local\n# ".utf8) + Data([0xe9, 10])
		try original.write(to: ignore)
		let processes = FakeProcesses { _ in Data(#"{"project":{"schemes":["App"]}}"#.utf8) }
		let command = HeadlessInit(directory: directory, processes: processes, options: .init(force: true))
		XCTAssertThrowsError(try command.run(write: { _ in }))
		XCTAssertEqual(try Data(contentsOf: ignore), original)
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(), [".gitignore", "App.xcodeproj"])
	}

	func testScaffoldStaysInProjectAndCanRetry() throws {
		let directory = try temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let manager = FileManager.default
		try manager.createDirectory(at: directory.appendingPathComponent("App.xcodeproj"), withIntermediateDirectories: true)
		XCTAssertEqual(HeadlessInit.sourceFolder(in: directory, scheme: "..", container: "App.xcodeproj"), directory)
		let scenarios = directory.appendingPathComponent("HeadlessScenarios")
		try manager.createSymbolicLink(at: scenarios, withDestinationURL: directory)
		let processes = FakeProcesses { _ in Data(#"{"project":{"schemes":["App"]}}"#.utf8) }
		let command = HeadlessInit(directory: directory, processes: processes, options: .init())
		XCTAssertThrowsError(try command.run(write: { _ in }))
		XCTAssertFalse(manager.fileExists(atPath: directory.appendingPathComponent("smoke.json").path))
		try manager.removeItem(at: scenarios)
		try command.run(write: { _ in })
		XCTAssertNoThrow(try HeadlessProjectFile.load(from: directory))
	}

	private func temporaryDirectory() throws -> URL {
		let directory = FileManager.default.temporaryDirectory.appendingPathComponent("init-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		return directory
	}
}
#endif
