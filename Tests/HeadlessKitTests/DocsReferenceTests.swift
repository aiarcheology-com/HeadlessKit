//
//  DocsReferenceTests.swift
//  HeadlessKitTests
//
//  Brittle on purpose, and in two known ways. It scrapes source text (the error codes in Wire.swift,
//  `ParameterSpec.Kind`'s cases in Screens.swift, `Arguments`' public methods in Arguments.swift),
//  so a reformatted declaration can make it find nothing; it fails closed then, by asserting each
//  list is non-empty. And it parses the strict decoders' error messages ("…; expected a, b",
//  "…exactly one of: a, b"), so rewording those messages breaks it. Either break is a test to fix,
//  not a reason to drop the check: the point is that a new code, kind, method, scenario key or
//  command cannot ship without its line in the docs.
//
//  The forms it looks for: a code, a scenario key or an expectation kind as `name`; a parameter
//  kind as `.name`; an `Arguments` method as `name(_:)`; a `headless` command as `name` in docs/CLI.md.
//
//  It also holds README.md and docs/*.md to the release's version, as scripts/check-version.sh does
//  for a tag: no pre-release version, and no version newer than CHANGELOG.md's first heading.
//

import Foundation
import XCTest
import HeadlessKit
import HeadlessScenario
@testable import HeadlessSimulatorLauncher

/// The hand-written references stay complete: every error code, parameter kind and `Arguments`
/// method in docs/API.md, every scenario key and expectation kind in docs/SCENARIOS.md, and every
/// `headless` command in docs/CLI.md. And no version in them that the release does not have.
final class DocsReferenceTests: XCTestCase {

	private static let root = URL(fileURLWithPath: #filePath)
		.deletingLastPathComponent()
		.appendingPathComponent("../..")
		.standardizedFileURL

	private static func text(_ path: String) throws -> String {
		try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
	}

	/// Group 1 of every match of `pattern` in `text`, in order.
	private static func captures(_ pattern: String, in text: String) throws -> [String] {
		let regex = try NSRegularExpression(pattern: pattern)
		return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
			Range(match.range(at: 1), in: text).map { String(text[$0]) }
		}
	}

	private func assertMentions(_ names: [String], in path: String, as form: (String) -> String, what: String, file: StaticString = #filePath, line: UInt = #line) throws {
		XCTAssertFalse(names.isEmpty, "found no \(what) to look for", file: file, line: line)
		let document = try Self.text(path)
		for name in names {
			XCTAssertTrue(document.contains(form(name)), "\(path) does not mention \(what) \(form(name))", file: file, line: line)
		}
	}

	// MARK: - docs/API.md

