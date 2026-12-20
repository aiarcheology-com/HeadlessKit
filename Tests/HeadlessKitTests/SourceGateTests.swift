//
//  SourceGateTests.swift
//  HeadlessKitTests
//

import Foundation
import XCTest

/// The Release-footprint guarantee holds only while every source file is gated. A new file without
/// the gate would compile into every adopter's Release build, and nothing else notices until a
/// footprint check runs.
final class SourceGateTests: XCTestCase {

	private static let gate = "#if DEBUG || HeadlessHost"

	private static let sources = URL(fileURLWithPath: #filePath)
		.deletingLastPathComponent()
		.appendingPathComponent("../../Sources")
		.standardizedFileURL

	/// Every module the kit ships. A module missing here, or with no file, fails the scan closed.
	private static let modules = ["HeadlessKit", "HeadlessKitTransport", "HeadlessScenario", "HeadlessKitUI", "HeadlessKitUIKit", "HeadlessKitProbes", "HeadlessSimulatorLauncher", "HeadlessCLI"]

	/// The one file allowed an `#else` of the gate: the `headless` executable's entry point. A release
	/// build without the trait still links the executable, so that branch must exit with an error.
	private static let releaseStub = "HeadlessCLI/main.swift"

	/// The one file allowed code outside the gate: the view-probe markers an app writes inline. Its
	/// Release shape is fixed: `@_alwaysEmitIntoClient` View methods whose Release body is `self`,
	/// so the module defines nothing and a call site compiles to nothing.
	private static let markers = "HeadlessKitProbes/ProbeMarkers.swift"

	func testEverySourceFileIsWhollyGated() throws {
		let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: Self.sources, includingPropertiesForKeys: nil))
		let files = enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
		// Fail closed: finding nothing in a module means the path is wrong, not that it is gated.
		for module in Self.modules {
			XCTAssertTrue(files.contains { $0.deletingLastPathComponent().lastPathComponent == module }, "found no sources for \(module) under \(Self.sources.path)")
		}
		XCTAssertEqual(Set(files.map { $0.deletingLastPathComponent().lastPathComponent }), Set(Self.modules), "a module directory the scan does not know")

