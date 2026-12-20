//
//  Screens.swift
//  HeadlessKit
//

// Compiled only into Debug builds and host tools; see "Release footprint" in README.md.
#if DEBUG || HeadlessHost

import Foundation

/// A screen's identity, e.g. `home` or `settings.account`.
public struct Route: RawRepresentable, Hashable, Codable, Sendable, ExpressibleByStringLiteral,
	CustomStringConvertible {

	public let rawValue: String

	public init(rawValue: String) {
		self.rawValue = rawValue
	}

	public init(_ rawValue: String) {
		self.rawValue = rawValue
	}

	public init(stringLiteral value: String) {
		self.rawValue = value
	}

	/// The route an adopter's own route type names, such as a `String`-backed enum's case.
	public init(_ route: some RawRepresentable<String>) {
		self.rawValue = route.rawValue
	}

	public var description: String { rawValue }
}

/// One parameter of an action or a wait condition.
public struct ParameterSpec: Codable, Hashable, Sendable {

	public enum Kind: String, Codable, Hashable, Sendable {
		case string
		case integer
		case number
		case boolean
	}

	public let name: String
	public let kind: Kind
	public let isRequired: Bool
	public let summary: String
	/// The only values a `string` parameter accepts, in the order a client should show them.
	public let allowed: [String]?
	/// The fewest characters a `string` parameter accepts: Swift `Character`s, counted as given,
	/// with nothing trimmed, so `" "` has one.
	public let minLength: Int?
	/// The most characters a `string` parameter accepts, counted as ``minLength`` counts them. A
	/// declared cap replaces the one a view applies (a text field's limit), which a handler never
	/// passes through.
	public let maxLength: Int?
	/// The smallest value an `integer` or `number` parameter accepts, inclusive.
	public let minimum: Double?
	/// The largest value an `integer` or `number` parameter accepts, inclusive.
	public let maximum: Double?

	public init(
		_ name: String,
		_ kind: Kind,
		required isRequired: Bool = true,
		summary: String = "",
		allowed: [String]? = nil,
		minimum: Double? = nil,
		maximum: Double? = nil
	) {
		self.init(name: name, kind: kind, isRequired: isRequired, summary: summary, allowed: allowed, minLength: nil, maxLength: nil, minimum: minimum, maximum: maximum)
	}

	/// A `string` parameter that must be at least `minLength` characters long; see ``minLength``.
	public init(
		_ name: String,
		_ kind: Kind,
		required isRequired: Bool = true,
		summary: String = "",
		allowed: [String]? = nil,
		minLength: Int
	) {
		self.init(name: name, kind: kind, isRequired: isRequired, summary: summary, allowed: allowed, minLength: minLength, maxLength: nil, minimum: nil, maximum: nil)
	}

	/// A `string` parameter that must be at most `maxLength` characters long, and at least
	/// `minLength` when that is given; see ``maxLength``.
	public init(
		_ name: String,
		_ kind: Kind,
		required isRequired: Bool = true,
		summary: String = "",
		allowed: [String]? = nil,
		minLength: Int? = nil,
		maxLength: Int
	) {
		self.init(name: name, kind: kind, isRequired: isRequired, summary: summary, allowed: allowed, minLength: minLength, maxLength: maxLength, minimum: nil, maximum: nil)
	}

	private init(
		name: String, kind: Kind, isRequired: Bool, summary: String,
		allowed: [String]?, minLength: Int?, maxLength: Int?, minimum: Double?, maximum: Double?
	) {
		self.name = name
		self.kind = kind
		self.isRequired = isRequired
		self.summary = summary
		self.allowed = allowed
		self.minLength = minLength
		self.maxLength = maxLength
		self.minimum = minimum
		self.maximum = maximum
	}

