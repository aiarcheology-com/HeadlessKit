//
//  HeadlessDoctorTests.swift
//  HeadlessKitTests
//

#if os(macOS)
import Foundation
import XCTest
@testable import HeadlessSimulatorLauncher

final class HeadlessDoctorTests: XCTestCase {

	// MARK: - Versions

	func testReadsTheXcodeVersion() {
		XCTAssertEqual(HeadlessDoctor.xcodeVersion("Xcode 16.3\nBuild version 16E140\n"), [16, 3])
		XCTAssertEqual(HeadlessDoctor.xcodeVersion("Xcode 26.0 beta 2\nBuild version 17A5241e\n"), [26, 0])
		XCTAssertNil(HeadlessDoctor.xcodeVersion("xcode-select: error: tool 'xcodebuild' requires Xcode"))
	}

	func testComparesVersionsByComponent() {
		XCTAssertTrue(HeadlessDoctor.isAtLeast([16, 3], [16, 3]))
		XCTAssertTrue(HeadlessDoctor.isAtLeast([17], [16, 3]))
		XCTAssertTrue(HeadlessDoctor.isAtLeast([17, 0, 1], [17, 0]))
		XCTAssertFalse(HeadlessDoctor.isAtLeast([16, 2, 9], [16, 3]))
		XCTAssertFalse(HeadlessDoctor.isAtLeast([16], [17, 0]))
		XCTAssertNil(HeadlessDoctor.version("$(RECOMMENDED_IPHONEOS_DEPLOYMENT_TARGET)"))
	}

	// MARK: - simctl

