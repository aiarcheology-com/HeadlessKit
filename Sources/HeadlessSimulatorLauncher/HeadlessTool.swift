//
//  HeadlessTool.swift
//  HeadlessSimulatorLauncher
//

// Compiled only into Debug builds and host tools; see "Release footprint" in README.md.
#if DEBUG || HeadlessHost
#if os(macOS)

import Foundation
import HeadlessKit
import HeadlessKitTransport
import HeadlessScenario

/// The `headless` commands: build, run and drive an app in the Simulator, for any project.
///
/// Every device it uses is named `<devicePrefix><installation>`; it never touches any other.
public enum HeadlessTool {

	/// Runs one command line (without the program name): `build`, `up`, `exec`, `open`, `down`, `reset`,
	/// `test`, or `help`/`-h`/`--help`. Prints results to stdout; never prints errors and never
	/// exits: it throws.
	///
	/// `project` is read when the command line is: a failure to read it is thrown by any command but
	/// help, which then prints without the project's `up` options, so `help` works anywhere.
	/// `isolation` is the caller's, so `project` is read there and never sent to another.
	public static func run<P: HeadlessProject>(
		_ arguments: [String], project: @autoclosure () throws -> P, isolation: isolated (any Actor)? = #isolation
	) async throws {
		try await run(arguments, project: try project(), environment: .system)
	}

	/// 64 for a `HeadlessUsageError`, 1 for anything else (a failed scenario, a non-ok exec
	/// response, a refusal).
	public static func exitCode(for error: any Error) -> Int32 {
		error is HeadlessUsageError ? 64 : 1
	}

	/// What a caller prints to stderr (as `Error: <message>`) for `error`, or nil when the command
	/// already reported the failure on stdout: exec's non-ok response, `test`'s summary.
	public static func message(for error: any Error) -> String? {
		error is Reported ? nil : "\(error)"
	}

	/// A failure the command has already printed.
	struct Reported: Error, CustomStringConvertible {
		var description: String { "the failure is reported above" }
	}

