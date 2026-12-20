# Command-line reference

[HeadlessKit](../README.md) · [Commands and options](#commands-and-options) · [Timeouts](#an-app-that-does-not-answer) · [headless.json](#headlessjson) · [Custom projects](#more-than-a-file-conform-to-headlessproject) · [Agent tools](AUTOMATION.md)

## Drive it from the command line

`headless` builds the app, installs it on a Simulator device of its own and sends it commands.
From the directory that holds `headless.json`, run
`swift run --package-path <kit checkout> headless <command>`.

`swift run` writes its `.build` into the package directory, so do not point it at a shared or
read-only checkout. Clone the kit into the app's own ignored build directory, as in
[Try it in your app](INSTALL.md#try-it-in-your-app). For example, to read the CLI help for 1.4.0 run

```sh
git clone --branch v1.4.0 https://github.com/aiarcheology-com/HeadlessKit.git .build/HeadlessKit
swift run --package-path .build/HeadlessKit headless help
```

For a checkout you must not write into, give `swift run` a build directory of your own:
`swift run --package-path <kit checkout> --scratch-path <dir> headless <command>`.

`swift run` adds a few seconds to every call. For a series of `exec` commands, run the binary it
built: `.build/HeadlessKit/.build/debug/headless exec state`.

Run `headless doctor` from the app directory. It reads nearby Xcode project
files and checks up to 5,000 Swift files. These checks are advisory for conditional Swift
code, workspaces and settings inherited through xcconfig files. Verify a Release build too.
The launcher requires an iPhone runtime running iOS 17 or later within the selected SDK.

## Commands and options

HeadlessKit 1.4.0 adds the [live automation commands](AUTOMATION.md) from `mcp`
through `device-port`, `exec capabilities` and target selection options.

| Command | What it does |
|-|-|
| `init` | Generate `headless.json`, a Debug adapter and a smoke scenario. Select a project or workspace with `--project <name>` and the app scheme with `--scheme <name>`. Use `--force` to replace an existing `headless.json`. |
| `doctor` | Check the selected Xcode, Simulator runtimes, project, package links, deployment settings, Debug guards, lint exclusions and Git ignores. This read-only command also reports missing `headless.json`. A `FAIL` produces a nonzero exit. |
| `mcp` | Serve agent tools over stdio for a running app. |
| `watch` | Subscribe to command completions, route changes and adapter events. |
| `run` | Run one scenario against the current app, keeping its data. |
| `upload` / `download` | Transfer binary artifacts by opaque ID. Use `download <id> --output <file>`. |
| `record` | Save successful commands as a scenario. Use `start [--include <key,key>]`, `stop --output <file>` or `cancel`. |
| `device-port` | Read a developer app's listening port for USB forwarding. |
| `build` | Runs the project's build for installation `a`'s device. |
| `up` | Installs and launches the headless app on an installation's device, keeping its data. Prints one JSON object: `device`, `endpoint` (`host:port`, never the token), `protocolVersion`, `routes` (how many the app declares) and `metadata` (the app's handshake metadata). With a `headless.json` whose launch block is not empty, also `launch`: the block the launch used, with `environment` as the variables' names only. |
| `exec <command>` | Sends one command to a running app and prints the JSON response on one line: `help`, `state`, `actions`, `map`, `goto <route>`, `perform <action> [k=v…]`, `wait <condition> [k=v…] [timeout=s]`; `wait route <name>` is short for `wait route route=<name>`. `perform` takes only an action the current screen offers (`state` lists them); `goto` first. |
| `open <url>` | Opens a URL in the running app, as a deep link arrives (`simctl openurl` on the installation's device). Prints nothing; follow with `exec wait route <name>`. |
| `down` | Quits the app and shuts the device down. A named device retains data. A disposable device is removed. |
| `reset` | Erases the device: the next launch is a fresh install. |
| `test [file…]` | Builds, then runs each scenario on freshly erased devices. With no files, every `*.json` in the scenarios directory, sorted by name. `--launch <file>` runs them with another launch block; `--step-timeout <seconds>` bounds each step. |
| `help` | Prints the commands and options; so do `-h` and `--help`. |

[Agent tools and running targets](AUTOMATION.md) covers `exec capabilities`, the new commands
and target selection. Put `--session <name>`, `--endpoint <file>` or `--device <UDID> <bundle> <port>`
immediately after the command. `up --session auto` creates a disposable device. Save the returned
session name and use `down --session <name>` to remove it. `test --session auto` cleans up at exit.
If your project defines its own `--session` option for `up`, select the Simulator first with
`up --simulator-session agent-1 --session app-value`.

- `--state <name>` selects the installation for `up`, `open`, `down`, `reset` and commands on a running Simulator app. The default is `a`. Names are
  1 to 40 lowercase letters, digits or `-`.
- `--app-moves oneHop|off` (`up`, `test`): `off` accepts only declared transitions, to audit the
  navigation map. The default run is the gate.
- `--launch <file>` (`up`) launches the app the way a scenario does, so `exec` explores the same
  app the scenarios test: `up --launch HeadlessScenarios/counter.json`. The file, relative to the
  working directory, is one of two things. A scenario: `up` takes the `launch` block of the
  installation that `--state` names (default `a`), and `{}` when it has none. Or a JSON object
  that is the launch block itself. See [launch fields](SCENARIOS.md#installations-and-launch).
  `stage` sources resolve against the `headless.json` directory. Without `--launch`, `up`
  launches with the project-wide block, `launch` in [headless.json](#headlessjson), and without
  one, with no arguments, no environment and nothing staged. A field the file's block has
  replaces the project's; a field it leaves out is the project's.
- `--launch <file>` (`test`) runs the scenarios with another launch block, without editing
  `headless.json`: `test --launch live.json`, where `live.json` is
  `{ "arguments": ["-backend", "fixture", "-headlessViews", "live"] }`. The file, relative to the
  working directory, is a JSON object that is the launch block itself; a scenario file is
  refused, since a run launches every installation of every scenario. It sits between the two
  blocks a run already has, **project < `--launch` < scenario**, with the one rule they share: a
  field the file has replaces the project's whole, a field it leaves out is the project's, and
  an installation's own block is laid over both. So the file restates the project's arguments
  it wants to keep, and a scenario that states its own `arguments`, or opts out with
  `"stage": {}`, keeps them: `test` prints a `note:` under such a scenario, naming the fields
  the file did not reach. The file is read and checked before the build. It cannot be combined
  with `--lint`, which launches nothing.
- `--step-timeout <seconds>` (`test`, `exec`) is how long the tool waits for the app to answer
  one command, in place of the project's `stepTimeout` ([headless.json](#headlessjson)); the
  default is 660 s. See [An app that does not answer](#an-app-that-does-not-answer).
- `up` keeps the device's data, so after a `test` it serves what the last scenario left. Run
  `reset` first for a fresh install.
- **Deep links.** `open` hands a URL to the device, and the app receives it in its own
  `onOpenURL` or scene delegate: `headless open 'counter://settings?step=3'`, then
  `headless exec wait route settings`. The adapter needs no action for it. `open` works only on
  an app that `up` is serving and answers: a link that starts the app is refused, since the
  device would launch it without headless mode. For a custom scheme the tool first records the
  scheme's approval on the device, so the Simulator's "Open in “App”?" alert does not hold the
  link: a Simulator preference written on the tool's own device, verified on iOS 27.0 only.
  `open` asks the app again after the delivery, and fails, terminating the app, when the
  process that answered before is gone. Errors name the link with its query values
  replaced by `…`. In a scenario the same thing is the step `openURL`; see
  [docs/SCENARIOS.md](SCENARIOS.md#openurl), which also says where `onOpenURL` must go in a
  SwiftUI app.
- **A launch that is retried.** On a device just erased, `simctl launch` can fail with
  `NSPOSIXErrorDomain` 3 while the device settles, and the tool tries again, up to five times.
  Each retry is one line on standard error: `  launch on headless-a: attempt 1 failed (the device
  is still settling); retrying`. A failed attempt may have started the app all the same, and the
  app then wrote what it writes once (a first-launch default, a Keychain item). So on an
  installation that starts pristine the tool uninstalls the app and installs, grants and stages
  again before the next attempt: the app starts on a first launch whichever attempt succeeds.
  Pristine means `test`'s first launch of an installation, which erases the device (the Keychain
  is reset again there too), and `up` on a device the app is not on: a new device, or one
  `reset` erased. `up` over an installed app and a `relaunch` step keep the data they find and
  only launch again; so does `up` when `simctl` cannot say whether the app is installed. `--report` counts the retries (`launches[].retries`).
- **A launch that exits.** When the app exits before it listens, `up` and `test` say why: first
  the `reason:` its standard error gives (the `*** Terminating app due to uncaught exception …,
  reason: …` line of an Objective-C exception up to its call stack, or the last `Fatal error:`
  line), then the last
  20 lines of the app's standard error (a dyld error lands there), then
  the path of the newest crash report for the app's executable (the launched process's, when the
  report names its process) with its exception, termination and application-specific lines, and
  `raised at` or `crashed at <file>:<line> in <symbol>`: the first frame with a source file. The
  tool waits up to 15 s for the report, which the system writes seconds after the exit, and
  only for an app that exited.
  Neither is printed when there is nothing to read; the hint to check the launch arguments and
  the device log always is. The standard error of a headless launch goes to
  `tmp/headless-launch/stderr.log` in the device's data directory and is replaced on each launch.
  If a launch fails with that redirection, the tool launches once more without it and says so on
  stderr; that launch has no standard error to show.
- **The app's standard error.** `up` prints the log's path on the host as `stderr` in its JSON.
  The file is inside the device and goes when the device shuts down, so `down` first copies a
  non-empty log to `$TMPDIR/headless-launch/<device>.stderr.log` and prints where; `test` does
  the same for each installation a failed scenario launched, under its failure lines, to
  `<device>.<scenario>-<checksum>.stderr.log`. A later copy of the same name replaces the earlier
  one.
- **An app that will not serve.** When the application closure throws a `HeadlessRefusal`, or the
  server cannot start, the app says so in `status.json` beside its endpoint file. `up` and `test`
  stop as soon as they see it: `the app on <device> refused to serve: <reason>`, or
  `… failed to start headless mode: <reason>`. A launch that only times out prints the app's
  standard error so far.
- `--format json|dot|declaration` (`exec`): `json`, the default, prints the response; `dot`
  renders a `map` result as a Graphviz graph; `declaration` prints the map the app declares,
  without the live fields, as a map file. `dot` and `declaration` render only `map`. Options go
  before the app's command: `exec --format declaration map > HeadlessMap.json` writes the map
  file.
- `--no-build` (`test`) uses the app already built.
- `test` keeps a build that succeeds quiet: it prints `Building…`, and the build's output only
  when the build fails, all of it. `headless build` passes the output through. (A `HeadlessProject`
  of your own prints whatever its `build` prints.)
- `exec` prints the response with the members a reader looks for first: `ok`, `error`, `route`,
  `state`, `result`, `execution`, `context`, then `id`, and the long `actions` array last.
  `exec --no-actions <command>` leaves `actions` out (JSON only; the option goes before the
  command).
- `exec perform <action> name=` sends the empty string for a string parameter. A value the
  command line cannot convert to the declared kind is rejected by the tool, in text on stderr.
- `--lint` (`test`) only checks the scenarios, with no build and no Simulator: the schema, JSON
  pointer syntax, and that every `${name}` is captured by an earlier step, with or without a map;
  routes against the map only when `headless.json` names one; and, when the map has a catalog,
  every `perform`'s action and arguments and the `expect route`s no landing can meet. It says
  which checks it skipped, and refuses a map file with problems. It cannot know the app's state
  keys; those fail only in a run ([docs/SCENARIOS.md](SCENARIOS.md#the-static-check)).
- `--report <file>` (`test`) also writes every scenario's report to `<file>` as a JSON array,
  failures included. It cannot be combined with `--lint`.
- `--coverage` (`test`) prints, after the run, which `(route, action)` pairs of the map's catalog
  the scenarios executed, and which were rejected, skipped or never reached. It needs a map with
  a catalog, cannot be combined with `--lint`, and does not change the exit status
  ([docs/SCENARIOS.md](SCENARIOS.md#--coverage)).
- `test` prints one line per step: its mark, where it is, its command, and where the handler that
  ran started and where the app was after; `→ <route>` alone when no handler ran:
  `✓ steps[4] goto settings via open-settings: counter → settings`. See
  [docs/SCENARIOS.md](SCENARIOS.md#output) for the marks and the report's fields.
- Exit codes: 0 on success; 64 for a usage error: a bad command line (an unknown command or
  option, a missing or bad option value, `--report` or `--coverage` with `--lint`, `--coverage`
without a map that has a catalog), a `headless.json` that is
  missing or cannot be read (an unknown key included), or a step the tool cannot take yet (no
  build, no device, the app not running, no scenarios); 1 for everything else: a failed scenario,
  a non-ok `exec` response, an `exec` command the command line rejects (`exec frob`,
  `exec --format dot state`), a refused handshake.

## An app that does not answer

The tool waits up to the **step timeout** for the answer to each command it sends: a scenario
step, an `exec`, the reads around `open`. The default is **660 s**: a `wait` may run for 600 s,
the most a session accepts, and must still end in the app, with its own `timeout` response, so
the tool waits a minute longer than that. The default is deliberately not lower: a long `wait`
or a slow action that passes today would start to fail.

An app that hangs therefore costs 11 minutes per step, unless the project says how long its
slowest step is: `"stepTimeout": 60` in `headless.json`, or `--step-timeout 60` on `test` or
`exec` for one run. Keep it above the longest `wait` timeout and the slowest action the
scenarios use: a command still running in a working app when it passes fails the same way.
`test` prints a `note:` under a scenario whose `wait` step is given as long as the step timeout
or longer. When it passes, the step fails with what the tool knows:

```
  ✗ steps[1] perform hang
❌ hang
   steps[1]: the app on headlesskit-counter-a did not answer `perform hang` within 10 s, and the connection stayed open: the process is running. Either its main thread is blocked (a deadlock, a synchronous wait, a loop that does not end), or the command is still waiting in the app for something that has not happened (a handler's `await` that does not return)
     to see which, sample the process while it is still running: sample 62279 3
     a blocked main thread shows in `com.apple.main-thread`, the first in the call graph; one that is idle there means something else is being waited for. `headless test` terminates the app when the scenario ends: to keep it, run `headless up`, send the command with `headless exec`, then sample
```

- **Open and silent is not a crash.** An app that exits closes its connection, and the step
  fails at once, as a closed or failed connection. A timeout means the process is alive. It
  does not say why it is silent. The session runs on the main actor, so an app whose main
  thread is blocked answers nothing, a `state` included; a handler that awaits something that
  never happens leaves the main thread idle and its own command unanswered. The sample tells
  the two apart.
- **The first line says what was being waited for.** The limit covers each wait of a command:
  for the connection, for the hello when the command has to connect first, for the request to
  be written, and for the response. Only the last reads "did not answer `<command>`". The
  others say the command was not sent: `accepted a connection but did not answer the hello`,
  `stopped reading: … could not be sent whole`, `no connection … was made`.
- **`sample` reads it.** A Simulator app is a process of the Mac, so the Mac's own
  `sample <pid> <seconds>` works on it, with no `simctl`. The call graph of
  `com.apple.main-thread` shows the frame it waits in.
- **`test` has terminated the app by the time you read the failure.** Start it with `up`, send
  the same command with `exec --step-timeout 10 …`, and sample while it hangs or after `exec`
  gave up: `up` leaves the app running. `exec` did not launch the app and knows no pid, so the
  command it prints finds the process by the device's path and the app's executable:
  `sample $(pgrep -f '<device UDID>/.*\.app/<executable>( |$)') 3`. When the tool cannot name
  the executable either (the build is gone), it prints no command, only how to find the pid: a
  pattern without the executable would match any app on the device.
- **`open` fails the same way.** Its read before the link and its read after it have the step
  timeout and the same text; an app that is only silent is not terminated.
- **Each teardown step waits again.** The run's steps stop at the first failure, but teardown
  still runs. The tool dropped the connection when the step timed out, so each teardown step
  for that installation connects again and waits out the timeout once more while the app stays
  blocked.
- **A launch has its own deadline, not the step timeout.** `up` and each scenario launch wait
  120 s for the app to publish its endpoint and answer the hello, however short or long the
  step timeout is. An app that accepted the connection and never answered the hello fails the
  launch when those 120 s have passed:
  `published its endpoint and accepted a connection, but did not answer the hello within the 120 s a launch has`,
  with the `sample` command; the failed launch leaves the app running, so it can be sampled.
- A `HeadlessProject` of your own returns `stepTimeout`; a `HeadlessClient` of your own takes
  the limit per command, `send(_:timeout:)`, or for all of them, `requestTimeout:`
  ([docs/API.md](API.md#driving-it-in-process-inprocessdriver)).

## headless.json

Relative paths resolve against the file's directory; an unknown key is an error.

| Key | Default | Meaning |
|-|-|-|
| `app` | required | The iOS Simulator `.app` bundle to install. |
| `build` | none: `build` and `test` refuse; use `test --no-build` | An argv array, run without a shell in the file's directory. `{destination}` in any element becomes the device's UDID. The build does not inherit `SDKROOT`, `CPATH` or `LIBRARY_PATH`, which `swift run` sets for the Mac. |
| `bundleIdentifier` | `CFBundleIdentifier` from the app's Info.plist | The app to launch. |
| `devicePrefix` | `headless-` | Names every device the tool uses; must end with `-`. |
| `scenarios` | `HeadlessScenarios` | The directory `test` reads. |
| `launch` | none: a launch uses only its own block | The project-wide launch block, the same shape as a scenario's: `arguments`, `environment`, `privacy`, `stage`, `resources`, `requires`. Every launch starts from it: `up`, `up --launch`, `test --launch`, each scenario's installations, relaunches. See below. |
| `stepTimeout` | `660` | Seconds the tool waits for the app to answer one command, a number above 0: each scenario step, each `exec`, the reads around `open`. `test --step-timeout` and `exec --step-timeout` replace it for one run. Keep it above the longest `wait` timeout and the slowest action; see [An app that does not answer](#an-app-that-does-not-answer). |
| `map` | none: the route checks before a run are skipped | A checked-in copy of the navigation map the app declares (`{"routes": […]}`), written with `exec --format declaration map > HeadlessMap.json`. `test` and `test --lint` check every route the scenarios name against it before anything is built, and, when it has a catalog, every `perform`'s action and arguments. Regenerate it when the adapter's map changes. |

A launch block can prepare Simulator `resources` and name capabilities it `requires`.
It also takes `arguments` for the app, `environment`, variables for the app's process,
`privacy`, the services granted with `simctl privacy` so no permission prompt appears
(`["location"]`), and `stage`, fixture files or whole directories copied into the app's data
container before every launch, relaunches included; see
[docs/SCENARIOS.md](SCENARIOS.md#installations-and-launch). A block belongs to a scenario's
installation, to the file `up --launch` names, or, as `launch` here, to the whole project:

```json
{ "app": ".build/Debug-iphonesimulator/Countries.app",
  "launch": { "arguments": ["-countriesBackend", "fixture"],
              "stage": { "Documents/fixtures": "Fixtures/countries" } } }
```

One rule joins the two. **A field the scenario's block leaves out is the project's; a field it
has replaces the project's whole**, `[]` and `{}` included. Nothing is merged inside a field and
there is no syntax to delete one entry: a scenario that adds one staged file restates the
project's entries, and a scenario that wants none of them writes `"stage": {}`. An empty `stage`
stops the copying; it does not erase what an earlier launch staged on a device that kept its
data. The project's block is checked when `headless.json` is read, before anything is built.
`up` prints the block a launch used as `launch` in its JSON, with `environment` as the
variables' names, never their values. `test --launch <file>` puts one more block between the
two, for one run: project < `--launch` < scenario, by the same rule
([Drive it from the command line](#drive-it-from-the-command-line)).

**Pin the locale.** A device the tool creates takes the Mac's language and region, so on a Mac
with a European region a price reads `1.000.000,00 €`, and a scenario that expects
`€1,000,000.00` passes on one machine and fails on the next. Pin both in the project-wide
block, where every launch gets them:

```json
{ "app": "…", "launch": { "arguments": ["-AppleLocale", "en_US", "-AppleLanguages", "(en)"] } }
```

`-AppleLocale` takes a locale identifier. `-AppleLanguages` takes a list, and the parentheses
are part of the value: `"(en)"`. With this pair the same price reads `€1,000,000.00`. (In the
one run made, on the iOS 27.0 Simulator, a bare `"en"` left the device's first language as it
was.) A scenario that states its own `arguments` replaces
the project's whole, so it restates the two.

A build with a build-tool plugin (the SwiftLint plugin, say) fails at "Validate plug-in" in a
non-interactive build without `-skipPackagePluginValidation` in the `build` argv. A tool that
scans the repository sees the package checkouts under an in-repository `-derivedDataPath`:
exclude `.build` in its configuration ([Install](INSTALL.md#install)).

### An unsigned build: entitlements and app groups

A `build` argv with `CODE_SIGNING_ALLOWED=NO` makes an app without its entitlements: no app
group, no iCloud container. The app's lookups for them then fail, and many apps fall back in
silence, to another container or an in-memory store; one adoption ended on an in-memory store,
and its CloudKit code raised an exception. Leave signing on when the Simulator build works
with it. Otherwise make the fallback explicit under `#if DEBUG`, report in `state()` which store is
in use, and prove persistence with a `relaunch`, which an in-memory store fails.

## More than a file: conform to `HeadlessProject`

A project that needs more writes its own tool: a macOS executable that links
`HeadlessSimulatorLauncher` and conforms a type to `HeadlessProject`. Only `app` is required;
every other requirement has the default `headless.json` uses. `upOptions` adds `up` options that
fill the launch block, on top of the block `--launch <file>` gave. A project option named
`launch` replaces the tool's `--launch`: the tool's is then hidden, and `up` and `help` say so.
`prepareLaunch` turns that block, or a scenario's `launch`, into a `HeadlessLaunchPreparation`:
the app's `arguments`, its `environment`, the `privacy` services to grant it, and a `stage`
closure that writes into the app's data container before every launch.
`accept` checks the handshake; throw to refuse, and the tool closes the connection and terminates
the app. `build(destination:)` runs your build; call `destination()` only when you need the
device, since it may create one. `willInstall` runs before every install,
`validateWorkingDirectory` before every command, and `invocation` names the tool in hints.
`stepTimeout` is how long the tool waits for one answer, 660 s by default; `test` and `exec`
take `--step-timeout` whatever the project.

```swift
do {
    try await HeadlessTool.run(Array(CommandLine.arguments.dropFirst()), project: MyProject())
} catch {
    if let message = HeadlessTool.message(for: error) {
        FileHandle.standardError.write(Data("Error: \(message)\n".utf8))
    }
    exit(HeadlessTool.exitCode(for: error))
}
```

`HeadlessTool.message(for:)` is nil when the command already reported the failure. For a unit
test that every committed scenario names declared routes, use `HeadlessRouteLint` from
`HeadlessScenario`: `HeadlessRouteLint(mapFile:)` then `check(_:)` on the scenario files.
