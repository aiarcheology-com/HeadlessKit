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
	private static let modules = ["HeadlessKit", "HeadlessKitTransport", "HeadlessScenario", "HeadlessKitUI"]

	func testEverySourceFileIsWhollyGated() throws {
		let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: Self.sources, includingPropertiesForKeys: nil))
		let files = enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
		// Fail closed: finding nothing in a module means the path is wrong, not that it is gated.
		for module in Self.modules {
			XCTAssertTrue(files.contains { $0.deletingLastPathComponent().lastPathComponent == module }, "found no sources for \(module) under \(Self.sources.path)")
		}
		XCTAssertEqual(Set(files.map { $0.deletingLastPathComponent().lastPathComponent }), Set(Self.modules), "a module directory the scan does not know")

		for file in files {
			let code = try String(contentsOf: file, encoding: .utf8)
				.components(separatedBy: .newlines)
				.map { $0.trimmingCharacters(in: .whitespaces) }
				.filter { !$0.isEmpty && !$0.hasPrefix("//") }
			XCTAssertTrue(Self.isWhollyGated(code), "\(file.lastPathComponent) must open with \(Self.gate) before any import and close it on its last line, with no #else, #elseif or early #endif of it")
		}
	}

	func testTheScanRejectsCodeThatEscapesTheGate() {
		XCTAssertTrue(Self.isWhollyGated([Self.gate, "import Foundation", "#if canImport(Network)", "struct A {}", "#else", "struct B {}", "#endif", "#endif"]))
		XCTAssertFalse(Self.isWhollyGated(["import Foundation", Self.gate, "#endif"]), "code before the gate")
		XCTAssertFalse(Self.isWhollyGated([Self.gate, "struct A {}", "#endif", "struct B {}"]), "code after the gate")
		XCTAssertFalse(Self.isWhollyGated([Self.gate, "struct A {}", "#else", "struct B {}", "#endif"]), "an #else of the gate")
		XCTAssertFalse(Self.isWhollyGated([Self.gate, "struct A {}", "#elseif os(macOS)", "struct B {}", "#endif"]), "an #elseif of the gate")
		XCTAssertFalse(Self.isWhollyGated([Self.gate, "#endif", "struct B {}", Self.gate, "#endif"]), "closed and reopened")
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