	func testListsOnlyAvailableIOSRuntimes() {
		let json = #"""
		{"runtimes": [
		  {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-18-2", "name": "iOS 18.2", "isAvailable": true},
		  {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-17-0", "name": "iOS 17.0", "isAvailable": false},
		  {"identifier": "com.apple.CoreSimulator.SimRuntime.watchOS-11-2", "name": "watchOS 11.2", "isAvailable": true}
		]}
		"""#
		XCTAssertEqual(HeadlessDoctor.availableIOSRuntimes(Data(json.utf8)), ["iOS 18.2"])
		XCTAssertEqual(HeadlessDoctor.availableIOSRuntimes(Data("not json".utf8)), [])
	}

	func testInvalidPrefixesStopBeforeListingDevices() {
		let processes = FakeProcesses { _ in Data() }
		for prefix in ["", "demo"] {
			let app = ToolTestProject(app: URL(fileURLWithPath: "/App.app"), devicePrefix: prefix)
			let doctor = HeadlessDoctor(directory: FileManager.default.temporaryDirectory, processes: processes, project: .success(app))
			XCTAssertEqual(doctor.projectFile().map(\.level), [.fail])
		}
		XCTAssertTrue(processes.calls.isEmpty)
	}

	func testListsDeviceNamesAcrossRuntimes() {
		let json = #"""
		{"devices": {
		  "com.apple.CoreSimulator.SimRuntime.iOS-18-2": [{"name": "iPhone 16"}, {"name": "headless-a"}],
		  "com.apple.CoreSimulator.SimRuntime.iOS-18-0": [{"name": "headless-b"}]
		}}
		"""#
		XCTAssertEqual(HeadlessDoctor.deviceNames(Data(json.utf8)), ["headless-a", "headless-b", "iPhone 16"])
	}

	// MARK: - Sources

	func testDoctorAndLauncherRejectUnsupportedRuntimes() {
		for version in ["16.4", "19.0"] {
			let data = Data(#"{"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-test","version":"\#(version)","isAvailable":true,"supportedDeviceTypes":[{"identifier":"phone","productFamily":"iPhone"}]}]}"#.utf8)
			let processes = FakeProcesses { $0.first == "simctl" ? data : Data("18.0".utf8) }
			let doctor = HeadlessDoctor(directory: FileManager.default.temporaryDirectory, processes: processes, project: .failure(HeadlessUsageError("fixture")))
			XCTAssertThrowsError(try HeadlessSimulatorChoice.choose(runtimesJSON: data, sdkVersion: "18.0"))
			XCTAssertEqual(doctor.runtimes().first?.level, .fail)
		}
	}

	func testGuardMustRequireDebug() {
		func check(_ expression: String) -> Int? {
			HeadlessDoctor.kitUseOutsideDebug("import HeadlessKit\n#if \(expression)\nclass M: HeadlessApplication {}\n#endif")
		}
		XCTAssertEqual(check("DEBUG || os(iOS)"), 3)
		XCTAssertEqual(check("!DEBUG"), 3)
		XCTAssertEqual(check("DEBUGGING"), 3)
		XCTAssertEqual(check("os(iOS) // DEBUG"), 3)
		XCTAssertNil(check("os(iOS) && DEBUG"))
	}

	func testFlagsKitUseOutsideDebug() {
		XCTAssertEqual(HeadlessDoctor.kitUseOutsideDebug("import SwiftUI\nimport HeadlessKit\nextension Model: HeadlessApplication {}\n"), 3)
		XCTAssertEqual(HeadlessDoctor.kitUseOutsideDebug("import HeadlessKitUI\n#if os(iOS)\nContentView().headless { model }\n#endif\n"), 3)
		XCTAssertEqual(HeadlessDoctor.kitUseOutsideDebug("import HeadlessKitUIKit\n#if DEBUG\n#else\nHeadlessUIKit.serve { model }\n#endif\n"), 4)
		XCTAssertEqual(HeadlessDoctor.kitUseOutsideDebug("import struct HeadlessKit.Route\nstruct S: HeadlessScreen {}\n"), 2)
	}

	func testAcceptsKitUseInsideDebugAndBareImports() {
		// The example app's shape: the import outside, every use inside.
		let example = "import SwiftUI\nimport HeadlessKitUI\n#if DEBUG\nCounterView(counter: counter)\n\t.headless { counter }\n#else\nCounterView(counter: counter)\n#endif\n"
		XCTAssertNil(HeadlessDoctor.kitUseOutsideDebug(example))
		XCTAssertNil(HeadlessDoctor.kitUseOutsideDebug("#if DEBUG\n#if os(iOS)\nimport HeadlessKitUIKit\nHeadlessUIKit.serve { m }\n#endif\n#endif\n"))
		XCTAssertNil(HeadlessDoctor.kitUseOutsideDebug("import HeadlessKit\n// conforms to HeadlessApplication in Debug\n"))
		XCTAssertNil(HeadlessDoctor.kitUseOutsideDebug("struct HeadlessScreen {}\n"), "a file that does not import the kit is not looked at")
	}

	func testRecognisesKitImports() {
		XCTAssertTrue(HeadlessDoctor.isKitImport("import HeadlessKitProbes"))
		XCTAssertNil(HeadlessDoctor.kitUseOutsideDebug("import HeadlessKitProbes\nV().headlessRoute(\"home\")"))
		XCTAssertEqual(HeadlessDoctor.kitUseOutsideDebug("import HeadlessKitUI\nV().headlessProbes()"), 2)
		XCTAssertTrue(HeadlessDoctor.isKitImport("import HeadlessKit"))
		XCTAssertTrue(HeadlessDoctor.isKitImport("@testable import HeadlessKitUI"))
		XCTAssertTrue(HeadlessDoctor.isKitImport("import struct HeadlessKit.Route"))
		XCTAssertFalse(HeadlessDoctor.isKitImport("import HeadlessKitFake"))
		XCTAssertFalse(HeadlessDoctor.isKitImport("// import HeadlessKit"))
	}

	// MARK: - Xcode project

	static let pbxproj = #"""
	// !$*UTF8*$!
	{
		archiveVersion = 1;
		classes = {
		};
		objectVersion = 77;
		objects = {
			P1 /* Project object */ = {
				isa = PBXProject;
				buildConfigurationList = PL /* Build configuration list for PBXProject "App" */;
				targets = (
					T1 /* App */,
					T2 /* Widget */,
					T3 /* Plain */,
				);
			};
			PL = {isa = XCConfigurationList; buildConfigurations = (PD, PR, ); };
			PD = {isa = XCBuildConfiguration; name = Debug; buildSettings = {IPHONEOS_DEPLOYMENT_TARGET = 17.0; }; };
			PR = {isa = XCBuildConfiguration; name = Release; buildSettings = {IPHONEOS_DEPLOYMENT_TARGET = 17.0; }; };
			T1 /* App */ = {
				isa = PBXNativeTarget;
				name = App;
				productType = "com.apple.product-type.application";
				buildConfigurationList = TL;
				buildPhases = (S1 /* SwiftLint */, );
				packageProductDependencies = (D1 /* HeadlessKit */, D2 /* HeadlessKitUI */, );
			};
			TL = {isa = XCConfigurationList; buildConfigurations = (TD, TR, ); };
			TD = {isa = XCBuildConfiguration; name = Debug; buildSettings = {SWIFT_VERSION = 6.0; }; };
			TR = {isa = XCBuildConfiguration; name = Release; buildSettings = {IPHONEOS_DEPLOYMENT_TARGET = 15.0; }; };
			S1 = {isa = PBXShellScriptBuildPhase; shellScript = "swiftlint --fix\n"; };
			D1 = {isa = XCSwiftPackageProductDependency; productName = HeadlessKit; };
			D2 = {isa = XCSwiftPackageProductDependency; productName = HeadlessKitUI; };
			T2 /* Widget */ = {
				isa = PBXNativeTarget;
				name = Widget;
				productType = "com.apple.product-type.app-extension";
				packageProductDependencies = (D3, );
			};
			D3 = {isa = XCSwiftPackageProductDependency; productName = HeadlessKit; };
			T3 = {isa = PBXNativeTarget; name = Plain; productType = "com.apple.product-type.framework"; };
		};
		rootObject = P1 /* Project object */;
	}
	"""#

	func testReadsTargetsFromAProjectFile() throws {
		let model = try XCTUnwrap(XcodeProjectModel(Data(Self.pbxproj.utf8)))
		XCTAssertEqual(model.targets.map(\.name), ["App", "Widget", "Plain"])
		let app = model.targets[0]
		XCTAssertTrue(app.isApplication)
		XCTAssertEqual(app.products, ["HeadlessKit", "HeadlessKitUI"])
		// Debug sets none and takes the project's; Release sets its own.
		XCTAssertEqual(app.iOSDeploymentTargets, ["Debug": "17.0", "Release": "15.0"])
		XCTAssertEqual(app.shellScripts, ["swiftlint --fix\n"])
		XCTAssertFalse(model.targets[1].isApplication)
		XCTAssertNil(XcodeProjectModel(Data("{ not a project".utf8)))
		let external = Self.pbxproj.replacingOccurrences(of: "TD = {isa = XCBuildConfiguration;", with: "TD = {isa = XCBuildConfiguration; baseConfigurationReference = File;")
		let overridden = try XCTUnwrap(XcodeProjectModel(Data(external.utf8)))
		XCTAssertNil(overridden.targets[0].iOSDeploymentTargets["Debug"])
	}

	func testLintExclusionsMustCoverBuildDirectory() {
		XCTAssertFalse(HeadlessDoctor.excludesBuild("# excluded: [.build]", tool: .swiftlint))
		XCTAssertFalse(HeadlessDoctor.excludesBuild("excluded: [.build/generated]", tool: .swiftlint))
		XCTAssertFalse(HeadlessDoctor.excludesBuild("--exclude .build/generated", tool: .swiftformat))
		XCTAssertTrue(HeadlessDoctor.excludesBuild("excluded: [Pods, '.build']", tool: .swiftlint))
		XCTAssertTrue(HeadlessDoctor.excludesBuild("--exclude .build,Pods", tool: .swiftformat))
	}

	func testChecksLinkingDeploymentTargetAndLint() throws {
		let model = try XCTUnwrap(XcodeProjectModel(Data(Self.pbxproj.utf8)))
		let found = HeadlessDoctor.check(model, name: "App.xcodeproj", lint: .init())
		XCTAssertTrue(found.contains(.ok("App.xcodeproj: App links HeadlessKit, HeadlessKitUI")), "\(found)")
		XCTAssertTrue(found.contains { $0.level == .fail && $0.text.contains("App deploys to iOS 15.0 (Release)") }, "\(found)")
		XCTAssertTrue(found.contains { $0.level == .warn && $0.text.contains("App runs SwiftLint") }, "\(found)")
		XCTAssertTrue(found.contains { $0.level == .warn && $0.text.contains("Widget is not an app") }, "\(found)")
		XCTAssertFalse(found.contains { $0.text.contains("Plain") }, "a target without the kit is not checked: \(found)")

		let excluded = HeadlessDoctor.check(model, name: "App.xcodeproj", lint: .init(swiftlint: "excluded:\n  - .build\n"))
		XCTAssertFalse(excluded.contains { $0.text.contains("runs SwiftLint") }, "\(excluded)")
	}

	func testIndirectPackageLinksAreAdvisory() {
		let model = XcodeProjectModel(targets: [.init(
			name: "App", productType: "com.apple.product-type.application", products: [],
			iOSDeploymentTargets: [:], macOSDeploymentTargets: [:], shellScripts: []
		)])
		let found = HeadlessDoctor.check(model, name: "App.xcodeproj", lint: .init())
		XCTAssertEqual(found.map(\.level), [.warn])
	}

	func testGroupsLowDeploymentTargetsByVersion() {
		XCTAssertEqual(
			HeadlessDoctor.below([16, 0], in: ["Debug": "15.0", "Release": "15.0", "Beta": "14.4", "Prod": "16.2"]),
			"14.4 (Beta), 15.0 (Debug, Release)"
		)
		XCTAssertEqual(HeadlessDoctor.below([16, 0], in: ["Debug": "16.0"]), "")
	}

	// MARK: - The command

	func testParsesTheCommand() throws {
		XCTAssertEqual(try HeadlessToolCommand.parse(["doctor"], upOptions: []), .doctor)
		XCTAssertEqual(try HeadlessToolCommand.parse(["doctor", "--help"], upOptions: []), .help)
		XCTAssertThrowsError(try HeadlessToolCommand.parse(["doctor", "extra"], upOptions: []))
		XCTAssertTrue(HeadlessToolCommand.usage(invocation: "headless", upOptions: []).contains("  doctor  "))
	}

	func testBuildIgnoreRespectsGitScopeInheritanceAndNegation() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("doctor-\(UUID().uuidString)")
		let app = root.appendingPathComponent("App")
		try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let processes = SystemProcesses()
		_ = try processes.run(executable: "/usr/bin/git", arguments: ["-C", root.path, "init", "-q"])
		let doctor = HeadlessDoctor(directory: app, processes: processes, project: .failure(HeadlessUsageError("no project")))
		let parent = root.appendingPathComponent(".gitignore")
		let local = app.appendingPathComponent(".gitignore")
		try "/.build/\n".write(to: parent, atomically: true, encoding: .utf8)
		XCTAssertEqual(doctor.gitignore().count, 1)
		try ".build/\n".write(to: parent, atomically: true, encoding: .utf8)
		try "other/\n".write(to: local, atomically: true, encoding: .utf8)
		XCTAssertTrue(doctor.gitignore().isEmpty)
		try ".build/\n!.build/\n".write(to: local, atomically: true, encoding: .utf8)
		XCTAssertEqual(doctor.gitignore().count, 1)
	}

	func testReportsEveryFindingAndFailsOnAProblem() throws {
		let directory = FileManager.default.temporaryDirectory.appendingPathComponent("doctor-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: directory) }
		try "import HeadlessKit\n#if DEBUG\nextension M: HeadlessApplication {}\n#endif\n".write(to: directory.appendingPathComponent("Good.swift"), atomically: true, encoding: .utf8)
		try "import HeadlessKitUI\nlet v = V().headless { m }\n".write(to: directory.appendingPathComponent("Bad.swift"), atomically: true, encoding: .utf8)
		try ".build/\n".write(to: directory.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)

		let processes = FakeProcesses { arguments in
			switch arguments {
			case ["xcodebuild", "-version"]: Data("Xcode 16.4\nBuild version 16F6\n".utf8)
			case ["xcodebuild", "-version", "-sdk", "iphonesimulator", "SDKVersion"]: Data("18.2".utf8)
			case ["simctl", "list", "runtimes", "-j"]:
				Data(#"{"runtimes": [{"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-18-2", "name": "iOS 18.2", "version": "18.2", "isAvailable": true, "supportedDeviceTypes": [{"identifier":"phone","productFamily":"iPhone"}]}]}"#.utf8)
			default: Data()
			}
		}
		let doctor = HeadlessDoctor(
			directory: directory, processes: processes,
			project: .failure(HeadlessUsageError("no headless.json in \(directory.path)"))
		)
		let output = OutputLines()
		XCTAssertThrowsError(try doctor.run(write: output.write)) { error in
			XCTAssertTrue(error is HeadlessTool.Reported, "\(error)")
		}
		let lines = output.lines
		XCTAssertTrue(lines.contains("ok    Xcode 16.4"), "\(lines)")
		XCTAssertTrue(lines.contains("ok    iOS Simulator runtimes: iOS 18.2"), "\(lines)")
		XCTAssertTrue(lines.contains { $0.hasPrefix("FAIL  no headless.json") }, "\(lines)")
		XCTAssertTrue(lines.contains { $0.hasPrefix("warn  no .xcodeproj") }, "\(lines)")
		XCTAssertTrue(lines.contains("warn  kit API used outside #if DEBUG, which may fail a Release build: Bad.swift:2"), "\(lines)")
		XCTAssertFalse(lines.contains { $0.contains(".gitignore") }, "\(lines)")
		XCTAssertEqual(lines.last, "1 problem to fix before a run, 2 to look at.")
	}

	func testFailsWithoutXcodeOrARuntime() {
		let doctor = HeadlessDoctor(
			directory: FileManager.default.temporaryDirectory, processes: FakeProcesses { arguments in
				if arguments.first == "xcodebuild" { throw HeadlessUsageError("xcrun: error: unable to find utility") }
				return Data(#"{"runtimes": []}"#.utf8)
			},
			project: .failure(HeadlessUsageError("no headless.json"))
		)
		XCTAssertEqual(doctor.xcode().level, .fail)
		XCTAssertEqual(doctor.runtimes().map(\.level), [.fail])
	}
}
#endif
