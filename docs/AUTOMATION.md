# Driving a running app

Build the host tool with `swift build`. From the repository root, try the following in a shell.
The session name printed by `up` identifies this disposable Simulator.

```sh
tool="$(swift build --show-bin-path)/headless"
cd Examples/CounterApp
"$tool" build
"$tool" up --session auto
```

Set `session` to the returned `session` value. Then try a recording.

```sh
"$tool" exec --session "$session" capabilities
"$tool" record --session "$session" start --include value
"$tool" exec --session "$session" goto settings
"$tool" exec --session "$session" perform set-step value=3
"$tool" exec --session "$session" goto counter
"$tool" record --session "$session" stop --output /tmp/counter-demo.json
"$tool" run --session "$session" /tmp/counter-demo.json
"$tool" down --session "$session"
```

## Sessions and ownership

Put target selection first after the verb, before `--state` or any other options. Without it
the original device names still apply. `--session agent-1` scopes every installation, including
a scenario's `a` and `b`, to devices named `<devicePrefix>session.agent-1.<installation>`.
Use a distinct name per agent. A name uses the same letters, digits and hyphens as an installation.
Named sessions keep their data across `down` and `up`. As with the default installation, `reset`
and `test` erase data. Builds still use the project's configured output directory.

`--simulator-session` is the explicit spelling of `--session` for Simulator selection.
If a custom project defines an `up` option named `session`, select the Simulator first with
`up --simulator-session agent-1 --session app-value`. A bare `up --session agent-1` is
ambiguous in that project and fails before touching a device.

`up --session auto` allocates a unique name. Use it with every subsequent command, including
`down`, which removes the temporary device after checking its name and recorded UDID.
`test --session auto` allocates devices for one run and removes them when the run finishes.
Cleanup needs the ownership record in the user's temporary directory. If the process is killed
or the record disappears, a device can remain. A nonblocking per-device lock protects commands
and scenario runs from other CLI processes using the same temporary directory. The lock lasts
for the command, including the lifetime of an MCP server. `watch` can run concurrently.

### Simulator templates

A new device, and a device a fresh launch resets, is a clone of a template: one device per
project, runtime and device type, named `<devicePrefix>template.<runtime>.<device type>`, that
has booted once to the end of first boot and stays shut down. A created or erased device spends
a long first boot; a clone starts past it. Each clone is still a device of its own: nothing is
shared between installations or sessions.

The first run on a runtime prepares the template and says so. Runs that need the same template
wait for each other while it is prepared.

**Only devices the tool recorded making are reused or deleted.** A device that merely carries a
template's name, several devices under one, or a recorded template of another runtime or type is
left alone, and the device is created or erased as without templates.

Every clone, a new device's too, is made under a unique staging name, recorded as soon as
`simctl` prints its UDID, and checked in the listing (its UDID, name, runtime and type, and that it
is available; the lookup is retried a few times) before it takes the installation's name. A clone
that cannot be checked is not deleted then, but a disposable session's cleanup removes it by its
record; one that is checked but unusable is deleted. A new device's clone takes the name only
while no other device holds it, checked before and after the rename. It is recorded under that
name first, so a naming that cannot be confirmed (the listing fails) is settled by the next launch
or by a disposable session's cleanup. If another device appears under the name, the clone is
deleted, by its UDID and the name both confirmed, and the other device is left alone; if the clone
itself was renamed outside the tool, it is left alone and no longer recorded. Either way the run
stops with an error.

**A fresh launch replaces the device instead of erasing it.** Once the clone is checked, the name
must still identify exactly the device the launch found; if it was renamed, deleted or duplicated
meanwhile, the clone is deleted and the launch stops with an error, deleting and erasing nothing.
A session's ownership record then names the clone; only then is the used device deleted and the
clone renamed. Until the delete, any failure deletes the clone and leaves the used device in
place, erased as before, but only once the name is confirmed to still identify exactly that
device: if it changed, nothing is erased and the launch stops with an error. If the record cannot
be handed back to the used device either, the device is recorded for recovery, the launch stops
with an error, and the next launch or the session's cleanup takes it back, with or without the
session's own record. The delete is the point of no return: if the rename then fails,
the clone is deleted too, the launch stops with an error, and the next run creates the device
again. A disposable session's cleanup also removes any staging clone it recorded. The replacement
keeps the device's runtime and device type, so an iPad made under an installation's name stays an
iPad, but it is a new device with a new UDID. If you rely on a stable UDID, set
`HEADLESS_SIMULATOR_TEMPLATES=0` to create and erase devices in place, as before.

Records and locks are kept in `~/Library/Caches/HeadlessKit/SimulatorTemplates`. Delete a
template device to have the next run prepare it again.

## Simulator resources

In `headless.json` or a scenario installation, set the following fields inside `launch`.

```json
{
  "resources": {
    "photos": ["Fixtures/cat.jpg"],
    "location": { "latitude": 52.52, "longitude": 13.405 },
    "appearance": "dark",
    "locale": "de_DE"
  },
  "privacy": ["photos", "location"],
  "requires": ["photoLibrary"]
}
```

A custom `HeadlessProject` can accept these same two fields in `prepareLaunch(_:)`.
Remove `resources` and `requires` from the app-specific options, build the launch plan, then call
`try plan.applySimulatorOptions(resources: resources, requires: requires, relativeTo: root)`
with the project directory. This preserves the app's own arguments and staging closure.

The host resolves media relative to the project directory under the same rules as staged
files. It sets light or dark appearance, sets location and imports media once before installation.
Launch retries and scenario relaunches do not import a second copy. Repeating `up` imports again.
These settings belong to the simulator and can persist. Use a disposable session for a fresh library.
The locale is passed to the app through `-AppleLocale` on every launch. Language selection is
independent. Each launch block replaces an inherited `resources` object as a whole.

