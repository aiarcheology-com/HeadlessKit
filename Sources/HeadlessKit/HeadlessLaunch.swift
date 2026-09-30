//
//  HeadlessLaunch.swift
//  HeadlessKit
//

// Compiled only into Debug builds and host tools; see "Release footprint" in README.md.
#if DEBUG || HeadlessHost

import Foundation

/// How a process was asked to launch: with its UI, or headless, served over the kit.
///
/// Read from launch arguments, which are key/value pairs as `UserDefaults` reads them:
/// - `-interface headless` selects headless mode; `-interface ui`, or no `-interface`, is the UI.
///   The last `-interface` wins, and only it is checked.
/// - `-headlessAppMoves oneHop|off` sets the session's `AppMoves`. Absent is `oneHop`; the last one
///   wins. It is read only in headless mode, so a UI launch never stops on a stale one.
///
/// A host launching the app passes ``arguments``; the app reads ``current``.
public struct HeadlessLaunch: Equatable, Sendable {

	/// Whether headless mode was asked for.
	public var isRequested: Bool
	/// Whether the session also accepts the app's own moves after an action.
	public var appMoves: AppMoves

	public init(isRequested: Bool, appMoves: AppMoves = .oneHop) {
		self.isRequested = isRequested
		self.appMoves = appMoves
	}

	/// Reads a launch from `arguments`.
	///
	/// Refuses, rather than quietly starting the other interface, a request that cannot be
	/// honoured: a final `-interface` without a value, with a value that reads as the next option
	/// (a leading `-`), or with anything but `ui` or `headless`; a malformed `-headlessAppMoves` in
	/// headless mode; and headless mode in an XCTest host (`XCTestConfigurationFilePath`), because
	/// a scheme hands its launch arguments to its tests too.
	public init(arguments: [String], environment: [String: String]) throws(HeadlessRefusal) {
		guard let interface = Self.lastValue(of: "-interface", in: arguments) else {
			self.init(isRequested: false)
			return
		}
		switch interface {
		case "ui":
			self.init(isRequested: false)
			return
		case "headless":
			break
		case .some(let value):
			throw HeadlessRefusal("-interface must be ui or headless, got \(value)")
		case .none:
			throw HeadlessRefusal("-interface needs a value: ui or headless")
		}
		if environment["XCTestConfigurationFilePath"] != nil {
			throw HeadlessRefusal("-interface headless in a test host: turn off the scheme's -interface argument before running tests")
		}
		switch Self.lastValue(of: "-headlessAppMoves", in: arguments) {
		case .none:
			self.init(isRequested: true)
		case .some(let value):
			guard let appMoves = value.flatMap(AppMoves.init(rawValue:)) else {
				throw HeadlessRefusal("-headlessAppMoves needs oneHop or off, got \(value ?? "nothing")")
			}
			self.init(isRequested: true, appMoves: appMoves)
		}
	}

	/// This process's launch. A refused launch stops here with the refusal's message: an
	/// automation run on a misread configuration would pass or fail for the wrong reason.
	public static let current: HeadlessLaunch = {
		let info = ProcessInfo.processInfo
		do throws(HeadlessRefusal) {
			return try HeadlessLaunch(arguments: info.arguments, environment: info.environment)
		} catch {
			fatalError(error.description)
		}
	}()

	/// Whether this process was launched headless.
	public static var isRequested: Bool { current.isRequested }

	/// The launch arguments that ask for this launch, as a host passes them. A headless launch reads
	/// back as the same launch; a UI launch needs none, and reads back with the default `appMoves`.
	public var arguments: [String] {
		guard isRequested else { return [] }
		switch appMoves {
		case .oneHop: return ["-interface", "headless"]
		case .off: return ["-interface", "headless", "-headlessAppMoves", AppMoves.off.rawValue]
		}
	}

	/// The value of the last `key`: `nil` if `key` never occurs, `.some(nil)` if the last one
	/// has no value, or a value that starts with `-`.
	private static func lastValue(of key: String, in arguments: [String]) -> String?? {
		var requested: String??
		var index = arguments.startIndex
		while index < arguments.endIndex {
			guard arguments[index] == key else {
				index += 1
				continue
			}
			let next = arguments.index(after: index)
			if next < arguments.endIndex, arguments[next].hasPrefix("-") == false {
				requested = .some(arguments[next])
				index = arguments.index(after: next)
			} else {
				requested = .some(nil)
				index = next
			}
		}
		return requested
	}
}

/// A launch the kit will not serve: a malformed launch argument, or an adopter's own reason, such
/// as a backend it must never drive. Thrown from an application factory, it shows as
/// `HeadlessStatus.refused` rather than a failure.
public struct HeadlessRefusal: Error, Equatable, Sendable, CustomStringConvertible {

	public let message: String

	public init(_ message: String) {
		self.message = message
	}

	public var description: String { message }
}

#endif
