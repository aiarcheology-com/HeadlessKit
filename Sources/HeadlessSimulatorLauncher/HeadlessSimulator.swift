//
//  HeadlessSimulator.swift
//  HeadlessSimulatorLauncher
//

// Compiled only into Debug builds and host tools; see "Release footprint" in README.md.
#if DEBUG || HeadlessHost
#if os(macOS)

import Darwin
import Foundation
import HeadlessKit
import HeadlessKitTransport
import HeadlessScenario

/// Runs a tool to completion and returns its standard output; a non-zero exit is an error.
protocol ProcessRunning: Sendable {
	/// `environment` is added to the tool's own for this one process; the tool's is never changed.
	func run(executable: String, arguments: [String], environment: [String: String]) throws -> Data
}

extension ProcessRunning {
	func run(executable: String, arguments: [String]) throws -> Data {
		try run(executable: executable, arguments: arguments, environment: [:])
	}
}

/// What the commands reach outside the process through, so a test can replace all of it.
struct HeadlessToolEnvironment: Sendable {
	var session: String?
	var automaticSession = false
	var processes: any ProcessRunning
	/// Whether a process still exists; a launched app that has gone away will never listen.
	var isProcessRunning: @Sendable (Int32) -> Bool
	/// One line of standard output.
	var write: @Sendable (String) -> Void
	/// The pause between attempts of a `simctl` step a freshly erased device may fail.
	var settlingDelay: Duration = .seconds(2)
	/// The look for modified package checkouts before a `headless.json` build, and its budget.
	var checkoutScan = CheckoutScan()
	/// Runs `test`'s scenarios instead of the simulators, for tests.
	var scenarioLauncher: (any InstallationLauncher)?
	/// One line of standard error: a note that must not join a command's output on stdout.
	var writeError: @Sendable (String) -> Void = { line in
		FileHandle.standardError.write(Data((line + "\n").utf8))
	}
	/// Where the system writes crash reports, a simulator app's included.
	var diagnosticReports: URL = FileManager.default.homeDirectoryForCurrentUser
		.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
	/// How long a launch that exited waits for its crash report: ReportCrash writes it afterwards,
	/// seconds later on a busy machine (3.5 s and 11 s were seen). Only an app that exited waits,
	/// and only until its report is there.
	var crashReportWait: Duration = .seconds(15)
	/// How long a launched app has to publish its endpoint and accept the handshake.
	var connectTimeout: Duration = .seconds(120)
	/// Where `down` and a failed `test` keep a copy of a launch's standard error: the original is in
	/// the device, and goes when the device shuts down.
	var keptLogs: URL = FileManager.default.temporaryDirectory.appendingPathComponent("headless-launch", isDirectory: true)
	/// Whether a new device, or one a fresh launch resets, is cloned from a template of its runtime
	/// and device type that has been through first boot once: a clone boots in seconds, where a new
	/// or erased device spends about a minute on first boot. Off here, so a test that scripts
	/// `simctl` sees its plain calls; `.system` turns it on unless `HEADLESS_SIMULATOR_TEMPLATES=0`.
	var simulatorTemplates = false
	/// Where the templates' readiness records and locks are kept.
	var simulatorTemplateDirectory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
		.appendingPathComponent("HeadlessKit/SimulatorTemplates", isDirectory: true)

	static let system = HeadlessToolEnvironment(
		processes: SystemProcesses(),
		isProcessRunning: { pid in !(kill(pid, 0) != 0 && errno == ESRCH) },
		write: { line in
			print(line)
			fflush(stdout) // Ahead of a build's output, which goes straight to the same stream.
		},
		simulatorTemplates: ProcessInfo.processInfo.environment["HEADLESS_SIMULATOR_TEMPLATES"] != "0"
	)
}

/// One installation's simulator, found — or created — by its prefixed name only.
///
/// Agents share this machine's simulators. Every device the tool creates, boots, erases or shuts
/// down is named with the project's `devicePrefix`, and it resolves devices by that exact name
/// alone: there is no way to hand it someone else's device.
struct HeadlessSimulator: Sendable {

	struct Failure: Error, CustomStringConvertible {
		let description: String
	}

	struct InvalidName: Error, CustomStringConvertible {
		let name: String
		var description: String {
			"'\(name)' is not a usable installation name: use 1-40 lowercase letters, digits or '-', starting with a letter or digit"
		}
	}

	let project: any HeadlessProject
	let environment: HeadlessToolEnvironment
	let deviceName: String
	/// How long the app has to answer one command: the run's `--step-timeout`, else the project's.
	let stepTimeout: Duration
	private let prefix: String
	/// The project's own prefix, without a session's part: templates are shared by its sessions.
	private let basePrefix: String

	init(installation: String, project: any HeadlessProject, environment: HeadlessToolEnvironment, stepTimeout: Duration? = nil) throws {
		self.project = project
		self.environment = environment
		basePrefix = try Self.checkedPrefix(project.devicePrefix)
		prefix = basePrefix + (environment.session.map { "session.\($0)." } ?? "")
		deviceName = try Self.deviceName(for: installation, prefix: prefix)
		// The command line's and `headless.json`'s are checked where they are read; this is a
		// project's own.
		let timeout = stepTimeout ?? project.stepTimeout
		guard timeout > .zero else {
			throw HeadlessUsageError("the project's step timeout must be above 0, got \(timeout)")
		}
		self.stepTimeout = timeout
	}

	/// A prefix that sets the tool's devices apart: non-empty, ending in "-".
	static func checkedPrefix(_ prefix: String) throws -> String {
		guard prefix.isEmpty == false, prefix.hasSuffix("-") else {
			throw HeadlessUsageError("the device prefix '\(prefix)' must be non-empty and end with '-', so the tool's devices are told apart from any other")
		}
		return prefix
	}

	/// The device name for an installation, e.g. `a` → `headless-a`.
	static func deviceName(for installation: String, prefix: String) throws -> String {
		let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
		guard (1...40).contains(installation.count),
			  installation.allSatisfy(allowed.contains),
			  installation.first != "-" else {
			throw InvalidName(name: installation)
		}
		return prefix + installation
	}

	/// The launch arguments the tool sets itself: headless mode and the run's `--app-moves`. The app
	/// reads the last occurrence of each, so one among a project's arguments would silently override
	/// the run's rule, and a map audit would pass for the wrong reason.
	static let reservedArguments = Set(HeadlessLaunch(isRequested: true, appMoves: .off).arguments.filter { $0.hasPrefix("-") })

	static func refuseReservedArguments(_ arguments: [String]) throws {
		let reserved = arguments.filter(reservedArguments.contains)
		guard reserved.isEmpty else {
			throw HeadlessUsageError("launch arguments must not include \(Set(reserved).sorted().joined(separator: ", ")): the tool sets headless mode itself, and the transition rule with --app-moves")
		}
	}

	static func isToolDevice(named name: String, prefix: String) -> Bool {
		name.hasPrefix(prefix) && name.count > prefix.count
	}

	/// Launches the app in headless mode — erasing the device first when `fresh`, installing the
	/// current build when `install` — and returns a driver whose client is connected to the new
	/// endpoint.
	func launch(options: JSONValue, fresh: Bool, install: Bool, appMoves: AppMoves) async throws -> SimulatorAppDriver {
		try await launchKeepingLog(options: options, fresh: fresh, install: install, appMoves: appMoves).driver
	}

