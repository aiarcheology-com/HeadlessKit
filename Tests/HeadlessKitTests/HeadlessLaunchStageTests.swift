//
//  HeadlessLaunchStageTests.swift
//  HeadlessKitTests
//

#if os(macOS)
import Foundation
import XCTest
import HeadlessKit
@testable import HeadlessSimulatorLauncher

/// `headless.json` projects staging fixture files through a scenario's `launch` block.
final class HeadlessLaunchStageTests: XCTestCase {

	private var root: URL!
	/// Holds `headless.json` and `Fixtures/`.
	private var project: URL!
	/// Stands in for the app's data container.
	private var container: URL!
	private let manager = FileManager.default

	override func setUpWithError() throws {
		root = manager.temporaryDirectory.appendingPathComponent("HeadlessLaunchStageTests-\(UUID().uuidString)", isDirectory: true)
		project = root.appendingPathComponent("dir", isDirectory: true)
		container = root.appendingPathComponent("container", isDirectory: true)
		try manager.createDirectory(at: project.appendingPathComponent("Fixtures"), withIntermediateDirectories: true)
		try manager.createDirectory(at: container, withIntermediateDirectories: true)
		try Data(#"{ "app": "App.app" }"#.utf8).write(to: project.appendingPathComponent(HeadlessProjectFile.fileName))
		try write("corrupt", to: project.appendingPathComponent("Fixtures/corrupt.json"))
		try write("outside", to: root.appendingPathComponent("outside.json"))
	}

	override func tearDownWithError() throws {
		try? manager.removeItem(at: root) // Best-effort cleanup of a temp directory.
	}

	private func write(_ text: String, to url: URL) throws {
		try Data(text.utf8).write(to: url)
	}

	private func contents(_ relativePath: String) throws -> String {
		String(decoding: try Data(contentsOf: container.appendingPathComponent(relativePath)), as: UTF8.self)
	}

	private func prepare(_ options: JSONValue) throws -> HeadlessLaunchPreparation {
		try HeadlessProjectFile.load(from: project).prepareLaunch(options)
	}

	private func assertRefused(_ options: JSONValue, containing text: String, file: StaticString = #filePath, line: UInt = #line) {
		XCTAssertThrowsError(try prepare(options), file: file, line: line) { error in
			XCTAssertTrue("\(error)".contains(text), "\(error)", file: file, line: line)
		}
	}

	private func assertStageRefused(_ options: JSONValue, containing text: String, file: StaticString = #filePath, line: UInt = #line) throws {
		let stage = try XCTUnwrap(try prepare(options).stage, file: file, line: line)
		XCTAssertThrowsError(try stage(container), file: file, line: line) { error in
			XCTAssertTrue("\(error)".contains(text), "\(error)", file: file, line: line)
		}
	}

	// MARK: Copying

	func testCopiesIntoANestedDestinationAndAgainOnEveryLaunch() throws {
		let stage = try XCTUnwrap(try prepare(["stage": ["Documents/Nested/sync-ups.json": "Fixtures/corrupt.json"]]).stage)
		try stage(container)
		XCTAssertEqual(try contents("Documents/Nested/sync-ups.json"), "corrupt")

		// The app rewrote it; a relaunch runs the same closure and restores the fixture.
		try write("written by the app", to: container.appendingPathComponent("Documents/Nested/sync-ups.json"))
		try stage(container)
		XCTAssertEqual(try contents("Documents/Nested/sync-ups.json"), "corrupt")
	}

	func testReplacesAnExistingFile() throws {
		try manager.createDirectory(at: container.appendingPathComponent("Documents"), withIntermediateDirectories: true)
		try write("old", to: container.appendingPathComponent("Documents/sync-ups.json"))
		try XCTUnwrap(try prepare(["stage": ["Documents/sync-ups.json": "Fixtures/corrupt.json"]]).stage)(container)
		XCTAssertEqual(try contents("Documents/sync-ups.json"), "corrupt")
	}

	func testEntriesAreSortedByDestination() throws {
		let files = try HeadlessProjectFile.stagedEntries(["b/x": "Fixtures/corrupt.json", "a/y": "Fixtures/corrupt.json", "Documents/z": "Fixtures/corrupt.json"], directory: project)
		XCTAssertEqual(files.map(\.destination), ["Documents/z", "a/y", "b/x"])
	}

	func testArgumentsStillWorkAlongsideStageAndAnEmptyStageStagesNothing() throws {
		let preparation = try prepare(["arguments": ["-a", "1"], "stage": ["Documents/a.json": "Fixtures/corrupt.json"]])
		XCTAssertEqual(preparation.arguments, ["-a", "1"])
		XCTAssertNotNil(preparation.stage)
		XCTAssertEqual(try prepare(["arguments": ["-b"]]).arguments, ["-b"])
		XCTAssertNil(try prepare(["stage": [:]]).stage, "nothing to stage: the container is never looked up")
	}

	// MARK: Directories

	private func makeFixtureDirectory() throws {
		try manager.createDirectory(at: project.appendingPathComponent("Seed/Nested"), withIntermediateDirectories: true)
		try write("one", to: project.appendingPathComponent("Seed/one.json"))
		try write("two", to: project.appendingPathComponent("Seed/Nested/two.json"))
		try write("hidden", to: project.appendingPathComponent("Seed/.hidden"))
	}

	func testCopiesADirectoryWithEverythingInIt() throws {
		try makeFixtureDirectory()
		let entries = try HeadlessProjectFile.stagedEntries(["Documents/seed": "Seed", "Documents/a.json": "Fixtures/corrupt.json"], directory: project)
		XCTAssertEqual(entries.map(\.isDirectory), [false, true])
		try XCTUnwrap(try prepare(["stage": ["Documents/seed": "Seed"]]).stage)(container)
		XCTAssertEqual(try contents("Documents/seed/one.json"), "one")
		XCTAssertEqual(try contents("Documents/seed/Nested/two.json"), "two")
		XCTAssertEqual(try contents("Documents/seed/.hidden"), "hidden")
	}

	/// Replaced whole on every launch: what the app added or changed inside is gone, not merged.
	func testADirectoryReplacesTheDestinationWholeOnEveryLaunch() throws {
		try makeFixtureDirectory()
		let stage = try XCTUnwrap(try prepare(["stage": ["Documents/seed": "Seed"]]).stage)
		try stage(container)
		try write("written by the app", to: container.appendingPathComponent("Documents/seed/extra.json"))
		try write("changed", to: container.appendingPathComponent("Documents/seed/one.json"))
		try stage(container)
		XCTAssertFalse(manager.fileExists(atPath: container.appendingPathComponent("Documents/seed/extra.json").path), "nothing is merged")
		XCTAssertEqual(try contents("Documents/seed/one.json"), "one")
	}

	func testADirectoryReplacesAnExistingFileAndALink() throws {
		try makeFixtureDirectory()
		try write("a file", to: container.appendingPathComponent("seed"))
		try XCTUnwrap(try prepare(["stage": ["seed": "Seed"]]).stage)(container)
		XCTAssertEqual(try contents("seed/one.json"), "one")

		// A link there is removed, never followed: what it pointed to is untouched.
		let outside = root.appendingPathComponent("elsewhere", isDirectory: true)
		try manager.createDirectory(at: outside, withIntermediateDirectories: true)
		try write("kept", to: outside.appendingPathComponent("kept.json"))
		try manager.createSymbolicLink(at: container.appendingPathComponent("linked"), withDestinationURL: outside)
		try XCTUnwrap(try prepare(["stage": ["linked": "Seed"]]).stage)(container)
		XCTAssertEqual(try manager.attributesOfItem(atPath: container.appendingPathComponent("linked").path)[.type] as? FileAttributeType, .typeDirectory)
		XCTAssertEqual(try contents("linked/one.json"), "one")
		XCTAssertEqual(String(decoding: try Data(contentsOf: outside.appendingPathComponent("kept.json")), as: UTF8.self), "kept")
	}

	func testAnEmptyDirectoryCreatesAnEmptyDestination() throws {
		try manager.createDirectory(at: project.appendingPathComponent("Empty"), withIntermediateDirectories: true)
		try manager.createDirectory(at: container.appendingPathComponent("Documents/seed"), withIntermediateDirectories: true)
		try write("old", to: container.appendingPathComponent("Documents/seed/old.json"))
		try XCTUnwrap(try prepare(["stage": ["Documents/seed": "Empty"]]).stage)(container)
		XCTAssertEqual(try manager.contentsOfDirectory(atPath: container.appendingPathComponent("Documents/seed").path), [])
	}

	/// `copyItem` would copy a link as a link: any link inside is refused, wherever it points.
	func testRefusesADirectoryWithASymlinkAnywhereInsideWhenPreparedAndAgainWhenCopied() throws {
		try makeFixtureDirectory()
		let stage = try XCTUnwrap(try prepare(["stage": ["Documents/seed": "Seed"]]).stage)
		// Added after the launch block was read: caught when it is copied.
		try manager.createSymbolicLink(at: project.appendingPathComponent("Seed/Nested/inside-link.json"), withDestinationURL: project.appendingPathComponent("Seed/one.json"))
		XCTAssertThrowsError(try stage(container)) { error in
			XCTAssertTrue("\(error)".contains("contains a symlink"), "\(error)")
			XCTAssertTrue("\(error)".contains("inside-link.json"), "\(error)")
		}
		XCTAssertFalse(manager.fileExists(atPath: container.appendingPathComponent("Documents/seed").path), "nothing was copied")
		assertRefused(["stage": ["Documents/seed": "Seed"]], containing: "contains a symlink")
		try manager.removeItem(at: project.appendingPathComponent("Seed/Nested/inside-link.json"))
		try manager.createSymbolicLink(at: project.appendingPathComponent("Seed/out"), withDestinationURL: root)
		assertRefused(["stage": ["Documents/seed": "Seed"]], containing: "contains a symlink")
	}

	// MARK: The source, checked again before the copy

	/// A source directory that became a link out of the project after the block was read.
	func testRefusesADirectorySourceReplacedByASymlinkOutsideAfterItWasPrepared() throws {
		try makeFixtureDirectory()
		let outside = root.appendingPathComponent("elsewhere", isDirectory: true)
		try manager.createDirectory(at: outside, withIntermediateDirectories: true)
		try write("secret", to: outside.appendingPathComponent("secret.json"))
		let stage = try XCTUnwrap(try prepare(["stage": ["Documents/seed": "Seed"]]).stage)
		try write("kept", to: container.appendingPathComponent("existing.json"))
		try manager.removeItem(at: project.appendingPathComponent("Seed"))
		try manager.createSymbolicLink(at: project.appendingPathComponent("Seed"), withDestinationURL: outside)
		XCTAssertThrowsError(try stage(container)) { error in
			XCTAssertTrue("\(error)".contains("has become a symlink"), "\(error)")
		}
		XCTAssertEqual(try manager.contentsOfDirectory(atPath: container.path), ["existing.json"], "nothing was copied")
	}

	/// The same for a file; what was at the destination is left as it was.
	func testRefusesAFileSourceReplacedByASymlinkAfterItWasPrepared() throws {
		let stage = try XCTUnwrap(try prepare(["stage": ["a.json": "Fixtures/corrupt.json"]]).stage)
		try write("before", to: container.appendingPathComponent("a.json"))
		let source = project.appendingPathComponent("Fixtures/corrupt.json")
		try manager.removeItem(at: source)
		try manager.createSymbolicLink(at: source, withDestinationURL: root.appendingPathComponent("outside.json"))
		XCTAssertThrowsError(try stage(container)) { error in
			XCTAssertTrue("\(error)".contains("has become a symlink"), "\(error)")
		}
		XCTAssertEqual(try contents("a.json"), "before", "nothing was copied, and nothing removed")
	}

	/// The source's own path is unchanged, but a directory above it now leads out of the project.
	func testRefusesASourceWhoseAncestorWasReplacedByASymlinkOutsideAfterItWasPrepared() throws {
		let outside = root.appendingPathComponent("elsewhere", isDirectory: true)
		try manager.createDirectory(at: outside, withIntermediateDirectories: true)
		try write("secret", to: outside.appendingPathComponent("corrupt.json"))
		try manager.createDirectory(at: outside.appendingPathComponent("Seed"), withIntermediateDirectories: true)
		try manager.createDirectory(at: project.appendingPathComponent("Fixtures/Seed"), withIntermediateDirectories: true)
		let file = try XCTUnwrap(try prepare(["stage": ["a.json": "Fixtures/corrupt.json"]]).stage)
		let directory = try XCTUnwrap(try prepare(["stage": ["seed": "Fixtures/Seed"]]).stage)
		try manager.removeItem(at: project.appendingPathComponent("Fixtures"))
		try manager.createSymbolicLink(at: project.appendingPathComponent("Fixtures"), withDestinationURL: outside)
		for stage in [file, directory] {
			XCTAssertThrowsError(try stage(container)) { error in
				XCTAssertTrue("\(error)".contains("now resolves to"), "\(error)")
				XCTAssertTrue("\(error)".contains("elsewhere"), "\(error)")
			}
		}
		XCTAssertEqual(try manager.contentsOfDirectory(atPath: container.path), [], "nothing was copied")
	}

	/// A file where a directory was prepared, a directory where a file was, and a source that is gone.
	func testRefusesASourceThatChangedKindOrWentAwayAfterItWasPrepared() throws {
		try makeFixtureDirectory()
		let directory = try XCTUnwrap(try prepare(["stage": ["seed": "Seed"]]).stage)
		let file = try XCTUnwrap(try prepare(["stage": ["a.json": "Fixtures/corrupt.json"]]).stage)
		try manager.removeItem(at: project.appendingPathComponent("Seed"))
		try write("now a file", to: project.appendingPathComponent("Seed"))
		XCTAssertThrowsError(try directory(container)) { error in
			XCTAssertTrue("\(error)".contains("is no longer a directory"), "\(error)")
		}
		try manager.removeItem(at: project.appendingPathComponent("Fixtures/corrupt.json"))
		XCTAssertThrowsError(try file(container)) { error in
			XCTAssertTrue("\(error)".contains("no longer exists"), "\(error)")
		}
		try manager.createDirectory(at: project.appendingPathComponent("Fixtures/corrupt.json"), withIntermediateDirectories: true)
		XCTAssertThrowsError(try file(container)) { error in
			XCTAssertTrue("\(error)".contains("is no longer a file"), "\(error)")
		}
		XCTAssertEqual(try manager.contentsOfDirectory(atPath: container.path), [], "nothing was copied")
	}

	func testRefusesADirectoryOutsideTheDirectory() throws {
		let outside = root.appendingPathComponent("elsewhere", isDirectory: true)
		try manager.createDirectory(at: outside, withIntermediateDirectories: true)
		assertRefused(["stage": ["Documents/seed": "../elsewhere"]], containing: "outside the headless.json directory")
		try manager.createSymbolicLink(at: project.appendingPathComponent("LinkedOut"), withDestinationURL: outside)
		assertRefused(["stage": ["Documents/seed": "LinkedOut"]], containing: "outside the headless.json directory")
	}

	/// The container side is checked for a directory as for a file.
	func testRefusesADirectoryWhoseDestinationAncestorLinksOutside() throws {
		try makeFixtureDirectory()
		let outside = root.appendingPathComponent("elsewhere", isDirectory: true)
		try manager.createDirectory(at: outside, withIntermediateDirectories: true)
		try manager.createSymbolicLink(at: container.appendingPathComponent("Documents"), withDestinationURL: outside)
		try assertStageRefused(["stage": ["Documents/seed": "Seed"]], containing: "outside the app's data container")
		XCTAssertEqual(try manager.contentsOfDirectory(atPath: outside.path), [], "nothing was written outside")
		assertRefused(["stage": ["Documents/../seed": "Seed"]], containing: "\"..\" components")
		assertRefused(["stage": ["/seed": "Seed"]], containing: "not absolute")
	}

	// MARK: Environment

	func testEnvironmentIsAcceptedAlongsideArgumentsAndStage() throws {
		let preparation = try prepare(["arguments": ["-a"], "environment": ["API_URL": "http://localhost", "EMPTY": ""], "stage": ["a.json": "Fixtures/corrupt.json"]])
		XCTAssertEqual(preparation.environment, ["API_URL": "http://localhost", "EMPTY": ""])
		XCTAssertEqual(preparation.arguments, ["-a"])
		XCTAssertNotNil(preparation.stage)
		XCTAssertEqual(try prepare([:]).environment, [:])
		assertRefused(["bogus": 1], containing: "use arguments, environment, privacy, stage, resources or requires")
	}

	// MARK: Refusals before any device work

	func testAnUnknownKeyIsStillRefused() {
		assertRefused(["flags": [:]], containing: "unknown launch option(s): flags")
		assertRefused(["-a"], containing: "must be an object")
	}

	func testRefusesASourceOutsideTheDirectory() throws {
		assertRefused(["stage": ["Documents/a.json": "../outside.json"]], containing: "outside the headless.json directory")
		assertRefused(["stage": ["Documents/a.json": .string(root.appendingPathComponent("outside.json").path)]], containing: "must be relative")
		try manager.createSymbolicLink(at: project.appendingPathComponent("Fixtures/link.json"), withDestinationURL: root.appendingPathComponent("outside.json"))
		assertRefused(["stage": ["Documents/a.json": "Fixtures/link.json"]], containing: "outside the headless.json directory")
	}

	func testASiblingSharingTheDirectorysNameAsAPrefixIsOutside() throws {
		let sibling = root.appendingPathComponent("dir-foo", isDirectory: true)
		try manager.createDirectory(at: sibling, withIntermediateDirectories: true)
		try write("sibling", to: sibling.appendingPathComponent("x.json"))
		assertRefused(["stage": ["Documents/a.json": "../dir-foo/x.json"]], containing: "outside the headless.json directory")
	}

	func testASymlinkResolvingInsideTheDirectoryIsAccepted() throws {
		try manager.createSymbolicLink(at: project.appendingPathComponent("Fixtures/alias.json"), withDestinationURL: project.appendingPathComponent("Fixtures/corrupt.json"))
		try XCTUnwrap(try prepare(["stage": ["Documents/a.json": "Fixtures/alias.json"]]).stage)(container)
		XCTAssertEqual(try contents("Documents/a.json"), "corrupt")
	}

	func testRefusesAMissingSourceAndANonStringValue() {
		assertRefused(["stage": ["Documents/a.json": "Fixtures/missing.json"]], containing: "does not exist")
		assertRefused(["stage": ["Documents/a.json": 3]], containing: "the source must be a string")
		assertRefused(["stage": ["Documents/a.json": ""]], containing: "the source is empty")
		assertRefused(["stage": ["Fixtures/corrupt.json"]], containing: "must be an object")
	}

	func testRefusesADestinationWithDotsAnAbsoluteOneAndAnEmptyOne() {
		assertRefused(["stage": ["Documents/../../escape.json": "Fixtures/corrupt.json"]], containing: "\"..\" components")
		assertRefused(["stage": ["./a.json": "Fixtures/corrupt.json"]], containing: "\"..\" components")
		assertRefused(["stage": ["/tmp/a.json": "Fixtures/corrupt.json"]], containing: "not absolute")
		assertRefused(["stage": ["": "Fixtures/corrupt.json"]], containing: "is empty")
		assertRefused(["stage": ["/": "Fixtures/corrupt.json"]], containing: "not absolute")
	}

	// MARK: Refusals in the container

	func testRefusesADestinationWhoseAncestorInTheContainerLinksOutside() throws {
		let outside = root.appendingPathComponent("elsewhere", isDirectory: true)
		try manager.createDirectory(at: outside, withIntermediateDirectories: true)
		try manager.createSymbolicLink(at: container.appendingPathComponent("Documents"), withDestinationURL: outside)
		try assertStageRefused(["stage": ["Documents/Deeper/a.json": "Fixtures/corrupt.json"]], containing: "outside the app's data container")
		XCTAssertFalse(manager.fileExists(atPath: outside.appendingPathComponent("Deeper").path), "nothing was written outside")
	}

	/// The destination itself is never followed: a symlink there, even one leading outside, is
	/// replaced by a plain file in the container.
	func testReplacesAnExistingDestinationThatLinksOutsideWithAFile() throws {
		try manager.createSymbolicLink(at: container.appendingPathComponent("a.json"), withDestinationURL: root.appendingPathComponent("outside.json"))
		try XCTUnwrap(try prepare(["stage": ["a.json": "Fixtures/corrupt.json"]]).stage)(container)
		let attributes = try manager.attributesOfItem(atPath: container.appendingPathComponent("a.json").path)
		XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeRegular, "the link was replaced, not followed")
		XCTAssertEqual(try contents("a.json"), "corrupt")
		XCTAssertEqual(String(decoding: try Data(contentsOf: root.appendingPathComponent("outside.json")), as: UTF8.self), "outside")
	}

