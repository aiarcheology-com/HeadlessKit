# Get started in your app

[HeadlessKit](../README.md) · [Products](#choose-the-app-products) · [First scenario](#try-it-in-your-app) · [Install](#install) · [Xcode project files](#without-the-xcode-gui) · [Local packages](#screens-in-a-local-swift-package)

## Choose the app products

| Product | Depends on | Purpose |
|-|-|-|
| `HeadlessKit` | Foundation | Screen/action model, `HeadlessSession`, wire types, `InProcessDriver` |
| `HeadlessKitTransport` | Network.framework | `HeadlessServer` (loopback JSON Lines) and `HeadlessClient` |
| `HeadlessScenario` | `HeadlessKit` | Declarative JSON scenarios, `ScenarioRunner` and `HeadlessRouteLint` |
| `HeadlessKitUI` | SwiftUI | `.headless(when:)` and `HeadlessServerView`: the in-app wiring for a SwiftUI app |
| `HeadlessKitProbes` | SwiftUI | [Experimental live view probes](proposals/VIEW-PROBES.md) for view-local state |
| `HeadlessKitUIKit` | UIKit | `HeadlessUIKit.serve`, `HeadlessUIKit.settle` and the counted `HeadlessUIView` animations: the in-app wiring for a UIKit app |
| `HeadlessSimulatorLauncher` | `HeadlessKitTransport`, `HeadlessScenario` | macOS host library: `HeadlessProject` and `HeadlessTool` drive an app in the Simulator |
| `headless` (executable) | `HeadlessSimulatorLauncher` | The command line over `headless.json`: build, up, exec, down, reset, test, help |

A SwiftUI app links `HeadlessKit` and `HeadlessKitUI`. A UIKit app links `HeadlessKit` and
`HeadlessKitUIKit`, and so does a UIKit app that hosts SwiftUI views
([docs/UIKIT.md](UIKIT.md#a-uikit-app-that-hosts-swiftui-views)). For view-local state, SwiftUI apps can also link
`HeadlessKitProbes` and [opt into probes](proposals/VIEW-PROBES.md).

The two kinds of app are driven differently. In a SwiftUI app, `.headless` replaces the views with
one status line, so the views do not run and the adapter drives the model; launched with
`-headlessViews live`, it keeps them and their lifecycle callbacks run
([Keep the views](SWIFTUI.md#keep-the-views--headlessviews-live)). A UIKit app keeps its
views on screen, and the adapter drives the live view controllers: see
[docs/UIKIT.md](UIKIT.md).

**What adopting costs depends on where the state is.** The adapter reads and drives models. An
app whose state is in models needs the adapter and little else. For a model adapter, an app whose state is all view
`@State` (loads, search text, navigation paths, query results) must first move it into models the
views bind to, and that is most of the work: in one such app, about 1,100 lines of state moved for
14 routes ([When the state is in the views](SWIFTUI.md#when-the-state-is-in-the-views)). Live views do not
avoid it: the kit still reads only what the adapter reads.

## Generate a starter project configuration

With an unreleased checkout of the kit, run `headless init` in the directory containing
your trusted Xcode project or workspace. It asks Xcode for the app scheme and product,
creates `headless.json`, `HeadlessScenarios/smoke.json` and a Debug-only `HeadlessAdapter.swift`,
and adds `.build/` to `.gitignore` if needed. Review the generated build command and device prefix.
Existing adapters and scenarios are kept. Only use `--force` to replace the project configuration.
If setup stops before it writes the configuration, fix the reported problem and rerun it.

Follow the printed instructions to link the package, verify adapter target membership and
serve `HeadlessStarter.shared`. Run `headless doctor` and then `headless test --session auto`.
The smoke test checks a ping. Replace the starter with your own screens and expectations.

## Try it in your app

1. Add the package to the app's Xcode project ([Install](#install)) and link `HeadlessKit` and
   `HeadlessKitUI` to the app target. (A UIKit app: `HeadlessKit` and `HeadlessKitUIKit`, then
   follow [docs/UIKIT.md](UIKIT.md) for step 2.)
2. Write an adapter over your model, and serve it from the window:
   `CounterView(counter: counter).headless { counter }`, under `#if DEBUG`. The smallest is one
   screen whose actions declare themselves inline:

```swift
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
		[HeadlessAction("increment", summary: "Add the step.") { [counter] _ in counter.increment(); return nil }]
	}
}
#endif
```

   An action that declares no outcomes stays on its screen; one that moves says where:
   `outcomes: [.route("settings")]`. CounterApp's two-screen adapter is in
   [Adopt in a SwiftUI app](SWIFTUI.md#adopt-in-a-swiftui-app).

3. Beside the Xcode project, describe the app in `headless.json`. This is `Examples/CounterApp`'s,
   without its `map` key ([headless.json](CLI.md#headlessjson)). Without a map, `test --lint` checks
   no route or action name: a misspelt action then fails only in the run:

```json
{
  "app": ".build/headless/Build/Products/Debug-iphonesimulator/CounterApp.app",
  "build": ["xcodebuild", "-project", "CounterApp.xcodeproj", "-scheme", "CounterApp",
    "-configuration", "Debug", "-destination", "platform=iOS Simulator,id={destination}",
    "-derivedDataPath", ".build/headless", "-quiet", "build"],
  "devicePrefix": "headlesskit-counter-"
}
```

4. Write a scenario in `HeadlessScenarios/`, say `counter.json`:

```json
{ "schemaVersion": 1, "name": "counter", "installations": { "a": {} },
  "steps": [
    { "on": "a", "perform": { "action": "increment" },
      "expect": [ { "route": "counter" }, { "equals": { "pointer": "/state/count", "value": 1 } } ] } ] }
```

5. From the app directory, clone the kit into `.build/` and run the scenario. Add `.build/`
   to the app's `.gitignore`. Use the tag matching the version Xcode or SwiftPM resolved
   for the app. The example below uses 1.3.0. **Choose a unique device prefix first.**
   This command erases any Simulator named `headlesskit-counter-a` with the sample configuration.

```sh
git clone --branch v1.3.0 https://github.com/aiarcheology-com/HeadlessKit.git .build/HeadlessKit
swift run --package-path .build/HeadlessKit headless test
```

   If you already have the matching checkout, pass it to `--package-path`.
   [Drive it from the command line](CLI.md#drive-it-from-the-command-line) covers read-only checkouts.

`test` builds the app, then runs each scenario in the iOS Simulator, on devices named
`<devicePrefix><installation>` (here `headlesskit-counter-a`). The tool creates and erases those
devices and touches no other. A device it creates is an iPhone, never an iPad: on the newest
installed iOS runtime the active Xcode's SDK can drive, the iPhone model that needs the newest
runtime. `headless.json` has no key for it, but the tool uses a device of that name when one
exists. For an iPad layout, create it first:
`xcrun simctl create headlesskit-counter-a <an iPad device type>`. A fresh launch then replaces it
with a clone of the same runtime and device type, a new device with a new UDID
([Simulator templates](AUTOMATION.md#simulator-templates)). With
`HEADLESS_SIMULATOR_TEMPLATES=0` the tool erases it in place and keeps its UDID.

## Install

**The deployment target first.** The package needs iOS 16 or macOS 14, and that floor applies to
the whole target that links it, Release included, even though a Release build carries nothing of
the kit. Set the minimum for your platform in every build configuration.

The iOS 16 deployment target requires an unreleased checkout. The latest tag requires iOS 17.
Serving uses Observation and requires iOS 17 or later. On iOS 16, `.headless` leaves the view
unchanged and `HeadlessUIKit.serve` returns immediately. Guard direct uses of `HeadlessServerView`
with `if #available(iOS 17, *)`. Use a compatible Simulator for headless runs.

In a `Package.swift`:

```swift
.package(url: "https://github.com/aiarcheology-com/HeadlessKit.git", from: "1.0.0")
```

In an app's Xcode project, with no manifest:

1. In Xcode, choose File > Add Package Dependencies… and enter
   `https://github.com/aiarcheology-com/HeadlessKit.git`.
2. Set Dependency Rule to Up to Next Major Version, from `1.0.0`, and add the package.
3. Add `HeadlessKit` and `HeadlessKitUI` to the app target only; in a UIKit app, `HeadlessKit` and
   `HeadlessKitUIKit`. Do not add them to a widget, extension or test target unless that target
   uses them.

**Before the first build, exclude `.build` from every tool of the app that scans or rewrites the
repository.** A lint run-script phase sees the package checkouts under `.build/headless`, and one
that fixes (`swiftlint --fix`) rewrote about 80 files there in one adoption, the kit's among them.
`headless build` and `test` warn before building when a checkout under the build's
`-derivedDataPath` has modified files.

Every 1.x release keeps the 1.0.0 Swift API ([Versioning](RELEASE.md#versioning)), so the range is safe. To
pin one release exactly, for a reproducible build, write `exact: "<version>"`, or Exact Version in
Xcode.

### Without the Xcode GUI

An agent or a script adds the package by editing `<App>.xcodeproj/project.pbxproj`. These are the
entries, for a SwiftUI app; a UIKit app writes `HeadlessKitUIKit` where this says `HeadlessKitUI`.
Each goes into the section or the list its comment names. Create a section, or a list, that the
file does not have yet; the sections sit inside `objects = { … }`.

```
/* Begin PBXBuildFile section */
		AD0000000000000000000011 /* HeadlessKit in Frameworks */ = {isa = PBXBuildFile; productRef = AD0000000000000000000002 /* HeadlessKit */; };
		AD0000000000000000000012 /* HeadlessKitUI in Frameworks */ = {isa = PBXBuildFile; productRef = AD0000000000000000000003 /* HeadlessKitUI */; };

/* The app target's PBXFrameworksBuildPhase: in files = ( … ) */
				AD0000000000000000000011 /* HeadlessKit in Frameworks */,
				AD0000000000000000000012 /* HeadlessKitUI in Frameworks */,

/* The app's PBXNativeTarget: in packageProductDependencies = ( … ) */
				AD0000000000000000000002 /* HeadlessKit */,
				AD0000000000000000000003 /* HeadlessKitUI */,

/* The PBXProject object: in packageReferences = ( … ) */
				AD0000000000000000000001 /* XCRemoteSwiftPackageReference "HeadlessKit" */,

/* Begin XCRemoteSwiftPackageReference section */
		AD0000000000000000000001 /* XCRemoteSwiftPackageReference "HeadlessKit" */ = {
			isa = XCRemoteSwiftPackageReference;
			repositoryURL = "https://github.com/aiarcheology-com/HeadlessKit.git";
			requirement = {
				kind = upToNextMajorVersion;
				minimumVersion = 1.0.0;
			};
		};

/* Begin XCSwiftPackageProductDependency section */
		AD0000000000000000000002 /* HeadlessKit */ = {
			isa = XCSwiftPackageProductDependency;
			package = AD0000000000000000000001 /* XCRemoteSwiftPackageReference "HeadlessKit" */;
			productName = HeadlessKit;
		};
		AD0000000000000000000003 /* HeadlessKitUI */ = {
			isa = XCSwiftPackageProductDependency;
			package = AD0000000000000000000001 /* XCRemoteSwiftPackageReference "HeadlessKit" */;
			productName = HeadlessKitUI;
		};
```

- The five ids are any 24 hexadecimal characters that no other object in the file uses.
- A list the file lacks is written whole, as a key of the object its comment names, each entry
  ending with a comma: `packageReferences = ( … );` in the `PBXProject` object,
  `packageProductDependencies = ( … );` in the app's `PBXNativeTarget`.
- **A new source file**, the adapter. A target with `fileSystemSynchronizedGroups` compiles
  every file in those folders: add nothing. An older project lists each file, in four places:

  ```
  /* Begin PBXBuildFile section */
          AD0000000000000000000021 /* AppHeadless.swift in Sources */ = {isa = PBXBuildFile; fileRef = AD0000000000000000000020 /* AppHeadless.swift */; };

  /* Begin PBXFileReference section */
          AD0000000000000000000020 /* AppHeadless.swift */ = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = AppHeadless.swift; sourceTree = "<group>"; };

  /* The PBXGroup of the folder that holds the file: in children = ( … ) */
                  AD0000000000000000000020 /* AppHeadless.swift */,

  /* The app target's PBXSourcesBuildPhase: in files = ( … ) */
                  AD0000000000000000000021 /* AppHeadless.swift in Sources */,
  ```
- A project file from before Swift packages may need a newer format: if Xcode rejects the entries,
  set `objectVersion = 52;` or higher at the top of the file.
- To pin one release exactly, the requirement is `kind = exactVersion; version = "<version>";`
  in place of the two `upToNextMajorVersion` lines (quoted, since a version may hold a hyphen).
- To follow a branch, or to pin one commit, of a kit that is not released yet, the requirement
  is one of these, again in place of those two lines:

  ```
              requirement = {
                  kind = branch;
                  branch = "feature/my-branch";
              };

              requirement = {
                  kind = revision;
                  revision = 1c6264905e9f39ca2e4a9f54463eb09f57b62fb9;
              };
  ```

  `branch = main;` needs no quotes; Xcode writes a name that holds a `-` in quotes, as above. A
  revision is the full 40-character commit hash. A branch moves: the build takes what
  `Package.resolved` recorded until the packages are resolved again. In a `Package.swift` the
  same two are `.package(url: …, branch: "main")` and `.package(url: …, revision: "<hash>")`.
- Resolving is optional: the next build resolves the package. To do it on its own, into the
  derived data the build uses, run
  `xcodebuild -resolvePackageDependencies -project <App>.xcodeproj -scheme <App> -derivedDataPath <the build's path>`;
  `-derivedDataPath` needs `-scheme`, and without both the packages go to Xcode's default
  location.
- For a checkout on disk instead of the URL, the reference is an `XCLocalSwiftPackageReference`
  with `relativePath = <path to the kit>;` in place of `repositoryURL` and `requirement`, and the
  two product dependencies carry no `package =` line. The examples' project files are written
  this way.

### Screens in a local Swift package

When the app target is a few lines and the views and models live in a local package, add the kit
to that package, not to the Xcode project. The dependency goes in the package's `Package.swift`,
and each target links the products it imports: `HeadlessKit` in the target that holds the adapter,
and `HeadlessKitUI` (or `HeadlessKitUIKit`) in the target that calls `.headless` (or
`HeadlessUIKit.serve`).

```swift
dependencies: [
	.package(url: "https://github.com/aiarcheology-com/HeadlessKit.git", from: "1.0.0")
],
targets: [
	.target(name: "Screens", dependencies: [
		.product(name: "HeadlessKit", package: "HeadlessKit"),
		.product(name: "HeadlessKitUI", package: "HeadlessKit")
	])
]
```

Put the adapter in the module that owns the model, so it reaches internal types. The app target
links nothing of the kit when the call site is in the package; a target links only the products
whose modules it imports. The package's own `platforms` must be iOS 16 and macOS 14 or later. The Release footprint is unchanged: the [binary check](RELEASE.md#check-it) passed on an app
that links the kit only through a local package.

**An app split over several packages.** The adapter needs models that are `internal` to
different packages. Keep one adapter, in the app target or the package with the call site, and
give each other package a small `public` facade it can call: a type that owns or reaches that
package's model and offers the few reads and calls the adapter needs. A facade that only passes
values needs nothing of the kit; one that returns `JSONValue` or builds actions links
`HeadlessKit` in its own `Package.swift`. Widening a few declarations to `public` is the
alternative when a package has little to expose.

- Every place that names the kit (the Xcode project and each `Package.swift`) must state the same
  requirement, or the packages do not resolve.
- A view model held in a view's `@State` has no instance the adapter can reach. Hoist it into a
  model the view and the adapter share
  ([When the state is in the views](SWIFTUI.md#when-the-state-is-in-the-views)). An adapter or a facade
  that owns a second instance is the last resort: it re-enacts what the view does with its own,
  and it forecloses live views, where the view's instance is the one on screen.
- A package that links the kit carries it into every Debug target that links the package, a
  widget or an extension included. Release stays empty; to keep such a target clean in Debug too,
  put the adapter in a target the extension does not link.
