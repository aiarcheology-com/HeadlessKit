# HeadlessKit

Operate a real app **without its UI**. An agent or a test sends commands and reads JSON back,
while the app runs its real models, persistence and backends.

| Product | Depends on | Purpose |
|-|-|-|
| `HeadlessKit` | Foundation | Screen/action model, `HeadlessSession`, wire types, `InProcessDriver` |
| `HeadlessKitTransport` | Network.framework | `HeadlessServer` (loopback JSON Lines) and `HeadlessClient` |
| `HeadlessScenario` | `HeadlessKit` | Declarative JSON scenarios and `ScenarioRunner` |
| `HeadlessKitUI` | SwiftUI | `.headless(when:)` and `HeadlessServerView`: the in-app wiring |

No third-party dependencies. iOS 17 and macOS 14 or later; Swift tools 6.1 (Xcode 16.3 or later).

## Install

```swift
.package(url: "https://github.com/aiarcheology-com/HeadlessKit.git", exact: "0.3.0")
```

The repository is private: resolving it needs GitHub credentials for git over HTTPS, for
example `gh auth setup-git`.

## Adopt in a SwiftUI app

Link `HeadlessKit` and `HeadlessKitUI`. Then write an adapter over the model your views already
use, and swap the window's content when the app is launched with `-interface headless`. This is
all of `Examples/CounterApp`'s headless code:

```swift
// CounterHeadless.swift
#if DEBUG
import HeadlessKit

extension Counter: HeadlessApplication {
    func currentScreen() -> any HeadlessScreen { CounterScreen(counter: self) }
}

struct CounterScreen: HeadlessScreen {
    let counter: Counter
    var route: Route { "counter" }
    func state() -> JSONValue { ["count": .number(Double(counter.count))] }
    func actions() -> [HeadlessAction] {
        [
            HeadlessAction("increment", summary: "Add one.") { [counter] _ in
                counter.increment()
                return nil
            },
            HeadlessAction("reset", summary: "Back to zero.") { [counter] _ in
                counter.reset()
                return nil
            }
        ]
    }
}
#endif

// In the App's body
WindowGroup {
    #if DEBUG
    CounterView(counter: counter)
        // Its own file: an unsandboxed Mac app shares Application Support with every other.
        .headless(endpointFile: .applicationSupportDirectory.appending(path: "CounterApp/endpoint.json")) { counter }
    #else
    CounterView(counter: counter)
    #endif
}
```

- `currentScreen()` derives the screen from app state on every call. Each screen gives its
  `state()` and the `actions()` legal now; each action calls the same model methods the view
  calls, and returns once their effect has completed.
- `.headless` replaces the view with one status line and serves the application over a loopback
  `HeadlessServer`. It publishes `{host, port, token}` to `HeadlessEndpoint.defaultFile`
  (`Headless/endpoint.json` in Application Support), where the launching tool reads it. An
  unsandboxed Mac app shares that directory with every other app, so it passes its own
  `endpointFile:`, as CounterApp does.
- The server belongs to the process: it starts once, the first time the view appears, and runs
  until the process ends. A second window shows the same status. `application` runs once; throw
  `HeadlessRefusal` from it to refuse serving (say, against a production backend). `onStatus`
  reports each status change for your own logging.
- An app with a separate headless `App` uses `HeadlessServerView { … }` as its window's content.
- `HeadlessLaunch` reads `-interface ui|headless` and `-headlessAppMoves oneHop|off`; its
  `arguments` are what a launching tool passes.
- **One `#if DEBUG` at the call site.** In Release the kit compiles to nothing, so `.headless`
  does not exist there, and neither do your adapter types. The kit offers no Release no-op
  stand-in on purpose: a stub that compiled in Release would put kit symbols back into the
  binary, and it would still need your adapter types, which are Debug-only too.
- Drive it with `HeadlessClient` or `ScenarioRunner`, or in-process with `InProcessDriver`.
  `Tests/HeadlessKitTests/CounterApp.swift` exercises every shape the session handles.

## Release footprint

An app's Release build carries nothing of the kit, with no workaround in the app. Every source
file compiles only under `#if DEBUG || HeadlessHost`, so in Release its modules are empty:
`import HeadlessKit` still resolves, and there is no server, no listener and no `Network` import
to link. Xcode links package products into every configuration, and dead-stripping keeps Swift
type metadata, so gating the app's own calls alone would not remove the kit.

- **Host tools.** A command-line tool or scenario runner that needs the client and runner in a
  `-c release` build enables the `HeadlessHost` trait:
  `.package(url: …, exact: "0.3.0", traits: ["HeadlessHost"])`.
- **Never enable `HeadlessHost` in an app.** Traits are unified across a package graph: if any
  package the app depends on enables it, the kit compiles into the app's Release build too.
- **Build configurations.** Only a configuration that defines `DEBUG` compiles the kit: Xcode's
  `Debug`, or SwiftPM's `-c debug`. Xcode is understood to define it for package targets only in
  a configuration named `Debug`; any other name (a custom `Staging`, say) gets empty modules. Only
  `Debug` and `Release` are tested.
- **Check it.** `scripts/check-footprint.sh <Release product> --control <Debug product>` scans
  every Mach-O for symbols naming the kit, kit module-name strings, the kit's endpoint path and
  any `--string` you pass, such as your own endpoint path, and requires 0 of each. It also prints imported `NWListener`
  symbols without judging them, since another dependency of your app may use `NWListener` too. Run it on an `.xcarchive`, or on a build
  product beside its dSYMs: a Release product is stripped, so symbols come from the dSYM, and a
  stripped binary without one fails the check. The Debug control must show every count above 0.
  CI runs it on `Examples/CounterApp` (`scripts/check-example-footprint.sh`), which links the
  products an app does, and checks the trait build (`scripts/check-host-build.sh`), which also
  shows every module, `HeadlessScenario` included, empty in a release build without the trait. `SourceGateTests` fails when a source file under
  `Sources/` is not gated from its first line of code to its last.
- **Tests** build in Debug. A release test build needs the trait:
  `swift test -c release --traits HeadlessHost`.

## Test

```sh
scripts/test.sh                     # swift test, at least 143 tests, none skipped
scripts/check-example-footprint.sh  # Release footprint of the example adopter
scripts/check-host-build.sh         # -c release with and without the HeadlessHost trait
```

## License

MIT. See [LICENSE](LICENSE).