	/// ``launch(options:fresh:install:appMoves:)``, and where on the host the launch's standard error
	/// is written: `nil` when it is not kept (`launchApp`).
	func launchKeepingLog(options: JSONValue, fresh: Bool, install: Bool, appMoves: AppMoves) async throws -> (driver: SimulatorAppDriver, stderrLog: URL?) {
		guard FileManager.default.fileExists(atPath: project.app.path) else {
			throw HeadlessUsageError("no build at \(project.app.path); run `\(project.invocation) build` first")
		}
		let bundleIdentifier = try project.bundleIdentifier
		let preparation = try project.prepareLaunch(options)
		try Self.refuseReservedArguments(preparation.arguments)
		// Here too: a project's own `prepareLaunch` may fill the arguments and the environment.
		try HeadlessProjectDefaults.checkArguments(preparation.arguments)
		try HeadlessProjectDefaults.checkEnvironment(preparation.environment)
		try HeadlessProjectDefaults.checkPrivacy(preparation.privacy)
		let clock = ContinuousClock()
		var phases: [LaunchReport.Phase] = []
		var phaseStart = clock.now
		func endPhase(_ name: String) {
			phases.append(LaunchReport.Phase(name: name, seconds: ScenarioRunner.seconds(clock.now - phaseStart)))
			phaseStart = clock.now
		}
		let device = try ensureDevice()
		var udid = device.udid
		var knownDataPath = device.dataPath
		if fresh, let replacement = try freshen(udid, cloned: device.cloned) {
			udid = replacement
			knownDataPath = nil
		}
		try boot(udid)
		if fresh {
			// Keychain items survive app deletion by design; the reset keeps a fresh install fresh
			// on a runtime whose `erase` might not clear them.
			try await settling("keychain reset") {
				try simctl(["keychain", udid, "reset"])
			}
		}
		if install {
			try preparation.resources?.prepare(udid) { _ = try simctl($0) }
		}
		endPhase("boot")
		// Whether the app's containers hold nothing anyone means to keep once this call has
		// installed it: the device was erased here, or the app is not on it (a device just
		// created, or erased by `reset`, or one the app was removed from). Asked before the
		// install. Only `simctl`'s own "no such app" counts: any other failure of the lookup says
		// nothing, and an installation whose state is not known keeps its data.
		let startsPristine = install && (fresh || isNotInstalled(udid: udid, bundleIdentifier: bundleIdentifier))
		/// The app as the launch must find it: installed when `install`, granted, staged.
		func prepareApp() async throws {
			if install {
				try project.willInstall()
				try await settling("install") {
					try simctl(["install", udid, project.app.path])
				}
			}
			// After the install, which is what the grant is recorded against, and on every launch, as the
			// staging below: a relaunch re-sends the same options. Not retried as a settling step is: a
			// service `simctl` does not know fails the same way every time. Its words are quoted, and
			// they do not say that (iOS 27.0: "Failed to create TCC authorization record"), so the
			// likely cause is named beside them.
			for service in preparation.privacy {
				do {
					try simctl(["privacy", udid, "grant", service, bundleIdentifier])
				} catch {
					throw Failure(description: "launch privacy: granting \"\(service)\" to \(bundleIdentifier) on \(deviceName) failed (is it a service `xcrun simctl privacy` lists?): \(error)")
				}
			}
			// On every launch, relaunches included: a relaunch re-sends the same options, so the staged
			// files must match the current ones.
			if let stage = preparation.stage {
				// An app still running from an earlier launch (`up` keeps it) could write over the staged
				// files as it is terminated; stop it first. Not running is fine.
				_ = try? simctl(["terminate", udid, bundleIdentifier])
				let container = try await settling("get_app_container") { try dataContainer(udid: udid, bundleIdentifier: bundleIdentifier) }
				try stage(container)
			}
		}
		try await prepareApp()
		endPhase("install")
		// A launch `simctl` reports as failed may have started the app all the same (`NSPOSIXErrorDomain`
		// 3 on a device still settling: "did not return a process handle"), and the app has then
		// written what it writes once: a first-launch default, a migrated store, a Keychain item. On
		// an installation that started pristine nothing else is in the app's containers, so they are
		// thrown away with the app and it is installed, granted and staged again: the next attempt
		// is a first launch too. That covers `test`'s first launch and `up` on a device without the
		// app, after `reset` included. Never otherwise: `up` over an installed app and a relaunch
		// keep the data they found. The Keychain is the device's, not the app's: it is reset again
		// only where this call reset it.
		let restoreFresh: (() async throws -> Void)? = startsPristine ? {
			_ = try? simctl(["terminate", udid, bundleIdentifier]) // Not running is fine.
			try await settling("uninstall") {
				try simctl(["uninstall", udid, bundleIdentifier])
			}
			if fresh {
				try await settling("keychain reset") {
					try simctl(["keychain", udid, "reset"])
				}
			}
			try await prepareApp()
		} : nil
		let arguments = HeadlessLaunch(isRequested: true, appMoves: appMoves).arguments + preparation.arguments
		// The device's data directory, from the listing that found the device; a device just created
		// was in none, so it is asked for.
		let dataPath = knownDataPath ?? (try? self.dataPath(udid)).flatMap { $0 }
		let launched = try await launchApp(
			udid: udid, dataPath: dataPath, bundleIdentifier: bundleIdentifier, arguments: arguments,
			environment: preparation.environment, restoreFresh: restoreFresh
		)
		endPhase("launch")
		let app = silentApp(udid: udid, pid: launched.pid)
		let (client, hello) = try await connectWhenListening(udid: udid, bundleIdentifier: bundleIdentifier, launched: launched, app: app)
		endPhase("connect")
		do {
			try preparation.checkCapabilities(hello)
			try project.accept(hello, appMoves: appMoves)
		} catch {
			await client.close()
			try? terminate() // Best effort: the refusal is what the user must see.
			throw error
		}
		let driver = SimulatorAppDriver(client: client, app: app, launchPhases: phases, launchRetries: launched.retries)
		return (driver, launched.logs?.appendingPathComponent(Self.stderrLog))
	}

	/// What a failure names when the app on `udid` goes silent: at its launch, or on a command.
	private func silentApp(udid: String, pid: Int32?) -> SilentApp {
		SilentApp(
			deviceName: deviceName,
			udid: udid,
			pid: pid,
			executable: HeadlessCrashReport.executableName(of: project.app),
			stepTimeout: stepTimeout,
			invocation: project.invocation
		)
	}

