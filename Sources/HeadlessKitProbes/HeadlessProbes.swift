//
//  HeadlessProbes.swift
//  HeadlessKitProbes
//
//  What the probe modifiers do: the registry the mounted views report to, the modifiers that
//  report, and the application that serves the current screen from them. See
//  docs/proposals/VIEW-PROBES.md.
//

// Compiled only into Debug builds and host tools; see "Release footprint" in README.md.
#if DEBUG || HeadlessHost

import Foundation
import SwiftUI
import HeadlessKit

// MARK: - Registry

/// The latest of what one probe reports: refreshed on every body evaluation of its view, read when
/// a client asks.
@MainActor
public final class HeadlessProbeBox {
	public let token = UUID()
	var isEnabled = true
	var read: @MainActor () -> JSONValue = { .null }
	var write: (@MainActor (Arguments) throws -> Void)?
	var kind: ParameterSpec.Kind?
	var perform: (@MainActor () async throws -> Void)?

	public init() {}
}

/// What the mounted views report: their routes, state and actions, while they are on screen.
@MainActor
public final class HeadlessProbeRegistry {

	enum Probe {
		case state(key: String, box: HeadlessProbeBox)
		case action(name: String, summary: String, leadsTo: [String], box: HeadlessProbeBox)
	}

	private struct RouteEntry {
		var route: String
		let sequence: Int
	}

	private struct ProbeEntry {
		let probe: Probe
		let sequence: Int
		/// The identity of the enclosing route, even if a different screen has the same name.
		let route: UUID?
	}

	private var routes: [UUID: RouteEntry] = [:]
	private var probes: [UUID: ProbeEntry] = [:]
	private var sequence = 0

	public init() {}

	/// The most recently appeared route still on screen.
	public var currentRoute: String? { currentToken.flatMap { routes[$0]?.route } }
	private var currentToken: UUID? {
		routes.max { $0.value.sequence < $1.value.sequence }?.key
	}

	public var isEmpty: Bool { routes.isEmpty && probes.isEmpty }

	func addRoute(_ token: UUID, _ route: String) {
		sequence += 1
		routes[token] = RouteEntry(route: route, sequence: sequence)
	}

	/// Body updates may change metadata without another appearance. Only update mounted
	/// entries and preserve their order, including routes obscured by a later presentation.
	func refreshRoute(_ token: UUID, _ route: String) {
		routes[token]?.route = route
	}

	func refresh(_ token: UUID, _ probe: Probe, route: UUID?) {
		guard let sequence = probes[token]?.sequence else { return }
		probes[token] = ProbeEntry(probe: probe, sequence: sequence, route: route)
	}

	func add(_ token: UUID, _ probe: Probe, route: UUID?) {
		sequence += 1
		probes[token] = ProbeEntry(probe: probe, sequence: sequence, route: route)
	}

	func remove(_ token: UUID) {
		routes[token] = nil
		probes[token] = nil
	}

	func currentProbes() -> [(token: UUID, probe: Probe)] {
		let route = currentToken
		return probes
			.filter { $0.value.route == route || $0.value.route == nil }
			.sorted { $0.value.sequence < $1.value.sequence }
			.map { ($0.key, $0.value.probe) }
	}

	private func visibleProbe(_ token: UUID) -> Probe? {
		guard let entry = probes[token], entry.route == nil || entry.route == currentToken else { return nil }
		return entry.probe
	}

	func write(_ token: UUID, key: String, arguments: Arguments) throws {
		guard case .state(key, let box) = visibleProbe(token), box.isEnabled, let write = box.write else {
			throw HeadlessError(.invalidArgument, "that value is no longer editable")
		}
		try write(arguments)
	}

	func perform(_ token: UUID, name: String) async throws {
		guard case .action(name, _, _, let box) = visibleProbe(token), box.isEnabled, let perform = box.perform else {
			throw HeadlessError(.invalidArgument, "that action is no longer available")
		}
		try await perform()
	}
}

// MARK: - Modifiers

private enum RegistryKey: EnvironmentKey {
	static let defaultValue: HeadlessProbeRegistry? = nil
}

private enum RouteKey: EnvironmentKey {
	static let defaultValue: UUID? = nil
}

