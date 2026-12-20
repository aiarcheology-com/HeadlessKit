//
//  HeadlessToolCommand.swift
//  HeadlessSimulatorLauncher
//

// Compiled only into Debug builds and host tools; see "Release footprint" in README.md.
#if DEBUG || HeadlessHost
#if os(macOS)

import Foundation
import HeadlessKit
import HeadlessScenario

/// One `headless` command line, read: the subcommand and its options.
///
/// Options take `--name value` or `--name=value`; `--` ends them. An unknown option, a missing or
/// unusable value, a stray argument or a single-valued option given twice is a usage error.
enum HeadlessToolCommand: Equatable {
	case help
	/// `doctor`: check the machine and the app's project; runs with or without a `headless.json`.
	case doctor
	/// `init`: write `headless.json`, a smoke scenario and a starter adapter; runs without a `headless.json`.
	case setUp(HeadlessInit.Options)
	case build
	case live(installation: String, operation: LiveOperation)
	/// `launchFile` is the file `--launch` names, relative to the working directory, unread: its
	/// launch block is the base. `values` are the project's `up` options as given, by option name,
	/// not yet applied: the runner applies each once, with `launchBlock(base:values:upOptions:)`,
	/// on the base block and before any simulator operation.
	case up(installation: String, appMoves: AppMoves, launchFile: String?, values: [String: [String]])
	/// `command` is already read and checked against `format`. `noActions` leaves the response's
	/// `actions` member out of the JSON printed. `stepTimeout` is `--step-timeout`, already read; nil
	/// is the project's.
	case exec(installation: String, format: HeadlessExecFormat, noActions: Bool, command: Command, stepTimeout: Duration? = nil)
	case down(installation: String)
	case reset(installation: String)
	/// `url` is already read: a URL with a scheme.
	case open(installation: String, url: URL)
	/// `report` is the file `--report` names, relative to the working directory. `coverage` prints
	/// the adapter action coverage after the run. `launchFile` is the file `--launch` names, unread:
	/// the runner reads its block with `launchBlock(forTestInFile:)`. `stepTimeout` is
	/// `--step-timeout`, already read; nil is the project's.
	case test(
		noBuild: Bool, lint: Bool, coverage: Bool, appMoves: AppMoves, report: String?, files: [String],
		launchFile: String? = nil, stepTimeout: Duration? = nil
	)