		XCTAssertTrue(files.contains(where: Self.isReleaseStub), "found no \(Self.releaseStub) under \(Self.sources.path)")
		for file in files {
			let code = try Self.code(of: file)
			if file.standardizedFileURL.path.hasSuffix("/Sources/" + Self.markers) {
				XCTAssertTrue(Self.isMarkerFile(code), "\(Self.markers) may hold only @_alwaysEmitIntoClient View methods whose release branch is `self`")
			} else if Self.isReleaseStub(file) {
				XCTAssertTrue(Self.isGatedWithReleaseStub(code), "\(Self.releaseStub) must be one \(Self.gate) block whose only #else exits with exit(1)")
			} else {
				XCTAssertTrue(Self.isWhollyGated(code), "\(file.lastPathComponent) must open with \(Self.gate) before any import and close it on its last line, with no #else, #elseif or early #endif of it")
			}
		}
	}

	/// The exception is used, and only in its own form: the executable's entry point has an `#else` of
	/// the gate (so it is not wholly gated), and that branch exits with an error.
	func testOnlyTheExecutablesEntryPointHasAReleaseBranch() throws {
		let code = try Self.code(of: Self.sources.appendingPathComponent(Self.releaseStub))
		XCTAssertFalse(Self.isWhollyGated(code), "\(Self.releaseStub) no longer has its release branch")
		XCTAssertTrue(Self.isGatedWithReleaseStub(code))

		XCTAssertTrue(Self.isGatedWithReleaseStub([Self.gate, "#if os(macOS)", "run()", "#else", "skip()", "#endif", "#else", "import Foundation", "exit(1)", "#endif"]))
		XCTAssertFalse(Self.isGatedWithReleaseStub([Self.gate, "run()", "#else", "print(\"nothing\")", "#endif"]), "a release branch that does not exit(1)")
		XCTAssertFalse(Self.isGatedWithReleaseStub([Self.gate, "run()", "exit(1)", "#endif"]), "exit(1) only in the gated branch")
		XCTAssertFalse(Self.isGatedWithReleaseStub([Self.gate, "run()", "#else", "exit(1)", "#else", "run()", "#endif"]), "two #else of the gate")
		XCTAssertFalse(Self.isGatedWithReleaseStub([Self.gate, "run()", "#elseif os(Linux)", "run()", "#else", "exit(1)", "#endif"]), "an #elseif of the gate")
		XCTAssertFalse(Self.isGatedWithReleaseStub([Self.gate, "run()", "#else", "exit(1)", "#endif", "run()"]), "code after the gate")
		XCTAssertFalse(Self.isGatedWithReleaseStub(["import Foundation", Self.gate, "run()", "#else", "exit(1)", "#endif"]), "code before the gate")
	}

	func testTheMarkerFileKeepsItsReleaseShape() throws {
		let code = try Self.code(of: Self.sources.appendingPathComponent(Self.markers))
		XCTAssertTrue(Self.isMarkerFile(code))
		XCTAssertFalse(Self.isWhollyGated(code), "the markers are meant to compile in Release")

		let release = ["@_alwaysEmitIntoClient", "public func f() -> Self {", "self", "}"]
		let debug = ["public func f() -> some View {", "modifier(M())", "}"]
		let file = ["import SwiftUI", Self.gate, "import HeadlessKit", "extension View {"] + debug + ["}", "#else", "extension View {"] + release + ["}", "#endif"]
		XCTAssertTrue(Self.isMarkerFile(file))
		XCTAssertFalse(Self.isMarkerFile(file.filter { $0 != "@_alwaysEmitIntoClient" }), "a Release method emitted into the module")
		XCTAssertFalse(Self.isMarkerFile(file.enumerated().map { $0.offset > 7 && $0.element.hasSuffix("-> Self {") ? "public func f() -> some View {" : $0.element }), "an opaque type in Release")
		XCTAssertFalse(Self.isMarkerFile(file.map { $0 == "self" ? "work()" : $0 }), "a Release body that does something")
		XCTAssertFalse(Self.isMarkerFile(Array(file.dropLast()) + ["struct Leak {}", "#endif"]), "a type in Release")
		XCTAssertFalse(Self.isMarkerFile(Array(file.prefix(4)) + debug + ["public func g() -> some View {", "modifier(M())", "}"] + Array(file.dropFirst(7))), "a Debug method with no Release twin")
		XCTAssertFalse(Self.isMarkerFile(["import SwiftUI", "extension View {"] + release + ["}"]), "no gate")
	}

	func testTheScanRejectsCodeThatEscapesTheGate() {
		XCTAssertTrue(Self.isWhollyGated([Self.gate, "import Foundation", "#if canImport(Network)", "struct A {}", "#else", "struct B {}", "#endif", "#endif"]))
		XCTAssertFalse(Self.isWhollyGated(["import Foundation", Self.gate, "#endif"]), "code before the gate")
		XCTAssertFalse(Self.isWhollyGated([Self.gate, "struct A {}", "#endif", "struct B {}"]), "code after the gate")
		XCTAssertFalse(Self.isWhollyGated([Self.gate, "struct A {}", "#else", "struct B {}", "#endif"]), "an #else of the gate")
		XCTAssertFalse(Self.isWhollyGated([Self.gate, "struct A {}", "#elseif os(macOS)", "struct B {}", "#endif"]), "an #elseif of the gate")
		XCTAssertFalse(Self.isWhollyGated([Self.gate, "#endif", "struct B {}", Self.gate, "#endif"]), "closed and reopened")
	}

	/// The file's non-blank, non-comment lines, trimmed.
	private static func code(of file: URL) throws -> [String] {
		try String(contentsOf: file, encoding: .utf8)
			.components(separatedBy: .newlines)
			.map { $0.trimmingCharacters(in: .whitespaces) }
			.filter { !$0.isEmpty && !$0.hasPrefix("//") }
	}

	private static func isReleaseStub(_ file: URL) -> Bool {
		file.standardizedFileURL.path.hasSuffix("/Sources/" + releaseStub)
	}

	/// Whether `code` is one `gate` block with exactly one `#else` of it, whose branch contains
	/// `exit(1)`: no `#elseif` of the gate, no early `#endif`, nothing before or after the block.
	private static func isGatedWithReleaseStub(_ code: [String]) -> Bool {
		guard code.first == gate, code.last?.hasPrefix("#endif") == true else { return false }
		var depth = 0
		var releaseBranch: [String]?
		for (index, line) in code.enumerated() {
			if line.hasPrefix("#if") {
				depth += 1
			} else if line.hasPrefix("#endif") {
				depth -= 1
				if depth == 0, index != code.count - 1 { return false }
			} else if depth == 1, line.hasPrefix("#elseif") {
				return false
			} else if depth == 1, line.hasPrefix("#else") {
				guard releaseBranch == nil else { return false }
				releaseBranch = []
			} else if depth >= 1, releaseBranch != nil {
				releaseBranch?.append(line)
			}
		}
		return depth == 0 && releaseBranch?.contains("exit(1)") == true
	}

	/// Whether `code` has the markers' shape: `import SwiftUI`, then one `gate` block with one `#else`.
	/// The Release branch holds only `extension View` blocks of `@_alwaysEmitIntoClient public func`s
	/// that return `Self` with a body of `self`, and it declares the same methods, by name, as the
	/// Debug branch, so a call site compiles in both.
	private static func isMarkerFile(_ code: [String]) -> Bool {
		guard code.count >= 4, code[0] == "import SwiftUI", code[1] == gate, code.last == "#endif" else { return false }
		var depth = 0
		var elseIndex: Int?
		for index in 1..<code.count {
			let line = code[index]
			if line.hasPrefix("#if") {
				depth += 1
			} else if line.hasPrefix("#endif") {
				depth -= 1
				if depth == 0, index != code.count - 1 { return false }
			} else if depth == 1, line.hasPrefix("#elseif") {
				return false
			} else if depth == 1, line.hasPrefix("#else") {
				guard elseIndex == nil else { return false }
				elseIndex = index
			}
		}
		guard depth == 0, let elseIndex else { return false }
		let debug = Array(code[2..<elseIndex])
		let release = Array(code[(elseIndex + 1)..<(code.count - 1)])
		let declarations = ["struct ", "class ", "enum ", "actor ", "protocol ", "var ", "let ", "static ", "typealias ", "init(", "subscript", "#if", "import "]
		var index = 0
		var functions = 0
		while index < release.count {
			let line = release[index]
			if line == "extension View {" || line == "}" {
				index += 1
				continue
			}
			guard line == "@_alwaysEmitIntoClient", index + 1 < release.count, release[index + 1].hasPrefix("public func ") else { return false }
			// The signature runs to the line that opens the body.
			var end = index + 1
			while release[end].hasSuffix("{") == false {
				end += 1
				guard end < release.count, declarations.contains(where: { release[end].hasPrefix($0) }) == false else { return false }
			}
			guard release[end].hasSuffix("-> Self {"), end + 2 < release.count, Array(release[(end + 1)...(end + 2)]) == ["self", "}"] else { return false }
			functions += 1
			index = end + 3
		}
		return functions > 0 && methodNames(debug) == methodNames(release)
	}

	private static func methodNames(_ lines: [String]) -> [String] {
		lines.filter { $0.hasPrefix("public func ") }
			.map { String($0.dropFirst("public func ".count).prefix { $0 != "(" }) }
			.sorted()
	}

	/// Whether `code` (non-blank, non-comment lines) is one `gate` block: it opens on the first
	/// line, closes on the last, and no `#else`/`#elseif` of it, nor an early `#endif`, lets code out.
	private static func isWhollyGated(_ code: [String]) -> Bool {
		guard code.first == gate, code.last?.hasPrefix("#endif") == true else { return false }
		var depth = 0
		for (index, line) in code.enumerated() {
			if line.hasPrefix("#if") {
				depth += 1
			} else if line.hasPrefix("#endif") {
				depth -= 1
				if depth == 0, index != code.count - 1 { return false }
			} else if depth == 1, line.hasPrefix("#else") || line.hasPrefix("#elseif") {
				return false
			}
		}
		return depth == 0
	}
}