## Discovery and live events

`exec capabilities` prints the app platform, whether it runs in a Simulator and the capabilities
the adapter reports at handshake time. Use names that express what the app can currently do.
An omitted name is unknown. A launch requiring it fails, as does a launch on an older peer
that reports no capabilities. Permission grants and capability declarations are independent.

An existing adapter can add the following members and change its conformance from
`HeadlessApplication` to `HeadlessFeatures`. Here `canReadPhotos` is the app's own availability check.

```swift
var headlessCapabilities: [String: Bool] { ["photoLibrary": canReadPhotos] }
let headlessEvents: HeadlessEvents? = HeadlessEvents()
```

Publish changes from the main actor, for example
`headlessEvents?.emit("progress", data: .number(fraction))`. Keep the same event source throughout
the session. Only publish values safe to show a client.

Run `headless watch` in another terminal. It sends a hello with `observe: true`, receives
`{"event":"subscribed"}` and prints one JSON object per event. Any adapter gets `commandCompleted`
with the command name, route and success flag. A handler that lands on another route also
produces `routeChanged`. Publish independent, asynchronous changes explicitly. Observers cannot
issue commands. Events are live only and a slow observer disconnects after 64 outstanding sends.

In Swift, `HeadlessClient.watch(_:timeout:receive:)` gives each setup operation its own timeout
(10 seconds by default). This covers connecting, sending the hello and waiting for `subscribed`.
After that, a quiet stream stays open indefinitely. Return `false` from the callback to finish
after an event, or cancel the watching task to stop while the stream is quiet.

## Artifacts

`headless upload ./photo.jpg` copies a file and returns a JSON object with an `id`.
Pass that UUID as a string argument to an action. In the adapter,
`try HeadlessArtifacts().file(for: id)` locates it. For output, call
`try HeadlessArtifacts().store(resultURL)` and return the resulting ID. Fetch it with
`headless download <id> --output ./result.jpg`. Downloads refuse existing files.
The bytes stay outside JSON. The local store stages copies in a private directory and
publishes them with owner-only read and write permissions. Files remain beside the endpoint until the adapter calls
`try HeadlessArtifacts().remove(id)` or the installation is erased. For a custom endpoint,
initialize the store with its parent directory. Use regular files and keep private data out
of shared artifacts.

## Recording and replay

A recording belongs to the current process's endpoint. Stop it before restarting the app.
Commands append their steps before releasing control of the app. A file lock serializes
draft updates across processes. Included strings escape literal placeholder syntax on replay.
`record cancel` discards it. Successful state, goto, wait and perform commands become steps with
an assertion on the resulting route. The recorder excludes response bodies, failed commands,
help, map, deep links and scenario runs. It keeps route names and replaces argument values by
environment placeholders such as `${env:HEADLESS_STEP_0_ARG_0}`. Environment values are strings.
For typed numeric and boolean arguments explicitly allow safe keys with `--include value,enabled`
at start or edit the resulting JSON to use typed literals. The allowlist applies to every action.
Avoid including sensitive keys. Review the assertions before committing a recording.

`run <file>` executes one scenario in the current app, prints a report and leaves the app running.
It accepts one installation without launch options, relaunch or openURL. Both `run` and the
MCP scenario tool check the schema, pointers and capture references before sending any step.
They use the running app's route declarations and need no local map. Use `test` for fresh
Simulator launches or multi-installation scenarios.

## Agent tools

Start the app first. Configure an MCP client with the absolute path to the host executable, the
project directory as its working directory and arguments `["mcp"]` or
`["mcp", "--session", "agent-1"]`. The process speaks
[MCP over stdio](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports).
Initialize it and send `notifications/initialized` before listing or calling tools. Calls run
sequentially and stdin EOF ends the server.

| Tool | Input |
|-|-|
| `headless_get_state` | Empty object |
| `headless_get_navigation_map` | Empty object |
| `headless_get_capabilities` | Empty object |
| `headless_navigate` | `route` |
| `headless_perform_action` | `action` and optional typed JSON `arguments` |
| `headless_wait` | `condition`, optional `arguments` and optional `timeout` in seconds |
| `headless_run_scenario` | Inline `scenario` object under the same limits as `run` |

The scenario tool receives an empty host environment. The tools operate the real app and can
change data. Choose a test account and approve only the actions you intend to run.

## macOS and physical iOS targets

For a running Mac Debug app, use `headless exec --endpoint /path/to/endpoint.json state`.
The app must serve on loopback. A custom endpoint in an app-specific directory helps separate
unsandboxed Mac apps. This mode needs no project file.

For a paired physical device, launch the developer build from Xcode with `-interface headless`.
Keep it in the foreground. The Mac needs access to its app container via Xcode's `devicectl` and
a trusted local USB forwarder such as [iproxy](https://github.com/libimobiledevice/libusbmuxd).
Set `udid` and `bundle` to the device UDID and app bundle identifier. In one terminal run

```sh
port=$(headless device-port "$udid" "$bundle")
iproxy -u "$udid" -s 127.0.0.1 "42000:$port"
```

In another terminal use `headless exec --device "$udid" "$bundle" 42000 state`.
Use a free local port and verify that the forwarder started before connecting. Restart the
forwarder after every app launch. The CLI retrieves the endpoint from the app container,
prints only its port with `device-port`, and uses the forwarded connection for commands.
Device artifact transfers go through `devicectl`. Physical-device support is experimental
and depends on the device and toolchain allowing these transfers and loopback forwarding.

Both attachment modes support `exec`, `watch`, `record`, `run`, `mcp`, `upload` and `download`.
Installation, process lifecycle and device preparation remain Simulator functions.