	static func parse(_ arguments: [String], upOptions: [HeadlessUpOption]) throws -> HeadlessToolCommand {
		try checkNames(of: upOptions)
		guard let verb = arguments.first else { return .help }
		let rest = Array(arguments.dropFirst())
		switch verb {
		case "help", "-h", "--help":
			return .help
		case "build":
			let scanned = try scan(rest, options: [], positionals: .none)
			return scanned.isHelp ? .help : .build
		case "doctor":
			let scanned = try scan(rest, options: [], positionals: .none)
			return scanned.isHelp ? .help : .doctor
		case "init":
			let scanned = try scan(rest, options: [.project, .scheme, .force], positionals: .none)
			if scanned.isHelp { return .help }
			return .setUp(HeadlessInit.Options(
				container: scanned.single(OptionSpec.project.name),
				scheme: scanned.single(OptionSpec.scheme.name),
				force: scanned.flags.contains(OptionSpec.force.name)
			))
		case "up":
			// The project's own `--launch` replaces the tool's.
			let builtIn: [OptionSpec] = projectOwnsLaunch(upOptions) ? [.state, .appMoves] : [.state, .appMoves, .launch]
			let scanned = try scan(rest, options: builtIn + upOptions.map(OptionSpec.init), positionals: .none)
			if scanned.isHelp { return .help }
			let values = scanned.values.filter { name, _ in upOptions.contains { $0.name == name } }
			return .up(
				installation: scanned.state,
				appMoves: try scanned.appMoves(),
				launchFile: projectOwnsLaunch(upOptions) ? nil : scanned.single(OptionSpec.launch.name),
				values: values
			)
		case "exec":
			let scanned = try scan(rest, options: [.state, .format, .noActions, .stepTimeout], positionals: .rest)
			if scanned.isHelp { return .help }
			if scanned.positionals == ["capabilities"] {
				guard scanned.flags.isEmpty, scanned.single("format") == nil, scanned.single("step-timeout") == nil else {
					throw HeadlessUsageError("exec capabilities takes only --state")
				}
				return .live(installation: scanned.state, operation: .capabilities)
			}
			let format = try scanned.single(OptionSpec.format.name).map { value in
				guard let format = HeadlessExecFormat(rawValue: value) else {
					throw HeadlessUsageError("--format expects \(HeadlessExecFormat.names), got '\(value)'")
				}
				return format
			} ?? .json
			// Everything from the command on is the app's, verbatim.
			let command = try HeadlessCommandLine.parse(scanned.positionals)
			try format.check(command)
			let noActions = scanned.flags.contains(OptionSpec.noActions.name)
			if noActions, format != .json {
				throw HeadlessUsageError("--no-actions leaves a member out of the JSON response; --format \(format.rawValue) prints none")
			}
			return .exec(installation: scanned.state, format: format, noActions: noActions, command: command, stepTimeout: try scanned.stepTimeout())
		case "watch", "mcp", "run", "upload", "download", "record":
			let scanned = try scan(rest, options: [.state], positionals: .rest)
			if scanned.isHelp { return .help }
			return .live(installation: scanned.state, operation: try LiveOperation.parse(verb, scanned.positionals))
		case "down", "reset":
			let scanned = try scan(rest, options: [.state], positionals: .none)
			if scanned.isHelp { return .help }
			return verb == "down" ? .down(installation: scanned.state) : .reset(installation: scanned.state)
		case "open":
			let scanned = try scan(rest, options: [.state], positionals: .interleaved)
			if scanned.isHelp { return .help }
			guard scanned.positionals.count == 1 else {
				throw HeadlessUsageError("usage: open <url> [--state <name>]")
			}
			guard let url = HeadlessOpenURL.url(scanned.positionals[0]) else {
				throw HeadlessUsageError("open expects a URL with a scheme, such as myapp://settings; got '\(HeadlessOpenURL.redacted(scanned.positionals[0]))'")
			}
			return .open(installation: scanned.state, url: url)
		case "test":
			// The tool's own `--launch` always: a project's `up` options, one named `launch` included,
			// are `up`'s alone.
			let scanned = try scan(rest, options: [.noBuild, .lint, .coverage, .appMoves, .report, .launch, .stepTimeout], positionals: .interleaved)
			if scanned.isHelp { return .help }
			let lint = scanned.flags.contains(OptionSpec.lint.name)
			let coverage = scanned.flags.contains(OptionSpec.coverage.name)
			let report = scanned.single(OptionSpec.report.name)
			if lint, report != nil {
				throw HeadlessUsageError("--report records a run, and --lint runs nothing; use one or the other")
			}
			if lint, coverage {
				throw HeadlessUsageError("--coverage reports what a run executed, and --lint runs nothing; use one or the other")
			}
			let launchFile = scanned.single(OptionSpec.launch.name)
			if lint, launchFile != nil {
				throw HeadlessUsageError("--launch says how a run launches, and --lint runs nothing; use one or the other")
			}
			let stepTimeout = try scanned.stepTimeout()
			if lint, stepTimeout != nil {
				throw HeadlessUsageError("--step-timeout bounds a run's steps, and --lint runs nothing; use one or the other")
			}
			return .test(
				noBuild: scanned.flags.contains(OptionSpec.noBuild.name),
				lint: lint,
				coverage: coverage,
				appMoves: try scanned.appMoves(),
				report: report,
				files: scanned.positionals,
				launchFile: launchFile,
				stepTimeout: stepTimeout
			)
		default:
			throw HeadlessUsageError("unknown command '\(verb)'; use init, doctor, build, up, exec, open, down, reset, test or help for all commands")
		}
	}

	/// Whether the project declares an `up` option named `launch`: it then replaces the tool's
	/// `--launch <file>`, which is neither read nor listed.
	static func projectOwnsLaunch(_ upOptions: [HeadlessUpOption]) -> Bool {
		upOptions.contains { $0.name == launchOptionName }
	}

	static let launchOptionName = "launch"

	/// What `up` and `help` say when the project's own `--launch` hides the tool's.
	static let projectOwnsLaunchNote = "note: this project's own --launch replaces the tool's --launch <file>"

	/// `base` with the project's `up` options applied on top: in the project's order, each option's
	/// values in the order given, `apply` once per value.
	static func launchBlock(base: [String: JSONValue], values: [String: [String]], upOptions: [HeadlessUpOption]) throws -> [String: JSONValue] {
		var launch = base
		for option in upOptions {
			for value in values[option.name] ?? [] {
				try option.apply(&launch, value)
			}
		}
		return launch
	}