	/// This parameter with every constraint kept and no value required: for a check that knows a
	/// value is present without being able to read it.
	package var optional: ParameterSpec {
		ParameterSpec(
			name: name, kind: kind, isRequired: false, summary: summary,
			allowed: allowed, minLength: minLength, maxLength: maxLength, minimum: minimum, maximum: maximum
		)
	}

	private enum CodingKeys: String, CodingKey {
		case name
		case kind = "type"
		case isRequired = "required"
		case summary
		case allowed, minLength, maxLength, minimum, maximum
	}

	public init(from decoder: Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		name = try container.decode(String.self, forKey: .name)
		kind = try container.decode(Kind.self, forKey: .kind)
		isRequired = try container.decode(Bool.self, forKey: .isRequired)
		summary = try container.decode(String.self, forKey: .summary)
		// Constraints are optional and newer than protocol version 1's first release: a value this
		// build cannot read is dropped, so the parameter is still offered, only unconstrained.
		allowed = (try? container.decodeIfPresent([String].self, forKey: .allowed)) ?? nil
		minLength = (try? container.decodeIfPresent(Int.self, forKey: .minLength)) ?? nil
		maxLength = (try? container.decodeIfPresent(Int.self, forKey: .maxLength)) ?? nil
		minimum = (try? container.decodeIfPresent(Double.self, forKey: .minimum)) ?? nil
		maximum = (try? container.decodeIfPresent(Double.self, forKey: .maximum)) ?? nil
	}

	public func encode(to encoder: Encoder) throws {
		var container = encoder.container(keyedBy: CodingKeys.self)
		try container.encode(name, forKey: .name)
		try container.encode(kind, forKey: .kind)
		try container.encode(isRequired, forKey: .isRequired)
		try container.encode(summary, forKey: .summary)
		try container.encodeIfPresent(allowed, forKey: .allowed)
		try container.encodeIfPresent(minLength, forKey: .minLength)
		try container.encodeIfPresent(maxLength, forKey: .maxLength)
		// JSON cannot carry a non-finite number, and encoding one would fail the whole response. Such
		// a bound is a declaration problem (``problems``), reported on the action that has it.
		try container.encodeIfPresent(minimum.flatMap { $0.isFinite ? $0 : nil }, forKey: .minimum)
		try container.encodeIfPresent(maximum.flatMap { $0.isFinite ? $0 : nil }, forKey: .maximum)
	}

	/// What is wrong with this declaration itself, never with a value: a constraint on a kind it
	/// does not apply to, an empty `allowed`, a negative `minLength` or `maxLength`, a `minLength`
	/// above the `maxLength`, or bounds that no value, or no integer, can meet.
	package var problems: [String] {
		var problems: [String] = []
		if let allowed {
			if kind != .string {
				problems.append("allowed applies only to a string parameter, not \(kind.rawValue)")
			} else if allowed.isEmpty {
				problems.append("allowed is empty, so no value is accepted")
			}
		}
		if let minLength {
			if kind != .string {
				problems.append("minLength applies only to a string parameter, not \(kind.rawValue)")
			} else if minLength < 0 {
				problems.append("minLength \(minLength) is negative")
			}
		}
		if let maxLength {
			if kind != .string {
				problems.append("maxLength applies only to a string parameter, not \(kind.rawValue)")
			} else if maxLength < 0 {
				problems.append("maxLength \(maxLength) is negative")
			} else if let minLength, minLength > maxLength {
				problems.append("minLength \(minLength) is greater than maxLength \(maxLength)")
			}
		}
		let bounds = [("minimum", minimum), ("maximum", maximum)].compactMap { name, bound in bound.map { (name, $0) } }
		guard bounds.isEmpty == false else { return problems }
		guard kind == .integer || kind == .number else {
			problems.append("minimum and maximum apply only to integer and number parameters, not \(kind.rawValue)")
			return problems
		}
		for (name, bound) in bounds where bound.isFinite == false {
			problems.append("\(name) is not finite")
		}
		if let minimum, let maximum, minimum.isFinite, maximum.isFinite, minimum > maximum {
			problems.append("minimum \(Self.format(minimum)) is greater than maximum \(Self.format(maximum))")
		}
		if kind == .integer {
			for (name, bound) in bounds where bound.isFinite && bound.rounded() != bound {
				problems.append("\(name) \(Self.format(bound)) is not an integer")
			}
		}
		return problems
	}