	static func run<P: HeadlessProject>(
		_ arguments: [String], project: @autoclosure () throws -> P, environment: HeadlessToolEnvironment,
		isolation: isolated (any Actor)? = #isolation
	) async throws {
		if arguments.first == "device-port" {
			guard arguments.count == 3, arguments.dropFirst().allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") && !$0.contains("\0") }) else {
				throw HeadlessUsageError("usage: device-port <UDID> <bundle>")
			}
			let device = DeviceFiles(udid: arguments[1], bundle: arguments[2], processes: environment.processes)
			environment.write(String(try device.endpoint().port))
			return
		}
		let upProject = arguments.first == "up" ? Result { try project() } : nil
		let options = try TargetOptions(arguments, upOptions: (try? upProject?.get())?.upOptions ?? [])
		var environment = environment
		environment.session = options.session
		environment.automaticSession = options.automatic
		if options.attached {
			let command = try HeadlessToolCommand.parse(options.arguments, upOptions: [])
			switch command {
			case .live("a", let operation):
				let target = try options.attach(environment: environment, timeout: HeadlessProjectDefaults.stepTimeout)
				try await target.run(operation, write: environment.write)
			case .exec("a", let format, let noActions, let parsed, let timeout):
				let target = try options.attach(environment: environment, timeout: timeout ?? HeadlessProjectDefaults.stepTimeout)
				try await target.exec(parsed, format: format, noActions: noActions, write: environment.write)
			case .help:
				environment.write(HeadlessToolCommand.usage(invocation: "headless", upOptions: []))
			default: throw HeadlessUsageError("an attached target supports exec, run, mcp, watch, record, upload and download on one installation")
			}
			return
		}
		// Read once, its failure kept: help lists the project's `up` options when it loads and prints
		// without them when it does not; every other command needs it.
		let loaded = upProject ?? Result { try project() }
		let upOptions = (try? loaded.get())?.upOptions ?? []
		let command = try HeadlessToolCommand.parse(options.arguments, upOptions: upOptions)
		if case .up(_, _, _, let values) = command, values["session"] != nil, options.session == nil {
			throw TargetOptions.ambiguousSession
		}
		// Before the working directory is checked: help needs no project.
		if command == .help {
			let invocation = (try? loaded.get())?.invocation ?? "headless"
			environment.write(HeadlessToolCommand.usage(invocation: invocation, upOptions: upOptions))
			return
		}
		// Before the project is required: doctor reports a missing or unusable headless.json as one
		// of its findings.
		if case .setUp(let options) = command {
			let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
			try HeadlessInit(directory: directory, processes: environment.processes, options: options).run(write: environment.write)
			return
		}
		if command == .doctor {
			let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
			let doctor = HeadlessDoctor(directory: directory, processes: environment.processes, project: loaded.map { $0 as any HeadlessProject })
			try doctor.run(write: environment.write)
			return
		}
		let project = try loaded.get()
		try project.validateWorkingDirectory()
		try await Runner(project: project, environment: environment).run(command)
	}

	/// One line per installation of `scenario` whose own launch block has a field `override` has
	/// too: there the installation's field is the one used, whole.
	static func shadowedLaunchFields(of scenario: Scenario, under override: [String: JSONValue]) -> [String] {
		guard override.isEmpty == false else { return [] }
		return scenario.installations.keys.sorted().compactMap { name in
			let own = scenario.installations[name]?.launch.objectValue ?? [:]
			let shadowed = own.keys.filter { override[$0] != nil }.sorted()
			guard shadowed.isEmpty == false else { return nil }
			return "installation '\(name)' states its own \(shadowed.joined(separator: ", ")); --launch's \(shadowed.count == 1 ? "is" : "are") not used there"
		}
	}

	/// One line per `wait` step of `scenario` whose own timeout is not below `stepTimeout`: the tool
	/// stops waiting first, so in an app that works the step fails as unanswered.
	static func waitsOutlasting(_ stepTimeout: Duration, in scenario: Scenario) -> [String] {
		let limit = HeadlessProjectDefaults.secondsValue(stepTimeout)
		return [("steps", scenario.steps), ("teardown", scenario.teardown)].flatMap { phase, steps in
			steps.enumerated().compactMap { index, step in
				guard let timeout = step.wait?.timeout, timeout >= limit else { return nil }
				return "\(phase)[\(index)] waits up to \(timeout) s, and the step timeout is \(HeadlessProjectDefaults.seconds(stepTimeout)): the step fails as unanswered when that passes; raise --step-timeout above the wait"
			}
		}
	}

	private struct Runner {
		let project: any HeadlessProject
		let environment: HeadlessToolEnvironment

		private func write(_ line: String) {
			environment.write(line)
		}

		private func simulator(_ installation: String, stepTimeout: Duration? = nil) throws -> HeadlessSimulator {
			try HeadlessSimulator(installation: installation, project: project, environment: environment, stepTimeout: stepTimeout)
		}

		func run(_ command: HeadlessToolCommand) async throws {
			let lease: DeviceLease?
			switch command {
			case .help, .doctor, .setUp, .test, .live(_, .watch): lease = nil
			case .build: lease = try DeviceLease(simulator("a").deviceName)
			case .up(let name, _, _, _), .exec(let name, _, _, _, _), .open(let name, _),
				 .reset(let name), .down(let name), .live(let name, _):
				lease = try DeviceLease(simulator(name).deviceName)
			}
			defer { withExtendedLifetime(lease) {} }
			switch command {
			case .help, .doctor, .setUp:
				break
			case .live(let installation, let operation):
				try await simulator(installation).liveTarget().run(operation, write: environment.write)
			case .build:
				try await build()
			case .up(let installation, let appMoves, let launchFile, let values):
				// On standard error: `up` prints one JSON object, and a script reads it.
				if HeadlessToolCommand.projectOwnsLaunch(project.upOptions), values[HeadlessToolCommand.launchOptionName] != nil {
					environment.writeError(HeadlessToolCommand.projectOwnsLaunchNote)
				}
				// The file's block first, then the project's options on top of it, each applied once:
				// an option may need a field the file supplies. A value an option refuses is a usage
				// error here, before any simulator operation.
				let base = try launchFile.map { try HeadlessToolCommand.launchBlock(inFile: $0, installation: installation) } ?? [:]
				let launch = try HeadlessToolCommand.launchBlock(base: base, values: values, upOptions: project.upOptions)
				let simulator = try simulator(installation)
				var started = false
				defer { if !started { simulator.cleanUpAutomaticDevice() } }
				let (driver, stderrLog) = try await simulator.launchKeepingLog(options: .object(launch), fresh: false, install: true, appMoves: appMoves)
				let client = driver.client
				let hello = try await client.connect()
				let endpoint = await client.endpoint
				await client.close()
				// Never the token: the output may be logged or pasted, and the token alone drives the app.
				var printed: [String: JSONValue] = [
					"device": .string(simulator.deviceName),
					"endpoint": .string("\(endpoint.host):\(endpoint.port)"),
					"protocolVersion": .number(Double(hello.protocolVersion)),
					"routes": .number(Double(hello.routes?.count ?? 0)),
					"metadata": .object(hello.metadata)
				]
				printed["session"] = environment.session.map(JSONValue.string)
				// Where the app's standard error goes, on the host: only when it is kept.
				printed["stderr"] = stderrLog.map { .string($0.path) }
				// What the launch used once the project-wide block is laid under it, when there is any.
				printed["launch"] = (project as? HeadlessProjectFile)?.printedLaunch(launch)
				write(JSONValue.object(printed).jsonString)
				started = true
			case .exec(let installation, let format, let noActions, let parsed, let stepTimeout):
				let target = try simulator(installation, stepTimeout: stepTimeout).liveTarget()
				try await target.exec(parsed, format: format, noActions: noActions, write: environment.write)
			case .open(let installation, let url):
				try await open(url, installation: installation)
			case .down(let installation):
				let simulator = try simulator(installation)
				try simulator.terminate()
				// Before the shutdown: the log is in the device, and goes with it.
				if let copy = simulator.keepLaunchLog() {
					write("The app's standard error on \(simulator.deviceName) is kept at \(copy.path)")
				}
				try simulator.shutdown()
			case .reset(let installation):
				try await simulator(installation).erase()
			case .test(let noBuild, let lint, let coverage, let appMoves, let report, let files, let launchFile, let stepTimeout):
				try await test(
					noBuild: noBuild, lint: lint, coverage: coverage, appMoves: appMoves, report: report, files: files,
					launchFile: launchFile, stepTimeout: stepTimeout
				)
			}
		}

		/// The project's build, with installation `a`'s simulator as the destination, resolved only
		/// when the build asks for it.
		private func build() async throws {
			guard let file = project as? HeadlessProjectFile else {
				return try await project.build(destination: { try simulator("a").buildDestination() })
			}
			try file.runBuild(try await resolvedCheckingCheckouts(file), output: nil)
		}

		/// A `headless.json` build's argv, its destination resolved once, after a line for each of the
		/// package checkouts it builds from that was modified (`HeadlessProjectFile.modifiedCheckoutWarnings`).
		/// The look never fails or holds up the build beyond its budget.
		private func resolvedCheckingCheckouts(_ file: HeadlessProjectFile) async throws -> [String] {
			let arguments = try await file.resolvedBuildCommand(destination: { try simulator("a").buildDestination() })
			file.modifiedCheckoutWarnings(in: arguments, scan: environment.checkoutScan).forEach(write)
			return arguments
		}

		/// `test`'s build. A `headless.json` build is quiet when it succeeds: one line says it runs,
		/// and its output — kept in a temporary file — is printed, whole, only when it fails. Any
		/// other project's `build` is its own code, and prints as it always did.
		private func buildForTest() async throws {
			guard let file = project as? HeadlessProjectFile else { return try await build() }
			let arguments = try await resolvedCheckingCheckouts(file)
			write("Building…")
			let log = FileManager.default.temporaryDirectory.appendingPathComponent("headless-build-\(UUID().uuidString).log")
			guard FileManager.default.createFile(atPath: log.path, contents: nil), let output = try? FileHandle(forWritingTo: log) else {
				return try file.runBuild(arguments, output: nil) // Nowhere to keep the output: let it through.
			}
			defer {
				try? output.close()
				try? FileManager.default.removeItem(at: log) // Best-effort cleanup of a temp file.
			}
			do {
				try file.runBuild(arguments, output: output)
			} catch {
				let text = ((try? String(decoding: Data(contentsOf: log), as: UTF8.self)) ?? "").trimmingCharacters(in: .newlines)
				if text.isEmpty == false { write(text) }
				throw error
			}
		}

		/// `open`: the link goes to a headless app that answers, and to no other. `simctl openurl`
		/// starts a stopped app, and it would start without headless mode: a link that launches the
		/// app is not supported, so one is refused here before the device sees it.
		///
		/// The check and the delivery are not one step: an app that exits between them is started by
		/// the link. The connection is therefore kept through the delivery and asked again after it.
		/// It belongs to the process that answered, so a failure means that process is gone; what
		/// the link may have started is then terminated, and the command fails.
		private func open(_ url: URL, installation: String) async throws {
			let simulator = try simulator(installation)
			let app = try simulator.runningApp()
			let client = app.client
			do {
				_ = try await app.send(.state)
			} catch let silent as HeadlessSimulator.Failure {
				// The driver's own failure: the app is there and did not answer in time. It says what
				// that means; "run up first" would not help.
				await client.close()
				throw silent
			} catch {
				await client.close()
				throw HeadlessUsageError("the app on \(simulator.deviceName) did not answer (\(error)); `open` delivers a URL only to a running headless app, and a link that starts the app is not supported: run `\(project.invocation) up` first")
			}
			do {
				try simulator.openURL(url)
			} catch {
				await client.close()
				throw error
			}
			do {
				_ = try await app.send(.state)
			} catch let silent as HeadlessSimulator.Failure {
				// The connection is the one that answered before the link and it is still open, so the
				// process is the same one, headless: not terminated, so it can be looked at.
				await client.close()
				throw silent
			} catch {
				await client.close()
				try? simulator.terminate() // Best effort: an app the link started is not serving anyone.
				throw HeadlessSimulator.Failure(description: "the app on \(simulator.deviceName) stopped answering while the link was delivered (\(error)); if it had exited, the link started it without headless mode, so it was terminated: run `\(project.invocation) up` and open the link again")
			}
			await client.close()
		}

		private func test(
			noBuild: Bool, lint: Bool, coverage: Bool, appMoves: AppMoves, report reportFile: String?, files: [String],
			launchFile: String?, stepTimeout: Duration?
		) async throws {
			let map = try project.navigationMap.map { try HeadlessRouteLint(mapFile: $0) }
			// An invalid map checks no scenario, and the app would refuse every perform and goto. First:
			// whatever else is wrong with the invocation, nothing can be said about it until the map is fixed.
			if let problems = map?.mapProblems, problems.isEmpty == false {
				problems.forEach(write)
				write("The navigation map has \(problems.count) problem(s); fix the adapter's declaration and regenerate the map file. No scenario was checked.")
				throw Reported()
			}
			// Coverage is measured against the catalog: without one there is nothing it could count.
			if coverage, map?.map.hasCatalog != true {
				throw HeadlessUsageError(
					map == nil
						? #"--coverage needs a navigation map with a catalog; none is configured (headless.json "map")"#
						: "--coverage needs a navigation map with a catalog; the configured map has none (regenerate it with exec --format declaration map)"
				)
			}
			// Read and checked now, with the project's block under it: a file that cannot be used
			// fails before anything is built.
			let launchOverride = try launchFile.map(launchOverride(inFile:)) ?? [:]
			let paths = files.isEmpty ? try defaultScenarios() : files.map { URL(fileURLWithPath: $0) }
			guard paths.isEmpty == false else {
				throw HeadlessUsageError("no scenarios found")
			}
			// Without a map no route is checked before the run; the schema, the pointers and the
			// placeholders still are, and the runner checks routes after each launch.
			let checker = map ?? HeadlessRouteLint(map: .empty)
			let outcomes = checker.check(paths)
			let failing = outcomes.filter { $0.passed == false }
			if lint {
				let warnings = outcomes.map { printLint($0, map: checker.map) }.reduce(0, +)
				// Warnings never fail the check: they point at steps that assert nothing, or that the
				// run may refuse.
				let warned = warnings == 0 ? "" : " \(warnings) warning\(warnings == 1 ? "" : "s")."
				if map == nil {
					write(#"Route and action checks skipped: no navigation map is configured (headless.json "map")."#)
				} else if map?.map.hasCatalog == false {
					write("Action checks skipped: the map has no catalog.")
				}
				guard failing.isEmpty else {
					write("\(failing.count) of \(paths.count) scenario(s) failed the check.\(warned)")
					throw Reported()
				}
				write("All \(paths.count) scenario(s) passed the check.\(warned)")
				return
			}
			// One file that fails the check must not stop the others: it is reported and counted as
			// failed, and the rest run.
			let plan = HeadlessTestPlan(outcomes)
			var failed: [String] = []
			// Rejected first, then the runs, as printed.
			var reports = plan.rejected.map { outcome in
				ScenarioReport(
					scenario: outcome.name,
					setupFailure: outcome.failures.joined(separator: "\n"),
					steps: [],
					teardown: [],
					completedAllSteps: false,
					durationSeconds: 0
				)
			}
			for outcome in plan.rejected {
				failed.append(outcome.name)
				write("❌ \(outcome.name)")
				HeadlessReportText.indented(outcome.failures, by: "   ").forEach(write)
			}
			guard plan.runnable.isEmpty == false else {
				write("\(failed.count) of \(paths.count) scenario(s) failed the check; nothing was built or launched.")
				try reportFile.map { try Self.writeReports(reports, to: $0) }
				throw Reported()
			}
			if failed.isEmpty {
				write("All \(paths.count) scenario(s) passed the check.")
			} else {
				write("\(failed.count) of \(paths.count) scenario(s) failed the check and will not run; running the other \(plan.runnable.count).")
			}
			if appMoves == .off {
				write("⚠︎ --app-moves off: every launch accepts only declared transitions. A map audit, not the gate: the suite's gate is the default run.")
			}
			var names = Set(plan.runnable.flatMap { $0.installations.keys })
			if !noBuild { names.insert("a") }
			// Leave unusable installation names to the runner, which reports setup failures per
			// scenario. A real lock failure must still stop the run before any device is touched.
			let leases: [DeviceLease] = try environment.scenarioLauncher == nil ? names.sorted().compactMap { name in
				do { return try DeviceLease(simulator(name).deviceName) }
				catch is HeadlessSimulator.InvalidName { return nil }
			} : []
			defer { withExtendedLifetime(leases) {} }
			defer {
				if environment.automaticSession {
					for name in names { try? simulator(name).cleanUpAutomaticDevice() }
				}
			}
			if noBuild == false {
				do {
					try await buildForTest()
				} catch {
					// The report must not keep describing an earlier run: every scenario that would
					// have run is recorded as not run, beside those the check rejected.
					try reportFile.map { file in
						try Self.writeReports(reports + plan.runnable.map { scenario in
							ScenarioReport(
								scenario: scenario.name,
								setupFailure: "not run: the build failed: \(error)",
								steps: [],
								teardown: [],
								completedAllSteps: false,
								durationSeconds: 0
							)
						}, to: file)
					}
					throw error
				}
			}
			let launcher = environment.scenarioLauncher ?? SimulatorLauncher(
				project: project, environment: environment, appMoves: appMoves, launchOverride: launchOverride, stepTimeout: stepTimeout
			)
			var installations: Set<String> = []
			for scenario in plan.runnable {
				installations.formUnion(scenario.installations.keys)
				write("▶︎ \(scenario.name)")
				// Never silent: `--launch` does not reach a field an installation states itself.
				HeadlessTool.shadowedLaunchFields(of: scenario, under: launchOverride).forEach { write("   note: \($0)") }
				HeadlessTool.waitsOutlasting(stepTimeout ?? project.stepTimeout, in: scenario).forEach { write("   note: \($0)") }
				let started = Date()
				let report = await ScenarioRunner(launcher: launcher).run(scenario)
				reports.append(report)
				for step in report.steps + report.teardown {
					write(HeadlessReportText.line(for: step, in: scenario))
				}
				// Never silent: a best-effort cleanup that did not run is printed on a green run too.
				report.warnings.forEach { write("   warning: \($0)") }
				// Where the time went, on a green run too: a slow one is otherwise unexplained.
				HeadlessReportText.timing(for: report).map { write("   \($0)") }
				if report.passed {
					write("✅ \(scenario.name) (\(String(format: "%.1f", report.durationSeconds)) s)")
				} else {
					failed.append(scenario.name)
					write("❌ \(scenario.name)")
					// Every line: a setup failure such as the route check's lists one step per line.
					HeadlessReportText.indented(report.failures, by: "   ").forEach(write)
					// Now, not after the run: the next scenario's fresh launch erases the device, and
					// the shutdown after the run takes the log with it.
					for installation in scenario.installations.keys.sorted() {
						// Only what this scenario launched: an installation it never reached still holds
						// an earlier scenario's log.
						guard let simulator = try? simulator(installation),
							  let copy = simulator.keepLaunchLog(label: scenario.name, since: started) else { continue }
						write("   the app's standard error on \(simulator.deviceName): \(copy.path)")
					}
				}
			}
			for installation in installations {
				try? simulator(installation).shutdown() // Best effort: frees the Simulator after the run.
			}
			let mode = appMoves == .off ? " with --app-moves off" : ""
			// The summary first: a report that cannot be written must not hide which scenarios failed.
			// Coverage after the summary, and it never changes the exit status: it is a measure, not a gate.
			let coverageReport = coverage ? map.map { AdapterActionCoverage(map: $0.map, reports: reports).report() } : nil
			if failed.isEmpty == false {
				write("\(failed.count) of \(paths.count) scenario(s) failed\(mode): \(failed.joined(separator: ", "))")
				coverageReport.map(write)
				try reportFile.map { try Self.writeReports(reports, to: $0) }
				throw Reported()
			}
			write("All \(paths.count) scenario(s) passed\(mode).")
			coverageReport.map(write)
			try reportFile.map { try Self.writeReports(reports, to: $0) }
		}

		/// The block `test --launch <file>` names, checked as a launch would check it, over the
		/// project's own block: an unknown key, a missing fixture or a reserved argument is a usage
		/// error naming the file.
		private func launchOverride(inFile path: String) throws -> [String: JSONValue] {
			let block = try HeadlessToolCommand.launchBlock(forTestInFile: path)
			do {
				try HeadlessSimulator.refuseReservedArguments(try project.prepareLaunch(.object(block)).arguments)
			} catch {
				throw HeadlessUsageError("--launch: \(path): \(error)")
			}
			return block
		}

		/// `reports` as a pretty-printed JSON array of `ScenarioReport`, written to `path` atomically: to
		/// a temporary file beside it, then renamed over it, so a reader never sees half a report and
		/// a failed write leaves the previous one.
		private static func writeReports(_ reports: [ScenarioReport], to path: String) throws {
			let encoder = HeadlessCoding.makeEncoder()
			encoder.outputFormatting.insert(.prettyPrinted)
			let data = try encoder.encode(reports)
			let destination = URL(fileURLWithPath: path)
			let temporary = destination.deletingLastPathComponent()
				.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
			do {
				try data.write(to: temporary)
				// rename(2) replaces an existing file in one step; FileManager's move refuses to.
				guard rename(temporary.path, destination.path) == 0 else {
					throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
				}
			} catch {
				try? FileManager.default.removeItem(at: temporary) // Best effort: the write's failure is what matters.
				throw ReportNotWritten(path: path, reason: "\(error)")
			}
		}

		struct ReportNotWritten: Error, CustomStringConvertible {
			let path: String
			let reason: String
			var description: String { "could not write the report to \(path): \(reason)" }
		}

		/// The project's scenarios directory's *.json, sorted by name; none when it does not exist.
		private func defaultScenarios() throws -> [URL] {
			let directory = project.scenariosDirectory
			guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
			return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
				.filter { $0.pathExtension == "json" }
				.sorted { $0.lastPathComponent < $1.lastPathComponent }
		}

		/// `✓ <scenario>`, or `✗ <scenario>` and each failure on its own indented line; then, for a
		/// file that reads, each warning (`ScenarioLint.warnings`, with `map`'s catalog) as
		/// `warning: …`. Returns how many warnings it printed.
		private func printLint(_ outcome: HeadlessRouteLint.Outcome, map: NavigationMap) -> Int {
			write("\(outcome.passed ? "✓" : "✗") \(outcome.name)")
			HeadlessReportText.indented(outcome.failures, by: "   ").forEach(write)
			// A file that fails is fixed first: what it would assert once it runs is not known yet.
			guard outcome.passed, case .checked(let file, let scenario, _) = outcome else { return 0 }
			// The file again, as plain JSON: only there is `"expect": []` told from no `expect`.
			let document = (try? Data(contentsOf: file)).flatMap { try? HeadlessCoding.makeDecoder().decode(JSONValue.self, from: $0) }
			let warnings = ScenarioLint.warnings(in: scenario, document: document, map: map)
			HeadlessReportText.indented(warnings.map { "warning: \($0)" }, by: "   ").forEach(write)
			return warnings.count
		}
	}
}

#endif
#endif