	/// The launch block `--launch <file>` names. A JSON object with an `installations` member is a
	/// scenario: the block is its installation `installation`'s `launch` (`{}` when it has none).
	/// Any other JSON object is the block itself. Paths inside it (`stage` sources) are not touched:
	/// the project resolves them as it does a scenario's, against the `headless.json` directory.
	static func launchBlock(inFile path: String, installation: String) throws -> [String: JSONValue] {
		let members = try launchDocument(inFile: path, holding: "a scenario, or a launch block")
		guard let installations = members["installations"] else { return members }
		guard let named = installations.objectValue else {
			throw HeadlessUsageError("--launch: \(path): \"installations\" must be an object")
		}
		guard let chosen = named[installation] else {
			throw HeadlessUsageError("--launch: the scenario \(path) has no installation '\(installation)'; it has \(named.keys.sorted().joined(separator: ", ")) (choose one with --state)")
		}
		guard let block = (chosen.objectValue?["launch"] ?? .object([:])).objectValue, chosen.objectValue != nil else {
			throw HeadlessUsageError("--launch: \(path): installation '\(installation)' must be an object whose \"launch\" is an object")
		}
		return block
	}

	/// The launch block `test --launch <file>` names: a JSON object that is the block itself. A
	/// scenario is refused: `up` launches one installation and takes that installation's block, but
	/// a run launches every installation of every scenario, and each already has its own.
	static func launchBlock(forTestInFile path: String) throws -> [String: JSONValue] {
		let members = try launchDocument(inFile: path, holding: "a launch block")
		guard members["installations"] == nil else {
			throw HeadlessUsageError("--launch: \(path) is a scenario; test --launch takes a JSON file that is the launch block itself (arguments, environment, privacy, stage, resources, requires), which every scenario's installations then start from")
		}
		return members
	}

