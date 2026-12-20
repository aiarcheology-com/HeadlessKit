//
//  HeadlessOpenURL.swift
//  HeadlessScenario
//

// Compiled only into Debug builds and host tools; see "Release footprint" in README.md.
#if DEBUG || HeadlessHost

import Foundation

/// A deep link a scenario's `openURL` step, or `headless open`, hands to a running app: reading it,
/// and writing it where it may be logged.
package enum HeadlessOpenURL {

	/// `text` as the URL to open: one with a scheme, read as written. Nil for anything else, a
	/// string that would need its characters encoded first included, so what is opened is what
	/// was written.
	package static func url(_ text: String) -> URL? {
		// Before iOS 17, URL(string:) never encodes: it already refuses what would need encoding.
		let parsed: URL?
		if #available(iOS 17.0, *) {
			parsed = URL(string: text, encodingInvalidCharacters: false)
		} else {
			parsed = URL(string: text)
		}
		guard let url = parsed, url.scheme?.isEmpty == false else { return nil }
		return url
	}

	/// `text` as it may be printed: every query value replaced by `…` and the fragment too, since a
	/// link carries tokens there (`shell://reset-password?token=…`). The scheme, host, path and the
	/// query's names stay, which is what tells one link from another. Works on text, so a string
	/// that is not a URL, or still holds `${…}`, is redacted the same way.
	package static func redacted(_ text: String) -> String {
		let fragment = text.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
		let query = fragment[0].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
		var result = String(query[0])
		if query.count > 1 {
			let items = query[1].split(separator: "&", omittingEmptySubsequences: false).map { item in
				item.firstIndex(of: "=").map { "\(item[..<$0])=…" } ?? String(item)
			}
			result += "?" + items.joined(separator: "&")
		}
		return fragment.count > 1 ? result + "#…" : result
	}

	/// `message`, someone else's error text, made fit to print beside `display`, the form of `url`
	/// the caller shows: a tool that fails names its whole command line, the link included, and may
	/// quote it percent-decoded.
	///
	/// Every spelling of the whole link (as written, percent-decoded, and each of those redacted,
	/// which is how a launcher of the kit's own names it) becomes `display`. Then every part of the
	/// link that `display` does not show (a query value, the fragment, and a host or path component
	/// that a `${…}` filled in) becomes `…` wherever it still stands, as written and
	/// percent-decoded. Parts shorter than four characters are left: they cannot be told from the
	/// rest of a message, and replacing them would garble it.
	package static func sanitized(_ message: String, url: URL, display: String) -> String {
		let absolute = url.absoluteString
		let decoded = absolute.removingPercentEncoding ?? absolute
		var result = message
		for spelling in Set([absolute, decoded, redacted(absolute), redacted(decoded)]).sorted(by: longerFirst) where spelling != display {
			result = result.replacingOccurrences(of: spelling, with: display)
		}
		for part in hiddenParts(of: url, display: display) {
			result = result.replacingOccurrences(of: part, with: "…")
		}
		return result
	}

	/// The parts of `url` that `display` does not show, longest first, each as written and
	/// percent-decoded.
	private static func hiddenParts(of url: URL, display: String) -> [String] {
		let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
		var parts = [components?.percentEncodedHost, components?.percentEncodedFragment, components?.percentEncodedUser, components?.percentEncodedPassword].compactMap { $0 }
		parts += (components?.percentEncodedPath ?? "").split(separator: "/").map(String.init)
		parts += (components?.percentEncodedQueryItems ?? []).compactMap(\.value)
		let spellings = Set(parts.flatMap { [$0, $0.removingPercentEncoding ?? $0] })
		return spellings.filter { $0.count >= 4 && display.contains($0) == false }.sorted(by: longerFirst)
	}

	/// Longest first, so a part that contains another is replaced whole; then by text, for one order.
	private static func longerFirst(_ lhs: String, _ rhs: String) -> Bool {
		lhs.count != rhs.count ? lhs.count > rhs.count : lhs < rhs
	}
}

#endif
