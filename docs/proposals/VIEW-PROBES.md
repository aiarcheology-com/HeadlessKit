# Proposal: view probes — headless state without moving it out of the views

Experimental since HeadlessKit 1.4.0. Based on [Ehsan Azish’s proposal](https://github.com/EhsanAzish80/HeadlessKit/pull/5).
Link and import `HeadlessKitProbes` in the view and use `HeadlessKitUI` for the Debug entry point.

## The problem

The adapter reads models. That is the right default: it is deterministic, fast, and needs no
rendering. But it is the only way in, and an app whose state lives in view `@State` (search text,
loads, navigation paths, query results) has to move that state into models before it gets any
value. The [installation guide](../INSTALL.md) reports about 1,100 lines moved for 14 routes in one adoption. Live
views (`-headlessViews live`) do not help today, since the kit still reads only what the adapter
reads.

## The idea

With live views the screens are mounted, so they can say what they show and what they can do.
Three modifiers, written inline with no `#if DEBUG` at the call site:

```swift
struct SearchView: View {
    @State private var query = ""
    @State private var results: [Item] = []

    var body: some View {
        List(results) { ItemRow(item: $0) }
            .searchable(text: $query)
            .headlessState("query", $query)              // a Binding: read, and settable
            .headlessState("resultCount", results.count) // a value: read only
            .headlessAction("submit", summary: "Run the search.") { await search() }
            .headlessRoute("search")
    }
}
```

and one line at the window, in place of an adapter:

```swift
#if DEBUG
ContentView().headlessProbes()
#else
ContentView()
#endif
```

A client sees exactly what it sees from an adapter: a route, a `state` object, typed actions.
Scenarios, MCP tools, recordings and the wire protocol are unchanged.

## Semantics

- **Registration follows the view's life.** A probe registers on `onAppear` and leaves on
  `onDisappear`. Changes to route names, state keys and action declarations update the mounted
  probe without changing its order.
- **Apply `.disabled(...)` after the action or binding probe** so it receives the control’s
  enabled state. Disabled probes still report values, but clients cannot invoke their actions
  or edit their bindings. An enclosing disabled container has the same effect.
- **The current route** is the most recently appeared `headlessRoute` still on screen. A pushed
  screen or a sheet replaces it; popping or dismissing brings the one below back.
- **Put `.headlessRoute` last** so the route encloses its state and action modifiers.
  SwiftUI passes a unique route identity to descendants. Separate screens named `detail` keep
  their own actions and values. Probes outside a route are shared across that root’s screens.
  Each `.headlessProbes()` root gets a separate registry. Only the first server starts.
- **A Binding is writable.** `headlessState("query", $query)` adds `set-query` with one typed
  `value` parameter (`string`, `integer`, `number` or `boolean`, from the Binding's type).
  `headlessState(_:encoding:)` takes any `Encodable`, read only.
- **Actions declare where they land.** `headlessAction(_:summary:leadsTo:perform:)`: an empty
  `leadsTo` is `.stays`; otherwise each name is a `.route`. The session checks landings as it
  does for an adapter's inline actions. A `set-…` action declares `.stays`: navigation driven by
  a Binding (`isPresented`) belongs in an action with `leadsTo`.
- **Mixing with an adapter.** `headlessProbes(fallback:)` takes an adapter. When probes name a
  route, they make the screen; when that route is also the adapter's current one, the adapter's
  state and actions are merged in, probes winning on a name. With no probe route on screen, the
  adapter's screen is served as is. An app can migrate screen by screen, in either direction.
- **Probes force live views** (`.headlessProbes` serves with `HeadlessViews.live` and its
  transition-aware settle), since a replaced view registers nothing.

## The Release footprint

In Release, `ProbeMarkers.swift` defines inline methods that return `Self` and leave their
autoclosures unevaluated. Keep probe-only calculations inside the arguments. Values computed
before the call still run. All serving and registration code stays behind the Debug or host gate.

The markers rely on Swift’s underscored `@_alwaysEmitIntoClient` attribute. The source checks
verify the shape of the Release methods. The example footprint check inspects the actual binary,
checks for probe symbols in Debug and runs a separate optimized program whose arguments trap
if evaluated.

## Trade-offs

- Live views only: slower than replaced views, and timing follows the view lifecycle, so settle
  matters more. The existing live-mode settle (no view controller in transition, counted UIKit
  animations) already covers the transitions this depends on.
- Test hooks in view code. That is the deal accessibility identifiers already make for XCUITest;
  here the hooks are semantic (state and typed actions), not tap targets.
- An action exists only while its view does. That is a feature for truthfulness, and a cost for
  state behind a lazy container (a row scrolled away registers nothing).
- A Binding-driven `set-` action cannot declare a move it might cause. Explicit actions can.

## Not in this proposal

- A UIKit equivalent (`view.headlessState(...)` on `UIView`): the same registry would serve it.
- Inferring routes from `NavigationStack` paths.
- Probes with a navigation map catalog: probe actions are inline, so a map with a catalog cannot
  host them yet.

## Prototype

`Examples/ProbesApp`: an app with no model and no adapter, all `@State` (a searchable list, a
pushed detail, favourites), driven end to end by `HeadlessScenarios/fruit.json`: a settable
Binding, a value that follows the next body, a push and a pop. CI lints its scenario and runs the
Release footprint check on it, so the markers' "compiles to nothing" is measured, not assumed.

```sh
scripts/check-example.sh ProbesApp --session auto
scripts/check-example-footprint.sh ProbesApp
```