	/// The problems of a parameter list: a name declared twice, then each parameter's own, each
	/// naming the parameter.
	package static func problems(of parameters: [ParameterSpec]) -> [String] {
		var seen: Set<String> = []
		var twice: [String] = []
		for parameter in parameters {
			if seen.insert(parameter.name).inserted == false, twice.contains(parameter.name) == false {
				twice.append(parameter.name)
			}
		}
		return twice.map { "parameter '\($0)' is declared twice" }
			+ parameters.flatMap { parameter in parameter.problems.map { "parameter '\(parameter.name)': \($0)" } }
	}

	/// A number as a person writes it: `5`, not `5.0`; `2.5` stays `2.5`.
	package static func format(_ number: Double) -> String {
		JSONValue.exactInteger(number).map(String.init) ?? String(number)
	}
}

/// One way an action can end: on another route, or where it started.
///
/// An outcome's identity is its **target**: `route`, or the route the action runs on for
/// ``stays``. Every rule of the session compares targets, never two outcomes with `==`, which also
/// compares their conditions.
public struct ActionOutcome: Hashable, Codable, Sendable, CustomStringConvertible {

	/// Where the app lands; `nil` when it stays on the route the action ran on.
	public let route: Route?
	/// When this outcome happens, for people and the map's graph; no rule reads it. `""` when there
	/// is nothing to say.
	public let condition: String

	private init(route: Route?, condition: String) {
		self.route = route
		self.condition = condition
	}

	/// The app stays on the route the action ran on.
	public static let stays = ActionOutcome(route: nil, condition: "")

	/// The app stays on the route the action ran on, when `condition` holds.
	public static func stays(when condition: String) -> ActionOutcome {
		ActionOutcome(route: nil, condition: condition)
	}

	/// The app lands on `route`.
	public static func route(_ route: Route, when condition: String = "") -> ActionOutcome {
		ActionOutcome(route: route, condition: condition)
	}

	/// The app lands on a route of the adopter's own route type, such as a `String`-backed enum.
	public static func route(_ route: some RawRepresentable<String>, when condition: String = "") -> ActionOutcome {
		ActionOutcome(route: Route(route), condition: condition)
	}

	/// This outcome with `condition` in place of its own.
	package func when(_ condition: String) -> ActionOutcome {
		ActionOutcome(route: route, condition: condition)
	}

	/// Where this outcome lands for an action that runs on `origin`.
	package func target(from origin: Route) -> Route {
		route ?? origin
	}

	public var description: String { route?.rawValue ?? "stays" }

	private enum CodingKeys: String, CodingKey {
		case to, stays, condition
	}

	public init(from decoder: Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		let route = try container.decodeIfPresent(Route.self, forKey: .to)
		let stays = try container.decodeIfPresent(Bool.self, forKey: .stays) ?? false
		// Exactly one: an outcome that both moves and stays, or does neither, says nothing.
		guard (route != nil) != stays else {
			throw DecodingError.dataCorruptedError(
				forKey: .to,
				in: container,
				debugDescription: "an outcome needs exactly one of 'to' and 'stays': true"
			)
		}
		self.route = route
		self.condition = try container.decodeIfPresent(String.self, forKey: .condition) ?? ""
	}

	public func encode(to encoder: Encoder) throws {
		var container = encoder.container(keyedBy: CodingKeys.self)
		if let route {
			try container.encode(route, forKey: .to)
		} else {
			try container.encode(true, forKey: .stays)
		}
		if condition.isEmpty == false {
			try container.encode(condition, forKey: .condition)
		}
	}
}

