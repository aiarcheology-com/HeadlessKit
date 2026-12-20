// Compile alongside the Release markers. Even evaluating a parameter must fail this check.
import SwiftUI

@MainActor func unexpected<T>() -> T { fatalError("A Release marker evaluated an argument") }

@MainActor func throwingArgument<T>() throws -> T { unexpected() }

@MainActor func checkMarkers() throws {
    _ = try Text("Example")
        .headlessState("snapshot", encoding: throwingArgument() as [Int])
        .headlessAction("noop", summary: throwingArgument()) { }
        .headlessRoute(throwingArgument())
    _ = Text("Example")
        .headlessState(unexpected(), unexpected() as Int)
        .headlessState("values", encoding: unexpected() as [Int])
        .headlessState("binding", unexpected() as Binding<String>)
        .headlessAction(unexpected(), summary: unexpected(), leadsTo: unexpected()) { }
        .headlessAction("noop", summary: "No-op", perform: unexpected())
        .headlessRoute(unexpected())
}

try MainActor.assumeIsolated { try checkMarkers() }