	func testAPIReferenceNamesEveryErrorCode() throws {
		let codes = try Self.captures(#"public static let (\w+) = Code\("#, in: Self.text("Sources/HeadlessKit/Wire.swift"))
		try assertMentions(codes, in: "docs/API.md", as: { "`\($0)`" }, what: "the error code")
	}

	func testAPIReferenceNamesEveryParameterKind() throws {
		let screens = try Self.text("Sources/HeadlessKit/Screens.swift")
		let body = try XCTUnwrap(try Self.captures(#"public enum Kind[^{]*\{([^}]*)\}"#, in: screens).first, "no ParameterSpec.Kind in Screens.swift")
		let kinds = try Self.captures(#"case (\w+)"#, in: body)
		try assertMentions(kinds, in: "docs/API.md", as: { "`.\($0)`" }, what: "the parameter kind")
	}

	func testAPIReferenceNamesEveryArgumentsMethod() throws {
		let source = try Self.text("Sources/HeadlessKit/Arguments.swift")
		let methods = try Self.captures(#"public func (\w+)\("#, in: source)
		try assertMentions(methods, in: "docs/API.md", as: { "`\($0)(_:)`" }, what: "the Arguments method")
		// The other public accessors: properties by name, subscripts by their labels.
		let properties = try Self.captures(#"public (?:let|var) (\w+)"#, in: source)
		try assertMentions(properties, in: "docs/API.md", as: { "`\($0)`" }, what: "the Arguments property")
		let subscripts = try Self.captures(#"public subscript\((\w+):"#, in: source)
		try assertMentions(subscripts, in: "docs/API.md", as: { "`subscript(\($0):)`" }, what: "the Arguments subscript")
	}

	// MARK: - docs/SCENARIOS.md

	/// The keys a strict decoder accepts, from its own message for an unknown key:
	/// `Unknown key(s) zzz; expected a, b, c`.
	private static func acceptedKeys<T: Decodable>(of type: T.Type) throws -> [String] {
		do {
			_ = try HeadlessCoding.makeDecoder().decode(T.self, from: Data(#"{"zzz": 1}"#.utf8))
		} catch DecodingError.dataCorrupted(let context) {
			let marker = "; expected "
			guard let range = context.debugDescription.range(of: marker) else {
				throw ParseFailure(description: "\(T.self)'s message has no '\(marker)': \(context.debugDescription)")
			}
			return context.debugDescription[range.upperBound...].components(separatedBy: ", ")
		}
		throw ParseFailure(description: "\(T.self) decoded an unknown key, or failed some other way")
	}

	private struct ParseFailure: Error, CustomStringConvertible {
		let description: String
	}

	func testScenarioReferenceNamesEveryKey() throws {
		let keys = try [
			Self.acceptedKeys(of: Scenario.self),
			Self.acceptedKeys(of: Installation.self),
			Self.acceptedKeys(of: Step.self),
			Self.acceptedKeys(of: Perform.self),
			Self.acceptedKeys(of: Wait.self)
		].flatMap { $0 }
		try assertMentions(keys, in: "docs/SCENARIOS.md", as: { "`\($0)`" }, what: "the scenario key")
	}

	func testScenarioReferenceNamesEveryExpectation() throws {
		let kinds: [String]
		do {
			_ = try HeadlessCoding.makeDecoder().decode(Expectation.self, from: Data("{}".utf8))
			return XCTFail("an empty expectation decoded")
		} catch DecodingError.dataCorrupted(let context) {
			let marker = "exactly one of: "
			let range = try XCTUnwrap(context.debugDescription.range(of: marker), "Expectation's message has no '\(marker)': \(context.debugDescription)")
			kinds = context.debugDescription[range.upperBound...].components(separatedBy: ", ")
		}
		try assertMentions(kinds, in: "docs/SCENARIOS.md", as: { "`\($0)`" }, what: "the expectation")
	}

	/// `HeadlessViews`' cases, which an adopter otherwise guesses: each as `.name` in docs/API.md,
	/// beside the property that reports the launch's.
	func testAPIReferenceNamesEveryHeadlessViewsCase() throws {
		let launch = try Self.text("Sources/HeadlessKit/HeadlessLaunch.swift")
		let body = try XCTUnwrap(try Self.captures(#"public enum HeadlessViews[^{]*\{([\s\S]*?)\n\}"#, in: launch).first, "no HeadlessViews in HeadlessLaunch.swift")
		let cases = try Self.captures(#"case (\w+)"#, in: body)
		XCTAssertEqual(cases.compactMap(HeadlessViews.init(rawValue:)).count, cases.count, "\(cases)")
		try assertMentions(cases, in: "docs/API.md", as: { "`.\($0)`" }, what: "the views mode")
		try assertMentions(cases, in: "docs/API.md", as: { "case \($0)" }, what: "the printed case")
		try assertMentions(["HeadlessLaunch.current.views"], in: "docs/API.md", as: { "`\($0)`" }, what: "the property")
	}

	// MARK: - docs/CLI.md

	#if os(macOS)
	/// Every key `headless.json` accepts has its row in the CLI reference table.
	func testCLIReferenceNamesEveryProjectFileKey() throws {
		try assertMentions(HeadlessProjectFile.keys.sorted(), in: "docs/CLI.md", as: { "| `\($0)` |" }, what: "the headless.json key")
	}

	/// Every option `help` lists is named in the CLI reference.
	func testCLIReferenceNamesEveryOption() throws {
		let usage = HeadlessToolCommand.usage(invocation: "headless", upOptions: [])
		let options = Set(try Self.captures(#"(?m)^\s+(--[a-z][a-z-]*)"#, in: usage)).sorted()
		XCTAssertTrue(options.contains("--step-timeout") && options.contains("--launch"), "\(options)")
		// Not always at the start of a code span: `exec --no-actions <command>`.
		try assertMentions(options, in: "docs/CLI.md", as: { "\($0)" }, what: "the option")
	}

	/// The command names in `help`'s COMMANDS section: each line indented two spaces, its first word.
	func testCLIReferenceNamesEveryCommand() throws {
		let usage = HeadlessToolCommand.usage(invocation: "headless", upOptions: [])
		let lines = usage.components(separatedBy: "\n")
		let start = try XCTUnwrap(lines.firstIndex(of: "COMMANDS:"), "no COMMANDS: in the usage text")
		let section = lines[(start + 1)...].prefix { $0.isEmpty == false }
		let commands = section.compactMap { line -> String? in
			guard line.hasPrefix("  "), line.hasPrefix("   ") == false else { return nil }
			return line.split(separator: " ").first.map(String.init)
		}
		try assertMentions(commands, in: "docs/CLI.md", as: { "`\($0)`" }, what: "the command")
	}
	#endif

	// MARK: - Versions

	/// README.md and every docs/*.md: what an adopter copies a version from.
	private static func adopterDocuments() throws -> [String] {
		let docs = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("docs").path)
			.filter { $0.hasSuffix(".md") }
			.sorted()
			.map { "docs/\($0)" }
		return ["README.md"] + docs
	}

	/// Every `X.Y.Z` in `text` that is not part of a longer dotted number (`127.0.0.1` is none), with
	/// its line and whether a pre-release suffix follows it: `-` and an identifier, whichever it is
	/// (`-rc.1`, `-beta`, `-preview.5`).
	private static func versions(in text: String) throws -> [(line: Int, numbers: [Int], isPreRelease: Bool)] {
		let regex = try NSRegularExpression(pattern: #"(?<![0-9.])(\d+)\.(\d+)\.(\d+)(?!\d|\.\d)(-[0-9A-Za-z][0-9A-Za-z.-]*)?"#)
		var found: [(line: Int, numbers: [Int], isPreRelease: Bool)] = []
		for (index, line) in text.components(separatedBy: "\n").enumerated() {
			for match in regex.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
				let numbers = (1...3).compactMap { Range(match.range(at: $0), in: line).flatMap { Int(line[$0]) } }
				found.append((index + 1, numbers, match.range(at: 4).location != NSNotFound))
			}
		}
		return found
	}

	/// Any identifier after `X.Y.Z-` makes a pre-release, not only `rc`, `beta` and `alpha`.
	func testAnyIdentifierAfterAVersionIsAPreRelease() throws {
		let text = "1.0.1-preview.5, 1.0.1-rc.1, 2.0.0-beta and 1.2.3-x-y. Not: 1.0.1, 1.0.1., 1.0.1- and 127.0.0.1-rc."
		let found = try Self.versions(in: text)
		XCTAssertEqual(found.map(\.numbers), [[1, 0, 1], [1, 0, 1], [2, 0, 0], [1, 2, 3], [1, 0, 1], [1, 0, 1], [1, 0, 1]])
		XCTAssertEqual(found.map(\.isPreRelease), [true, true, true, true, false, false, false])
	}

	/// The docs pin no pre-release and name no version the changelog has not reached:
	/// what scripts/check-version.sh checks against a tag before a release.
	func testDocsNameNoPreReleaseAndNoVersionNewerThanTheChangelog() throws {
		let heading = try XCTUnwrap(
			try Self.captures(#"(?m)^## (\d+\.\d+\.\d+[^ \n]*)"#, in: Self.text("CHANGELOG.md")).first,
			"CHANGELOG.md has no versioned heading"
		)
		let newest = try XCTUnwrap(try Self.versions(in: heading).first, "the changelog's first heading, \(heading), is not a version")
		XCTAssertFalse(newest.isPreRelease, "CHANGELOG.md's first versioned heading is a pre-release: \(heading)")
		let documents = try Self.adopterDocuments()
		XCTAssertTrue(documents.contains("docs/API.md"), "found no docs to check")
		var checked = 0
		for path in documents {
			for version in try Self.versions(in: Self.text(path)) {
				checked += 1
				let name = version.numbers.map(String.init).joined(separator: ".")
				XCTAssertFalse(version.isPreRelease, "\(path):\(version.line): \(name) is a pre-release version")
				XCTAssertFalse(
					newest.numbers.lexicographicallyPrecedes(version.numbers),
					"\(path):\(version.line): \(name) is newer than the changelog's \(heading)"
				)
			}
		}
		// The README names the version to depend on: finding none means the scan broke.
		XCTAssertGreaterThan(checked, 0, "found no version in the docs")
	}
}