/// What a client sees of an action: enough to decide to call it, never how it works.
///
/// One type for both places a declaration can live: inline on a ``HeadlessAction``, or as an entry
/// of the navigation map's catalog (``RouteDeclaration/actions``).
public struct ActionSpec: Codable, Hashable, Sendable {

	public let name: String
	public let summary: String
	public let parameters: [ParameterSpec]
	/// Every way the action can end. `nil` only when decoded from a peer older than 1.0.0-rc.3,
	/// which sent at most a `navigatesTo`: unknown, never read as ``ActionOutcome/stays``.
	///
	/// This is what makes `goto` honest: it can only ever take an action the current screen offers
	/// with the one target asked for, so a client cannot reach a screen a user could not have
	/// reached from here.
	public let outcomes: [ActionOutcome]?
	/// Why the session cannot use this action, when it is offered but its declaration fails to
	/// resolve; the action is refused until the adapter is fixed.
	public let problem: String?

	public init(_ name: String, summary: String, parameters: [ParameterSpec] = [], outcomes: [ActionOutcome] = [.stays]) {
		self.init(name: name, summary: summary, parameters: parameters, outcomes: outcomes, problem: nil)
	}

	package init(name: String, summary: String, parameters: [ParameterSpec], outcomes: [ActionOutcome]?, problem: String?) {
		self.name = name
		self.summary = summary
		self.parameters = parameters
		self.outcomes = outcomes
		self.problem = problem
	}

	/// The one route the action leads to, when `outcomes` is exactly one `.route`: what a peer older
	/// than 1.0.0-rc.3 reads. Any other set has no single destination, so it is `nil`.
	public var navigatesTo: Route? {
		guard let outcomes, outcomes.count == 1 else { return nil }
		return outcomes[0].route
	}

	/// This spec, marked with why it cannot be used.
	package func withProblem(_ problem: String?) -> ActionSpec {
		ActionSpec(name: name, summary: summary, parameters: parameters, outcomes: outcomes, problem: problem)
	}

	/// This spec with `outcomes` replaced, for a live refinement the caller has already checked.
	package func narrowed(to outcomes: [ActionOutcome]) -> ActionSpec {
		ActionSpec(name: name, summary: summary, parameters: parameters, outcomes: outcomes, problem: problem)
	}

	/// What is wrong with this declaration for an action that runs on `origin`: no outcomes, two
	/// outcomes with one target, an outcome to a route outside `declaredRoutes` (unchecked when
	/// `nil`), and its parameters' problems.
	package func problems(on origin: Route, declaredRoutes: [Route]?) -> [String] {
		var problems: [String] = []
		if let outcomes {
			if outcomes.isEmpty {
				problems.append("declares no outcomes")
			}
			var seen: Set<Route> = []
			var twice: [Route] = []
			for outcome in outcomes {
				let target = outcome.target(from: origin)
				if seen.insert(target).inserted == false, twice.contains(target) == false {
					twice.append(target)
				}
			}
			for target in twice {
				problems.append(target == origin
					? "two outcomes stay on '\(origin)' (.stays and .route(\"\(origin)\") are the same target)"
					: "two outcomes land on '\(target)'")
			}
			if let declaredRoutes {
				var reported: Set<Route> = []
				for route in outcomes.compactMap(\.route) where declaredRoutes.contains(route) == false {
					if reported.insert(route).inserted {
						problems.append("an outcome leads to '\(route)', which the map does not declare")
					}
				}
			}
		} else {
			problems.append("its outcomes are missing or could not be read")
		}
		return problems + ParameterSpec.problems(of: parameters)
	}

	private enum CodingKeys: String, CodingKey {
		case name, summary, parameters, outcomes, navigatesTo, problem
	}

