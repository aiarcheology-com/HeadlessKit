//
//  ProbeMarkers.swift
//  HeadlessKitProbes
//
//  The view modifiers an app writes inline, with no #if DEBUG at the call site. The one source
//  file of the kit that is not wholly gated, held to a fixed shape by SourceGateTests: the Debug
//  branch is the modifiers; the Release branch declares the same methods, each
//  @_alwaysEmitIntoClient, returning `Self` with a body of `self`. No opaque type and no call
//  survive optimization, so a Release app carries no symbol of the kit (check-footprint.sh on
//  Examples/ProbesApp measures it). What the modifiers do is in HeadlessProbes.swift, gated like
//  every other file.
//

import SwiftUI

#if DEBUG || HeadlessHost
import HeadlessKit

extension View {

	/// Apply this after the state and action modifiers to scope them to this screen. The most recently appeared `headlessRoute` still on
	/// screen is the current route.
	public func headlessRoute(_ route: String) -> some View {
		modifier(HeadlessRouteProbe(route: route))
	}

	/// A value in the current screen's state, read only.
	public func headlessState(_ key: String, _ value: String) -> some View {
		modifier(HeadlessValueProbe(key: key, value: .string(value)))
	}

	public func headlessState(_ key: String, _ value: Int) -> some View {
		modifier(HeadlessValueProbe(key: key, value: .number(Double(value))))
	}

	public func headlessState(_ key: String, _ value: Double) -> some View {
		modifier(HeadlessValueProbe(key: key, value: .number(value)))
	}

	public func headlessState(_ key: String, _ value: Bool) -> some View {
		modifier(HeadlessValueProbe(key: key, value: .bool(value)))
	}

	/// Any `Encodable` value in the current screen's state, read only, as plain JSON.
	public func headlessState(_ key: String, encoding value: some Encodable) -> some View {
		modifier(HeadlessValueProbe(key: key, encoding: value))
	}

	/// A value in the current screen's state that a client can also set, with `set-<key>`.
	public func headlessState(_ key: String, _ binding: Binding<String>) -> some View {
		modifier(HeadlessBindingProbe(key: key, binding: binding))
	}

	public func headlessState(_ key: String, _ binding: Binding<Int>) -> some View {
		modifier(HeadlessBindingProbe(key: key, binding: binding))
	}

	public func headlessState(_ key: String, _ binding: Binding<Double>) -> some View {
		modifier(HeadlessBindingProbe(key: key, binding: binding))
	}

	public func headlessState(_ key: String, _ binding: Binding<Bool>) -> some View {
		modifier(HeadlessBindingProbe(key: key, binding: binding))
	}

	/// An action the current screen offers while this view is on screen. An empty `leadsTo`
	/// declares that it stays; otherwise each name is a route it may land on.
	public func headlessAction(
		_ name: String,
		summary: String,
		leadsTo: [String] = [],
		perform: @escaping @MainActor () async throws -> Void
	) -> some View {
		modifier(HeadlessActionProbe(name: name, summary: summary, leadsTo: leadsTo, perform: perform))
	}
}

#else

// Release: each call site inlines to `self`.
extension View {

	@_alwaysEmitIntoClient
	public func headlessRoute(_ route: @autoclosure () throws -> String) -> Self {
		self
	}

	@_alwaysEmitIntoClient
	public func headlessState(_ key: @autoclosure () throws -> String, _ value: @autoclosure () throws -> String) -> Self {
		self
	}

	@_alwaysEmitIntoClient
	public func headlessState(_ key: @autoclosure () throws -> String, _ value: @autoclosure () throws -> Int) -> Self {
		self
	}

	@_alwaysEmitIntoClient
	public func headlessState(_ key: @autoclosure () throws -> String, _ value: @autoclosure () throws -> Double) -> Self {
		self
	}

	@_alwaysEmitIntoClient
	public func headlessState(_ key: @autoclosure () throws -> String, _ value: @autoclosure () throws -> Bool) -> Self {
		self
	}

	@_alwaysEmitIntoClient
	public func headlessState(_ key: @autoclosure () throws -> String, encoding value: @autoclosure () throws -> some Encodable) -> Self {
		self
	}

	@_alwaysEmitIntoClient
	public func headlessState(_ key: @autoclosure () throws -> String, _ binding: @autoclosure () throws -> Binding<String>) -> Self {
		self
	}

	@_alwaysEmitIntoClient
	public func headlessState(_ key: @autoclosure () throws -> String, _ binding: @autoclosure () throws -> Binding<Int>) -> Self {
		self
	}

	@_alwaysEmitIntoClient
	public func headlessState(_ key: @autoclosure () throws -> String, _ binding: @autoclosure () throws -> Binding<Double>) -> Self {
		self
	}

	@_alwaysEmitIntoClient
	public func headlessState(_ key: @autoclosure () throws -> String, _ binding: @autoclosure () throws -> Binding<Bool>) -> Self {
		self
	}

	@_alwaysEmitIntoClient
	public func headlessAction(
		_ name: @autoclosure () throws -> String,
		summary: @autoclosure () throws -> String,
		leadsTo: @autoclosure () throws -> [String] = [],
		perform: @autoclosure () throws -> @MainActor () async throws -> Void
	) -> Self {
		self
	}
}

#endif
