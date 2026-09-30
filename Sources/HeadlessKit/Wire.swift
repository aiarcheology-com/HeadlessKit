//
//  Wire.swift
//  HeadlessKit
//

// Compiled only into Debug builds and host tools; see "Release footprint" in README.md.
#if DEBUG || HeadlessHost

import Foundation

/// Version of the request/response protocol. Bump it only for a change an older peer would
/// misread; adding an optional field is not one.
public enum HeadlessProtocol {
	public static let version = 1
}

/// Coders every peer uses, so the same value always produces the same bytes.
public enum HeadlessCoding {

	public static func makeEncoder() -> JSONEncoder {
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
		return encoder
	}

	public static func makeDecoder() -> JSONDecoder {
		JSONDecoder()
	}
}

/// A failure a client can act on, by code.
public struct HeadlessError: Error, Codable, Hashable, Sendable, CustomStringConvertible {

	/// An open set: a newer peer may send a code this build does not know, and it must still decode.
	public struct Code: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
		public let rawValue: String
		public init(rawValue: String) { self.rawValue = rawValue }
		public var description: String { rawValue }

		/// The request could not be read.
		public static let malformedRequest = Code(rawValue: "malformedRequest")
		public static let unknownCommand = Code(rawValue: "unknownCommand")
		/// The current screen offers no action of that name.
		public static let unknownAction = Code(rawValue: "unknownAction")
		public static let unknownCondition = Code(rawValue: "unknownCondition")
		/// No single transition from the current screen leads to the requested route.
		public static let unreachable = Code(rawValue: "unreachable")
		public static let invalidArgument = Code(rawValue: "invalidArgument")
		/// The action ran and failed.
		public static let actionFailed = Code(rawValue: "actionFailed")
		/// The action ran, and the app ended up on a route it does not declare: the adapter
		/// and the app disagree about navigation.
		public static let undeclaredTransition = Code(rawValue: "undeclaredTransition")
		public static let timeout = Code(rawValue: "timeout")
		public static let unauthorized = Code(rawValue: "unauthorized")
		public static let protocolMismatch = Code(rawValue: "protocolMismatch")
		/// Another client is driving the app: only one connection may. Sent in the hello's
		/// error line; the connection is then closed.
		public static let busy = Code(rawValue: "busy")
	}

	public let code: Code
	public let message: String

	public init(_ code: Code, _ message: String) {
		self.code = code
		self.message = message
	}

	public var description: String { "\(code): \(message)" }
}

/// What a client asks for.
public enum Command: Sendable, Equatable {
	/// The built-in commands, the current actions and the wait conditions.
	case help
	/// The current screen, unchanged.
	case state
	/// The current screen, unchanged; kept distinct from `state` for clients that only list.
	case actions
	/// The navigation map: every declared route and the transitions that are possible from it,
	/// with which of the current route's transitions are open now.
	case map
	case perform(action: String, arguments: [String: JSONValue])
	/// Take the one transition from the current screen that leads to `route`.
	case goto(Route)
	/// Wait until a named condition holds. `timeout` is in seconds; `nil` uses the session default.
	case wait(condition: String, arguments: [String: JSONValue], timeout: Double?)

	/// The command's wire name.
	public var name: String {
		switch self {
		case .help: "help"
		case .state: "state"
		case .actions: "actions"
		case .map: "map"
		case .perform: "perform"
		case .goto: "goto"
		case .wait: "wait"
		}
	}
}

/// One request: `{"id": "7", "command": "perform", "action": "enable", "arguments": {"id": "…"}}`.
///
/// Flat rather than nested so a person or an agent can type it by hand.
public struct Request: Codable, Sendable, Equatable {

	public let id: String
	public let command: Command

	public init(id: String, command: Command) {
		self.id = id
		self.command = command
	}

	private enum CodingKeys: String, CodingKey {
		case id, command, action, arguments, route, condition, timeout
	}

	public init(from decoder: Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		id = try container.decode(String.self, forKey: .id)
		let name = try container.decode(String.self, forKey: .command)
		let arguments = try container.decodeIfPresent([String: JSONValue].self, forKey: .arguments) ?? [:]
		switch name {
		case "help":
			command = .help
		case "state":
			command = .state
		case "actions":
			command = .actions
		case "map":
			command = .map
		case "perform":
			command = .perform(action: try container.decode(String.self, forKey: .action), arguments: arguments)
		case "goto":
			command = .goto(try container.decode(Route.self, forKey: .route))
		case "wait":
			command = .wait(
				condition: try container.decode(String.self, forKey: .condition),
				arguments: arguments,
				timeout: try container.decodeIfPresent(Double.self, forKey: .timeout)
			)
		default:
			// A readable request naming a command this build does not have: the client learns that
			// precisely, rather than as a generic malformed request.
			throw HeadlessError(
				.unknownCommand,
				"Unknown command '\(name)' (commands: help, state, actions, map, perform, goto, wait)"
			)
		}
	}