	public init(from decoder: Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		name = try container.decode(String.self, forKey: .name)
		summary = try container.decode(String.self, forKey: .summary)
		parameters = try container.decode([ParameterSpec].self, forKey: .parameters)
		// Read defensively, like `execution`: an outcome set this build cannot read is unknown,
		// never a failed response. An older peer's `navigatesTo` is the singleton it meant.
		if let outcomes = (try? container.decodeIfPresent([ActionOutcome].self, forKey: .outcomes)) ?? nil {
			self.outcomes = outcomes
		} else if let target = (try? container.decodeIfPresent(Route.self, forKey: .navigatesTo)) ?? nil {
			self.outcomes = [.route(target)]
		} else {
			self.outcomes = nil
		}
		problem = (try? container.decodeIfPresent(String.self, forKey: .problem)) ?? nil
	}

	public func encode(to encoder: Encoder) throws {
		try encode(to: encoder, navigatesTo: true)
	}

	/// The wire form, with `navigatesTo` or without it: a map file's catalog entry leaves it out.
	package func encode(to encoder: Encoder, navigatesTo includesNavigatesTo: Bool) throws {
		var container = encoder.container(keyedBy: CodingKeys.self)
		try container.encode(name, forKey: .name)
		try container.encode(summary, forKey: .summary)
		try container.encode(parameters, forKey: .parameters)
		try container.encodeIfPresent(outcomes, forKey: .outcomes)
		// Sent only for an honest singleton, so an older peer never sees a destination that is one
		// of several.
		if includesNavigatesTo {
			try container.encodeIfPresent(navigatesTo, forKey: .navigatesTo)
		}
		try container.encodeIfPresent(problem, forKey: .problem)
	}
}

/// A user action the current screen offers, with the code that performs it.
///
/// The handler must call the same model methods the UI calls for this action; the package cannot
/// check that, the adopter's review can. It returns once the action's own effect has completed —
/// awaiting a readiness signal, never a duration — so the state in the response is the state
/// after the action, not a guess at it.
///
/// Its declaration lives in exactly one place: inline here when the app's navigation map has no
/// catalog, or in the catalog when it has one, referenced here by name.
public struct HeadlessAction: Sendable {

	public typealias Handler = @MainActor @Sendable (Arguments) async throws -> JSONValue?

	/// Where the action's spec comes from.
	package enum Declaration: Sendable {
		/// The spec travels with the handler.
		case inline(ActionSpec)
		/// The catalog entry for (current route, name) is the spec; `narrowedTo`, when set, is the
		/// subset of the entry's outcomes that holds right now.
		case reference(narrowedTo: [ActionOutcome]?)
	}

	public let name: String
	package let declaration: Declaration
	public let handler: Handler

	/// An action that declares its spec inline. Only valid when the map has no catalog.
	public init(
		_ name: String,
		summary: String,
		parameters: [ParameterSpec] = [],
		outcomes: [ActionOutcome] = [.stays],
		handler: @escaping Handler
	) {
		self.name = name
		self.declaration = .inline(ActionSpec(name, summary: summary, parameters: parameters, outcomes: outcomes))
		self.handler = handler
	}

	/// An action whose spec is its catalog entry on the current route. Only valid with a catalog.
	///
	/// `narrowedTo` is a live refinement: a non-empty subset of the entry's outcomes that holds
	/// right now, such as the one screen an authorized start leads to. It never widens the entry.
	/// An outcome given without a `when:` keeps the entry's words for the same target.
	public init(_ name: String, narrowedTo: [ActionOutcome]? = nil, handler: @escaping Handler) {
		self.name = name
		self.declaration = .reference(narrowedTo: narrowedTo)
		self.handler = handler
	}

	/// A body with no parameters and no result.
	public typealias Perform = @MainActor @Sendable () async throws -> Void

