//
//  SourceCompatibility100Tests.swift
//  HeadlessKitTests
//
//  Compile-only: sources spelled as a v1.0.0 adopter wrote them, importing only HeadlessKit and
//  HeadlessKitUI. `HeadlessStatus` has since moved to HeadlessKitTransport, so this file is what
//  shows that naming it through HeadlessKitUI still compiles. It builds unchanged against the
//  v1.0.0 tag; keep it that way, and add nothing a 1.0.0 adopter could not have written.
//

#if canImport(SwiftUI) && canImport(Network)
import Foundation
import HeadlessKit
import HeadlessKitUI
import SwiftUI
import XCTest

@MainActor
private func log(_ status: HeadlessStatus) -> String {
	switch status {
	case .starting: "starting"
	case .listening(let endpoint): "listening on \(endpoint.host):\(endpoint.port)"
	case .refused(let reason): "refused: \(reason)"
	case .failed(let reason): "failed: \(reason)"
	}
}

private struct AdopterView: View {
	let application: any HeadlessApplication
	let file: URL

	var body: some View {
		Text(verbatim: "content")
			.headless { application }
	}

	var everyArgument: some View {
		Text(verbatim: "content")
			.headless(when: HeadlessLaunch.isRequested, endpointFile: file, onStatus: { _ = log($0) }, application: { application })
	}

	@available(iOS 17.0, *)
	var separateApp: HeadlessServerView {
		HeadlessServerView(appMoves: HeadlessLaunch.current.appMoves, endpointFile: file, onStatus: { status in _ = log(status) }) {
			throw HeadlessRefusal("backend is production")
		}
	}

	@available(iOS 17.0, *)
	var defaults: HeadlessServerView {
		HeadlessServerView { application }
	}
}

final class SourceCompatibility100Tests: XCTestCase {

	@MainActor
	func testAStatusNamedThroughHeadlessKitUIIsTheOneTheViewReports() {
		let handler: @MainActor (HeadlessStatus) -> Void = { _ = log($0) }
		handler(.starting)
		XCTAssertEqual(log(HeadlessStatus.refused("not now")), "refused: not now")
		XCTAssertEqual(HeadlessStatus.failed("gone").description, "Headless: failed, gone")
		XCTAssertEqual(HeadlessStatus.starting, .starting)
	}
}
#endif