	public func encode(to encoder: Encoder) throws {
		var container = encoder.container(keyedBy: CodingKeys.self)
		try container.encode(id, forKey: .id)
		try container.encode(command.name, forKey: .command)
		switch command {
		case .help, .state, .actions, .map:
			break
		case .perform(let action, let arguments):
			try container.encode(action, forKey: .action)
			if arguments.isEmpty == false {
				try container.encode(arguments, forKey: .arguments)
			}
		case .goto(let route):
			try container.encode(route, forKey: .route)
		case .wait(let condition, let arguments, let timeout):
			try container.encode(condition, forKey: .condition)
			if arguments.isEmpty == false {
				try container.encode(arguments, forKey: .arguments)
			}
			try container.encodeIfPresent(timeout, forKey: .timeout)
		}
	}
}

/// Every response carries the whole current screen, so a client never needs a second round trip
/// to learn where an action left it — which is what lets an agent loop on "look, act, look".
public struct Response: Codable, Sendable, Equatable {

	public let id: String
	public let ok: Bool
	public let route: Route
	public let state: JSONValue
	public let actions: [ActionSpec]
	public let context: JSONValue
	public let result: JSONValue?
	public let error: HeadlessError?

	public init(
		id: String,
		route: Route,
		state: JSONValue,
		actions: [ActionSpec],
		context: JSONValue,
		result: JSONValue? = nil,
		error: HeadlessError? = nil
	) {
		self.id = id
		self.ok = error == nil
		self.route = route
		self.state = state
		self.actions = actions
		self.context = context
		self.result = result
		self.error = error
	}

	private enum CodingKeys: String, CodingKey {
		case id, ok, route, state, actions, context, result, error
	}

	public init(from decoder: Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		id = try container.decode(String.self, forKey: .id)
		ok = try container.decode(Bool.self, forKey: .ok)
		route = try container.decode(Route.self, forKey: .route)
		state = try container.decode(JSONValue.self, forKey: .state)
		actions = try container.decode([ActionSpec].self, forKey: .actions)
		context = try container.decode(JSONValue.self, forKey: .context)
		result = try container.decodeIfPresent(JSONValue.self, forKey: .result)
		error = try container.decodeIfPresent(HeadlessError.self, forKey: .error)
		// `ok` is redundant with `error` on purpose — it is what a person scanning the JSON reads —
		// so a response where they disagree is malformed, not something to guess about.
		guard ok == (error == nil) else {
			throw DecodingError.dataCorruptedError(
				forKey: .ok,
				in: container,
				debugDescription: "'ok' is \(ok) but 'error' is \(error == nil ? "absent" : "present")"
			)
		}
	}

	/// The response exactly as it travels, as one JSON document — so a JSON pointer written against
	/// the wire format (`/state/models/0/id`, `/error/code`) addresses the same thing here.
	public var document: JSONValue {
		do {
			let data = try HeadlessCoding.makeEncoder().encode(self)
			return try HeadlessCoding.makeDecoder().decode(JSONValue.self, from: data)
		} catch {
			// Unreachable for values this type can hold; `null` makes any pointer miss loudly
			// rather than match something stale.
			return .null
		}
	}
}

/// The first line a client sends.
public struct ClientHello: Codable, Sendable, Equatable {
	public let protocolVersion: Int
	public let token: String

	public init(protocolVersion: Int = HeadlessProtocol.version, token: String) {
		self.protocolVersion = protocolVersion
		self.token = token
	}
}

/// The server's answer to a valid `ClientHello`.
public struct ServerHello: Codable, Sendable, Equatable {
	public let protocolVersion: Int
	public let metadata: [String: JSONValue]
	/// The routes the app declares, in declaration order; absent when it declares none. Optional so
	/// an older peer, which neither sends nor reads it, still interoperates.
	public let routes: [Route]?

	public init(protocolVersion: Int = HeadlessProtocol.version, metadata: [String: JSONValue], routes: [Route]? = nil) {
		self.protocolVersion = protocolVersion
		self.metadata = metadata
		self.routes = routes
	}
}

#endif