extension EnvironmentValues {
	package var headlessRegistry: HeadlessProbeRegistry? {
		get { self[RegistryKey.self] }
		set { self[RegistryKey.self] = newValue }
	}

	fileprivate var probeRoute: UUID? {
		get { self[RouteKey.self] }
		set { self[RouteKey.self] = newValue }
	}
}

@MainActor
public struct HeadlessRouteProbe: ViewModifier {
	let route: String
	@Environment(\.headlessRegistry) private var registry
	@State private var token = UUID()

	public init(route: String) {
		self.route = route
	}

	public func body(content: Content) -> some View {
		registry?.refreshRoute(token, route)
		return content
			.environment(\.probeRoute, token)
			.onAppear { [token, route] in registry?.addRoute(token, route) }
			.onDisappear { [token] in registry?.remove(token) }
	}
}

@MainActor
public struct HeadlessValueProbe: ViewModifier {
	let key: String
	let value: JSONValue
	@Environment(\.headlessRegistry) private var registry
	@Environment(\.probeRoute) private var route
	@State private var box = HeadlessProbeBox()

	public init(key: String, value: JSONValue) {
		self.key = key
		self.value = value
	}

	/// Any `Encodable`, as `HeadlessCoding` writes it; `null` when it does not encode.
	public init(key: String, encoding encodable: some Encodable) {
		let value = try? JSONValue(encoding: encodable)
		self.init(key: key, value: value ?? .null)
	}

	public func body(content: Content) -> some View {
		let value = value
		box.read = { value }
		let probe = HeadlessProbeRegistry.Probe.state(key: key, box: box)
		registry?.refresh(box.token, probe, route: route)
		return content
			.onAppear { [box] in registry?.add(box.token, probe, route: route) }
			.onDisappear { [box] in registry?.remove(box.token) }
	}
}

@MainActor
public struct HeadlessBindingProbe: ViewModifier {
	let key: String
	let kind: ParameterSpec.Kind
	let read: @MainActor () -> JSONValue
	let write: @MainActor (Arguments) throws -> Void
	@Environment(\.isEnabled) private var isEnabled
	@Environment(\.headlessRegistry) private var registry
	@Environment(\.probeRoute) private var route
	@State private var box = HeadlessProbeBox()

	init(key: String, kind: ParameterSpec.Kind, read: @escaping @MainActor () -> JSONValue, write: @escaping @MainActor (Arguments) throws -> Void) {
		self.key = key
		self.kind = kind
		self.read = read
		self.write = write
	}

	public init(key: String, binding: Binding<String>) {
		self.init(key: key, kind: .string, read: { .string(binding.wrappedValue) }, write: { binding.wrappedValue = try $0.string("value") })
	}

	public init(key: String, binding: Binding<Int>) {
		self.init(key: key, kind: .integer, read: { .number(Double(binding.wrappedValue)) }, write: { binding.wrappedValue = try $0.integer("value") })
	}

	public init(key: String, binding: Binding<Double>) {
		self.init(key: key, kind: .number, read: { .number(binding.wrappedValue) }, write: { binding.wrappedValue = try $0.number("value") })
	}

	public init(key: String, binding: Binding<Bool>) {
		self.init(key: key, kind: .boolean, read: { .bool(binding.wrappedValue) }, write: { binding.wrappedValue = try $0.boolean("value") })
	}

	public func body(content: Content) -> some View {
		box.read = read
		box.write = write
		box.kind = kind
		box.isEnabled = isEnabled
		let probe = HeadlessProbeRegistry.Probe.state(key: key, box: box)
		registry?.refresh(box.token, probe, route: route)
		return content
			.onAppear { [box] in registry?.add(box.token, probe, route: route) }
			.onDisappear { [box] in registry?.remove(box.token) }
	}
}

@MainActor
public struct HeadlessActionProbe: ViewModifier {
	let name: String
	let summary: String
	let leadsTo: [String]
	let perform: @MainActor () async throws -> Void
	@Environment(\.isEnabled) private var isEnabled
	@Environment(\.headlessRegistry) private var registry
	@Environment(\.probeRoute) private var route
	@State private var box = HeadlessProbeBox()

