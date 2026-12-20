# HeadlessKit adapter API

The Swift API an app uses to be driven headless, and the parts of the transport and the launch an
app or a test touches. Most examples come from `Examples/CounterApp`: a counter with a Settings
sheet, two routes, a parameterized action and a navigation map with a catalog. Where CounterApp
has no case to show (a constraint, an action with several outcomes), the example is an adopter's
meeting app, SyncUps. `docs/SCENARIOS.md` covers the scenario files that drive it, and
[UIKIT.md](UIKIT.md) adopting in a UIKit app.

Everything here compiles only in a configuration that defines `DEBUG` (or with the `HeadlessHost`
trait); see [Release footprint](RELEASE.md#release-footprint). Write the adapter inside `#if DEBUG`.

## HeadlessApplication

The app as the session drives it. `@MainActor` and `AnyObject`: a class, read on the main actor.

| Requirement | Default | Read |
|-|-|-|
| `func currentScreen() -> any HeadlessScreen` | required | For every response, and after every action. |
| `var metadata: [String: JSONValue]` | `[:]` | Once, in the handshake. `headless up` prints it. |
| `func context() -> JSONValue` | `{}` | For every response, as its `context`. |
| `func waitConditions() -> [WaitCondition]` | `[]` | For every `wait` and `help`. |
| `var navigationMap: NavigationMap` | `.empty` | Once, on first use; the session keeps that value. The handshake, `goto`, `wait route`, `map` and every action's resolution and landing check use it. |

`currentScreen()` derives the screen from the app's own state on every call. Keep no separate
navigation stack in the adapter: it would drift from the app. **It only reads.** It runs for
every response, a `state` and each poll of `wait route` included, so a load or a navigation
started from it would run at times nobody chose; the SwiftUI guide’s
[Loads on appear](SWIFTUI.md#loads-on-appear-on-disappear-and-at-launch) says where an
arrival's work goes. In a SwiftUI app served with
`.headless`, views do not run in headless mode (unless the launch keeps them,
[`-headlessViews live`](#views-replaced-or-live)), so every navigation fact the adapter reads (a
selected tab, a navigation path, a sheet's flag) must live in a model, not in a view's `@State`.
(A UIKit app keeps its views and reads the route from its view controllers:
[UIKIT.md](UIKIT.md#derive-the-route-from-the-controllers).) CounterApp keeps its sheet's flag in
the model, and the view binds to it:

```swift
@MainActor @Observable
final class Counter {
	private(set) var count = 0
	private(set) var step = 1
	var isShowingSettings = false
	// increment(), reset(), setStep(_:), openSettings(), closeSettings()
}

extension Counter: HeadlessApplication {
	var metadata: [String: JSONValue] { ["app": "counter"] }

	func currentScreen() -> any HeadlessScreen {
		isShowingSettings ? SettingsScreen(counter: self) : CounterScreen(counter: self)
	}
}
```

The conformance need not be on a model. When the app's state spans several objects, write a
separate `@MainActor final class` that holds them and conforms; the `.headless { … }` closure
returns it.

`metadata` and `navigationMap` hold for a whole connection: do not change them while a client is
connected. Put nothing secret in `metadata`, `state()` or `context()`: they leave the app as
plain JSON.

## HeadlessScreen

One screen as a client sees it. `@MainActor`.

| Requirement | Default |
|-|-|
| `var route: Route` | required |
| `func state() -> JSONValue` | `{}` |
| `func actions() -> [HeadlessAction]` | required |

`route` names the screen. `Route` is a string: a literal (`"settings"`), `Route("settings")`, or
`Route(CounterRoute.settings)` for any `RawRepresentable<String>`, such as a `String`-backed enum.

`state()` is what the screen shows, with a stable shape so a scenario can address it by JSON
pointer (`/state/count`). Leave out images and secrets.

**Assert text where the app holds it, never a copy.** Text read from the model, or from a live
control (`countLabel.text` and `alert.title`, as the UIKit example's `state()` reads them), is
what the app shows, and is assertable. Text the adapter reconstructs is not: an alert's title,
a toast, a display title or a filtered list that only a replaced SwiftUI view computes, or any
string restated in the adapter. Move it to the model, where the view and `state()` both read
it, or leave it out. A UIKit app moves nothing: its controls are live
([UIKIT.md](UIKIT.md#when-the-app-has-no-model-layer)).

`actions()` lists what a user could do here now: an action is offered only while its control is
visible and enabled. One the UI would hide or disable is absent, not present and failing.

**An action legal only for some arguments** (upvote this row but not that one, an Add button
disabled while its field is empty) is one action that takes the argument, offered while any
argument is legal. `state()` reports per row the fact the view reads to show the control
(`"canUpvote": true`), and the handler checks that same fact before it calls the app, throwing
`invalidArgument` that names the row. That check is the adapter's, not the app's
([Errors](#errors)). An inline spec is built on every call, so a small set can be its
`allowed:`; a catalog entry is static.

```swift
enum CounterRoute: String { case counter, settings }

struct SettingsScreen: HeadlessScreen {
	let counter: Counter
	var route: Route { Route(CounterRoute.settings) }
	func state() -> JSONValue { ["step": .number(Double(counter.step))] }
	func actions() -> [HeadlessAction] { … }
}
```

`JSONValue` is an enum (`.string`, `.number`, `.bool`, `.array`, `.object`, `.null`) that takes
literals: `["count": 3, "name": "a", "items": []]`. A number is a `Double`; `.number(Double(n))`
wraps an `Int`. Its accessors (`stringValue`, `numberValue`, `intValue`, `boolValue`,
`arrayValue`, `objectValue`) are `nil` for another kind, and `value(at:)` reads a JSON pointer.

Numbers use Double precision. Pass identifiers outside ±9,007,199,254,740,991 as strings.

From Swift values, `JSONValue(counter.count)` is `.number(Double(counter.count))`; any integer or
floating-point type, `Bool` and `String` work the same way. `try JSONValue(encoding:)` takes any
`Encodable`, through `HeadlessCoding`'s encoder: a screen can keep its state in a struct of its own
and still send plain JSON. It throws what the encoder throws, such as for a non-finite number.

```swift
struct Snapshot: Encodable { let count: Int; let step: Int }
func state() -> JSONValue {
	(try? JSONValue(encoding: Snapshot(count: counter.count, step: counter.step))) ?? .null
}
```

## HeadlessAction

```swift
// Inline: the spec travels with the handler. Only when the map has no catalog.
HeadlessAction(_ name: String, summary: String, parameters: [ParameterSpec] = [],
	outcomes: [ActionOutcome] = [.stays], handler: @escaping Handler)
// Reference: the map's catalog entry for this route and name is the spec. Only with a catalog.
HeadlessAction(_ name: String, narrowedTo: [ActionOutcome]? = nil, handler: @escaping Handler)
// Handler = @MainActor @Sendable (Arguments) async throws -> JSONValue?

// The same two, for a body that takes no arguments and returns no result.
HeadlessAction(_ name: String, summary: String, outcomes: [ActionOutcome] = [.stays],
	perform: @escaping Perform)
HeadlessAction(_ name: String, narrowedTo: [ActionOutcome]? = nil, perform: @escaping Perform)
// Perform = @MainActor @Sendable () async throws -> Void
```

Most actions call one model method: `HeadlessAction("increment", summary: "Add the step.") {
counter.increment() }`, with no `_ in` and no `return nil`. A trailing closure that names an
argument takes the handler form, as before.

`outcomes` lists every way the action can end. The default, `[.stays]`, says it stays on its
route. Which constructor to use, `narrowedTo:`, and how the session checks where an action lands
are in [Moves](#moves).

The handler calls the same model methods the view calls for this action, and returns once their
effect has completed. When the effect is asynchronous, await it: a readiness signal, never a
duration. For a handler that has nothing better to await, [HeadlessWait](#headlesswait) polls a
named condition, or lets the main queue drain. The response is built after the handler returns
(and after the session's `settle`, when it has one), so its `state` is the state after the action.

What the handler returns lands in the response's `result`. Returning `.null` sends `"result": null`
and `nil` leaves `result` out. Throwing
fails the command (see [Errors](#errors)), and the effect the handler already had stays.

CounterApp's `set-step`, a reference to its catalog entry (see
[Two places to declare](#two-places-to-declare-one-at-a-time)):

```swift
HeadlessAction("set-step") { [counter] arguments in
	counter.setStep(try arguments.integer("value"))
	return nil
}
```

A handler that creates something can return its identity, for a scenario to capture:
`return ["id": .string(order.id)]` puts it at `/result/id`.

`ActionSpec` is what a client sees of an action: its name, summary, parameters and outcomes,
never the handler; see [ActionSpec](#actionspec).

## ParameterSpec

```swift
ParameterSpec(_ name: String, _ kind: Kind, required: Bool = true, summary: String = "",
	allowed: [String]? = nil, minimum: Double? = nil, maximum: Double? = nil)

ParameterSpec(_ name: String, _ kind: Kind, required: Bool = true, summary: String = "",
	allowed: [String]? = nil, minLength: Int)

ParameterSpec(_ name: String, _ kind: Kind, required: Bool = true, summary: String = "",
	allowed: [String]? = nil, minLength: Int? = nil, maxLength: Int)
```

On the wire a parameter is `{"name", "type", "required", "summary"}`, plus `"allowed"`,
`"minLength"`, `"maxLength"`, `"minimum"` and `"maximum"` when they are set. The session checks every argument against the
action's effective parameters before the handler runs: an unknown name, a missing required value,
a value of the wrong JSON type, or a value its constraints refuse fails with `invalidArgument`,
and the handler never sees it. A JSON `null` counts as absent. Types are strict; nothing is
converted:

| Kind | Accepts |
|-|-|
| `.string` | a JSON string; `7` is refused |
| `.integer` | a JSON number with no fractional part in the range −9,007,199,254,740,991 through 9,007,199,254,740,991. Use strings for larger identifiers. |
| `.number` | a finite JSON number |
| `.boolean` | `true` or `false` |

After the type, the constraints, each only on the kinds it applies to:

| Constraint | Kinds | A refused value, as the client reads it |
|-|-|-|
| `allowed` | `.string` | `'set-theme': 'theme' must be one of: bubblegum, buttercup` |
| `minLength` | `.string` | `'add-scrum': 'title' must be at least 1 character long, got 0` |
| `maxLength` | `.string` | `'add-note': 'note' must be at most 280 characters long, got 300` |
| `minimum`, `maximum` | `.integer`, `.number` | `'set-step': 'value' must be 1 to 10, got 31` |

The bounds are inclusive, and either may be set alone: `'value' must be at least 1, got 0`,
`'value' must be at most 10, got 11`. `minLength` counts Swift `Character`s as given: nothing
is trimmed, so `" "` meets `minLength: 1`, and a rule about blank text stays in the app.
`maxLength` counts the same way. Validation errors omit rejected text and show the character
count for length failures. A cap a view
applies (a text field's limit) is not in the model's path, so a handler passes it by: declare it
here. With
`allowed` too, `allowed` is checked first. A client reads the constraints from the action's spec, so
it learns the valid values without failing; a client older than 1.0.0 ignores them, and
the session still enforces them.

A constraint that cannot apply is a declaration problem, not a refused value: `allowed` on
another kind or empty, `minLength` or `maxLength` on another kind or negative, a `minLength` above the `maxLength`, bounds on a string or boolean, a bound that is not finite, a `minimum`
above the `maximum`, or a fractional bound on an integer. The session then refuses the action
with `invalidDeclaration` (see [Problems](#problems-invaliddeclaration)).

CounterApp's `set-step` declares `ParameterSpec("value", .integer, minimum: 1, maximum: 10)`
(from its `1...10`), so the session refuses `value=0` and a client sees the range. An
address that depends on the model (an order id, an index into today's list) cannot be declared:
the handler throws `invalidArgument` for one that names nothing. A rule the app enforces in
code (one across parameters, a title its model rejects) is restated neither in a handler nor
in a `ParameterSpec`: the handler passes the value on, and the app's refusal is `actionFailed`
([Errors](#errors)). Declare only what the UI cannot send: where Add is disabled while the
field is empty, `ParameterSpec("title", .string, minLength: 1)` makes the session refuse `""`
before the handler, and with a catalog in the map file `test --lint` refuses a scenario that
writes it.

`headless exec perform set-step value=3` reads the current screen's parameters first and converts
`3` to the declared kind, so the command line can type text; a scenario writes JSON values.

## Arguments

The validated arguments of one action or wait.

| Accessor | Missing value | Value of another kind |
|-|-|-|
| `string(_:)` | throws `invalidArgument` | throws `invalidArgument` |
| `integer(_:)` | throws `invalidArgument` | throws `invalidArgument`, also for `2.5` |
| `number(_:)` | throws `invalidArgument` | throws `invalidArgument` |
| `boolean(_:)` | throws `invalidArgument` | throws `invalidArgument` |
| `subscript(name:)`, `arguments["name"]` | `nil` | the raw `JSONValue` |
| `values` | not a key | the raw `JSONValue` |

For a declared parameter the session has already checked presence and type, so a typed accessor
only throws for an optional parameter the client left out, or for a name the action does not
declare. For an optional parameter, read `arguments["name"]` and handle `nil`. Thrown from the
handler, the accessor's `invalidArgument` reaches the client as is.

## Errors

A failed command still answers with the whole current screen, plus `ok: false` and
`error: {"code", "message"}`. `HeadlessError(_ code: Code, _ message: String)` is that error.
`Code` is an open set: a client accepts a code it does not know.

| Code | Sent by | When |
|-|-|-|
| `malformedRequest` | the transport | The first line is not a hello, or a line is longer than 4 MiB: in the hello's error line, then the connection closes. A request line that cannot be read: a response, with its `id` when one can be read, and the connection stays. |
| `unknownCommand` | the server, reading the request | A readable request names a command this build does not have. A response; the connection stays. |
| `unknownAction` | the session | `perform` names an action the current screen does not offer now. |
| `unknownCondition` | the session | `wait` names a condition neither the app nor the built-in `route` defines. |
| `unreachable` | the session | `goto`: no offered action, or several, has that route as its single outcome, or the one that does has a required parameter. |
| `invalidArgument` | the session, `Arguments`, a handler | An argument the parameters refuse (its name, its presence, its type, `allowed` or the bounds); a `wait` timeout that is not positive or exceeds 600 s; a route the navigation map does not declare, in `goto` or `wait route`; a handler whose argument names nothing (no row at that index). |
| `actionFailed` | the session, a handler | App code refused, and the handler threw it; or a handler or a wait condition threw an error that is not a `HeadlessError`. The message is the error's `LocalizedError.errorDescription` when it has one, the text the app would show; otherwise `String(describing: error)`. A session's `settle` that throws such an error answers `settle failed: …`. |
| `undeclaredTransition` | the session | An action's handler returned and the app landed on a route the action does not declare. The message names the outcome to add; for a landing on the route the action ran on, it says the move did not happen. |
| `invalidDeclaration` | the session | The adapter's declaration is wrong: the navigation map has problems, a live action's spec is not where the map says it must be or does not resolve, or a wait condition's parameters are invalid. Refused before any handler runs. |
| `timeout` | the session | A `wait` condition did not hold within the timeout. Also what `HeadlessUIKit.settle` throws when UIKit does not settle. |
| `unauthorized` | the transport | A wrong token, or no hello within the handshake timeout (10 s by default). In the hello's error line, then the connection closes. |
| `protocolMismatch` | the transport | The client's protocol version is not the server's. In the hello's error line, then the connection closes. |
| `busy` | the transport | Another client is connected: one controller at a time. In the hello's error line, then the connection closes. |

A handler throws a `HeadlessError` to choose the code, and the client receives it unchanged.
One rule chooses between the two a handler uses: **a refusal made by app code is
`actionFailed`**, with the text the app shows. `invalidArgument` is the session's, for a
declared parameter the arguments break, and the adapter's only for an address it cannot resolve
(no row at that index, a malformed id), before any app code ran. Business validation is never
re-implemented in a handler. Any other error a handler throws becomes `actionFailed`. Throw neither a transport
code nor `undeclaredTransition`: the client would read it as something the kit detected.

**What a refusal proves.** An `invalidArgument` from the session (a declared `allowed`,
`minLength` or bound) or from the adapter's own check never reached the app: a scenario that
expects it tests the kit or the adapter. A declared constraint also replaces the app's check,
since the model's validation never sees the value. Declare what the UI enforces by construction
(a stepper's range, a picker's cases); a rule the app enforces in code, and a scenario should
prove, stays undeclared, so that app code refuses
([SCENARIOS.md](SCENARIOS.md#expectations)).

**An operation the app refuses, or a load that ends on an error screen.** Do both: the handler
throws `HeadlessError(.actionFailed, <the text the app shows>)` (or rethrows the stored error),
and `state()` reports the same text, since the screen shows it. A scenario then expects the error
and can still read `/state/error`. A load nobody performs, the one at launch, has no response to
fail: it reports through state and a wait condition only. Know what a throw skips: the session
does not await `settle` and does not check the landing after a handler that throws, and a catalog
has no way to declare "this action can fail", so say it in the action's summary.

## Capabilities, events and files

An adapter can conform to `HeadlessFeatures` to report `headlessCapabilities` in the handshake
and publish live notifications on `headlessEvents`. The built-in command events need no adapter
changes. A read-only observer can subscribe alongside the controller. `HeadlessArtifacts` shares
binary files by UUID. See [running targets and agent tools](AUTOMATION.md) for examples.

## context() and metadata

`context()` is app-wide state that belongs to no single screen, such as the signed-in account or a
banner. It is read for every response and sent as `context`, so `/context/…` works in every step.

`metadata` describes the process: build, environment, launch options. It is sent once, in the
handshake, and `headless up` prints it with the device, the endpoint, the protocol version and
the number of declared routes. A launcher's `HeadlessProject.accept` can refuse a handshake by
it.

## Wait conditions

```swift
WaitCondition(_ name: String, summary: String, parameters: [ParameterSpec] = [],
	isSatisfied: @escaping @MainActor @Sendable (Arguments) throws -> Bool)
```

A condition is a named state a client can wait for: "the list finished loading", "the save reached
disk". `wait` evaluates it every 50 ms until it holds or the timeout passes. The default timeout
is 30 s, a request may set its own, and none may exceed 600 s. When it does not hold in time, the
response is `timeout`. Its arguments are checked like an action's. A wait runs no handler, so its
response has no `execution`.

The built-in condition `route`, with one string parameter `route`, holds when the current screen
has that route: `wait route settings` on the command line (short for `wait route route=settings`),
`{"wait": {"condition": "route", "arguments": {"route": "settings"}}}` in a scenario. With a
navigation map, a route the map does not declare is refused at once with `invalidArgument`
rather than waited out.

## HeadlessWait

Three waits for a handler whose effect is not something it can `await`.

```swift
public enum HeadlessWait {
	@MainActor
	public static func until(
		timeout: Duration,
		pollInterval: Duration = .milliseconds(50),
		_ condition: @MainActor () throws -> Bool
	) async throws -> Bool

	@MainActor
	public static func untilChanged<V: Equatable>(
		timeout: Duration,
		pollInterval: Duration = .milliseconds(50),
		_ read: @MainActor () -> V,
		after trigger: @MainActor () throws -> Void,
		until done: @MainActor () throws -> Bool = { true }
	) async throws -> Bool

	@MainActor
	public static func mainQueueDrained() async
}
```

`until` evaluates `condition` now, then every `pollInterval`, until it holds or `timeout` passes.
It returns `true` when the condition held and `false` on timeout: the timeout is an upper bound on
a named condition, never the thing waited for. Both durations are `Duration` values
(`.seconds(5)`, `.milliseconds(200)`), not a number of seconds as in a `wait` command. It throws
whatever `condition` throws, and `CancellationError` when the task is cancelled, so the call is
`try await`. In a handler:

```swift
HeadlessAction("open-deep-link") { [router] arguments in
	router.open(try arguments.string("url"))
	// The router pushes the screen a moment later: wait for the screen, not for a duration.
	guard try await HeadlessWait.until(timeout: .seconds(5), { router.path.isEmpty == false }) else {
		throw HeadlessError(.timeout, "the deep link opened no screen within 5 s")
	}
	return nil
}
```

`mainQueueDrained()` is one turn of the main queue: it returns once everything already enqueued
on it has run. It is the readiness signal for an effect that is dispatched to the main queue
instead of awaited: `DispatchQueue.main.async` in a view model, Combine's
`receive(on: DispatchQueue.main)`, RxSwift's `MainScheduler`. Such an effect often has no
condition to poll (the new value may equal the old one), and without the wait the response shows
the state before the action, with `ok: true`.

```swift
HeadlessAction("press") { [calculator] arguments in
	calculator.press(try arguments.string("key"))
	await HeadlessWait.mainQueueDrained()
	return nil
}
```

It catches only the work enqueued before the call. A block that enqueues another is a chain of
hops, and the second may still be pending: wait for a named condition with `until` instead. Work
on a background queue or behind a timer is not waited for at all.

To drain after every handler without writing it in each, give the session a `settle`
([HeadlessServer](#headlessserver)). `HeadlessUIKit.serve` does that for a UIKit app.

**Work started in a `Task`.** Neither `mainQueueDrained()` nor a session's `settle` waits for
Swift concurrency: a handler that triggers `Task { await model.save() }` returns before the save.
Await the model's async method directly when the handler can call it. Otherwise the handler
waits for a condition, and `until` alone has a trap: a condition that already held before the
trigger ("not loading, and an error is shown", true since the last attempt) returns at once with
the old result.

`untilChanged` closes it. It reads a value, runs `trigger`, and polls until the value differs
from what it read **and** `done` holds; the changed value proves this attempt started, `done`
that it ended. It returns `false` on timeout, like `until`, and throws what `trigger` or `done`
throws. A cancelled task throws `CancellationError`: one cancelled before the call does not run
`trigger`, and one cancelled later never gets `true`, even when the value has changed.

```swift
HeadlessAction("save") { [model] _ in
	guard try await HeadlessWait.untilChanged(
		timeout: .seconds(10),
		{ model.saveAttempts },                  // raised once per save, never lowered
		after: { model.saveTapped() },           // starts a Task and returns
		until: { model.isSaving == false }
	) else { throw HeadlessError(.timeout, "the save did not finish within 10 s") }
	return nil
}
```

**Pass closure literals.** The parameters are declared as printed above, `@MainActor () -> V`,
`@MainActor () throws -> Void` and `@MainActor () throws -> Bool`, and `until`'s `condition` the
same way. A function type isolated to a global actor is also `@Sendable`, so the compiler names
them `@MainActor @Sendable () -> …`, and that is the type an argument must convert to. A closure
literal does. A closure the app already has in a property typed `() -> Void` does not:

```swift
// viewModel.onTap is declared `var onTap: () -> Void`
after: viewModel.onTap            // refused: "converting non-Sendable function value to
                                  // '@MainActor @Sendable () throws -> Void' may introduce data races"
after: { viewModel.onTap() }      // a literal that calls it: compiles in every language mode
```

What was compiled, with the Swift 6.4 compiler: in the Swift 6 language mode the first line is
an error, and a method reference (`after: viewModel.tap`) and a stored closure typed
`@MainActor () -> Void` compile; the kit's tests hold those three. In the Swift 5 language mode,
with and without strict concurrency checking, the first line was a warning, and so were the
method reference and the `@MainActor`-typed stored closure. That second set was built once by
hand and no test holds it; another compiler may differ. The literal was clean in every one of
those builds.
The signature stays as it is: parameters without `@MainActor` would take the stored closure, but
a literal passed from code that is not on the main actor could then no longer touch main-actor
state, which compiles today; an overload beside this one is ambiguous for a method reference.

It works the same for an `@Observable` model, a `@Published` property and a UIKit outlet: it
only compares what `read` returns. What `read` returns is the whole contract:

- **Specific to the operation.** An attempt counter, the identity of a result, a revision. A
  value something else also changes (a clock, a shared `lastUpdated`) satisfies the wait without
  this trigger having done anything.
- **It stays changed.** A flag that flips `false → true → false` between two polls is never seen
  to differ: do not read `isLoading`; put it in `until`.
- An idempotent action, which leaves every value as it was, has nothing to read: add a counter
  to the model, under `#if DEBUG`
  ([gated](RELEASE.md#what-you-add-for-headless-must-be-gated)), or await the method.

An app with no per-attempt counter can read a **composite**, several values of which the
operation always changes at least one:

```swift
guard try await HeadlessWait.untilChanged(
	timeout: .seconds(10),
	{ [String(feed.posts.count), feed.posts.last?.id ?? "", feed.errorMessage ?? ""] },
	after: { feed.loadNextPageTapped() },
	until: { feed.isLoading == false }
) else { throw HeadlessError(.timeout, "the next page did not load within 10 s") }
```

It fits an operation that cannot end as it began (a page appended, a row added). One that can
(a refresh that returns the same list, a retry with the same error) has no fingerprint: add the
counter.

**Three wait traps**, in a handler's wait and in a wait condition alike:

- **The wrong store.** A `persisted` condition that reads `UserDefaults` while the feature
  writes elsewhere (the iCloud key-value store, a database) holds at once and proves nothing.
  Read the store the feature writes.
- **A condition a concurrent effect can un-satisfy.** "The last fetch was for the selected day"
  turns false for good when the action starts two fetches and the other one ends last. Counting
  fetches does not repair it: "as many finished as started" holds before the first one starts,
  and again after a stale one overwrote the result. Wait for this request's own result: a
  token the model raises per request, and a result that says which request and which day it
  answers.

  ```swift
  // In the model:  request += 1; let mine = request
  //                Task { loaded = (request: mine, day: day, events: await fetch(day)) }
  guard try await HeadlessWait.untilChanged(
  	timeout: .seconds(15),
  	{ store.request },
  	after: { store.select(day) },
  	until: { store.loaded?.request == store.request && store.loaded?.day == day }
  ) else { throw HeadlessError(.timeout, "the selected day's events did not arrive within 15 s") }
  ```

  A timeout here with the fetches over is the app's bug: an older result replaced the newer.
- **An app that never rests.** "Nothing is in flight" holds at once between two moves of a game
  the computer plays against itself, and never where something always runs. Wait for a named
  result (the move count reached N), not for rest.

The kit does not wait for "the tasks this action started": that needs Task introspection or
swizzling, and it uses neither. [UIKIT.md](UIKIT.md#settling) has the pattern for a control.

## Responses and execution

Every command answers with the whole current screen, so a client never needs a second round trip:

| Field | Meaning |
|-|-|
| `id` | The request's id. |
| `ok` | `true` when there is no `error`. |
| `route` | Where the app is after the command: for an action, where it landed. |
| `state`, `actions`, `context` | The current screen's state, its actions' effective specs (with `problem` on one that does not resolve), and the app's context. |
| `result` | What the handler returned, or the result of `help` or `map`; absent when there is none. |
| `error` | `{"code", "message"}` when the command failed. |
| `execution` | The handler that ran, when one did: `{"action", "origin", "milliseconds"}`. |

`execution.action` is the action that ran; for `goto`, the action it took. `origin` is the route it
ran on, so `origin` and `route` together say where it went. `milliseconds` times the handler's
await only, rounded, including any readiness it awaited and not the session's `settle`. `execution` is present when the handler
failed too. It is absent when no handler ran: `state`, `help`, `map`, `wait`, a `goto` to the
route the app is already on, and a `perform` or `goto` refused before its handler
(`unknownAction`, `invalidDeclaration`, an argument the parameters refuse).

The commands, as `Command` in Swift and on the wire: `help` (the commands, the protocol version
and the wait conditions), `state` (the wire word `actions` is the same command), `map`,
`perform` (`action`, `arguments`), `goto` (`route`) and `wait` (`condition`, `arguments`,
`timeout` in seconds).

## Serving it: HeadlessKitUI

```swift
import SwiftUI
import HeadlessKitUI   // no #if needed: in Release the module is empty

WindowGroup {
	#if DEBUG
	CounterView(counter: counter)
		.headless { counter }
	#else
	CounterView(counter: counter)
	#endif
}
```

```swift
extension View {
	func headless(
		when requested: Bool = HeadlessLaunch.isRequested,
		endpointFile: URL = HeadlessEndpoint.defaultFile,
		onStatus: @escaping @MainActor (HeadlessStatus) -> Void = { _ in },
		application: @escaping @MainActor () throws -> any HeadlessApplication
	) -> some View

	func headless(
		when requested: Bool = HeadlessLaunch.isRequested,
		endpointFile: URL = HeadlessEndpoint.defaultFile,
		onStatus: @escaping @MainActor (HeadlessStatus) -> Void = { _ in },
		settle: @escaping @MainActor () async throws -> Void,
		application: @escaping @MainActor () throws -> any HeadlessApplication
	) -> some View
}

HeadlessServerView(
	appMoves: AppMoves = HeadlessLaunch.current.appMoves,
	endpointFile: URL = HeadlessEndpoint.defaultFile,
	onStatus: @escaping @MainActor (HeadlessStatus) -> Void = { _ in },
	application: @escaping @MainActor () throws -> any HeadlessApplication
)

HeadlessServerView(
	appMoves: AppMoves = HeadlessLaunch.current.appMoves,
	endpointFile: URL = HeadlessEndpoint.defaultFile,
	onStatus: @escaping @MainActor (HeadlessStatus) -> Void = { _ in },
	settle: @escaping @MainActor () async throws -> Void,
	application: @escaping @MainActor () throws -> any HeadlessApplication
)
```

`.headless` returns the view unchanged, or, when `requested`, a `HeadlessServerView` in its
place. Apply it at the composition root, where the application's objects are in reach: when a
model lives in the SwiftUI environment (a SwiftData `ModelContext`, an `@Environment` object), put
the modifier inside the view that reads it, not on the `WindowGroup`. The postfix form writes the
view once:

```swift
RootView(container: container)
	#if DEBUG
	.headless { AppHeadless(container: container) }
	#endif
```

`HeadlessServerView` is the same thing as a view, for an app with a separate headless `App`.
`appMoves` defaults to the launch's `-headlessAppMoves`.

- `application` is synchronous and may throw. It runs once, on the main actor, when the server
  starts, and returns the application to serve. Throw `HeadlessRefusal(_:)` from it to refuse
  serving, for example against a production backend. It is also the place for what the root view
  would have done on appear, such as starting the first load.
- `endpointFile` is where the server publishes `{host, port, token}`; by default
  `HeadlessEndpoint.defaultFile`, `Headless/endpoint.json` in Application Support. An iOS app
  keeps the default. An unsandboxed Mac app passes its own file.
- `onStatus` receives every status change, for the app's own logging.
- The server belongs to the process: it starts the first time the view appears and runs until the
  process ends. A second window shows the same status. The first view's arguments are the ones
  used.

Without `settle`, and with replaced views (or `HeadlessServerView` used directly), the session
reads a response as soon as the handler returns; with live views it awaits that mode's default
([Views: replaced or live](#views-replaced-or-live)). In the first case a handler
whose effect is dispatched to the main queue ends with `await HeadlessWait.mainQueueDrained()`
([HeadlessWait](#headlesswait)). The overloads that take `settle` make a session that awaits it
after every action's handler, before it reads the landing and the screen, so the drain is
written once:

```swift
ContentView(model: model)
	.headless(settle: { await HeadlessWait.mainQueueDrained() }) { AppHeadless(model: model) }
```

A `HeadlessError` that `settle` throws is the action's error as it is, its code kept (a
`timeout`, say); any other error fails the action with `actionFailed` and the text
`settle failed: …`. It does not wait for a `Task` a
handler started; that is `HeadlessWait.untilChanged`, in the handler.

### Views: replaced or live

What `.headless` does with the view it is applied to is the launch's choice, `-headlessViews`
([HeadlessLaunch](#headlesslaunch)); both modifiers take it, and their signatures do not change.

| `-headlessViews` | The view | The session's `settle` when you pass none |
|-|-|-|
| `replaced`, or absent | Discarded: a `HeadlessServerView` stands in its place and nothing of it runs. | None: a response is read as soon as the handler returns. |
| `live` | Kept and mounted; the server view is behind it, hidden. Its `.task`, `.onAppear` and `.onDisappear` run as the model navigates. | Where there is UIKit (iOS), `HeadlessUIKit.settle()`: until no view controller is in transition and no `HeadlessUIView` animation runs, failing with `timeout` after 10 s. On macOS, only `HeadlessWait.mainQueueDrained()`: no transition is observed and there is no timeout. |

A `settle:` you pass is the session's in both modes. The mode is read only when the modifier's
`when` is true; `HeadlessServerView` used directly is always the status line. `HeadlessKitUI`
links `HeadlessKitUIKit` for that wait, so an app that links the first needs nothing more.

So the guarantee that a pop's or a dismissal's `.onDisappear` shows in that command's response
holds on iOS only. On macOS the response can come first: pass a `settle:` that awaits your own
readiness, or have the scenario `wait` for a condition.

In `live`, handlers only change the model: calling a lifecycle body from a handler, or from the
`application` closure, runs it twice. On iOS each navigating command takes the transition's time,
about 0.5 s. View `@State` stays out of the adapter's reach, and a screen covered by a push runs
`.onAppear` and `.task` again on the pop back. The SwiftUI guide’s
[Keep the views](SWIFTUI.md#keep-the-views--headlessviews-live) has the full list, with what
was not tested.

`HeadlessStatus` is what the view shows, one line. It is one type for both in-app products,
declared in `HeadlessKitTransport`; `HeadlessKitUI.HeadlessStatus` and
`HeadlessKitUIKit.HeadlessStatus` are type aliases of it, so `import HeadlessKitUI` or
`import HeadlessKitUIKit` alone reaches it:

| Case | Meaning |
|-|-|
| `.starting` | The server is starting. |
| `.listening(HeadlessEndpoint)` | Serving. The line names host and port, never the token. |
| `.refused(String)` | `application` threw a `HeadlessRefusal`. Final. |
| `.failed(String)` | `application` threw another error, the server did not start, or it stopped after listening. Final. |

**What the host sees of a refusal.** When the status becomes `.refused` or `.failed`, the view
(and `HeadlessUIKit.serve`) writes `status.json` beside the endpoint file: `{"status": "refused"`
or `"failed", "reason": "…"}`, readable only by its owner, never the token. It is removed when
the next launch starts and by `HeadlessServer.stop()`. The `headless` tool reads it while it waits
for the app and stops at once with the reason. An app that runs `HeadlessServer` itself publishes
no such file.

## Serving it: HeadlessKitUIKit

A UIKit app keeps its views and calls one function once its window exists:

```swift
import HeadlessKitUIKit   // under #if DEBUG

HeadlessUIKit.serve { try AppHeadless(window: window) }
```

| Member | What it does |
|-|-|
| `HeadlessUIKit.serve(when:appMoves:endpointFile:onStatus:application:)` | Starts the process's one server when the launch asked for headless mode, keeps it for the process's life, reports `HeadlessStatus` to `onStatus` (by default it prints the line), and honors `HeadlessRefusal`. Its session awaits `settle` after each action's handler. |
| `HeadlessUIKit.settle(in:timeout:)` | Waits until the blocks already on the main queue have run, no view controller is in transition and no `HeadlessUIView` animation is running, on two samples a main-queue turn apart. Throws `timeout` when one still is after `timeout`; it cannot pre-empt work that is blocking the main queue. |
| `HeadlessUIView` | `UIView`'s `animate(withDuration:…)` and `transition(with:…)` class methods with their labels and defaults, each animation counted until its completion has run, for `settle`. Reached through an app alias that is `UIView` in Release ([UIKIT.md](UIKIT.md#counted-animations)). |

[UIKIT.md](UIKIT.md) has the full declarations, where to call `serve`, how to derive the route
from view controllers, what an action calls for each control, and what `settle` does not wait for.

A UIKit app that hosts SwiftUI views is served by `serve` alone, and links only `HeadlessKit` and
`HeadlessKitUIKit`. `serve` and `.headless` start the same one server: the first to start
serves, and the other is ignored, with one line on the console, so an app uses one of them
([UIKIT.md](UIKIT.md#a-uikit-app-that-hosts-swiftui-views)). `-headlessViews` changes nothing
under `serve`, which keeps every view.

## HeadlessServer

The loopback JSON Lines server that `HeadlessServerView` and `HeadlessUIKit.serve` run. Use it
directly only when neither fits; a UIKit app uses `HeadlessUIKit.serve`:

```swift
let server = HeadlessServer(
	session: HeadlessSession(application: counter, appMoves: HeadlessLaunch.current.appMoves),
	endpointFile: HeadlessEndpoint.defaultFile,
	onTermination: { error in log("headless server stopped: \(error)") }
)
let endpoint = try await server.start()
```

`start()` binds an ephemeral port on 127.0.0.1, publishes the endpoint file (readable only by its
owner) and returns the endpoint. Concurrent and repeated calls share one listener. The listener
has 10 seconds to become ready, including any time spent waiting for the network. If that limit
expires, `start()` throws a `HeadlessTransportError` of kind `.timeout` and publishes no endpoint.
`stop()` closes every connection and removes the file. If a listener that was ready fails or
the system cancels it, the server closes its connections, removes the endpoint file and calls
`onTermination` once. An explicit `stop()` skips this callback. The server does not retry.
`HeadlessServerView` reports a listener failure as `.failed`.

`HeadlessSession` runs the commands, one at a time. It has two initializers:

```swift
HeadlessSession(application: any HeadlessApplication, defaultWaitTimeout: Duration = .seconds(30),
	pollInterval: Duration = .milliseconds(50), appMoves: AppMoves = .oneHop)
HeadlessSession(application: any HeadlessApplication, defaultWaitTimeout: Duration = .seconds(30),
	pollInterval: Duration = .milliseconds(50), appMoves: AppMoves = .oneHop,
	settle: @escaping @MainActor () async throws -> Void)
```

`settle` is awaited after an action's handler returns, for `perform` and for the action `goto`
takes, before the session reads where the app landed and what it shows. It is the place for an
app whose handlers start work that finishes a moment later:
`HeadlessSession(application: app, settle: { await HeadlessWait.mainQueueDrained() })`. It is not
awaited when the handler throws, nor for a command that runs no handler (`state`, `help`, `map`,
`wait`). A `HeadlessError` it throws is the command's error; any other becomes `actionFailed`
(`settle failed: …`). Without `settle`, the first initializer, the session reads at once, as 1.0.0
did.

`settle` runs inside the session's serialized queue, as part of the command that is waiting for
it. It must read the application directly and never send the same session a command, through
`handle` or an `InProcessDriver`: that request would queue behind the command waiting for the
hook, and neither would finish.

## HeadlessLaunch

How the process was launched, read from its arguments. It is declared in `HeadlessKit`:

- `-interface headless` asks for headless mode; `-interface ui`, or none, is the UI. The last one
  wins.
- `-headlessAppMoves oneHop|off` sets `AppMoves`, read only in headless mode; absent is `oneHop`.
- `-headlessViews replaced|live` sets `HeadlessViews`, read only in headless mode; absent is
  `replaced`. The last one wins. `live` keeps a SwiftUI app's views mounted beside the server
  ([Views: replaced or live](#views-replaced-or-live)). The `headless` tool does not set it: pass
  it in a launch block's `arguments`.

```swift
public struct HeadlessLaunch: Equatable, Sendable {
	public var isRequested: Bool
	public var appMoves: AppMoves          // .oneHop, the default, or .off
	public var views: HeadlessViews        // .replaced, the default, or .live
	public static let current: HeadlessLaunch
	public static var isRequested: Bool { get }
	// … the initializers and `arguments`, in the table below
}

/// What a SwiftUI app's `.headless` does with the views it is applied to: `-headlessViews`.
public enum HeadlessViews: String, Equatable, Sendable {
	/// A status line stands in the views' place and nothing of them runs. The default.
	case replaced
	/// The views stay mounted and the server runs beside them.
	case live
}
```

An adapter that serves both modes branches on the launch's, `.replaced` or `.live`:

```swift
if HeadlessLaunch.current.views == .live {
	// The view's own .task loads: the handler only changes the model.
} else {
	await library.load()    // .replaced: no view runs, so the handler does what .task would
}
```

`HeadlessLaunch.current.views` is `.replaced` in a UI launch too: the argument is read only in
headless mode, so read it where the adapter runs, not to decide whether the app is headless.
That is `HeadlessLaunch.isRequested`. Under `HeadlessUIKit.serve` it reports the argument and
changes nothing, since a UIKit app keeps its views either way.

| Member | Meaning |
|-|-|
| `HeadlessLaunch.current` | This process's launch, read once. A malformed `-interface`, `-headlessAppMoves` or `-headlessViews`, or headless mode in an XCTest host, stops the process with the reason (`fatalError`): a run on a misread configuration would pass or fail for the wrong reason. |
| `HeadlessLaunch.isRequested` | `current.isRequested`: whether this process runs headless. |
| `isRequested`, `appMoves`, `views` | The launch's facts. `init(isRequested:appMoves:)` makes one with replaced views; `init(isRequested:appMoves:views:)` names the mode. |
| `arguments` | The launch arguments that ask for this launch, as a host passes them; `[]` for a UI launch. |
| `init(arguments:environment:)` | Reads a launch, throwing `HeadlessRefusal` where `current` stops. |

Use `HeadlessLaunch.isRequested` to substitute what nobody can answer headless, such as a system
permission prompt, a clock the adapter must control, or a backend: under `#if DEBUG`, at the
composition root, before the app builds the objects that use the dependency and before their
first use. That is the `App`'s `init` in a SwiftUI app with one `App`, and the function that
builds the dependencies in an app with a container. In a UIKit app it is
`application(_:didFinishLaunchingWithOptions:)` (or `willFinishLaunchingWithOptions`) when the
root view controller's view has not loaded yet, which a storyboard app should verify; see
[UIKIT.md](UIKIT.md#substitute-dependencies), which names `URLProtocol.registerClass` for the
network.

## Driving it in-process: InProcessDriver

`InProcessDriver(session:)` drives a session in the same process, with no transport, for a unit
test of the adapter:

```swift
@MainActor
func testStepIsRefusedOutsideItsRange() async throws {
	let driver = InProcessDriver(session: HeadlessSession(application: Counter()))
	_ = try await driver.send(.goto("settings"))
	let refused = try await driver.send(.perform(action: "set-step", arguments: ["value": 0]))
	XCTAssertEqual(refused.error?.code, .invalidArgument)
	let set = try await driver.send(.perform(action: "set-step", arguments: ["value": 3]))
	XCTAssertEqual(set.state.value(at: "/step"), 3)
}
```

`send(_:)` throws only when the app cannot be reached; a refused command is a `Response` whose
`error` is set. `HeadlessClient` (`HeadlessKitTransport`) is the same `HeadlessDriving` over the
socket: `connect()`, `send(_:)`, `close()`. A `ScenarioRunner` takes an `InstallationLauncher`
that returns either.

**How long the client waits.** `HeadlessClient(endpoint:requestTimeout:)` bounds every wait of
every exchange: for the connection, for the hello to be written and answered, for the request
to be written, and for the response. Each wait has the whole limit, so an exchange that has to
connect first can take a few times the limit at most. `requestTimeout` defaults to 660 s, the
session's longest `wait` (`HeadlessSession.maximumWaitTimeout`, 600 s) and a minute, so a
`wait` at the ceiling still ends in the app, with a response. `send(_:timeout:)` gives one
command its own limit instead, and `connect(timeout:)` the handshake alone, for a launcher with
a deadline of its own. `send(_:deadline:)` takes a `ContinuousClock.Instant` and gives the queue,
connection, handshake, request and response one shared budget. If the deadline expires in the
queue, the command times out in `.sending` without sending anything or disturbing the active
exchange. A nonpositive limit or an expired deadline fails immediately.

```swift
let client = HeadlessClient(endpoint: endpoint)
let response = try await client.send(.perform(action: "save", arguments: [:]), timeout: .seconds(30))
```

When a socket operation times out, `send` throws `HeadlessTransportError` with the kind `.timeout`
and closes the connection. The next call reconnects. Its `phase` says which wait did not end:
`.connecting`, `.handshake`, `.sending` (the peer stopped reading) or `.response`; only the
last means the command reached the app. `.timeout` also means **the app did not close the
connection**: the process is alive and silent. Its main thread may be blocked, since the app
answers there, or, for `.response`, the command's handler may still be awaiting something. An
app that exited is `.closed` or `.connectionFailed` instead, at once. The `headless` tool applies its step timeout
this way and adds how to sample the app
([An app that does not answer](CLI.md#an-app-that-does-not-answer)).

For [live events](AUTOMATION.md), `HeadlessClient.watch(_:timeout:receive:)` applies its timeout
to each connection and handshake operation. After subscription there is no idle timeout.
Cancel the task to end a quiet watch.

## Moves

What an action declares can happen after it, and how the session holds it to that.
[moves.md](moves.md) is the design note: why the model has this shape, the acceptance rule as a
formula, and its known limits.

### Outcomes

An action declares an **outcome set**: every way it can end. `ActionOutcome` is one way:

| Outcome | The app |
|-|-|
| `.stays` | stays on the route the action ran on. |
| `.stays(when: "…")` | stays, under that condition. |
| `.route(r)`, `.route(r, when: "…")` | lands on `r`, a `Route` or a `RawRepresentable<String>` such as `CounterRoute.settings`. |

The condition is one line for people and the map's graph; no rule reads it. An outcome's
**target** is its route, or the action's own route for `.stays`, and every rule compares targets:
`.stays` and `.route(<own route>)` are the same target, and one set may not hold both.

### Two places to declare, one at a time

A declaration lives in exactly one place.

**Inline**, when the map has no catalog, which includes an app with no map. The spec travels with
the handler:

```swift
HeadlessAction("increment", summary: "Add the step.") { … }   // stays
HeadlessAction("open-settings", summary: "Show the settings.",
			   outcomes: [.route(CounterRoute.settings)]) { … }
```

**In the catalog**, when the map has one. Each `RouteDeclaration` lists its `actions`, and the
screen references each entry by name. This is CounterApp's settings screen and its map:

```swift
var navigationMap: NavigationMap {
	NavigationMap(routes: [
		RouteDeclaration(route: CounterRoute.counter, summary: "The count and its buttons.", actions: CounterScreen.catalog),
		RouteDeclaration(route: CounterRoute.settings, summary: "The step, in a sheet.", actions: SettingsScreen.catalog)
	])
}

struct SettingsScreen: HeadlessScreen {
	// route, state() …
	static let catalog: [ActionSpec] = [
		ActionSpec("set-step", summary: "How much increment adds, 1 to 10.",
				   parameters: [ParameterSpec("value", .integer, minimum: Double(Counter.steps.lowerBound), maximum: Double(Counter.steps.upperBound))]),
		ActionSpec("done", summary: "Close the settings.", outcomes: [.route(CounterRoute.counter, when: "Done closes the sheet.")])
	]

	func actions() -> [HeadlessAction] {
		[
			HeadlessAction("set-step") { [counter] arguments in … },
			HeadlessAction("done") { [counter] _ in
				counter.closeSettings()
				return nil
			}
		]
	}
}
```

The catalog is **map-wide**: every `RouteDeclaration` has `actions`, or none has. `actions: []`
says the route offers no actions; `nil`, the default, says the map has no catalog. On the wire
an absent `actions` is omitted and an empty one is `[]`. A map that mixes the two has a problem.
The arrays are ordinary Swift values: a screen type can keep its entries beside its handlers, as
CounterApp does, and two routes can share one array.

Choosing: inline is less to write. A catalog makes the map the app's inventory of actions, staying
ones included: `headless test --lint` checks the scenarios' actions and arguments against it,
`headless test --coverage` measures which entries the scenarios ran, and the map file carries
every action.

**`narrowedTo:`** is a live refinement of a catalog entry: a non-empty subset, by target, of the
entry's outcomes that holds right now. It never widens the entry. An outcome given without a
`when:` keeps the entry's condition for that target, so the response still says when it applies;
one given with its own words keeps those. An action whose entry lists
several outcomes can narrow to one when the screen knows which, and `goto` can then take it:

```swift
// Its entry: outcomes: [.route(SyncUpsRoute.record), .route(SyncUpsRoute.speechDenied), .route(SyncUpsRoute.speechRestricted)]
HeadlessAction("startMeeting", narrowedTo: authorized ? [.route(SyncUpsRoute.record)] : nil) { … }
```

### ActionSpec

```swift
ActionSpec(_ name: String, summary: String, parameters: [ParameterSpec] = [],
	outcomes: [ActionOutcome] = [.stays])
```

What a client sees of an action, in every response's `actions`: its **effective spec** (below),
never the handler. On the wire:

| Field | Meaning |
|-|-|
| `name`, `summary`, `parameters` | As declared. |
| `outcomes` | Each outcome as `{"to": "<route>"}` or `{"stays": true}`, with `"condition"` when it is not empty. In Swift, `outcomes` is `nil` only when decoded from a peer older than 1.0.0: unknown, never read as `.stays`. |
| `navigatesTo` | A projection for older peers, sent only when `outcomes` is exactly one `.route`. In Swift, a computed property. A map file's catalog entries leave it out. |
| `problem` | Present only on an offered action whose declaration does not resolve: why. The session refuses that action until the adapter is fixed. |

An offered action that does not resolve is still listed, so the failure shows before anyone
performs it: with its inline spec or its catalog entry, or, when it has neither, as
`{"name", "summary": "", "parameters": [], "outcomes": []}`, each with `problem`. A client older
than 1.0.0 sees no destination for an action with several outcomes, and no constraints; the
session still enforces both.

### RouteDeclaration and NavigationMap

```swift
NavigationMap(routes: [RouteDeclaration])
RouteDeclaration(route: Route, summary: String, actions: [ActionSpec]? = nil, appMoves: [ActionOutcome] = [])
```

`route` also takes a `RawRepresentable<String>`. `appMoves` are the moves the app makes on its own
from this route, each a `.route(_:when:)`: launching to home once loaded, a prompt it raises by
itself.

`transitions` is a projection, never authored: one `TransitionDeclaration(action:to:condition:)`
per route outcome of each catalog entry (`.stays` is no edge; a `.route` to the route itself is
one), then one action-less edge per app move. The `map` result and the map file send it, the
shape every peer of protocol version 1 reads. Without a catalog the map holds no action edges, so
the `map` result and the dot graph show routes and app moves only; the live screen's actions, with
their outcomes, are in every response.

A non-empty map also makes `goto` and `wait route` refuse a route it does not declare
(`invalidArgument`), sends the route names in the handshake so a scenario run checks its routes
before its first step, and fills the `map` result. Without a map, `exec map` answers `routes: []`,
and nothing is checked against routes; each action is still held to its outcomes.

### Problems: invalidDeclaration

`NavigationMap.problems` lists what is wrong with the declaration itself, one message each; it is
empty for a valid map. Assert it is empty in a unit test:

```swift
@MainActor
func testNavigationMapHasNoProblems() {
	XCTAssertEqual(Counter().navigationMap.problems, [])
}
```

A problem is a route declared twice; a mixed catalog; an action declared twice on one route; an
entry with no outcomes, or with two outcomes of one target; an outcome or an app move to a route
the map does not declare; `.stays` among app moves; or a parameter declared twice, or with a
constraint that cannot apply ([ParameterSpec](#parameterspec)).

While the map has problems, or carries action edges read from a map file older than 1.0.0
([the map file](#the-map-command-and-the-checked-in-map-file)), every `perform` and `goto` fails
with `invalidDeclaration` (`the navigation map is invalid: …`). `state`, `help`, `map` and `wait` still work, and the `map` result
lists the problems.

Before anything uses a live action, the session resolves it to its **effective spec**: its inline
spec, or its catalog entry, narrowed when it says `narrowedTo:`. The response's `actions`, argument
validation, `goto` and the landing check all use that spec. Resolution fails with
`invalidDeclaration`, each message starting with the action and its route:

| Map | Live action | Message |
|-|-|-|
| no catalog | a reference | `'next' on 'record' references the catalog, but the app declares none` |
| a catalog | inline | `'next' on 'record' declares its spec inline, but the app has a catalog: reference its entry` |
| a catalog | a reference with no entry | `'next' on 'record' has no catalog entry (catalog: end, tick)` |
| a catalog | `narrowedTo:` outside the entry | `'next' on 'record' narrows to 'syncUp', which the entry does not declare` |

An empty `narrowedTo:`, or an inline spec with problems of its own (checked like a catalog entry,
its routes against the map when there is one), fails the same way. A wait condition whose
parameters have problems fails `wait` with `invalidDeclaration` too. A `perform` is refused before
any handler runs: no effect, and no `execution`.

### Where an action may land

`perform` does this, in order, before the handler runs:

1. Find the action on the current screen (`unknownAction`).
2. Refuse a map with problems, then resolve the effective spec (`invalidDeclaration`).
3. Validate the arguments against its parameters (`invalidArgument`).
4. Snapshot the routes it may land on.

The accepted routes are the outcome set's targets, plus one hop of the app's own moves: the
targets of the `appMoves` declared on those routes, when the map is not empty and `AppMoves` is
`.oneHop`. The route the action ran on is accepted only when the set declares it (`.stays`, or a
`.route` to itself), even when an app move leads back there. The formula is in
[moves.md](moves.md#the-sessions-acceptance-rule).

After the handler returns, the session awaits its `settle`, when it has one
([HeadlessServer](#headlessserver)), then reads `currentScreen().route`. A handler that throws is
not checked: its error is the answer. A landing outside the accepted routes fails the command with
`undeclaredTransition`, after the handler's effect: the response shows where the app landed, and
the message says what was accepted and which declaration would accept it:

```
'tick' on 'meeting/record' landed on 'syncUps'; declared: stays, syncUp; accepted after the app's own moves: none; if the app may do this, add .route("syncUps") to the outcomes of 'tick' on 'meeting/record'
```

Without a map, the moves part reads `none (no navigation map)`; with `AppMoves.off`,
`none (app moves off)`. A landing on a route a non-empty map does not declare ends with
`declare route 'X' in the map, then add .route("X") to the outcomes of 'x' on 'r'`.

A landing on the route the action ran on reads differently. The action declared only moves and
none happened, so the declaration is usually right and the handler is not:

```
'open-filter' on 'commits' landed on 'commits'; declared: filter; accepted after the app's own moves: none; the move did not happen: the app is still on 'commits'. Either the handler's navigation had no effect, or the handler returned before it finished (await it, or settle). If staying is a real outcome, add .stays to the outcomes of 'open-filter' on 'commits'
```

Check the handler first: a call that did nothing (UIKit's `present` from a controller outside the
window), or navigation that finishes after the handler returns. Add `.stays` only when staying
is a real outcome.

The hop comes from `AppMoves`. `.oneHop`, the default, adds one hop, never a chain. `.off` adds
nothing, so only what the action declares is accepted: a map audit, where every failure is a
missing declaration or a race the hop would have absorbed. Set it with `headless up --app-moves
off` or `headless test --app-moves off` (the launch argument `-headlessAppMoves off`), or
`HeadlessSession(appMoves:)`. The default run is the gate.

### goto

`goto <route>`, in order:

1. A route the map does not declare: `invalidArgument`.
2. A map with problems: `invalidDeclaration`.
3. Already on the route: nothing runs, and it succeeds.
4. Any action the current screen offers that does not resolve: `invalidDeclaration`
   (`Cannot go to '<route>': …`). `goto` never acts on an incomplete picture: the failed action
   might also lead there.
5. Exactly one offered action whose effective outcomes have the single target `route`, and whose
   parameters are all optional: it runs under the rules above, with no arguments.
6. Otherwise `unreachable`, `Cannot go to '<route>': ` and the reason: several actions lead there;
   the one that does `needs arguments`; no action leads there; or an action with that route among
   others, `'startMeeting' may lead there but can also land on syncUp/speechDenied,
   syncUp/speechRestricted; use perform`.

It is one hop: it never chains actions. An action whose entry lists several outcomes is reachable
by `goto` when the screen narrows it to one with `narrowedTo:`.

### The map command and the checked-in map file

`map` answers the declaration marked against the present. Each route has `route`, `summary`,
`current`, its `transitions`, and, when the map has a catalog, its `actions`. On the current route
a transition is `open` when `goto` would take it now: its target is another route, the screen
offers its action, the action's effective outcomes have exactly that single target, it has no
required parameter, and no other offered action qualifies for the same route. It is `available`
when the screen offers the action and it can land there, but `goto` would not take it (other
outcomes, a required parameter, two candidates, or a target that is the current route itself,
where `goto` returns without running anything): use `perform`. Both marks assume a valid declaration; `goto` refuses everything while
`problems` is not empty. `undeclared` lists, as
`{action, to}`, each outcome of the current screen's actions to a route the map does not declare;
it is empty without a map.
`problems` lists the map's own problems, then one line per action on the current screen that does
not resolve.

`headless test` and `headless test --lint` check scenarios against a checked-in copy of the map,
named by `headless.json`'s `map` key: routes always, and actions and arguments when it has a
catalog ([docs/SCENARIOS.md](SCENARIOS.md#the-static-check)). Produce it from the running app,
without the live fields:

```sh
swift run --package-path <kit> headless up
swift run --package-path <kit> headless exec --format declaration map > HeadlessMap.json
swift run --package-path <kit> headless down
```

Regenerate it whenever the adapter's map changes. Its catalog entries carry no `navigatesTo`: the
outcomes say it, and a peer older than 1.0.0 ignores `actions`. One that is present is
ignored.

A map file written by a release candidate before 1.0.0 still reads, as a map without a catalog
whose action edges are kept as written, so a host's route checks accept it. An app must not serve
such a map: the session cannot hold a landing to an edge no outcome set holds, so `perform` and
`goto` fail with `invalidDeclaration` and the `map` result lists it among its `problems`.
`NavigationMap.problems` does not.

### Behavior changes after 1.0.0

No Swift API breaks. What an adopter of 1.0.0 can notice:

- `open` in the `map` result is narrower: 1.0.0 marked a transition `open` when the action had
  that single outcome, also when `goto` would refuse it (a required parameter, a second
  candidate). Such a transition is now `available`.
- `undeclaredTransition` for a landing on the action's own route says the move did not happen,
  instead of leading with `add .stays`. A scenario that matches the old text needs the new one.
- `actionFailed` carries a `LocalizedError`'s description; 1.0.0 sent `String(describing:)` for
  every error.
- `headless exec` prints the same JSON object with its members in a reader's order, `actions`
  last; `headless test` keeps a successful build's output quiet; and `test --lint` reports every
  finding of a file at once and is stricter about `goto` and landings
  ([SCENARIOS.md](SCENARIOS.md#the-static-check)).

### Behavior changes in 1.0.0

Against the release candidates before it, for an adapter written for one of them:

- **An action that declares no outcomes now stays, also in an app without a map**; before, it was
  not checked there. If the app moves, the action fails with `undeclaredTransition`, and the
  message names the declaration to add. Migration: `navigatesTo: "x"` becomes
  `outcomes: [.route("x")]`; a moving action without `navigatesTo` lists its outcomes.
- An action may land on the route it ran on when it declares that (`.stays`, or a `.route` to
  itself); before, a declared self-edge failed once a map existed.
- One declaration per action: before, `navigatesTo` silently overrode the map's edges for the
  same action, and a staying-or-moving action could not be declared.
- `goto` takes an action whose effective outcomes have the single target, in either place a
  declaration lives; before, it read only `navigatesTo`.
- An offered action whose declaration does not resolve, or any action while the map has problems,
  is refused with the new `invalidDeclaration` before its handler runs.

| Before 1.0.0 | 1.0.0 |
|-|-|
| `HeadlessAction(..., navigatesTo: x)` | `HeadlessAction(..., outcomes: [.route(x)])`, or a catalog entry |
| an action with map edges and no `navigatesTo` | the edges' targets as its outcome set |
| `TransitionDeclaration(action: nil, to: x, condition: c)` | `appMoves: [.route(x, when: c)]` |
| `RouteDeclaration(..., transitions:)` | `RouteDeclaration(..., actions:, appMoves:)` |
| `ActionSpec(name:summary:parameters:navigatesTo:)` | `ActionSpec(_:summary:parameters:outcomes:)` |
| `action.spec` | `action.name`; the effective spec is what the session's responses list |
| a hand-written check of what the UI cannot send (a stepper's range, a picker's cases) | `ParameterSpec(..., allowed:)`, `minimum:`, `maximum:`; a rule of the app's stays in the app ([Errors](#errors)) |