	/// The destination resolves back inside, but the directory it is written through does not: the
	/// copy would replace `outside/file`, so it is refused.
	func testRefusesADestinationWhoseParentLinksOutsideEvenWhenItResolvesBackInside() throws {
		let outside = root.appendingPathComponent("outside", isDirectory: true)
		try manager.createDirectory(at: outside, withIntermediateDirectories: true)
		let safe = container.appendingPathComponent("safe")
		try write("safe", to: safe)
		try manager.createSymbolicLink(at: container.appendingPathComponent("Documents"), withDestinationURL: outside)
		try manager.createSymbolicLink(at: outside.appendingPathComponent("file"), withDestinationURL: safe)
		try assertStageRefused(["stage": ["Documents/file": "Fixtures/corrupt.json"]], containing: "outside the app's data container")
		XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: outside.appendingPathComponent("file").path), safe.path, "outside/file is untouched")
		XCTAssertEqual(try contents("safe"), "safe")
	}

	func testASiblingSharingTheContainersNameAsAPrefixIsOutside() throws {
		let sibling = root.appendingPathComponent("container-foo", isDirectory: true)
		try manager.createDirectory(at: sibling, withIntermediateDirectories: true)
		try manager.createSymbolicLink(at: container.appendingPathComponent("Documents"), withDestinationURL: sibling)
		try assertStageRefused(["stage": ["Documents/a.json": "Fixtures/corrupt.json"]], containing: "outside the app's data container")
	}

	func testRefusesToReplaceADirectory() throws {
		try manager.createDirectory(at: container.appendingPathComponent("Documents/a.json"), withIntermediateDirectories: true)
		try assertStageRefused(["stage": ["Documents/a.json": "Fixtures/corrupt.json"]], containing: "is a directory")
	}
}
#endif