	public init(name: String, summary: String, leadsTo: [String], perform: @escaping @MainActor () async throws -> Void) {
		self.name = name
		self.summary = summary
		self.leadsTo = leadsTo
		self.perform = perform
	}

	public func body(content: Content) -> some View {
		box.perform = perform
		box.isEnabled = isEnabled
		let probe = HeadlessProbeRegistry.Probe.action(name: name, summary: summary, leadsTo: leadsTo, box: box)
		registry?.refresh(box.token, probe, route: route)
		return content
			.onAppear { [box] in registry?.add(box.token, probe, route: route) }
			.onDisappear { [box] in registry?.remove(box.token) }
	}
}

// MARK: - Serving

/// Serves the current screen from the probes on screen, merged with an adapter's when one is given.
@MainActor
public final class HeadlessProbeApplication: HeadlessApplication {

	/// The route of a screen whose probes name none.
	public static let defaultRoute: Route = "app"

	let registry: HeadlessProbeRegistry
	let fallback: (any HeadlessApplication)?

	public init(registry: HeadlessProbeRegistry, fallback: (any HeadlessApplication)? = nil) {
		self.registry = registry
		self.fallback = fallback
	}

	public var metadata: [String: JSONValue] {
		var metadata = fallback?.metadata ?? [:]
		metadata["probes"] = .bool(true)
		return metadata
	}

	public var navigationMap: NavigationMap { fallback?.navigationMap ?? .empty }
	public func context() -> JSONValue { fallback?.context() ?? .object([:]) }
	public func waitConditions() -> [WaitCondition] { fallback?.waitConditions() ?? [] }

	public func currentScreen() -> any HeadlessScreen {
		let probes = registry.currentProbes()
		let probeRoute = registry.currentRoute.map { Route($0) }
		let adapterScreen = fallback?.currentScreen()
		// No probe on screen names a route or reports anything: the adapter's screen as it is.
		if probeRoute == nil, probes.isEmpty, let adapterScreen { return adapterScreen }
		let route = probeRoute ?? adapterScreen?.route ?? Self.defaultRoute

		var snapshot: JSONValue = .object([:])
		var fields: [String: JSONValue]?
		var actions: [HeadlessAction] = []
		if let adapterScreen, adapterScreen.route == route {
			snapshot = adapterScreen.state()
			actions = adapterScreen.actions()
		}
		for (token, probe) in probes {
			switch probe {
			case .state(let key, let box):
				// Only a state probe needs an object. Routes and actions preserve any JSON value.
				if fields == nil { fields = snapshot.objectValue ?? [:] }
				fields?[key] = box.read()
				if let kind = box.kind, box.write != nil {
					guard box.isEnabled else {
						actions.removeAll { $0.name == "set-\(key)" }
						continue
					}
					actions.append(HeadlessAction(
						"set-\(key)", summary: "Set \(key).", parameters: [ParameterSpec("value", kind)]
					) { [registry] arguments in
						try registry.write(token, key: key, arguments: arguments)
						return nil
					})
				}
			case .action(let name, let summary, let leadsTo, let box):
				guard box.isEnabled else {
					actions.removeAll { $0.name == name }
					continue
				}
				let outcomes: [ActionOutcome] = leadsTo.isEmpty ? [.stays] : leadsTo.map { .route(Route($0)) }
				actions.append(HeadlessAction(name, summary: summary, outcomes: outcomes) { [registry] _ in
					try await registry.perform(token, name: name)
					return nil
				})
			}
		}
		return HeadlessProbeScreen(route: route, snapshot: fields.map(JSONValue.object) ?? snapshot, offered: Self.lastOfEachName(actions))
	}

	/// One action per name, the last one offered: a probe wins over the adapter, and a later view
	/// over an earlier one.
	static func lastOfEachName(_ actions: [HeadlessAction]) -> [HeadlessAction] {
		var seen = Set<String>()
		return Array(actions.reversed().filter { seen.insert($0.name).inserted }.reversed())
	}
}

struct HeadlessProbeScreen: HeadlessScreen {
	let route: Route
	let snapshot: JSONValue
	let offered: [HeadlessAction]

	func state() -> JSONValue { snapshot }
	func actions() -> [HeadlessAction] { offered }
}

#endif