	/// The JSON object in the file `--launch` names; `expected` says what it may be, for the refusal.
	private static func launchDocument(inFile path: String, holding expected: String) throws -> [String: JSONValue] {
		let document: JSONValue
		do {
			document = try HeadlessCoding.makeDecoder().decode(JSONValue.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
		} catch {
			throw HeadlessUsageError("--launch: cannot read \(path) as JSON: \(error.localizedDescription)")
		}
		guard let members = document.objectValue else {
			throw HeadlessUsageError("--launch: \(path) must hold a JSON object: \(expected)")
		}
		return members
	}

	/// The text `help` prints.
	static func usage(invocation: String, upOptions: [HeadlessUpOption]) -> String {
		var lines = [
			"USAGE: \(invocation) <command> [options]",
			"",
			"COMMANDS:",
			"  build   Build the app for installation a's simulator.",
			"  init    Write headless.json, a smoke scenario and a starter adapter for the Xcode project here.",
			"  doctor  Check Xcode, Simulator runtimes, headless.json and the app's project for setup problems.",
			"  device-port  Print the running device app's listener port. Use device-port <UDID> <bundle>.",
			"  watch   Stream events until interrupted.",
			"  mcp     Serve Model Context Protocol tools on stdin and stdout.",
			"  run     Run one scenario file against the running app, keeping its data.",
			"  upload  Copy a file to the app and print its artifact ID.",
			"  download  Copy an artifact from the app. Use download <id> --output <file>.",
			"  record  Record successful exec steps. Use start [--include <key,key>], stop --output <file> or cancel.",
			"  up      Install and launch the headless app on an installation's own simulator, keeping its data.",
			"  exec    Send one command: help, state, actions, map, goto <route>, perform <action> [k=v…], wait <condition> [k=v…] [timeout=s]",
			"          (wait route <name> is short for wait route route=<name>).",
			"          exec capabilities reports the platform and app features.",
			"          Options go before the command: everything after it is passed to the app, e.g. exec --format dot map.",
			"  open    Open a URL in the running app, as a deep link arrives: open <url>. Follow with exec wait.",
			"  down    Quit and shut down. Automatically allocated devices are removed.",
			"  reset   Erase the installation's simulator: the next launch is a fresh install.",
			"  test    Run scenarios (default: every *.json in the scenarios directory), each on fresh installations.",
			"  help    Show this text.",
			"",
			"OPTIONS:",
			"  First option after the command (choose one):",
			"    --session <name>     Isolated Simulator namespace. With up or test, auto creates disposable devices.",
			"    --simulator-session <name>  Explicit spelling of --session. Required on up if the project defines --session.",
			"    --endpoint <file>    Attach to a running app's local endpoint file.",
			"    --device <UDID> <bundle> <port>  Attach via a locally forwarded physical device port.",
			"  init:",
			"    --project <name>      The .xcodeproj or .xcworkspace to build, when the directory has several.",
			"    --scheme <name>       The app's scheme, when the project has several.",
			"    --force               Replace an existing headless.json. Sources and scenarios are never replaced.",
			"  up, exec, open, down, reset, watch, mcp, run, record, upload, download:",
			"    --state <name>        Installation name; its device is the device prefix + name. (default: a)",
			"  up, test:",
			"    --app-moves <mode>    oneHop (default) or off: off accepts only declared transitions, to audit the navigation map.",
			"  exec:",
			"    --format <format>     json (the response on one line), dot (the map result as a Graphviz graph; map only) or",
			"                          declaration (the map as a map file, live fields dropped; map only):",
			"                          exec --format declaration map > HeadlessMap.json",
			"    --no-actions          Leave the actions member out of the JSON response (json format only).",
			"  exec, test:",
			"    --step-timeout <s>    How long to wait for the app to answer one command, in seconds, in place of the",
			"                          project's (headless.json \"stepTimeout\"; default \(HeadlessProjectDefaults.seconds(HeadlessProjectDefaults.stepTimeout))). Keep it above the longest wait.",
			"  test:",
			"    --no-build            Use the app already built instead of building first.",
			"    --lint                Only check the scenarios: schema, JSON pointers, ${…} captures, routes against the",
			"                          navigation map when one is configured, and actions, arguments and impossible",
			"                          expectations when the map has a catalog. Warns on steps that assert nothing, and on",
			"                          a goto only an action with several targets can take (it needs narrowedTo:).",
			"                          No build, no simulator.",
			"    --report <file>       Also write every scenario's report to <file> as a JSON array, failures included.",
			"    --coverage            After the run, print which (route, action) pairs of the map's catalog the scenarios",
			"                          executed, and which were rejected, skipped or never reached; then the expected errors",
			"                          no handler produced, and the app moves never observed. Needs a map with a catalog.",
			"    --launch <file>       Run with the launch block in <file> (relative to the working directory) laid over the",
			"                          project's: a field it has replaces the project's whole. A scenario's own block is",
			"                          laid over both. The file is the block itself, not a scenario.",
			"    <file> …              Scenario files."
		]
		if projectOwnsLaunch(upOptions) {
			lines.append("  up:")
			lines.append("    \(projectOwnsLaunchNote)")
		} else {
			lines += [
				"  up:",
				"    --launch <file>       Start from a launch block in <file> (relative to the working directory): a scenario,",
				"                          whose installation --state names gives its \"launch\", or a JSON file that is the",
				"                          block itself (arguments, environment, and whatever else the project reads, such as",
				"                          stage). The options below then apply on top."
			]
		}
		if upOptions.isEmpty == false {
			for option in upOptions {
				let name = "--\(option.name) <value>"
				let padded = name.count < 22 ? name.padding(toLength: 22, withPad: " ", startingAt: 0) : name + " "
				lines.append("    \(padded)\(option.help)\(option.isRepeatable ? " (repeatable)" : "")")
			}
		}
		return lines.joined(separator: "\n")
	}

	// MARK: - Scanning

	/// The names `up` and help already use. A project option with one of them would take the same
	/// value as the built-in, or never be reached.
	/// `launch` is not among them: a project that had its own before the tool did keeps it, and the
	/// tool's is hidden (`projectOwnsLaunch`).
	static let reservedOptionNames: Set<String> = ["state", "app-moves", "help", "h", "simulator-session"]

	/// Refuses project options a command line could not tell apart: reserved, repeated, or not a
	/// plain `--lowercase-name`.
	static func checkNames(of upOptions: [HeadlessUpOption]) throws {
		var seen: Set<String> = []
		let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
		for option in upOptions {
			guard option.name.isEmpty == false, option.name.first != "-", option.name.allSatisfy(allowed.contains) else {
				throw HeadlessUsageError("the project's up option '\(option.name)' must be lowercase letters, digits and '-', without leading dashes")
			}
			guard reservedOptionNames.contains(option.name) == false else {
				throw HeadlessUsageError("the project's up option --\(option.name) is one of the tool's own")
			}
			guard seen.insert(option.name).inserted else {
				throw HeadlessUsageError("the project declares the up option --\(option.name) twice")
			}
		}
	}

	private struct OptionSpec {
		let name: String
		let takesValue: Bool
		let isRepeatable: Bool

		static let state = OptionSpec(name: "state", takesValue: true, isRepeatable: false)
		static let appMoves = OptionSpec(name: "app-moves", takesValue: true, isRepeatable: false)
		static let launch = OptionSpec(name: launchOptionName, takesValue: true, isRepeatable: false)
		static let format = OptionSpec(name: "format", takesValue: true, isRepeatable: false)
		static let noActions = OptionSpec(name: "no-actions", takesValue: false, isRepeatable: false)
		static let noBuild = OptionSpec(name: "no-build", takesValue: false, isRepeatable: false)
		static let lint = OptionSpec(name: "lint", takesValue: false, isRepeatable: false)
		static let coverage = OptionSpec(name: "coverage", takesValue: false, isRepeatable: false)
		static let report = OptionSpec(name: "report", takesValue: true, isRepeatable: false)
		static let stepTimeout = OptionSpec(name: "step-timeout", takesValue: true, isRepeatable: false)
		static let project = OptionSpec(name: "project", takesValue: true, isRepeatable: false)
		static let scheme = OptionSpec(name: "scheme", takesValue: true, isRepeatable: false)
		static let force = OptionSpec(name: "force", takesValue: false, isRepeatable: false)

		init(name: String, takesValue: Bool, isRepeatable: Bool) {
			self.name = name
			self.takesValue = takesValue
			self.isRepeatable = isRepeatable
		}

		init(_ option: HeadlessUpOption) {
			self.init(name: option.name, takesValue: true, isRepeatable: option.isRepeatable)
		}
	}

	private enum Positionals {
		/// None accepted.
		case none
		/// Anywhere among the options.
		case interleaved
		/// The first one ends the options; it and everything after are kept verbatim.
		case rest
	}

	private struct Scanned {
		var values: [String: [String]] = [:]
		var flags: Set<String> = []
		var positionals: [String] = []
		var isHelp = false

		func single(_ name: String) -> String? {
			values[name]?.first
		}

		var state: String {
			values[OptionSpec.state.name]?.first ?? "a"
		}

		func appMoves() throws -> AppMoves {
			guard let value = values[OptionSpec.appMoves.name]?.first else { return .oneHop }
			guard let appMoves = AppMoves(rawValue: value) else {
				throw HeadlessUsageError("--app-moves expects \(AppMoves.allCases.map(\.rawValue).joined(separator: " or ")), got '\(value)'")
			}
			return appMoves
		}

		/// `--step-timeout`, in seconds; nil when it is not given.
		func stepTimeout() throws -> Duration? {
			guard let value = values[OptionSpec.stepTimeout.name]?.first else { return nil }
			guard let seconds = Double(value), let timeout = HeadlessProjectDefaults.stepTimeout(seconds: seconds) else {
				throw HeadlessUsageError("--step-timeout expects seconds, a number above 0 and at most \(Int(HeadlessProjectDefaults.longestStepTimeout)), got '\(value)'")
			}
			return timeout
		}
	}

	private static func scan(_ words: [String], options: [OptionSpec], positionals mode: Positionals) throws -> Scanned {
		var scanned = Scanned()
		var index = 0
		func takePositionals(from start: Int) throws {
			let remaining = Array(words[start...])
			guard mode != .none || remaining.isEmpty else {
				throw HeadlessUsageError("unexpected argument '\(remaining[0])'")
			}
			scanned.positionals += remaining
		}
		while index < words.count {
			let word = words[index]
			if word == "--" {
				try takePositionals(from: index + 1)
				return scanned
			}
			if word == "-h" || word == "--help" {
				scanned.isHelp = true
				return scanned
			}
			guard word.hasPrefix("-"), word != "-" else {
				switch mode {
				case .none:
					throw HeadlessUsageError("unexpected argument '\(word)'")
				case .interleaved:
					scanned.positionals.append(word)
					index += 1
					continue
				case .rest:
					try takePositionals(from: index)
					return scanned
				}
			}
			let body = word.hasPrefix("--") ? word.dropFirst(2) : word.dropFirst()
			let parts = body.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
			let name = String(parts[0])
			guard word.hasPrefix("--"), let option = options.first(where: { $0.name == name }) else {
				throw HeadlessUsageError("unknown option '\(word.prefix { $0 != "=" })'")
			}
			index += 1
			guard option.takesValue else {
				guard parts.count == 1 else {
					throw HeadlessUsageError("--\(name) takes no value")
				}
				guard scanned.flags.insert(name).inserted else {
					throw HeadlessUsageError("--\(name) given more than once")
				}
				continue
			}
			let value: String
			if parts.count > 1 {
				value = String(parts[1])
			} else {
				guard index < words.count, words[index].hasPrefix("--") == false else {
					throw HeadlessUsageError("--\(name) expects a value")
				}
				value = words[index]
				index += 1
			}
			if option.isRepeatable == false, scanned.values[name] != nil {
				throw HeadlessUsageError("--\(name) given more than once")
			}
			scanned.values[name, default: []].append(value)
		}
		return scanned
	}
}

#endif
#endif
