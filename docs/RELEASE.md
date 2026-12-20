# Release builds and compatibility

[HeadlessKit](../README.md) · [Release footprint](#release-footprint) · [Verify the binary](#check-it) · [Versioning](#versioning) · [Tests](#test)

## Release footprint

An app's Release build carries nothing of the kit, with no workaround in the app. Serving code compiles
only under `#if DEBUG || HeadlessHost`. The [experimental probe markers](proposals/VIEW-PROBES.md)
are inline no-ops in Release. For the adapter modules,
`import HeadlessKit` still resolves, and there is no server, no listener and no `Network` import
to link. Xcode links package products into every configuration, and dead-stripping keeps Swift
type metadata, so gating the app's own calls alone would not remove the kit.

- **Host tools.** A command-line tool or scenario runner that needs the client and runner in a
  `-c release` build enables the `HeadlessHost` trait:
  `.package(url: …, exact: "<version>", traits: ["HeadlessHost"])`.
- **The launcher and `headless` are gated too.** They are host products an app never links. A
  release build of `headless` needs `--traits HeadlessHost`; without it, `headless` exits 1 and
  says so. `swift run` builds in debug and needs nothing.
- **Never enable `HeadlessHost` in an app.** Traits are unified across a package graph: if any
  package the app depends on enables it, the kit compiles into the app's Release build too.
- **Build configurations.** Only a configuration that defines `DEBUG` compiles the kit: Xcode's
  `Debug`, or SwiftPM's `-c debug`. Xcode is understood to define it for package targets only in
  a configuration named `Debug`; any other name (a custom `Staging`, say) gets empty modules. Only
  `Debug` and `Release` are tested.
- **Tests** build in Debug. A release test build needs the trait:
  `swift test -c release --traits HeadlessHost`.

### What you add for headless must be gated

The kit removes itself from Release; what you add to the app for it does not. State moved from a
view into a model is the app's code now: it ships, and must behave as the `@State` did. What
exists only so that the adapter can wait, read or substitute (a counter, a flag, a seam, an
accessor) compiles under `#if DEBUG`, and Release stays as it was:

```swift
@MainActor @Observable
final class Editor {
	#if DEBUG
	private(set) var saveAttempts = 0   // a counter only the adapter's wait reads
	#endif

	func saveTapped() {
		#if DEBUG
		saveAttempts += 1
		#endif
		Task { await save() }
	}
}

@MainActor
enum Sync {
	#if DEBUG
	static var isEnabled = HeadlessLaunch.isRequested == false   // a flag or a seam: a variable in Debug,
	#else
	static let isEnabled = true                                  // the constant it was in Release
	#endif
}
```

An accessor to a private control is a `#if DEBUG` extension
([docs/UIKIT.md](UIKIT.md#reaching-private-controls)). Never switch a service off with an
ungated constant: `localOnly = true` takes sync and purchases out of Release too.

### Check it

`scripts/check-footprint.sh <Release product> --control <Debug product>` reads every Mach-O file
in a product (an `.app`, an `.xcarchive`, a directory or one file) and prints one line per file,
then the totals. **It counts the kit's symbols and strings only**: a `PASS` says nothing about
your own counters, flags and seams, whose gating is yours to review. This is its output for
`Examples/CounterApp`:

```
release: …/Release-iphonesimulator/CounterApp.app (1 Mach-O files)
  CounterApp: symbols 0, imports 0, modules 0, "Headless/endpoint.json" 0 (symbols from dSYM)
  total symbols 0
  total imports 0
  total modules 0
  total string:Headless/endpoint.json 0
control: …/Debug-iphonesimulator/CounterApp.app (3 Mach-O files)
  CounterApp.debug.dylib: symbols 8064, imports 28, modules 82, "Headless/endpoint.json" 2
  __preview.dylib: symbols 0, imports 0, modules 0, "Headless/endpoint.json" 0 (STRIPPED, no dSYM: symbols cannot be counted)
  CounterApp: symbols 0, imports 0, modules 0, "Headless/endpoint.json" 0
  total symbols 8064
  total imports 28
  total modules 82
  total string:Headless/endpoint.json 2
PASS: no HeadlessKit footprint (control above 0 in every judged count).
```

- `symbols`: defined symbols that name a kit module, plain or mangled, `HeadlessSimulatorLauncher`
  included, read from the file's dSYM when there is one.
- `imports`: imported `NWListener` and `nw_listener` symbols. Counted and printed, but not judged:
  another dependency of your app may use `NWListener` too.
- `modules`: strings that name a kit module, which survive stripping.
- Then one count per string: the kit's endpoint path, `Headless/endpoint.json`, and each
  `--string` you pass, such as your own endpoint path.

The Release product passes when its `symbols`, `modules` and string counts are all 0; otherwise
the check prints a `FAIL:` line on stderr and exits 1. The control must be above 0 in every count
but the kit's endpoint path, which an app that publishes to its own file may never reference;
otherwise `FAIL:` too. `PASS:` comes last on success. Exit status 2 is a usage or inspection
error.

Run it on an `.xcarchive`, or on a build product beside its dSYMs: a Release product is
stripped, so symbols come from the dSYM, and a stripped Release file without one fails the check.
In the control such a file is only marked, like Xcode's `__preview.dylib` above.

CI runs it on `Examples/CounterApp`, `Examples/UIKitCounterApp` and `Examples/ProbesApp`
(`scripts/check-example-footprint.sh [example]`), which link the products an app does; it also
requires 0 imports there, since the examples link nothing else. It checks
the trait build too (`scripts/check-host-build.sh`), which shows every module, `HeadlessScenario`
included, empty in a release build without the trait. `SourceGateTests` fails when a source file
under `Sources/` escapes its gate. The one marker file has a separate check for its Release methods.

## Versioning

From 1.0.0 the Swift API follows [Semantic Versioning](https://semver.org), and every 1.x release
speaks wire protocol version 1 (`HeadlessProtocol.version`). An additive wire change stays
version 1, so a peer ignores fields it does not know and accepts error codes it does not know.
Only a change an older peer would misread makes version 2. A server that cannot serve the
client's version answers its hello with a `protocolMismatch` error and closes the connection; a
version 2 server may still serve a version 1 client at version 1. See [CHANGELOG.md](../CHANGELOG.md).

The package requirement `from: "1.0.0"` allows SwiftPM to resolve compatible 1.x versions.
Use the corresponding Git tag for the CLI.

To release, move the **Unreleased** entries into a section headed `X.Y.Z` in `CHANGELOG.md`.
Update version links and CLI examples in the README and guides, then run
`scripts/check-version.sh <tag>` before creating the tag. It fails when the README or a file in
`docs/` names a pre-release version (any `X.Y.Z-identifier`) or a version newer than the tag's
`X.Y.Z`, or when the changelog's first versioned heading is not the tag's `X.Y.Z`. A release candidate's
tag (`vX.Y.Z-rc.1`) is checked by its `X.Y.Z`, like the final tag. CI runs it again on the pushed tag.

## Test

```sh
scripts/test.sh                     # swift test, checks the minimum count and rejects skips
scripts/check-example.sh --session auto              # SwiftUI scenarios, view-free and live
scripts/check-example.sh UIKitCounterApp --session auto  # UIKit scenario
scripts/check-example-footprint.sh                   # builds CounterApp in Debug and Release; checks the Release footprint
scripts/check-example-footprint.sh UIKitCounterApp   # the same for the UIKit example
scripts/check-host-build.sh         # -c release with and without the HeadlessHost trait, headless included
scripts/check-version.sh <tag>      # before a release: the docs and the changelog agree with the tag
```

CI runs `scripts/check-example.sh` with `--lint` for both examples. Run the full scenarios
with an iOS Simulator runtime before a release and after a change to `HeadlessKitUI` or
`HeadlessKitUIKit`: CounterApp's `live-views` scenario is the only check that a live session
waits for a transition on iOS, since the unit tests run on macOS, without UIKit.
