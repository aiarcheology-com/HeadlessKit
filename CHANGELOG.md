# Changelog

This project follows [Semantic Versioning](https://semver.org). From 1.0.0 on, only a major
version breaks the Swift API. The wire protocol has its own version, `HeadlessProtocol.version`:
every 1.x release speaks version 1.

## Unreleased

- **Simulator templates.** A new device, and one a fresh launch resets, is cloned from a template
  per project, runtime and device type that has been through first boot once: about a minute of
  first boot per launch is skipped, with every clone still a device of its own. Only devices the
  tool recorded making are reused or deleted. A fresh launch replaces the device (new UDID) and
  falls back to erasing on any failure before the used device is deleted;
  `HEADLESS_SIMULATOR_TEMPLATES=0` creates and erases in place. See
  [Automation](docs/AUTOMATION.md#simulator-templates).
- Allow the loopback listener to recover while waiting for the network during startup.
  Startup times out if the listener is still unavailable after 10 seconds.
- Omit rejected text from argument validation errors and mask environment data in
  scenario failure messages and saved response strings.
- Check pointers and capture references before `run` and MCP execute attached scenarios.
- Preserve explicit JSON null results across the wire and enforce the 4 MiB line limit
  regardless of how the network splits a line or its terminator.
- **Shorter adapters.** `HeadlessAction("increment", summary: …) { counter.increment() }`: an
  inline or catalog action whose body takes no arguments and returns no result. `JSONValue(n)`
  for any integer or floating-point number, `Bool` or `String`, and `try JSONValue(encoding:)`
  for any `Encodable`. Additive: every existing call compiles as before.
- **iOS 16 apps can adopt the kit.** The package's iOS floor is 16.0 (was 17.0); macOS stays 14.
  Serving needs iOS 17 (Observation) at run time: below it `.headless` shows the view as it is
  and `HeadlessUIKit.serve` does nothing, and every Simulator the tool creates runs newer.
  `HeadlessServerView` is `@available(iOS 17.0, *)`. CI builds the app-facing products for the
  iOS Simulator at the floor (`scripts/check-ios-floor.sh`).
- **`headless init`** sets an app up for its first run: `headless.json` from the Xcode project
  and scheme, a device prefix of its own, a smoke scenario, a starter adapter under `#if DEBUG`
  and `.build/` in `.gitignore`. `--project`, `--scheme`, `--force`. It never replaces a source
  file or a scenario.
- **`headless doctor`** checks the machine and the app before a run: Xcode, iOS Simulator
  runtimes, `headless.json`, which targets link the kit, deployment targets in every
  configuration, lint phases that would see `.build`, kit API used outside `#if DEBUG` and
  `.gitignore`. It reads only, works without a `headless.json`, and exits non-zero on a `FAIL`.
- **View probes (proposal, experimental).** `HeadlessKitProbes`: `headlessRoute`, `headlessState` and
  `headlessAction` on any SwiftUI view, written inline with no `#if DEBUG`, and
  `.headlessProbes(fallback:)` to serve them, with live views. An app whose state lives in view
  `@State` gets a headless screen without moving it into models; an adapter can be merged in.
  The markers compile to nothing in Release. See docs/proposals/VIEW-PROBES.md.
- Drive a running app with MCP tools, observe live events, transfer files, record commands
  and replay a scenario. Attach to a local Mac app or, experimentally, a physical iOS device.
- Isolate Simulator sessions by name or use `--session auto` for disposable devices.
  Configure media, location, appearance and locale, and check required capabilities at launch.
  See [Automation](docs/AUTOMATION.md) for examples.
- Escape literal scenario placeholders with `$${`. A failed best-effort relaunch no longer
  hides required cleanup failures.
- A client deadline now includes time spent waiting for earlier requests.
  Integer arguments must be between −9,007,199,254,740,991 and 9,007,199,254,740,991.
  Pass larger identifiers as strings.

## 1.3.0 (2026-10-03)

Follow-ups from testing 1.2.0 in sample apps. No breaking changes. Wire protocol version 1.

**Added**

- **`HeadlessUIView`** in `HeadlessKitUIKit`: `UIView`'s `animate(withDuration:animations:)`,
  `animate(withDuration:animations:completion:)`,
  `animate(withDuration:delay:options:animations:completion:)`, the
  `usingSpringWithDamping:initialSpringVelocity:` spring and
  `transition(with:duration:options:animations:completion:)`, with their labels and defaults and
  a non-escaping animations block (as `UIView` from the iOS 27.2 SDK on), each animation counted
  until its completion has run. `HeadlessUIKit.settle`, and with it the
  live views' default settle, now also waits until no counted animation runs, within its
  timeout; a chain started in a completion is never read as idle. The app reaches the type
  through one alias of its own that is `UIView` in Release (`#if DEBUG … typealias CountedView =
  HeadlessUIView #else typealias CountedView = UIView #endif`), so its call sites need no `#if`
  and a Release build still carries nothing of the kit. It replaces the recipe in
  docs/UIKIT.md. `UIKitCounterApp`'s `add` now animates its label in a chain whose second
  completion raises a counter, and its scenario reads both in the same response; a completion
  UIKit never calls leaves the count raised for the rest of the process.
- **`test --lint` warns on a `goto` only an action with several targets can take**: the run
  refuses such a `goto` as `unreachable` unless the screen narrows the action with
  `narrowedTo:`, which no scenario or map file shows. A warning, never a failure; it needs a
  map with a catalog.
- **`headless build` and `test` warn before building** when a package checkout under the build
  command's `-derivedDataPath` (or `-clonedSourcePackagesDirPath`) has modified tracked files,
  as an app's `swiftlint --fix` phase left about 80 in one adoption. The path is read from the
  argv the build runs, `{destination}` resolved. The look (`git --no-optional-locks status`) has
  2 s in all: a `git` still running then is terminated, a line says what was not looked at, and
  the build goes ahead, as it does after any warning.

**Docs**

- The warning to keep lint and format tools out of `.build` moved from Quick start into Install.
- README: a seeded random number generator beside the clock advice, and, where an adopter
  decides, what an all-`@State` SwiftUI app costs (about 1,100 lines of state moved for 14
  routes in one adoption).
- The "device is still settling" launch retry stays. No readiness signal was found that removes
  it: waiting for SpringBoard's startup notification left 4 retries in 10 fresh launches,
  against 6 in 10 without (`SimulatorSettling`).

## 1.2.0 (2026-10-02)

Improvements for common integration problems, including UIKit apps that host SwiftUI.
Every earlier signature is unchanged, and new parameters come as overloads. Wire protocol
version 1. A `headless.json` or a scenario that uses a new key is refused by an older tool, as
any unknown key is.

**Added**

- **A project-wide launch block.** `headless.json` takes `"launch"`, the same shape as a
  scenario's block (`arguments`, `environment`, `stage`), and every launch starts from it: `up`,
  `up --launch`, each scenario installation, relaunches. A field the scenario's block leaves out
  is the project's; a field it has replaces the project's whole, `[]` and `{}` included, so
  `"stage": {}` opts a scenario out of the fixtures. The block is checked when `headless.json`
  is read, before a build. `up` prints the block the launch used as `launch`, with `environment`
  as the variables' names only.
- **`HeadlessWait.untilChanged(timeout:pollInterval:_:after:until:)`**: reads a value, runs a
  trigger, and waits until the value differs and a completion holds. For a control that starts a
  `Task`: a condition that already held from the last attempt no longer passes. The value must
  be specific to the operation and stay changed (an attempt counter, not `isLoading`). Waiting
  for "the tasks this action started" stays refused: it needs Task introspection.
- **`settle:` on the SwiftUI entries.** `.headless(when:endpointFile:onStatus:settle:application:)`
  and `HeadlessServerView(appMoves:endpointFile:onStatus:settle:application:)` make a session
  that awaits `settle` after each action's handler, as `HeadlessUIKit.serve` always did. The
  overloads without it are unchanged.
- **`-headlessViews live`** keeps a SwiftUI app's views mounted and serves beside them, so their
  own `.task`, `.onAppear` and `.onDisappear` run when the model navigates and the adapter stops
  re-enacting them. It is a launch argument (`"launch": {"arguments": ["-headlessViews", "live"]}`),
  read into `HeadlessLaunch.views` (`HeadlessViews.replaced`, the default, or `.live`); the
  `.headless` call site and both its signatures are unchanged, and
  `HeadlessLaunch(isRequested:appMoves:views:)` is an added initializer. A live session without
  a `settle:` of its own awaits `HeadlessUIKit.settle()`, so `HeadlessKitUI` now links
  `HeadlessKitUIKit`; a navigating command takes the transition's time, about 0.5 s. Handlers
  must not call lifecycle bodies in this mode, and view `@State` stays unreadable. The transition wait and
  its 10 s timeout are iOS's; on macOS the live default only drains the main queue. README
  "Keep the views" lists the conditions and what was not tested.
- **Two recipes, no API.** README "When the state is in the views" now covers a
  `FetchDescriptor` shared by `@Query` and the adapter, focus kept as intent in the model, and
  typed destinations, and says plainly that the kit extracts no view state in either views mode.
  README "More than one position" and docs/moves.md say how a tab bar, per-tab stacks, sheets
  and a split view fit one flat route: the other positions in `context()`, `narrowedTo:` for
  the screen a pop uncovers, shared routes for identical destinations. A wildcard "whatever is
  underneath" outcome stays refused.
- **`exec wait route <name>`**, short for `exec wait route route=<name>`, which still reads.
- **`ParameterSpec(…, minLength:)`** for a `string` parameter: the fewest Swift `Character`s it
  accepts, nothing trimmed. The session refuses a shorter value with `invalidArgument` before
  the handler, and `test --lint` refuses a literal one when the map has a catalog. On the wire
  it is `"minLength"`, dropped by a client that cannot read it; a map file must read it whole.
  Regenerate a checked-in map after adding one, as after any declaration change.
- **Deep links.** A scenario step `{"openURL": "shell://reset-password?token=${t}"}` and the
  command `headless open <url>` hand a URL to the installation's device with `simctl openurl`,
  so the app's own `onOpenURL` or scene delegate receives it and the adapter needs no action.
  For a running app only: the step and the command first check that the app answers, and a link
  that would start the app is refused. `InstallationLauncher` gains
  `openURL(_:installation:)`, with a default implementation that fails the step as unsupported,
  and `Step` an initializer that takes `openURL`. Every message names the link as written (`${…}`
  unresolved) with its query values and fragment replaced by `…`, a launcher's or `simctl`'s
  own error text included. The running check is not atomic with the delivery: the read after
  the link fails the step when the app went away in between. Before a custom-scheme link the tool records the
  scheme's approval in the device's preferences
  (`com.apple.launchservices.schemeapproval`), because the Simulator otherwise holds the link
  behind an "Open in “App”?" alert; that preference is written on the tool's own device, is not
  a documented interface, and was verified on iOS 27.0 only. The lint checks the URL's `${…}` captures and takes the
  app to be on any route after the step. `Examples/CounterApp` claims the `counter` scheme and
  has a `links` scenario.
- **Privacy grants.** `"privacy": ["location"]` in a launch block, a scenario's or the
  project-wide one, grants each service with `simctl privacy <device> grant <service> <bundle
  identifier>` after the install and before the launch, so no permission prompt appears. The
  names are `simctl`'s; one it does not know fails the launch with its error.
  `HeadlessLaunchPreparation.privacy`, for a `HeadlessProject` of your own.
- **A step timeout.** The tool waited 660 s for every answer (`HeadlessClient`'s default: the
  600 s `wait` ceiling and a minute), so one hung app cost 11 minutes per step. It is now
  configurable: `"stepTimeout": <seconds>` in `headless.json`, `--step-timeout <seconds>` on
  `test` and `exec`, and `HeadlessProject.stepTimeout`, a new requirement with a default. The
  default stays 660 s, so a long `wait` or a slow action that passes today still does. A step
  that times out now says what was being waited for and what an open, silent connection means:
  the process is running, its main thread may be blocked or a handler may still be awaiting,
  and the `sample` command that shows which (by pid when the tool launched the app, by the
  device's path and the executable for `exec`; none when the process cannot be named without
  doubt). `open`'s reads fail the same way. `test` notes a `wait` step given as long as the
  step timeout. README "An app that does not answer".
- **The launch handshake has the launch's deadline.** An app that published its endpoint,
  accepted the connection and never answered the hello made `up` and `test` wait the client's
  660 s. The hello now has what is left of the launch's 120 s, and the failure says the process
  is running and how to sample it.
- **`HeadlessClient.send(_:timeout:)` and `connect(timeout:)`**: one command, or the handshake,
  with its own limit in place of `requestTimeout`. `send(_:)`, `connect()` and the initializer
  keep their signatures. The client's limit now also bounds its writes: a peer that stopped
  reading no longer stalls a large request past it. `HeadlessTransportError.phase` says which
  wait a timeout ended: `connecting`, `handshake`, `sending` or `response`.
- **One console line for an ignored entry.** When a later `HeadlessUIKit.serve` or `.headless`
  finds the process's server already started, the kit prints, once per process,
  `HeadlessKit: already serving; a later headless entry was ignored`. It reports no status: a
  second scene takes the same path, and the server that runs is not failing.
- **`headless test --launch <file>`** runs the scenarios with another launch block without
  editing `headless.json`. The file is the block itself, laid over the project's and under each
  installation's own (project < `--launch` < scenario), a present field replacing the whole, as
  everywhere; `test` notes each field an installation states itself. A scenario file is
  refused. It is checked before the build and cannot be combined with `--lint`.
- **Docs for a cold adoption.** A stub must answer later, on the protocol's client thread, and not after
  `stopLoading()` (README
  "The network", docs/UIKIT.md "Substitute dependencies"). A UIKit app that hosts SwiftUI links
  `HeadlessKit` and `HeadlessKitUIKit` and serves with `HeadlessUIKit.serve` alone; `serve` and
  `.headless` must not be combined, since the first to start serves and the other is ignored;
  `-headlessViews` changes nothing under `serve` (docs/UIKIT.md "A UIKit app that
  hosts SwiftUI views"). Pin `-AppleLocale` and `-AppleLanguages` in the project-wide launch
  block: a new device takes the Mac's region (README "headless.json"). The `project.pbxproj`
  requirement for a branch and for a revision (README "Without the Xcode GUI"). `HeadlessViews`
  and `HeadlessLaunch.current.views` are printed in docs/API.md. `HeadlessWait.untilChanged` and
  `until` take closure literals: a stored `() -> Void` is refused because a `@MainActor`
  function type is `@Sendable`; the signatures are unchanged (docs/API.md "HeadlessWait").
- **Docs for the drifts four blind adoptions showed.** No API change.
  - What an adopter adds for headless (a counter, a flag, a seam, an accessor) must be under
    `#if DEBUG`, with the forms; the footprint check counts kit symbols only (README "What you
    add for headless must be gated", "Check it").
  - One rule for a handler's codes: a refusal made by app code is `actionFailed`, and
    `invalidArgument` is for an argument the adapter cannot turn into a call. A pre-handler
    rejection or an adapter's own check is not evidence about the app, and a declared bound
    replaces the app's check; docs/SCENARIOS.md's example now expects an error that reaches app
    code. Text that exists only in a view is not assertable. A convention for an action legal
    only for some arguments, and an availability checklist (docs/API.md "HeadlessScreen",
    "Errors"; docs/SCENARIOS.md "Expectations"; README "Adopt in a SwiftUI app").
  - Hoisting ranks before an adapter-owned instance, which forecloses live views; the
    computed-property shim, `@FetchRequest`, a per-destination view model (README "When the
    state is in the views"). A SwiftUI `@main` whose screens are UIKit controllers,
    `HeadlessRefusal` for the wrong views mode, an arrival the app makes on its own
    (`currentScreen()` only reads), a screen that hosts another's model, the clock, and what one
    adoption ran with live views.
  - Three wait traps by name and a composite-fingerprint `untilChanged` (docs/API.md
    "HeadlessWait").
  - docs/UIKIT.md: a gated counting wrapper for `UIView.animate` chains; rows for a button
    wired to `primaryActionTriggered`, `UISearchBar`, a tab selection, an interactively
    dismissed sheet and a system controller; several alerts of one class; the faked background
    notification and its limits.
  - README: the iCloud key-value store and CloudKit are invisible to the network stub; an
    unsigned build has no entitlements; a library's auto-dismiss timer; a launch argument must
    not fake a state; the lint warning moved to the Quick start, which also names
    `--package-path` for an existing clone and the device the tool creates; the project-file
    recipe covers a missing list and a source file in an older project.

**From four blind adoptions and their drift audits**

- **Fixed: a custom scheme's approval is keyed as the link spells it.** `open
  'com.example.App://item'` wrote the Simulator's approval under the lowercased scheme, the
  "Open in “App”?" alert stayed up, and the `wait` after it timed out. The key is now the scheme
  as written, and its lowercased spelling too when that differs.
- **Fixed: a retried launch no longer consumes first-launch state.** `simctl launch` can report
  `NSPOSIXErrorDomain` 3 on a device still settling after it has started the app ("did not
  return a process handle"); the app had then written its once-only defaults, and the retry
  began the scenario on the wrong screen. On an installation that starts pristine (`test`'s
  first launch, which erases the device, and `up` on a device without the app: a new one, or
  one `reset` erased) the tool now uninstalls the app and installs, grants and stages again
  before each further attempt, resetting the Keychain too where it erased the device. `up` over
  an installed app and a relaunch keep their data, as before. The retry notice is one line, on
  standard error.
- **Fixed: an `equals` failure whose two values look the same.** Expected and got values, a
  `matches` text and pattern, an `absent` value and routes print with every non-ASCII space,
  separator, control and format character written as `\u{202F}`. A route and a pattern, which are
  not JSON, have their backslashes doubled and their ASCII controls written out as well, so no
  two strings print alike.
- **A launch that exits says why.** The reason from standard error (`*** Terminating app …,
  reason: …` up to the call stack, or the last `Fatal error:` line) is printed before the last
  20 lines; the tool waits up to 15 s (was 3 s) for the crash report, only when the app exited;
  and the report's summary adds `raised at` or `crashed at <file>:<line> in <symbol>`.
- **Timings.** A step report has `durationSeconds`; a scenario report has `launches`, one per
  launch, with `seconds`, `phases` (`boot`, `install`, `launch`, `connect`) and `retries`; `test`
  prints a `time:` line above each scenario's verdict. `LaunchReport` and the
  `HeadlessLaunchTimed` protocol, which a launcher's driver adopts to report its phases, are new;
  `ScenarioReport` and `StepReport` each gain an initializer, and the earlier ones are unchanged.
- **A timed-out `wait` says where the app was**: its route and state, from the response. A step
  the app does not answer within the step timeout asks for the state once more and says what it
  got: at most 5 s for the whole exchange, with `HeadlessClient.send(_:deadline:)`, which is new
  and bounds the connection, the handshake, the request and the response together.
- **`test --lint` warns** on a written-out empty `expect`, a step that does nothing, and a last
  step that acts while nothing reads the result. Warnings never fail the check.
- **`ParameterSpec(…, maxLength:)`** for a `string` parameter, beside `minLength`: checked by
  the session before the handler and by `test --lint` against a catalog, `"maxLength"` on the
  wire and in a map file, a declaration problem on another kind, when negative, or below
  `minLength`. Its refusal gives the count and not the value.
- **`narrowedTo:` keeps the catalog's `when`.** A narrowed outcome given without a condition
  takes the entry's for the same target, so responses no longer drop it.
- **`test --coverage`** adds two lines: the expected errors no handler produced, by the check
  that refused them (`StepReport.rejectedBy`, new and optional; for a `perform` and a `goto`
  only, since nothing records whether a `wait`'s predicate ran), and the map's app moves no run
  observed. A move that only may have happened (an action landed past two outcomes that both
  have a move there) is listed as possible, not credited.
- **Not added:** comparison expectations (`greaterThan`, `lessThan`): `Expectation` is a public
  enum, and a new case breaks an adopter's exhaustive `switch`, so they would need a major version.
  `matches` is no substitute for a number: it reads strings only and fails on a JSON number, so
  a nondeterministic count is asserted through a boolean or a string the model exposes; a date
  with a pinned clock. `background` / `foreground` steps: the host can deliver the real events
  (launch another app, then the app again), but the app is suspended and silent in between and
  nothing tells the host its background work is done, so a step could assert nothing there.
  Shared setup between scenarios: it is a change to the scenario format (a key, file
  resolution, lint and `${…}` rules across files), and the state it was wanted for lives in an
  app-group container, which `stage` cannot reach: staging into app groups is its own change.

## 1.1.0 (2026-10-02)

Released as 1.1.0, not 1.0.1, because it adds public API. Its release candidates were tagged
`v1.0.1-rc.1` and `v1.0.1-rc.2`.

UIKit support and fixes from [adoptions 4 to 7](docs/history/adoption-feedback.md).
Every 1.0.0 signature is unchanged,
new parameters come as overloads or with defaults, and a fixture written as a 1.0.0 adopter would
write it compiles against both (`SourceCompatibility100Tests`). Wire protocol version 1.

**Added**

- **`HeadlessKitUIKit`**, a new product: the in-app wiring for a UIKit app.
  `HeadlessUIKit.serve(when:appMoves:endpointFile:onStatus:application:)` starts the process's one
  server, keeps it, reports `HeadlessStatus` and honors `HeadlessRefusal`, as `.headless` does
  for SwiftUI; the app keeps its views and is driven live. `HeadlessUIKit.settle(in:timeout:)`
  waits until the blocks already on the main queue have run and no view controller is in
  transition, on two samples a main-queue turn apart; its `timeout` bounds the waiting between
  samples and cannot pre-empt work that blocks the main queue. `serve` installs it as the
  session's settle. A UIKit app links `HeadlessKit` and `HeadlessKitUIKit`.
- **A settle after each handler.** `HeadlessSession(application:defaultWaitTimeout:pollInterval:appMoves:settle:)`
  awaits `settle` after an action's handler returns and before it reads the landing and the
  screen. The 1.0.0 initializer is unchanged and reads at once.
- **`HeadlessWait.mainQueueDrained()`**: one turn of the main queue, for a handler or a settle
  whose effect is dispatched to the main queue.
- **`headless up --launch <file>`** launches the way a scenario does: the file is a scenario (the
  `launch` block of the installation `--state` names) or a bare launch block. A project's own `up`
  options apply on top; a project option named `launch` wins, and the tool says so.
- **`environment` in a launch block**: variables for the app's process, on every launch.
  `HeadlessLaunchPreparation.environment`, with an initializer that takes it, for a
  `HeadlessProject` of your own.
- **A directory as a `stage` source.** It replaces the destination whole on each launch; a
  symlink anywhere inside it is refused.
- **Why a launch exited.** When the app exits before it listens, the tool prints the end of the
  app's standard error and the newest crash report for its executable, with its exception and
  termination lines. The standard error of a headless launch is kept in
  `tmp/headless-launch/stderr.log` in the device's data directory, replaced on each launch, unless
  the launch had to be retried without the redirection.
- `Examples/UIKitCounterApp`: a navigation stack, an alert, a bar button and a stepper, driven
  live with animations on. `scripts/check-example.sh` and `scripts/check-example-footprint.sh`
  take the example's name; CI checks the Release footprint of both examples.
- `scripts/check-version.sh <tag>`, run before tagging and by CI on a pushed tag: the README and
  `docs/` name no pre-release version (any `X.Y.Z-identifier`) and none newer than the tag's
  `X.Y.Z`, and this file's first heading is the tag's `X.Y.Z`; a release candidate's tag is
  checked by its `X.Y.Z` too. `DocsReferenceTests` holds the docs to the same rules.
- **Docs.** `docs/UIKIT.md`, "Adopt in a UIKit app". README: the deployment-target floor, adding
  the package by editing `project.pbxproj`, apps whose screens live in a local package, placement
  at the composition root, loads on appear and at launch, timers, the network. `docs/API.md`:
  `HeadlessWait` and both in-app entry points with their full declarations.

- **Round 2** (three adoptions of 1.0.1-rc.1). A refusal or a failed start is published as
  `status.json` beside the endpoint file, and `up` and `test` stop at once with the app's reason
  instead of waiting 120 s; a timeout shows the app's standard error so far. `up` prints the
  standard error log's host path, `down` copies it out, and `test` does for a failed scenario.
  `exec --no-actions`; `exec perform a name=` sends the empty string. A step that expected its
  error says so on its line. A `bestEffort` or `unless` on a `steps` step is linted with the
  file's other findings.

**Changed**

- `HeadlessStatus` is declared in `HeadlessKitTransport`, shared by both in-app products;
  `HeadlessKitUI.HeadlessStatus` and `HeadlessKitUIKit.HeadlessStatus` are type aliases, so
  existing code compiles unchanged.
- The docs pin no patch version: install with `from: "1.0.0"`. No release-candidate string remains
  in the README or `docs/`.

**Behavior changes**

- **`open` in the `map` result is narrower.** A transition is `open` only when `goto` would take
  it now: its target is another route, its action has that single target, no required parameter,
  and is the only such action on the screen. 1.0.0 also marked one `goto` would refuse, and one
  to the current route itself, where `goto` runs nothing; both are now `available`.
- **`undeclaredTransition` on the action's own route says the move did not happen**: `the app is
  still on 'commits'. Either the handler's navigation had no effect, or the handler returned
  before it finished (await it, or settle). If staying is a real outcome, add .stays …`. 1.0.0
  led with `add .stays`. A scenario that matches the old message needs the new text.
- `actionFailed` carries a `LocalizedError`'s `errorDescription` when the error has one; 1.0.0
  sent `String(describing:)` for every error.
- `headless exec` prints the same one-line JSON object with its members in a reader's order:
  `ok`, `error`, `route`, `state`, `result`, `execution`, `context` first, `id` and `actions`
  last. It parses to the same object; only a consumer that compared the text sees a difference.
- `headless test` keeps a `headless.json` build quiet when it succeeds: it prints `Building…`, and
  the build's output only on failure. `headless build` is as verbose as before.
- **The lint is stricter and reports everything at once.** `test --lint`, and the check before
  `test`, report every finding of a file in one pass under the scenario's name; 1.0.0 stopped at
  the first schema-rule or pointer mistake. A `goto` is reachable only through a catalog entry
  with no required parameter; a `perform`'s landings come only from the entries that accept its
  arguments; and a map file's problems are refused before the `--coverage` prerequisite and before
  the scenarios are looked for. A scenario that could never pass may now fail the check where
  1.0.0 let it through to the run.

## 1.0.0 (2026-10-01)

The stable tag points to the same commit as `v1.0.0-rc.3`.

## 1.0.0-rc.3 (2026-10-01)

A [move model](docs/moves.md) based on navigation problems found in the first three
[adoptions](docs/history/adoption-feedback.md). It breaks adapters that declare
moves, and changes which moves pass. Wire protocol version 1: every new field is optional.

**Added**

- **Outcome sets.** `ActionOutcome` (`.stays`, `.stays(when:)`, `.route(_:when:)`) and
  `outcomes:` on `HeadlessAction` and `ActionSpec`: every way an action can end, so an action can
  stay or move, land on one of several routes, or land on its own route.
- **An optional catalog.** `RouteDeclaration(route:summary:actions:appMoves:)` lists every
  route's actions as `ActionSpec`s, and a screen references each by name with
  `HeadlessAction(_:narrowedTo:handler:)`. A declaration lives in one place: inline without a
  catalog, in the catalog with one, which is map-wide. `narrowedTo:` narrows an entry's outcomes
  for now, so `goto` can take an action with several.
- **`invalidDeclaration`**, a new error code: the adapter's declaration is wrong. It refuses every
  `perform` and `goto` while the map has problems, and an offered action that does not resolve,
  before any handler runs. `NavigationMap.problems` lists the map's problems; assert it is empty
  in a unit test. Also new: `NavigationMap.hasCatalog`, `HeadlessRouteLint.mapProblems`.
- **`problem`** on an offered action whose declaration does not resolve, in every response, and
  `problems` in the `map` result. The scenario runner fails any step whose response offers such
  an action.
- **Parameter constraints.** `ParameterSpec(…, allowed:, minimum:, maximum:)`, sent with the spec
  and checked by the session after the type: `'set-step': 'value' must be 1 to 10, got 31`.
- **Action lint.** With a catalog in the map file, `test --lint`, and the check before `test`,
  report an action no route declares, arguments no entry accepts, and an `expect route` that no
  landing can meet. A map file with problems is refused before any scenario is checked.
- **`test --coverage`** prints which `(route, action)` pairs of the catalog the run executed, and
  which were rejected, skipped or never reached; a pair refused or skipped where the catalog does
  not declare it is listed apart (`attempted but not declared there`). It needs a catalog, cannot
  be combined with `--lint`, and never changes the exit status.
- `StepReport.action` and `StepReport.errorCode`, in `--report` too.
- `Examples/CounterApp` declares its actions in a catalog, and its `HeadlessMap.json` carries them;
  `set-step` declares its 1 to 10 bounds instead of checking them in the handler.
- **Docs.** `docs/moves.md`; `docs/API.md` "Moves" replaces "Navigation in 1.0.0-rc.2";
  `docs/SCENARIOS.md` documents the action checks and `--coverage`. The README installs
  `1.0.0-rc.3` and shows the inline form in the Quick start.

**Changed**

- `goto` takes the one offered action whose effective outcomes have the single target, declared
  inline or in the catalog. It refuses with `invalidDeclaration` while any offered action does not
  resolve, and its `unreachable` message names an action that may lead there among other routes.
- `undeclaredTransition`'s message ends with the declaration that would accept the landing:
  `if the app may do this, add .route("syncUps") to the outcomes of 'tick' on 'meeting/record'`;
  `add .stays …` for a landing on the action's own route, and `declare route 'X' in the map, then
  add .route("X") …` for a route the map does not declare.
- The session reads `navigationMap` once, on first use, and keeps it.
- `test --lint` without a map says `Route and action checks skipped: …`.
- `RouteDeclaration.transitions` is a projection of the catalog and the app moves, never
  authored. A map file without a catalog keeps its edges as written, so it round-trips.
- **Breaking:** `HeadlessAction(…, navigatesTo:)`, `HeadlessAction.spec` (use `name`),
  `ActionSpec(name:summary:parameters:navigatesTo:)` (use `ActionSpec(_:summary:parameters:outcomes:)`;
  `navigatesTo` stays as a read-only projection), `RouteDeclaration(…, transitions:)` and
  `TransitionDeclaration`'s public initializers are removed. `NavigationMap.declares(action:from:to:)`
  and `NavigationMap.targets(of:from:)` are no longer public: read a route's `actions` or
  `transitions`. `docs/API.md` has the migration table.

**Behavior changes**

- **An action that declares no outcomes now stays, also in an app without a map**; rc.2 did not
  check it there. A move fails with `undeclaredTransition`, whose message names the declaration
  to add. Migration: `navigatesTo: "x"` becomes `outcomes: [.route("x")]`; a moving action without
  `navigatesTo` lists its outcomes.
- A declared landing on the action's own route passes with a map; rc.2 failed it (Food Truck B1).
- One declaration per action: rc.2's `navigatesTo` silently overrode the map's edges for the same
  action (Backyard Birds B2).
- A value outside a declared `allowed` or bound is refused with `invalidArgument` before the
  handler.
- With a catalog in the map file, `test` and `test --lint` fail scenarios rc.2 passed: an unknown
  action or argument, an impossible `expect route`. The runner fails a step that reaches a screen
  offering an undeclared action.

**Compatibility**

- Wire protocol version 1, no bump. The new fields are additive and optional: `outcomes`,
  `problem`, `allowed`, `minimum`, `maximum`, a route's `actions`, the `map` result's `problems`,
  `StepReport.action` and `errorCode`. An older peer decodes `invalidDeclaration` as a code it does
  not know.
- An rc.2 peer reads what it always read: `navigatesTo` is sent for a single `.route` outcome, and
  `transitions` always. Old clients cannot see alternatives (an action with several outcomes shows
  no destination) or constraints; the session still enforces both.
- This build reads rc.2 payloads: `navigatesTo` as a single outcome, an absent `outcomes` as
  unknown (never `.stays`), and an rc.2 map file as a map without a catalog whose action-less
  edges are app moves. A host's route checks accept such a file; an app that serves a map with
  its action edges fails `perform` and `goto` with `invalidDeclaration` until they are declared
  as outcomes, and its `map` result lists them among its `problems`.
- A map file's catalog entries carry no `navigatesTo` (the outcomes say it, and an rc.2 peer
  ignores `actions`); one that is present is ignored. A response's actions keep it. `WireCompatibilityTests` checks both directions with real rc.2 payloads.

**Known limits:** see [docs/moves.md](docs/moves.md#known-limits). Without a catalog the map has no
action edges; a `problem` seen only by an `unless` read is not reported; apps whose routes mostly
declare app moves get mostly catalog-wide lint; a stale catalog's extra entries read as never
executed; `goto` still accepts one hop of the app's own moves.

## 1.0.0-rc.2 (2026-10-01)

Fixes and documentation from three [sample app integrations](docs/history/adoption-feedback.md), with no breaking
API change. Wire protocol version 1: every new field is optional, and older peers decode as before.

- **Transport lifecycle.** `stop()` during startup resumes a `start()` still waiting for the
  listener, so it throws instead of hanging. A listener that fails or is cancelled after it was
  ready stops the server (connections closed, endpoint file removed) and calls the new optional
  `HeadlessServer(onTermination:)` once; `.waiting` is not terminal. `HeadlessKitUI` reports that
  as `.failed`, and a failure or refusal is final: a late listening never overwrites it. `stop()`
  no longer traps on an endpoint path under an ordinary file.
- **`execution`** on every response where a handler ran: `{action, origin, milliseconds}`, also
  when the handler threw or landed undeclared, and for the action a `goto` took. Absent when no
  handler ran. The runner records it in each step report, with no extra request.
- **Lint without a map.** `test --lint`, and the check `test` runs first, work with or without a
  navigation map: the schema, JSON pointer syntax, and that every `${name}` is captured by an
  earlier step; routes only with a map. A file that does not load is reported once, in one
  readable line (`steps[0]: unknown key 'perfrom' (expected …)`), as failing the check.
- **`exec --format declaration map`** prints the map the app declares, without the live fields,
  as a map file: `> HeadlessMap.json`. An app with no map is refused.
- **`test --report <file>`** writes every scenario's report as a JSON array, failures included.
  It cannot be combined with `--lint`.
- `build` no longer passes `SDKROOT`, `CPATH` and `LIBRARY_PATH`, which `swift run` sets for the
  Mac, to the app's build.
- **`stage` in `headless.json` launch blocks**: a scenario installation's `launch` maps a path in
  the app's data container to a file beside `headless.json`, copied before every launch,
  relaunches included. Both paths must stay inside their directories, symlinks resolved.
- `scripts/check-footprint.sh` also looks for `HeadlessSimulatorLauncher`, plain and mangled: an
  app never links it, so any of it in a Release product is a leak.
- `scripts/check-example.sh` runs `Examples/CounterApp`'s scenarios with the kit's own `headless`
  tool, in one command.
- `Examples/CounterApp` has a second screen: a Settings sheet whose flag lives in the model, a
  parameterized `set-step` action, a two-route navigation map and its checked-in
  `HeadlessMap.json`. Its scenario uses `goto`, an expected error and a capture.
- **`docs/API.md`** documents the adapter API, the error codes, `execution`, the in-app wiring and
  navigation as it is in this release. **`docs/SCENARIOS.md`** documents every scenario key and
  expectation, launch staging, the check and the run's output. `DocsReferenceTests` fails when an
  error code, a parameter kind, an `Arguments` accessor, a scenario key or expectation, or a
  `headless` command is missing from them.
- The README installs `1.0.0-rc.2`, in a `Package.swift` or an Xcode project, runs the tool from
  a clone in the app's own `.build`, quotes CounterApp's two-screen adapter, and has a section on
  what `.headless` replaces: views, their navigation state and their effects.
- **Changed output** an adopter's scripts may parse:
  - `up` prints `{"device", "endpoint", "protocolVersion", "routes", "metadata"}` instead of the
    bare metadata object. `endpoint` is `host:port`, never the token; `routes` is a count.
  - `test` prints each step's command and where the app went:
    `✓ steps[4] goto settings via open-settings: counter → settings` instead of
    `✓ steps[4] → settings`.
  - Lint and check summaries: `All N scenario(s) passed the check.` and `N of M scenario(s) failed
    the check.` replace "name only declared routes" and "failed the route check". Without a map, `test --lint` prints `Route checks skipped: no
    navigation map is configured (headless.json "map").` instead of failing with a usage error.
  - A route suggestion (`did you mean '…'?`) is offered only within `max(2, length / 3)` edits;
    otherwise an unknown-route message ends with the known routes alone.
  - `exec` on a device that is shut down exits 64 with "the app on … is not running", like any
    other `exec` before `up`, instead of 1 with `simctl`'s error.

## 1.0.0-rc.1 (2026-09-30)

- **The host side.** `HeadlessSimulatorLauncher`, a new macOS host library, builds, installs,
  launches and drives an app in the iOS Simulator, on devices named `<devicePrefix><installation>`
  that it creates and erases and no others. `HeadlessProject` describes one app; every
  requirement but `app` has a default. `HeadlessTool.run(_:project:)` runs `build`, `up`, `exec`,
  `down`, `reset` and `test`, reading its project only when a command needs it, so `help` works
  where the project does not load, and `HeadlessTool.exitCode(for:)` maps usage errors to 64 and other
  failures to 1.
- **The `headless` executable** reads `headless.json` from the working directory, so an adopter
  writes no host code: `swift run --package-path <kit> headless test`. A release build without
  the `HeadlessHost` trait exits 1 and says so.
- **`HeadlessRouteLint`** is public in `HeadlessScenario`: a unit test can check that every
  committed scenario names routes a checked-in navigation map declares.
- **Breaking:**
  - `Command.actions` is removed. The wire word `actions` is still accepted and reads as `.state`,
    which answers the same.
  - Package access, no longer public: `HeadlessSession`'s `enqueue`, `enqueueRejection` and `reject`, the
    `NavigationMap` suggestion helpers, and `RouteCheck`.
  - No longer public: `HeadlessServer.makeToken`, `HeadlessServer.defaultHandshakeTimeout` and
    `HeadlessClient.closeGracePeriod`.
- `RawRepresentable<String>` overloads let an app's route enum reach `Route`, the navigation map
  declarations and `navigatesTo` without `rawValue`. `HeadlessWait.until` has its own tests.
- `Examples/CounterApp` is an iOS app in an Xcode project, driven by a `headless.json` and one
  scenario with no host code. Its `import HeadlessKitUI` needs no `#if DEBUG`. The footprint check
  builds it for the iOS Simulator.
- **SemVer from here.** The Swift API follows Semantic Versioning, and 1.x speaks wire protocol
  version 1. An additive wire change (a new command, optional field, error code or metadata)
  stays version 1, so a peer ignores fields and accepts error codes it does not know. Only a
  change an older peer would misread makes version 2. A server that cannot serve the client's
  version answers its hello with a `protocolMismatch` error and closes the connection; a version
  2 server may serve a version 1 client by answering at version 1, and then sends it nothing only
  version 2 defines.

## 0.3.0-rc.1 (2026-09-30)

- **`HeadlessKitUI`**, a new optional product for SwiftUI apps: `.headless(when:)` swaps a window's
  content for a status line and serves the application; `HeadlessServerView` does the same for an
  app with a separate headless `App`. The server belongs to the process and starts once.
- **`HeadlessLaunch`** reads `-interface ui|headless` and `-headlessAppMoves`, and gives a
  launching tool the same arguments back. **`HeadlessRefusal`** refuses a launch.
- **`HeadlessEndpoint.defaultFile`** and **`.containerPath`**: the one place the endpoint path is
  declared.
- `Examples/CounterApp` replaces `Examples/FootprintApp`: the smallest SwiftUI adopter, and the
  subject of the Release-footprint check, which now covers `HeadlessKitUI` and counts the kit's
  endpoint path itself. `SourceGateTests` checks balanced conditional depth in every module.
- Additive, but the new public names `HeadlessLaunch`, `HeadlessRefusal` and `HeadlessStatus` can
  make an adopter's own type of the same name ambiguous where both modules are imported.
- Doc comments no longer cite the app the kit came from.

## 0.2.0-rc.1 (2026-09-30)

- **Zero Release footprint.** Every source file compiles only under `DEBUG || HeadlessHost`, so
  an app's Release build links three empty modules: no server, no listener, no `Network` import.
- **Breaking:** code that uses the kit outside `#if DEBUG` no longer compiles in Release. Keep
  adapter files under `#if DEBUG`, or, for a host tool, enable the new `HeadlessHost` trait.
- **Breaking:** Swift tools version 6.1 (Xcode 16.3 or later), for the trait.
- `scripts/check-footprint.sh` checks a Release product for the kit, with a Debug control;
  an example app and a CI job run it, and a second check covers the trait build.
  `SourceGateTests` keeps every source file gated (129 tests).

## 0.1.0 (2026-09-30)

- First release as a standalone package. The three products `HeadlessKit`,
  `HeadlessKitTransport` and `HeadlessScenario` and their tests move here from the ML Browser
  repository, with their git history. The code is unchanged: wire protocol v1, 128 tests.