	/// `simctl launch`, retried while a freshly erased device is still settling: its first launch
	/// often fails with `NSPOSIXErrorDomain` 3 (`SimulatorSettling`).
	///
	/// The app's `environment` travels as `simctl` reads it: each variable as `SIMCTL_CHILD_<name>` in
	/// the environment of this one `simctl` call. Its standard error goes to a file in the device's
	/// `launchLogDirectory`, so a launch that exits can say why; its standard output is left alone.
	///
	/// `dataPath` is where the device keeps its data on the host. Nil (a `simctl` that does not say):
	/// the app's standard error is not kept, and a launch that exits has only its crash report to show.
	///
	/// `restoreFresh`, when the launch is of a fresh install, is run before every attempt after one
	/// that failed: a failed attempt may have started the app, and what it wrote must not be what
	/// the next attempt starts from.
	private func launchApp(
		udid: String, dataPath: String?, bundleIdentifier: String, arguments: [String],
		environment variables: [String: String], restoreFresh: (() async throws -> Void)?
	) async throws -> Launched {
		let logs = dataPath.map {
			URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(Self.launchLogDirectory, isDirectory: true)
		}
		let child = Dictionary(uniqueKeysWithValues: variables.map { ("SIMCTL_CHILD_" + $0.key, $0.value) })
		func run(redirects: [String]) throws -> Data {
			try environment.processes.run(
				executable: "/usr/bin/xcrun",
				arguments: ["simctl", "launch", "--terminate-running-process"] + redirects + [udid, bundleIdentifier] + arguments,
				environment: child
			)
		}
		var failed = 0
		return try await settling("launch", onRetry: { _ in failed += 1 }) {
			if failed > 0 { try await restoreFresh?() }
			// A stale file — from a previous run, or from an attempt that reported failure but started
			// the app anyway before the next attempt replaced it — must not be read as this launch's.
			// The process that could write them goes first: one still running could publish its
			// status again between the removal and the launch. Not running is fine.
			_ = try? simctl(["terminate", udid, bundleIdentifier])
			removeEndpointFile(udid: udid, bundleIdentifier: bundleIdentifier)
			var kept = logs
			if let logs {
				// `simctl` appends to a file already there: removed before every attempt, so what is
				// read back is this launch's. Absent is fine.
				try? FileManager.default.removeItem(at: logs)
			}
			let started = Date()
			let output: Data
			if logs == nil {
				output = try run(redirects: [])
			} else {
				do {
					// A device path, not a host path: `simctl` resolves a redirection inside the device's
					// data directory and creates its directories (seen on Xcode 27.2 beta).
					output = try run(redirects: ["--stderr=/\(Self.launchLogDirectory)/\(Self.stderrLog)"])
				} catch where SimulatorSettling.isSettlingError(error) == false {
					// Not the device settling, so perhaps the redirection: another Xcode may resolve
					// its path differently. Once more without it; this launch then has no standard
					// error to show. A failure of that attempt is the one reported, and retried.
					// Not on stdout: `up` prints one JSON object there.
					environment.writeError("  launch on \(deviceName) failed with the app's standard error redirected; trying without: \(error)")
					failed += 1
					_ = try? simctl(["terminate", udid, bundleIdentifier]) // As above: the failed attempt may have started the app.
					try await restoreFresh?()
					removeEndpointFile(udid: udid, bundleIdentifier: bundleIdentifier)
					output = try run(redirects: [])
					kept = nil
				}
			}
			// "<bundle identifier>: 12345"
			let text = (String(bytes: output, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
			let pid = text.split(separator: ":").last.flatMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
			return Launched(pid: pid, started: started, logs: kept, retries: failed)
		}
	}

	/// One `simctl launch` that succeeded.
	private struct Launched {
		/// The launched process id, when `simctl` reports it.
		let pid: Int32?
		/// Just before the launch: a crash report older than this is another launch's.
		let started: Date
		/// The directory, on the host, the app's standard error is written in; nil when it is not kept.
		let logs: URL?
		/// How many attempts failed before this one.
		let retries: Int
	}

	/// Where the current launch's standard error is kept, relative to the device's data directory: in
	/// the device, so it goes when the device is erased, and each launch replaces the one before.
	static let launchLogDirectory = "tmp/headless-launch"
	static let stderrLog = "stderr.log"

	/// Why the app exited during launch, as indented lines under the failure's first line: the
	/// reason the runtime gave on its standard error, the end of that standard error (where dyld's
	/// errors land) and its crash report. Empty when none is found; never a failure of its own.
	private func launchExitReason(_ launched: Launched) async -> [String] {
		var lines: [String] = []
		if let stderrFile = launched.logs?.appendingPathComponent(Self.stderrLog) {
			let reason = HeadlessCrashReport.terminationReason(in: stderrFile)
			if reason.isEmpty == false {
				lines = ["  reason:"] + reason.map { "    " + $0 }
			}
		}
		lines += standardErrorTail(launched, heading: "its standard error ended")
		// The executable's name, not the bundle identifier, starts a report's file name.
		guard let executable = HeadlessCrashReport.executableName(of: project.app) else { return lines }
		// Bounded: a process that exited on its own (`exit`) leaves no report.
		let deadline = ContinuousClock.now + environment.crashReportWait
		// A report of another process with the same executable is passed over, and the wait goes on.
		func newest() -> URL? {
			HeadlessCrashReport.newest(in: environment.diagnosticReports, executable: executable, since: launched.started, pid: launched.pid)
		}
		var report = newest()
		while report == nil, ContinuousClock.now < deadline {
			try? await Task.sleep(for: .milliseconds(250))
			report = newest()
		}
		if let report {
			lines.append("  crash report: \(report.path)")
			lines += HeadlessCrashReport.summary(of: report).map { "    " + $0 }
		}
		return lines
	}

	/// The end of the launch's standard error, as indented lines under `heading` and the file's host
	/// path; none when it is not kept or is empty.
	private func standardErrorTail(_ launched: Launched, heading: String) -> [String] {
		guard let stderrFile = launched.logs?.appendingPathComponent(Self.stderrLog) else { return [] }
		let tail = HeadlessCrashReport.lastLines(of: stderrFile, count: 20)
		guard tail.isEmpty == false else { return [] }
		return ["  \(heading) (\(stderrFile.path)):"] + tail.map { "    " + $0 }
	}

	/// Copies the last launch's standard error out of the device, to `<device name>.stderr.log` in
	/// the environment's `keptLogs`, replacing an older copy: the original goes when the device
	/// shuts down. Returns the copy; `nil` when there is nothing to keep (no device, no log, an
	/// empty one) or it could not be copied — never a failure of its own.
	/// - Parameters:
	///   - label: set apart in the copy's name (`<device>.<label>.stderr.log`), so one scenario's
	///     copy does not replace another's; `nil` is the device's one copy.
	///   - since: a log last written before it is another launch's, and is not copied.
	func keepLaunchLog(label: String? = nil, since: Date? = nil) -> URL? {
		guard let dataPath = (try? existingDeviceEntry())?.dataPath else { return nil }
		let log = URL(fileURLWithPath: dataPath, isDirectory: true)
			.appendingPathComponent(Self.launchLogDirectory, isDirectory: true)
			.appendingPathComponent(Self.stderrLog)
		guard let attributes = try? FileManager.default.attributesOfItem(atPath: log.path),
			  let size = attributes[.size] as? UInt64, size > 0 else { return nil }
		// To the second: a file system may keep no finer time than that.
		if let since, let modified = attributes[.modificationDate] as? Date,
		   modified.timeIntervalSince1970 < since.timeIntervalSince1970.rounded(.down) {
			return nil
		}
		// A scenario's name may hold anything and be any length; a file name may not. The readable
		// part is bounded, and a checksum of the whole name keeps two names apart that read alike
		// once cleaned (`login/password`, `login_password`).
		let part = label.map { name -> String in
			let readable = String(name.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" }.prefix(60))
			let checksum = name.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
			return "\(readable)-\(String(checksum, radix: 16))."
		} ?? ""
		let copy = environment.keptLogs.appendingPathComponent("\(deviceName).\(part)\(Self.stderrLog)")
		do {
			try FileManager.default.createDirectory(at: environment.keptLogs, withIntermediateDirectories: true)
			try? FileManager.default.removeItem(at: copy) // An older copy; absent is fine.
			try FileManager.default.copyItem(at: log, to: copy)
			return copy
		} catch {
			return nil
		}
	}

	/// A `simctl` step that may fail while a freshly erased device settles — `install` fails with
	/// `IXErrorDomain` 2 ("Failed to create promise") — retried a bounded number of times, each
	/// failure reported in one line on standard error: `up` prints one JSON object on standard
	/// output, and a retry that then succeeds is a note, not a result. The last attempt's error is
	/// thrown whole.
	@discardableResult
	private func settling<T>(_ step: String, onRetry: (_ attempt: Int) -> Void = { _ in }, _ body: () async throws -> T) async throws -> T {
		try await SimulatorSettling.retrying(attempts: 5, delay: environment.settlingDelay, onRetry: { attempt, error in
			onRetry(attempt)
			environment.writeError("  \(step) on \(deviceName): attempt \(attempt) failed (\(SimulatorSettling.reason(of: error))); retrying")
		}, body)
	}

	func readEndpoint() throws -> HeadlessEndpoint {
		try runningEndpoint().endpoint
	}

	/// A driver for the app an earlier `up` left running, not yet connected: the first command
	/// connects.
	func runningApp() throws -> SimulatorAppDriver {
		let running = try runningEndpoint()
		return SimulatorAppDriver(client: HeadlessClient(endpoint: running.endpoint), app: silentApp(udid: running.udid, pid: nil))
	}

	func liveTarget() throws -> LiveTarget {
		let running = try runningEndpoint()
		let client = HeadlessClient(endpoint: running.endpoint, requestTimeout: stepTimeout)
		let driver = SimulatorAppDriver(client: client, app: silentApp(udid: running.udid, pid: nil))
		return LiveTarget(client: client, driver: driver, storage: .local(running.file.deletingLastPathComponent()))
	}

	/// The endpoint the running app published, and the device it runs on.
	private func runningEndpoint() throws -> (endpoint: HeadlessEndpoint, udid: String, file: URL) {
		guard let udid = try existingDevice() else {
			throw HeadlessUsageError("\(deviceName) does not exist; run `\(project.invocation) up` first")
		}
		let bundleIdentifier = try project.bundleIdentifier
		let notRunning = HeadlessUsageError("the app on \(deviceName) is not running; run `\(project.invocation) up` first")
		let file: URL
		do {
			file = try endpointFile(udid: udid, bundleIdentifier: bundleIdentifier)
		} catch {
			// A shut-down device has no container to ask about, and the app is not running there
			// either. Any other failure of the lookup is reported as it is.
			guard try deviceState(udid) == "Shutdown" else { throw error }
			throw notRunning
		}
		guard FileManager.default.fileExists(atPath: file.path) else {
			throw notRunning
		}
		return (try HeadlessEndpoint.read(from: file), udid, file)
	}

	/// Hands `url` to the device, which opens it in the app that claims its scheme: `simctl openurl`.
	/// For a running app only, which the caller has checked: a stopped one would be started by the
	/// link, without headless mode. A failure names the link with its query values and fragment
	/// left out, in `simctl`'s own words too.
	///
	/// A custom scheme is approved for the project's app first. The Simulator holds such a link
	/// behind an "Open in “App”?" alert until someone taps Open (seen on the iOS 27.0 runtime), and
	/// nothing here can tap it; the tap's answer is what this writes, in the device's own
	/// preferences, on a device only the tool uses. It is a Simulator preference, not an API: a
	/// runtime that stops reading it shows the alert again, and the `wait` after the link times out.
	func openURL(_ url: URL) throws {
		guard let udid = try existingDevice() else {
			throw HeadlessUsageError("\(deviceName) does not exist; run `\(project.invocation) up` first")
		}
		do {
			// A scheme is case-insensitive, so the web-scheme test reads it lowercased. The preference
			// is keyed by the scheme's text as the link spells it: `Example.App://x` is asked for under
			// `Example.App`, and a lowercased key alone leaves the alert up (seen on the iOS 27.0
			// runtime). The lowercased spelling is written beside it when it differs: harmless, and
			// the key a runtime that folds the case would read.
			if let scheme = url.scheme, Self.webSchemes.contains(scheme.lowercased()) == false {
				let bundleIdentifier = try project.bundleIdentifier
				let spellings = scheme == scheme.lowercased() ? [scheme] : [scheme, scheme.lowercased()]
				for spelling in spellings {
					try simctl([
						"spawn", udid, "defaults", "write", Self.schemeApprovalDomain,
						"\(Self.schemeApprovalOpener)-->\(spelling)", bundleIdentifier
					])
				}
			}
			try simctl(["openurl", udid, url.absoluteString])
		} catch {
			let display = HeadlessOpenURL.redacted(url.absoluteString)
			throw Failure(description: "\(deviceName) could not open \(display): \(HeadlessOpenURL.sanitized("\(error)", url: url, display: display))")
		}
	}

	/// The schemes no app claims as its own: a link with one goes to the browser, or to the app its
	/// domain is associated with, and no approval is asked for.
	static let webSchemes: Set<String> = ["http", "https"]
	/// Where a device keeps which app may open a custom scheme, and on whose request.
	static let schemeApprovalDomain = "com.apple.launchservices.schemeapproval"
	/// The process `simctl openurl` opens a link from.
	static let schemeApprovalOpener = "com.apple.CoreSimulator.CoreSimulatorBridge"

	func terminate() throws {
		guard let udid = try existingDevice() else { return }
		// Not running is fine; so is a build whose identifier cannot be read, as `down` then shuts the
		// device down anyway.
		_ = try? simctl(["terminate", udid, try project.bundleIdentifier])
	}

	func shutdown() throws {
		let matches = try namedDevices()
		if let owned = ownedDevice(in: matches) {
			if owned.isAvailable != false { _ = try? simctl(["shutdown", owned.udid]) }
			try removeAutomaticDevice(owned.udid)
		} else if let device = try availableDevice(in: matches) {
			_ = try? simctl(["shutdown", device.udid]) // Already shut down is fine.
		}
	}

	// Only a device created by an automatic allocation can be removed. Check the current
	// name and the recorded UDID so a replacement with the same name is never deleted.
	private var ownershipFile: URL? {
		guard let session = environment.session, UUID(uuidString: session) != nil else { return nil }
		return FileManager.default.temporaryDirectory.appendingPathComponent("headless-auto-\(session)-\(deviceName.dropFirst(prefix.count))")
	}

	private var recordedUDID: String? {
		guard let file = ownershipFile else { return nil }
		return try? String(contentsOf: file, encoding: .utf8)
	}

	private func ownedDevice(in matches: [DeviceList.Device]) -> DeviceList.Device? {
		matches.first { (recordedUDID != nil && $0.udid == recordedUDID) || isRecovered($0.udid) }
	}

	/// A device a failure left under this installation's name before the session could record it:
	/// an original whose ownership record could not be restored (`original`), or a new device's
	/// clone whose naming could not be confirmed (`promoting`). Recorded by UDID and name, and owned
	/// as if the session's record named it, by the next launch and by cleanup alike.
	private func isRecovered(_ udid: String?) -> Bool {
		guard environment.simulatorTemplates, let udid else { return false }
		return templateRecords.has(.original, udid, name: deviceName) || templateRecords.has(.promoting, udid, name: deviceName)
	}

	/// Whether a recovery record names this installation, so cleanup has something to settle even
	/// when the session's own record is missing.
	private var hasRecoveryRecord: Bool {
		guard environment.simulatorTemplates else { return false }
		return (templateRecords.all(.original) + templateRecords.all(.promoting)).contains { $0.name == deviceName }
	}

	private func removeAutomaticDevice(_ udid: String) throws {
		guard let file = ownershipFile, recordedUDID == udid || isRecovered(udid) else { return }
		try simctl(["delete", udid])
		try? FileManager.default.removeItem(at: file)
		if environment.simulatorTemplates { templateRecords.forget(udid) }
		environment.writeError("Removed temporary simulator \(deviceName)")
	}

	func cleanUpAutomaticDevice() {
		guard environment.automaticSession else { return }
		// A staging clone an interrupted replacement left: this session's name is never used again.
		if environment.simulatorTemplates, let listed = try? listedDevices() { removeRecordedStaging(listed) }
		guard recordedUDID != nil || hasRecoveryRecord else { return }
		do {
			if let owned = ownedDevice(in: try namedDevices()) { try removeAutomaticDevice(owned.udid) }
		} catch { environment.writeError("Temporary simulator cleanup failed: \(error)") }
	}

	/// Erases the device and resets its Keychain, as a scenario's fresh launch does, so `up` after
	/// `reset` meets a fresh install too. The device is left shut down.
	func erase() async throws {
		guard let udid = try existingDevice() else { return }
		_ = try? simctl(["shutdown", udid]) // Already shut down is fine.
		try simctl(["erase", udid])
		try boot(udid)
		try await settling("keychain reset") {
			try simctl(["keychain", udid, "reset"])
		}
		try simctl(["shutdown", udid])
	}

	// MARK: - Devices

	private struct DeviceList: Decodable {
		struct Device: Decodable {
			let name: String
			let udid: String
			let state: String
			let isAvailable: Bool?
			let deviceTypeIdentifier: String?
			/// The device's data directory on the host.
			let dataPath: String?
		}
		let devices: [String: [Device]]
	}

	/// Every path to a device starts here: by the tool's own name, exactly.
	private func existingDevice() throws -> String? {
		try existingDeviceEntry()?.udid
	}

	/// Lookup is read-only. In particular, observers do not hold a device lease.
	private func namedDevices() throws -> [DeviceList.Device] {
		precondition(Self.isToolDevice(named: deviceName, prefix: prefix), "only the tool's own devices are ever touched")
		let list = try JSONDecoder().decode(DeviceList.self, from: simctl(["list", "devices", "-j"]))
		return list.devices.values.flatMap { $0 }.filter { $0.name == deviceName }
	}

	private func existingDeviceEntry() throws -> DeviceList.Device? {
		try availableDevice(in: namedDevices())
	}

	private func availableDevice(in matches: [DeviceList.Device]) throws -> DeviceList.Device? {
		let available = matches.filter { $0.isAvailable != false }
		guard available.count <= 1 else {
			throw Failure(description: "several simulators are named \(deviceName); delete the extras")
		}
		if let recordedUDID, available.first?.udid != recordedUDID, isRecovered(available.first?.udid) == false { return nil }
		return available.first
	}

	/// The state `simctl` reports for the device, such as "Booted" or "Shutdown"; nil when it is gone.
	private func deviceState(_ udid: String) throws -> String? {
		let list = try JSONDecoder().decode(DeviceList.self, from: simctl(["list", "devices", "-j"]))
		return list.devices.values.flatMap { $0 }.first { $0.udid == udid }?.state
	}

	/// The device's data directory on the host, when `simctl` reports it.
	private func dataPath(_ udid: String) throws -> String? {
		let list = try JSONDecoder().decode(DeviceList.self, from: simctl(["list", "devices", "-j"]))
		return list.devices.values.flatMap { $0 }.first { $0.udid == udid }?.dataPath
	}

	/// The simulator a project's build targets: this installation's own, created if missing.
	func buildDestination() throws -> String {
		try ensureDevice().udid
	}

	/// The device, created if missing. `dataPath` is known only for one a listing found.
	private func ensureDevice() throws -> (udid: String, dataPath: String?, cloned: Bool) {
		let matches = try namedDevices()
		let device = try availableDevice(in: matches)
		// Only allocation holds a lease and needs to prune devices on removed runtimes.
		// Never reuse or prune a replacement under an automatic session's name.
		let owner = recordedUDID
		if environment.automaticSession || owner != nil {
			guard matches.allSatisfy({ $0.udid == owner || isRecovered($0.udid) }) else {
				throw Failure(description: "the simulator named \(deviceName) does not belong to this session")
			}
		}
		for stale in matches where stale.isAvailable == false {
			try simctl(["delete", stale.udid])
			environment.writeError("Deleted \(deviceName) (\(stale.udid)): its runtime is no longer available")
		}
		if let device {
			// Recovered: the session's record names it again.
			if isRecovered(device.udid) {
				if environment.automaticSession || owner != nil, let file = ownershipFile {
					try HeadlessEndpoint.writeOwnerOnly(Data(device.udid.utf8), to: file)
				}
				templateRecords.forget(device.udid)
			}
			return (device.udid, device.dataPath, false)
		}
		let sdk = (String(bytes: try environment.processes.run(executable: "/usr/bin/xcrun", arguments: ["xcodebuild", "-version", "-sdk", "iphonesimulator", "SDKVersion"]), encoding: .utf8) ?? "")
			.trimmingCharacters(in: .whitespacesAndNewlines)
		let choice = try HeadlessSimulatorChoice.choose(runtimesJSON: simctl(["list", "runtimes", "-j"]), sdkVersion: sdk)
		var clone: String?
		if environment.simulatorTemplates {
			// Cloned under a staging name and verified before it takes the installation's name, so an
			// uncertain clone never leaves a second device under it.
			if let staged = try stagedClone(runtime: choice.runtimeIdentifier, deviceType: choice.deviceTypeIdentifier) {
				clone = try promote(staged)
			}
			if clone == nil, try namedDevices().contains(where: { $0.isAvailable != false }) {
				throw Failure(description: "a device named \(deviceName) appeared while it was being created; delete it and run again")
			}
		}
		let udid = try clone ?? Self.trimmed(simctl(["create", deviceName, choice.deviceTypeIdentifier, choice.runtimeIdentifier]))
		if (environment.automaticSession || owner != nil), let file = ownershipFile {
			do {
				try HeadlessEndpoint.writeOwnerOnly(Data(udid.utf8), to: file)
			} catch {
				if let clone {
					// Keep the promotion record if cleanup must retry this deletion.
					if !discardClone((clone, deviceName)) {
						environment.writeError("Could not roll back \(deviceName) (\(clone))")
					}
				} else {
					do { try simctl(["delete", udid]) }
					catch { environment.writeError("Could not roll back \(deviceName) (\(udid)): \(error)") }
				}
				throw error
			}
		}
		if let clone { templateRecords.forget(clone) }
		environment.writeError(clone == nil ? "Created \(deviceName) (\(udid))" : "Created \(deviceName) (\(udid)) from a template")
		return (udid, nil, clone != nil)
	}

	private func boot(_ udid: String) throws {
		_ = try? simctl(["boot", udid]) // Already booted is fine; bootstatus below is the real check.
		try simctl(["bootstatus", udid, "-b"])
	}

	/// Whether `simctl` says the app is not on the device: its lookup of the app's bundle fails with
	/// `NSPOSIXErrorDomain` 2 ("No such file or directory", seen on the iOS 27.0 runtime). A lookup
	/// that succeeds, or fails any other way, is not that.
	private func isNotInstalled(udid: String, bundleIdentifier: String) -> Bool {
		do {
			try simctl(["get_app_container", udid, bundleIdentifier, "app"])
			return false
		} catch {
			return "\(error)".range(of: #"domain=NSPOSIXErrorDomain, code=2(?![0-9])"#, options: .regularExpression) != nil
		}
	}

	private func dataContainer(udid: String, bundleIdentifier: String) throws -> URL {
		let container = (String(bytes: try simctl(["get_app_container", udid, bundleIdentifier, "data"]), encoding: .utf8) ?? "")
			.trimmingCharacters(in: .whitespacesAndNewlines)
		// An empty answer would resolve against the working directory, and staging writes there.
		guard container.hasPrefix("/") else {
			throw Failure(description: "simctl reported no data container for \(bundleIdentifier) on \(deviceName)")
		}
		return URL(fileURLWithPath: container, isDirectory: true)
	}

	private func endpointFile(udid: String, bundleIdentifier: String) throws -> URL {
		try dataContainer(udid: udid, bundleIdentifier: bundleIdentifier).appendingPathComponent(HeadlessEndpoint.containerPath)
	}

	/// Removes the endpoint file and the status file beside it: what a launch finds there must be
	/// its own.
	private func removeEndpointFile(udid: String, bundleIdentifier: String) {
		guard let file = try? endpointFile(udid: udid, bundleIdentifier: bundleIdentifier) else { return } // No container yet: nothing stale.
		try? FileManager.default.removeItem(at: file) // Absent is fine.
		try? FileManager.default.removeItem(at: HeadlessEndpoint.statusFile(beside: file)) // Absent is fine.
	}

	/// Waits for the launched app to publish its endpoint and accept the handshake.
	///
	/// A refused connection is not final while the deadline lasts: the file found may belong to a
	/// process the launch retry has since replaced, and the live one rewrites it once listening.
	///
	/// An app that will not serve says so in a status file beside the endpoint file
	/// (`HeadlessEndpoint.statusFile(beside:)`): the wait ends at once, with the app's own reason,
	/// and the app is terminated as after a refused handshake.
	///
	/// The handshake has what is left of the same deadline, whatever the step timeout: an app that
	/// accepted the connection and never answers the hello ends the launch when the deadline passes,
	/// with what that means. The client is used again for the run's commands, which have the step
	/// timeout, each its own (`SimulatorAppDriver`); its later `connect()` returns the hello it has.
	private func connectWhenListening(udid: String, bundleIdentifier: String, launched: Launched, app: SilentApp) async throws -> (HeadlessClient, ServerHello) {
		let file = try endpointFile(udid: udid, bundleIdentifier: bundleIdentifier)
		let statusFile = HeadlessEndpoint.statusFile(beside: file)
		let timeout = Double(environment.connectTimeout.components.seconds) + Double(environment.connectTimeout.components.attoseconds) / 1e18
		let deadline = Date().addingTimeInterval(timeout)
		var lastError: Error?
		func refuseIfPublished() throws {
			guard let published = HeadlessPublishedStatus.read(from: statusFile) else { return }
			try? terminate() // Best effort: the app's reason is what the user must see.
			switch published.status {
			case .refused: throw Failure(description: "the app on \(deviceName) refused to serve: \(published.reason)")
			case .failed: throw Failure(description: "the app on \(deviceName) failed to start headless mode: \(published.reason)")
			}
		}
		while Date() < deadline {
			// The app's own word, before anything else: it is running and will never listen.
			try refuseIfPublished()
			// Simulator apps are host processes. One that has gone away will never listen: say so now
			// rather than after the deadline. A malformed launch argument can stop the app on purpose.
			if let pid = launched.pid, environment.isProcessRunning(pid) == false {
				let hint = "check its launch arguments (an unknown one can stop it) and the device log"
				let reason = await launchExitReason(launched)
				guard reason.isEmpty == false else {
					throw Failure(description: "the app on \(deviceName) exited during launch; \(hint)")
				}
				throw Failure(description: (["the app on \(deviceName) exited during launch:"] + reason + ["  if that does not explain it, \(hint)"]).joined(separator: "\n"))
			}
			if FileManager.default.fileExists(atPath: file.path) {
				do {
					let client = HeadlessClient(endpoint: try HeadlessEndpoint.read(from: file))
					// Never zero: a file found as the deadline passes still gets one short attempt.
					let remaining = max(deadline.timeIntervalSinceNow, 0.25)
					let hello = try await client.connect(timeout: .milliseconds(Int64(remaining * 1000)))
					return (client, hello)
				} catch let error as HeadlessTransportError where error.kind == .notRunning {
					lastError = error
				} catch let error as HeadlessTransportError where error.kind == .timeout && error.phase == .handshake {
					// The deadline passed with the connection open and the hello unanswered. Its reason,
					// if it published one meanwhile, is the answer; else the process is alive and silent.
					try refuseIfPublished()
					throw Failure(description: ([app.launchDescription(within: environment.connectTimeout)]
						+ standardErrorTail(launched, heading: "its standard error so far")).joined(separator: "\n"))
				} catch let error as HeadlessTransportError where error.kind == .closed || error.kind == .connectionFailed {
					// A server that stops while it is greeted closes its connections, removes its
					// endpoint and then says why. Its reason, once published, is the answer; until then
					// this is waited on like an app that is not listening yet, within the same deadline.
					try refuseIfPublished()
					lastError = error
				} catch {
					// Anything else (an endpoint file that vanished or does not decode): the app's
					// reason when it has one, else waited on if the file is gone, else the error.
					try refuseIfPublished()
					guard FileManager.default.fileExists(atPath: file.path) == false else { throw error }
					lastError = error
				}
			}
			try await Task.sleep(for: .milliseconds(250))
		}
		let summary = "the app on \(deviceName) did not accept a connection within \(Int(timeout.rounded())) s (\(lastError.map { "\($0)" } ?? "no endpoint published")); is it a Debug build that serves headless mode? Rebuild with `\(project.invocation) build`"
		// The app is still running and has said nothing the tool reads: what it wrote may say why.
		throw Failure(description: ([summary] + standardErrorTail(launched, heading: "its standard error so far")).joined(separator: "\n"))
	}

	// MARK: - Templates
	//
	// Only devices this tool recorded making are ever reused or deleted: a template by its recorded
	// UDID and name, a staging clone by its recorded UDID and unique name. A device that merely
	// carries such a name is never touched, and the launch falls back to creating or erasing.

	/// Every device with its runtime, which `simctl` lists it under.
	private func listedDevices() throws -> [(runtime: String, device: DeviceList.Device)] {
		let list = try JSONDecoder().decode(DeviceList.self, from: simctl(["list", "devices", "-j"]))
		return list.devices.flatMap { runtime, devices in devices.map { (runtime: runtime, device: $0) } }
	}

	private var templateRecords: HeadlessSimulatorTemplates.Records {
		HeadlessSimulatorTemplates.Records(directory: environment.simulatorTemplateDirectory)
	}

	/// The template for `runtime` and `deviceType`, shut down and past first boot: the one this tool
	/// recorded making, or a new one. Throws, touching nothing, when the name is held by a device the
	/// tool did not record, by several, or by one of another runtime or type. Call with the
	/// template's lock held, so concurrent runs prepare it once and never clone it while it boots.
	private func readyTemplate(runtime: String, deviceType: String, lock: HeadlessSimulatorTemplates.Lock) throws -> String {
		_ = lock
		let name = HeadlessSimulatorTemplates.name(prefix: basePrefix, runtime: runtime, deviceType: deviceType)
		precondition(Self.isToolDevice(named: name, prefix: basePrefix), "only the tool's own devices are ever touched")
		let records = templateRecords
		let named = try listedDevices().filter { $0.device.name == name }
		let owned = named.filter { records.has(.template, $0.device.udid, name: name) }
		guard owned.count == named.count else {
			throw Failure(description: "\(name) is a device this tool did not record making; delete it to use a template")
		}
		for stale in owned where stale.device.isAvailable == false {
			try simctl(["delete", stale.device.udid])
			records.forget(stale.device.udid)
		}
		let usable = owned.filter { $0.device.isAvailable != false }
		guard usable.count <= 1 else {
			throw Failure(description: "several devices are named \(name); delete them to use a template")
		}
		if let template = usable.first {
			guard template.runtime == runtime, template.device.deviceTypeIdentifier == deviceType else {
				throw Failure(description: "\(name) is not a \(deviceType) on \(runtime)")
			}
			if records.has(.ready, template.device.udid, name: name) {
				if template.device.state != "Shutdown" { try simctl(["shutdown", template.device.udid]) }
				return template.device.udid
			}
			// Made here and never finished its first boot: finish it.
			_ = try? simctl(["shutdown", template.device.udid])
			try prepare(template: template.device.udid, name: name)
			return template.device.udid
		}
		let udid = try Self.deviceID(simctl(["create", name, deviceType, runtime]))
		try records.mark(.template, udid, name: name)
		try prepare(template: udid, name: name)
		return udid
	}

	/// Boots a template once, to the end of first boot, shuts it down and records it ready.
	private func prepare(template udid: String, name: String) throws {
		environment.writeError("Preparing simulator template \(name): a first boot, once per runtime and device type")
		try boot(udid)
		try simctl(["shutdown", udid])
		try templateRecords.mark(.ready, udid, name: name)
	}

	/// Gives a new device's verified staging clone the installation's name, only while no other
	/// device holds it, before and after the rename. Nil, with the clone deleted, when the rename
	/// fails; throws, with the clone deleted and the other device untouched, on a collision.
	private func promote(_ staged: (udid: String, name: String)) throws -> String? {
		let collision = Failure(description: "a device named \(deviceName) appeared while it was being created; it was left alone, delete it and run again")
		guard try namedDevices().allSatisfy({ $0.isAvailable == false }) else {
			discardClone(staged)
			throw collision
		}
		guard recordPromotion(staged) else { return nil }
		do {
			try simctl(["rename", staged.udid, deviceName])
		} catch {
			discardClone(staged)
			return nil
		}
		try confirmPromotion(staged.udid)
		return staged.udid
	}

	/// Both names must be recoverable across the rename. For replacements, do this before
	/// deleting the old device so a write failure can still fall back to erasing it.
	private func recordPromotion(_ staged: (udid: String, name: String)) -> Bool {
		do {
			try templateRecords.mark(.promoting, staged.udid, name: deviceName)
			return true
		} catch {
			discardClone(staged)
			environment.writeError("Could not record promotion of \(staged.name): \(error)")
			return false
		}
	}

	/// The caller retires the records only after session ownership is also established.
	private func confirmPromotion(_ udid: String) throws {
		guard let listed = listedRetrying() else {
			throw Failure(description: "could not confirm \(deviceName) after naming its new clone \(udid); it is recorded, and the next launch or cleanup settles it")
		}
		guard let device = listed.first(where: { $0.device.udid == udid })?.device else {
			// A stale listing can omit a new clone. Keep the records for recovery.
			throw Failure(description: "could not find clone \(udid) after renaming it to \(deviceName)")
		}
		guard device.name == deviceName else {
			templateRecords.forget(udid)
			throw Failure(description: "clone \(udid) was renamed outside the tool and was left alone")
		}
		guard device.isAvailable != false else {
			discardClone((udid, deviceName))
			throw Failure(description: "clone \(udid) is unavailable after renaming it to \(deviceName)")
		}
		if listed.contains(where: { $0.device.name == deviceName && $0.device.udid != udid && $0.device.isAvailable != false }) {
			discardClone((udid, deviceName))
			throw Failure(description: "several simulators are named \(deviceName). The other devices were left alone.")
		}
	}

	/// Every listed device, looked up a few times: one failed listing does not decide anything.
	/// Nil when every attempt fails.
	private func listedRetrying() -> [(runtime: String, device: DeviceList.Device)]? {
		for attempt in 0..<3 {
			if attempt > 0 { Thread.sleep(forTimeInterval: Self.seconds(environment.settlingDelay)) }
			if let listed = try? listedDevices() { return listed }
		}
		return nil
	}

	/// The device a fresh launch starts from: `udid` as it is when it was just cloned, a fresh clone
	/// in its place, or `udid` erased. Nil when `udid` stays. With templates, the erase fallback
	/// first confirms that the installation's name still identifies exactly `udid`: a clone that
	/// failed may have taken a minute, and anything outside the tool may have renamed it meanwhile.
	func freshen(_ udid: String, cloned: Bool) throws -> String? {
		// Just cloned from a template: as fresh as an erased device, and past first boot.
		if cloned { return nil }
		if let replacement = try replaceWithFreshClone(udid) { return replacement }
		if environment.simulatorTemplates {
			guard let listed = listedRetrying() else {
				throw Failure(description: "could not list simulators to confirm \(deviceName) before erasing it; nothing was erased")
			}
			let holders = listed.filter { $0.device.name == deviceName && $0.device.isAvailable != false }
			guard holders.count == 1, holders[0].device.udid == udid else {
				throw Failure(description: "\(deviceName) changed while its fresh clone was prepared (renamed, deleted or duplicated outside the tool); nothing was erased")
			}
		}
		_ = try? simctl(["shutdown", udid]) // Already shut down is fine.
		try simctl(["erase", udid])
		return nil
	}

	/// The device listed under `udid`, its staging `name`, `runtime` and `deviceType`, looked up a
	/// few times: one failed or stale listing does not abandon a clone. Nil when it never shows so.
	private func listedClone(_ udid: String, name: String, runtime: String, deviceType: String) -> DeviceList.Device? {
		for attempt in 0..<3 {
			if attempt > 0 { Thread.sleep(forTimeInterval: Self.seconds(environment.settlingDelay)) }
			if let listed = try? listedDevices().first(where: { $0.device.udid == udid }),
			   listed.device.name == name, listed.runtime == runtime, listed.device.deviceTypeIdentifier == deviceType {
				return listed.device
			}
		}
		return nil
	}

	private static func seconds(_ duration: Duration) -> Double {
		Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
	}

	/// A clone of the template for `runtime` and `deviceType` under a new, unique staging name,
	/// verified: its UDID is printed, listed under that name, runtime and type, and available. Its
	/// staging record is kept until it takes the installation's name or is deleted. Nil, with a
	/// note, when the template cannot be had or the clone cannot be verified; a verified clone that
	/// is unusable is deleted, an unverified one is never touched.
	private func stagedClone(runtime: String, deviceType: String) throws -> (udid: String, name: String)? {
		let staging = "\(deviceName).next.\(UUID().uuidString.prefix(8).lowercased())"
		let clone: String
		do {
			let templateName = HeadlessSimulatorTemplates.name(prefix: basePrefix, runtime: runtime, deviceType: deviceType)
			let lock = try HeadlessSimulatorTemplates.Lock(templateName, directory: environment.simulatorTemplateDirectory)
			let template = try readyTemplate(runtime: runtime, deviceType: deviceType, lock: lock)
			clone = try withExtendedLifetime(lock) { try Self.deviceID(simctl(["clone", template, staging])) }
			guard clone != template else { throw Failure(description: "simctl clone printed the template's own UDID") }
		} catch {
			environment.writeError("Simulator template unavailable (\(error)); preparing \(deviceName) as before")
			return nil
		}

		let staged = (udid: clone, name: staging)
		do {
			try templateRecords.mark(.staging, clone, name: staging)
		} catch {
			// Without a record, a later cleanup cannot recover this device. Never silently
			// allocate another one when we cannot confirm the first one's removal.
			guard discardClone(staged) else {
				throw Failure(description: "could not record or remove staging clone \(staging) (\(clone)): \(error)")
			}
			environment.writeError("Could not record \(staging) (\(error)); removed the clone")
			return nil
		}
		guard let listed = listedClone(clone, name: staging, runtime: runtime, deviceType: deviceType) else {
			environment.writeError("Could not verify \(staging) (\(clone)); keeping its record for cleanup")
			return nil
		}
		guard listed.isAvailable != false else {
			discardClone(staged)
			environment.writeError("Simulator clone \(clone) is unavailable")
			return nil
		}
		return staged
	}

	/// Roll back a clone only while its UDID and expected name still match.
	@discardableResult
	private func discardClone(_ clone: (udid: String, name: String)) -> Bool {
		guard let listed = listedRetrying(),
			  listed.contains(where: { $0.device.udid == clone.udid && $0.device.name == clone.name }) else { return false }
		_ = try? simctl(["shutdown", clone.udid])
		guard (try? simctl(["delete", clone.udid])) != nil else { return false }
		templateRecords.forget(clone.udid)
		return true
	}

	/// A fresh launch's device: a new clone of the template for the device's own runtime and type,
	/// in place of `udid` under the same name.
	///
	/// The clone is made and verified under a staging name, and a session's ownership record names
	/// it, before the used device is deleted: until that delete, every failure deletes the clone,
	/// restores the record and returns nil with the used device untouched, for the caller to erase.
	/// The delete is the point of no return: if the clone then cannot take the name, it is deleted
	/// too and this throws; the session's record names a device that is gone, so the next launch
	/// creates one.
	func replaceWithFreshClone(_ udid: String) throws -> String? {
		guard environment.simulatorTemplates else { return nil }
		guard let listed = try? listedDevices(),
			  let entry = listed.first(where: { $0.device.udid == udid }),
			  let deviceType = entry.device.deviceTypeIdentifier else { return nil }
		removeRecordedStaging(listed)
		guard let staged = try stagedClone(runtime: entry.runtime, deviceType: deviceType) else { return nil }
		// Preparing a template can take a minute, and Xcode or `simctl` may change devices meanwhile:
		// the name must still identify exactly the device this launch found.
		let holders = (try? listedDevices().filter { $0.device.name == deviceName && $0.device.isAvailable != false }) ?? []
		guard holders.count == 1, holders[0].device.udid == udid else {
			discardClone(staged)
			throw Failure(description: "\(deviceName) changed while its fresh clone was prepared (renamed, deleted or duplicated outside the tool); nothing was deleted or erased")
		}
		guard recordPromotion(staged) else { return nil }
		let ownership = (environment.automaticSession || recordedUDID != nil) ? ownershipFile : nil
		if let ownership {
			do {
				try HeadlessEndpoint.writeOwnerOnly(Data(staged.udid.utf8), to: ownership)
			} catch {
				discardClone(staged)
				environment.writeError("Could not record \(deviceName)'s replacement (\(error)); erasing it instead")
				return nil
			}
		}
		do {
			_ = try? simctl(["shutdown", udid]) // Already shut down is fine.
			try simctl(["delete", udid])
		} catch {
			if let ownership {
				do {
					try HeadlessEndpoint.writeOwnerOnly(Data(udid.utf8), to: ownership)
				} catch let restore {
					// Record the original before clone cleanup, which can itself be interrupted.
					defer { discardClone(staged) }
					do { try templateRecords.mark(.original, udid, name: deviceName) }
					catch { throw Failure(description: "could not restore ownership or record recovery for \(deviceName) (\(udid)): \(error)") }
					throw Failure(description: "could not delete \(deviceName) (\(error)) nor hand its session record back (\(restore)); it is kept, and the next launch or cleanup recovers it")
				}
			}
			discardClone(staged)
			environment.writeError("Could not replace \(deviceName) (\(error)); erasing it instead")
			return nil
		}
		do {
			try simctl(["rename", staged.udid, deviceName])
		} catch {
			discardClone(staged)
			throw Failure(description: "could not give \(deviceName)'s name to its fresh clone after deleting it: \(error); the next run creates it again")
		}
		try confirmPromotion(staged.udid)
		templateRecords.forget(staged.udid)
		return staged.udid
	}

	/// Deletes this installation's staging clones that an interrupted run recorded and left: each
	/// only while it still carries the recorded name, under this device's lease.
	private func removeRecordedStaging(_ listed: [(runtime: String, device: DeviceList.Device)]) {
		let records = templateRecords
		for (udid, name) in records.all(.staging) where name.hasPrefix(deviceName + ".next.") {
			if listed.contains(where: { $0.device.udid == udid && $0.device.name == name }) {
				_ = try? simctl(["shutdown", udid])
				guard (try? simctl(["delete", udid])) != nil else { continue }
				records.forget(udid)
			} else {
				// No longer under its staging name: only this record goes. A clone that has since
				// taken the installation's name keeps its `promoting` record for cleanup to settle.
				records.forget(.staging, udid)
			}
		}
	}

	/// The UDID `simctl create` or `clone` printed; throws unless it is one.
	private static func deviceID(_ data: Data) throws -> String {
		let text = trimmed(data)
		guard UUID(uuidString: text) != nil else {
			throw Failure(description: "simctl printed no device UDID (got \"\(text.prefix(80))\")")
		}
		return text
	}

	private static func trimmed(_ data: Data) -> String {
		(String(bytes: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
	}

	// MARK: - Processes

	@discardableResult
	private func simctl(_ arguments: [String]) throws -> Data {
		try environment.processes.run(executable: "/usr/bin/xcrun", arguments: ["simctl"] + arguments)
	}
}

/// Launches scenario installations on their own simulators: fresh (erased) for a run's first
/// launch, with their data for a relaunch.
struct SimulatorLauncher: InstallationLauncher {

	let project: any HeadlessProject
	let environment: HeadlessToolEnvironment
	/// Every launch of the run carries it, relaunches included.
	let appMoves: AppMoves
	/// The run's `--launch` block, laid under every installation's own and over the project's: a
	/// field the installation's block has replaces this one's whole, as this one's replaces the
	/// project's. Empty without the option.
	var launchOverride: [String: JSONValue] = [:]
	/// The run's `--step-timeout`; nil is the project's.
	var stepTimeout: Duration?

	func launch(installation: String, options: JSONValue, relaunch: Bool) async throws -> any HeadlessDriving {
		let simulator = try HeadlessSimulator(installation: installation, project: project, environment: environment, stepTimeout: stepTimeout)
		// A relaunch is a user reopening the app: no reinstall. Reinstalling moves the app's data
		// container, and preference writes the system had not flushed yet are lost with the move.
		let driver = try await simulator.launch(
			options: launchOptions(options),
			fresh: relaunch == false,
			install: relaunch == false,
			appMoves: appMoves
		)
		try await driver.client.connect()
		return driver
	}

	/// An installation's block over the run's `--launch` block. Anything but an object is passed on
	/// as it is, for the project to refuse.
	func launchOptions(_ options: JSONValue) -> JSONValue {
		guard let own = options.objectValue else { return options }
		return .object(launchOverride.merging(own) { _, own in own })
	}

	func terminate(installation: String) async throws {
		try HeadlessSimulator(installation: installation, project: project, environment: environment, stepTimeout: stepTimeout).terminate()
	}

	func openURL(_ url: URL, installation: String) async throws {
		try HeadlessSimulator(installation: installation, project: project, environment: environment, stepTimeout: stepTimeout).openURL(url)
	}
}

/// Runs tools for real, capturing their output.
struct SystemProcesses: ProcessRunning {

	struct Failed: Error, CustomStringConvertible {
		let description: String
	}

	/// Runs a tool and returns its standard output; a non-zero exit is an error carrying its stderr.
	/// `environment` is added to a copy of the tool's own, for the child alone.
	func run(executable: String, arguments: [String], environment: [String: String]) throws -> Data {
		let task = Process()
		task.executableURL = URL(fileURLWithPath: executable)
		task.arguments = arguments
		if environment.isEmpty == false {
			task.environment = ProcessInfo.processInfo.environment.merging(environment) { _, added in added }
		}
		let output = Pipe()
		let errors = Pipe()
		task.standardOutput = output
		task.standardError = errors
		try task.run()
		// Both pipes drained at once: reading one to its end while the child fills the other's buffer
		// would deadlock on a chatty tool.
		let errorReader = PipeDrain(errors.fileHandleForReading)
		let data = output.fileHandleForReading.readDataToEndOfFile()
		let errorData = errorReader.wait()
		task.waitUntilExit()
		guard task.terminationStatus == 0 else {
			let message = (String(bytes: errorData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
			throw Failed(description: "\(([executable] + arguments).joined(separator: " ")) failed: \(message)")
		}
		return data
	}
}

/// Reads a pipe to its end on a background thread.
private final class PipeDrain: @unchecked Sendable {
	// @unchecked: `data` is written once by the reader before `done` is signalled, and read only after.
	private var data = Data()
	private let done = DispatchSemaphore(value: 0)

	init(_ handle: FileHandle) {
		DispatchQueue.global(qos: .utility).async {
			self.data = handle.readDataToEndOfFile()
			self.done.signal()
		}
	}

	func wait() -> Data {
		done.wait()
		return data
	}
}

#endif
#endif