	/// An inline action whose body takes no arguments and returns no result:
	/// `HeadlessAction("increment", summary: "Add the step.") { counter.increment() }`.
	public init(
		_ name: String,
		summary: String,
		outcomes: [ActionOutcome] = [.stays],
		perform: @escaping Perform
	) {
		self.init(name, summary: summary, parameters: [], outcomes: outcomes) { _ in
			try await perform()
			return nil
		}
	}

	/// A catalog action whose body takes no arguments and returns no result:
	/// `HeadlessAction("increment") { counter.increment() }`.
	public init(_ name: String, narrowedTo: [ActionOutcome]? = nil, perform: @escaping Perform) {
		self.init(name, narrowedTo: narrowedTo) { _ in
			try await perform()
			return nil
		}
	}
}

/// What a client sees of a wait condition.
public struct WaitConditionSpec: Codable, Hashable, Sendable {
	public let name: String
	public let summary: String
	public let parameters: [ParameterSpec]

	public init(name: String, summary: String, parameters: [ParameterSpec] = []) {
		self.name = name
		self.summary = summary
		self.parameters = parameters
	}
}

/// A named state a client can wait for, such as "the model finished loading".
///
/// Waiting is always on a condition the app defines, with a timeout only as an upper bound — a
/// test that sleeps for a duration encodes a guess about timing and fails on a slow machine.
public struct WaitCondition: Sendable {

	public typealias Predicate = @MainActor @Sendable (Arguments) throws -> Bool

	public let spec: WaitConditionSpec
	public let isSatisfied: Predicate

	public init(_ name: String, summary: String, parameters: [ParameterSpec] = [], isSatisfied: @escaping Predicate) {
		self.spec = WaitConditionSpec(name: name, summary: summary, parameters: parameters)
		self.isSatisfied = isSatisfied
	}
}

/// A screen of the app as a headless client sees it.
@MainActor
public protocol HeadlessScreen {
	var route: Route { get }
	/// The screen's content, redacted of anything that must not leave the app (images, secrets),
	/// with a stable shape so scenarios can address it by JSON pointer.
	func state() -> JSONValue
	/// The actions a user could take here **right now**. Context-sensitive: an action that the UI
	/// would disable is absent, not present-and-failing.
	func actions() -> [HeadlessAction]
}

extension HeadlessScreen {
	public func state() -> JSONValue { .object([:]) }
}

/// The adopter's app, as the session drives it.
///
/// A property is a declaration that holds for a whole connection: `metadata` is read only at the
/// handshake, and `navigationMap` is sent in the handshake — a client keeps its routes — and
/// consulted again by commands, so it must not change while a client is connected. A function is
/// read afresh each time it is needed: `currentScreen()` and `context()` for every response,
/// `waitConditions()` for every `wait` and `help`.
@MainActor
public protocol HeadlessApplication: AnyObject {
	/// Facts about this process, sent once in the handshake — build, environment, launch options.
	var metadata: [String: JSONValue] { get }
	/// The screen the app shows now, **derived from the app's own state** on every call. Keeping a
	/// separate navigation stack here would let the headless view of the app drift from the app.
	func currentScreen() -> any HeadlessScreen
	/// App-wide state that belongs to no single screen, returned with every response.
	func context() -> JSONValue
	/// The conditions `wait` accepts, in addition to the built-in `route` condition.
	func waitConditions() -> [WaitCondition]
	/// The app's routes and the transitions that are **possible** between them, each with the
	/// condition under which it applies — not a promise that any of them is open now; the current
	/// screen's actions say that. A non-empty map also makes `goto` and `wait route` reject a route
	/// it does not declare. The session reads it once, on first use, and keeps that value.
	var navigationMap: NavigationMap { get }
}

extension HeadlessApplication {
	public var metadata: [String: JSONValue] { [:] }
	public var navigationMap: NavigationMap { .empty }
	public func context() -> JSONValue { .object([:]) }
	public func waitConditions() -> [WaitCondition] { [] }
}

#endif
