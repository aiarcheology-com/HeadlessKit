//
//  HeadlessInit.swift
//  HeadlessSimulatorLauncher
//

// Compiled only into Debug builds and host tools; see "Release footprint" in README.md.
#if DEBUG || HeadlessHost
#if os(macOS)

import Foundation

/// `headless init`: sets an app up for its first run. From the Xcode project or workspace in the
/// directory and `xcodebuild`'s own answers it writes `headless.json` with a device prefix of the
/// app's own, a smoke scenario, a starter adapter under `#if DEBUG`, and `.build/` in `.gitignore`.
///
/// It never overwrites a source file or a scenario; `headless.json` only with `--force`. It edits
/// no Xcode project and no app source: linking the package and serving the adapter are printed as
/// the next steps.
struct HeadlessInit {
	struct Options: Equatable, Sendable {
		/// `--project`: an `.xcodeproj` or `.xcworkspace` in the directory.
		var container: String?
		/// `--scheme`.
		var scheme: String?
		/// `--force`: replace an existing `headless.json`.
		var force = false
	}

	/// What the files are written from.
	struct Plan: Equatable {
		/// `App.xcodeproj` or `App.xcworkspace`, relative to the directory.
		var container: String
		var scheme: String
		/// The built app's file name, `App.app`.
		var product: String
		var devicePrefix: String

		var isWorkspace: Bool { container.hasSuffix(".xcworkspace") }
	}

	/// How the app is built: what the wiring printed afterwards looks like.
	enum Interface: Equatable {
		case swiftUI, uiKit, unknown
	}

	static let adapterFileName = "HeadlessAdapter.swift"
	static let scenarioFileName = "smoke.json"

	let directory: URL
	let processes: any ProcessRunning
	let options: Options

	func run(write: (String) -> Void) throws {
		let manager = FileManager.default
		let projectFile = directory.appendingPathComponent(HeadlessProjectFile.fileName)
		if manager.fileExists(atPath: projectFile.path), options.force == false {
			throw HeadlessUsageError("\(HeadlessProjectFile.fileName) already exists in \(directory.path); check it with doctor, or pass --force to write a new one")
		}
		let container = try Self.container(in: try manager.contentsOfDirectory(atPath: directory.path), chosen: options.container)
		let schemes = try listSchemes(container)
		let scheme = try Self.scheme(from: schemes, chosen: options.scheme, container: container)
		let product = productName(container: container, scheme: scheme)
		let plan = Plan(
			container: container, scheme: scheme,
			product: product ?? scheme + ".app",
			devicePrefix: Self.devicePrefix(for: scheme) + UUID().uuidString.prefix(8).lowercased() + "-"
		)
		if product == nil {
			write("note  could not read the product name from xcodebuild -showBuildSettings; \"app\" assumes \(plan.product)")
		}

		let scenarios = directory.appendingPathComponent("HeadlessScenarios", isDirectory: true)
		let sources = Self.sourceFolder(in: directory, scheme: scheme, container: container)
		let gitignore = directory.appendingPathComponent(".gitignore")
		for target in [sources, scenarios, gitignore, projectFile] {
			if (try? manager.destinationOfSymbolicLink(atPath: target.path)) != nil {
				throw HeadlessUsageError("init cannot write through a symbolic link at \(target.path)")
			}
		}
		// Read before writing anything. An unreadable ignore file must never be treated as empty.
		let hasIgnore = manager.fileExists(atPath: gitignore.path)
		let ignored = hasIgnore ? try String(contentsOf: gitignore, encoding: .utf8) : ""
		try manager.createDirectory(at: scenarios, withIntermediateDirectories: true)
		let scenario = scenarios.appendingPathComponent(Self.scenarioFileName)
		write(try Self.write(Self.smokeScenario, to: scenario, replacing: false)
			? "wrote HeadlessScenarios/\(Self.scenarioFileName): reads the home screen"
			: "kept HeadlessScenarios/\(Self.scenarioFileName), which exists")

		let interface = Self.interface(of: sources)
		let adapter = sources.appendingPathComponent(Self.adapterFileName)
		let adapterPath = Self.relative(adapter, to: directory)
		write(try Self.write(Self.starterAdapter, to: adapter, replacing: false)
			? "wrote \(adapterPath): a starter adapter under #if DEBUG"
			: "kept \(adapterPath), which exists")

		if let updated = Self.ignoringBuild(ignored, gitIgnored: Self.gitIgnoresBuild(in: directory, processes: processes)) {
			try Self.write(updated, to: gitignore, replacing: hasIgnore)
			write("added .build/ to .gitignore")
		}

		try Self.write(Self.projectFileText(plan), to: projectFile, replacing: options.force)
		write("wrote \(HeadlessProjectFile.fileName): \(plan.container), scheme \(plan.scheme), devices named \(plan.devicePrefix)<installation>")

		write("")
		Self.nextSteps(plan: plan, adapterPath: adapterPath, interface: interface)
			.forEach(write)
	}

	// MARK: - The project

	/// The container to build: the one named, else the only workspace, else the only project.
	static func container(in entries: [String], chosen: String?) throws -> String {
		if let chosen {
			guard chosen.hasSuffix(".xcodeproj") || chosen.hasSuffix(".xcworkspace") else {
				throw HeadlessUsageError("--project expects an .xcodeproj or .xcworkspace, got '\(chosen)'")
			}
			guard entries.contains(chosen) else {
				throw HeadlessUsageError("no \(chosen) in this directory; run init from the app's directory")
			}
			return chosen
		}
		let workspaces = entries.filter { $0.hasSuffix(".xcworkspace") }.sorted()
		let projects = entries.filter { $0.hasSuffix(".xcodeproj") }.sorted()
		if workspaces.count == 1 { return workspaces[0] }
		if workspaces.isEmpty, projects.count == 1 { return projects[0] }
		if workspaces.isEmpty, projects.isEmpty {
			throw HeadlessUsageError("no .xcodeproj or .xcworkspace here; run init from the directory that holds the app's Xcode project")
		}
		throw HeadlessUsageError("several projects here (\((workspaces + projects).joined(separator: ", "))); choose one with --project <name>")
	}

	private func xcodebuild(_ arguments: [String], container: String) throws -> Data {
		let selector = container.hasSuffix(".xcworkspace") ? "-workspace" : "-project"
		return try processes.run(
			executable: "/usr/bin/xcrun",
			arguments: ["xcodebuild", selector, directory.appendingPathComponent(container).path] + arguments
		)
	}

	private func listSchemes(_ container: String) throws -> [String] {
		let data: Data
		do {
			data = try xcodebuild(["-list", "-json"], container: container)
		} catch {
			throw HeadlessUsageError("xcodebuild -list failed for \(container): \(error)")
		}
		return Self.schemes(fromList: data)
	}

	/// The schemes in `xcodebuild -list -json`'s answer, which may follow lines that are not JSON.
	static func schemes(fromList data: Data) -> [String] {
		guard let root = jsonObject(data) as? [String: Any] else { return [] }
		let section = (root["workspace"] ?? root["project"]) as? [String: Any]
		return (section?["schemes"] as? [String]) ?? []
	}

	/// The scheme named, else the only one, else the one named like the container.
	static func scheme(from schemes: [String], chosen: String?, container: String) throws -> String {
		if let chosen {
			guard schemes.isEmpty || schemes.contains(chosen) else {
				throw HeadlessUsageError("no scheme '\(chosen)' in \(container); its schemes: \(schemes.joined(separator: ", "))")
			}
			return chosen
		}
		if schemes.count == 1 { return schemes[0] }
		let base = (container as NSString).deletingPathExtension
		if schemes.contains(base) { return base }
		if schemes.isEmpty {
			throw HeadlessUsageError("\(container) lists no scheme; share one in Xcode (Product > Scheme > Manage Schemes) or name it with --scheme")
		}
		throw HeadlessUsageError("several schemes in \(container) (\(schemes.joined(separator: ", "))); choose the app's with --scheme <name>")
	}

	/// The app's file name from the scheme's Debug settings for the Simulator; nil when they do not say.
	private func productName(container: String, scheme: String) -> String? {
		guard let data = try? xcodebuild(["-scheme", scheme, "-configuration", "Debug", "-sdk", "iphonesimulator", "-showBuildSettings", "-json"], container: container) else {
			return nil
		}
		return Self.productName(fromSettings: data)
	}

	/// The first application target's `FULL_PRODUCT_NAME` in `xcodebuild -showBuildSettings -json`.
	static func productName(fromSettings data: Data) -> String? {
		guard let targets = jsonObject(data) as? [[String: Any]] else { return nil }
		for target in targets {
			guard let settings = target["buildSettings"] as? [String: Any],
				  settings["WRAPPER_EXTENSION"] as? String == "app",
				  let name = settings["FULL_PRODUCT_NAME"] as? String else { continue }
			return name
		}
		return nil
	}

	/// Skip leading diagnostics, including messages with brackets or braces.
	static func jsonObject(_ data: Data) -> Any? {
		for start in data.indices where data[start] == UInt8(ascii: "{") || data[start] == UInt8(ascii: "[") {
			if let value = try? JSONSerialization.jsonObject(with: data[start...]) { return value }
		}
		return nil
	}

	/// `headless-my-app-` for "My App": lowercase letters and digits, hyphens between words.
	static func devicePrefix(for scheme: String) -> String {
		var slug = ""
		for character in scheme.lowercased() {
			if character.isASCII, character.isLetter || character.isNumber {
				slug.append(character)
			} else if slug.isEmpty == false, slug.last != "-" {
				slug.append("-")
			}
		}
		while slug.last == "-" { slug.removeLast() }
		return "headless-\(slug.isEmpty ? "app" : slug)-"
	}

	// MARK: - The files

	static func projectFileText(_ plan: Plan) -> String {
		let build = [
			"xcodebuild", plan.isWorkspace ? "-workspace" : "-project", plan.container, "-scheme", plan.scheme,
			"-configuration", "Debug", "-destination", "platform=iOS Simulator,id={destination}",
			"-derivedDataPath", ".build/headless", "-quiet", "build"
		].map(quoted).joined(separator: ", ")
		return """
		{
		  "app": \(quoted(".build/headless/Build/Products/Debug-iphonesimulator/" + plan.product)),
		  "build": [\(build)],
		  "devicePrefix": \(quoted(plan.devicePrefix))
		}

		"""
	}

	/// `text` as a JSON string literal.
	static func quoted(_ text: String) -> String {
		let encoder = JSONEncoder()
		encoder.outputFormatting = .withoutEscapingSlashes
		return (try? encoder.encode(text)).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
	}

	static let smokeScenario = """
	{
	  "schemaVersion": 1,
	  "name": "smoke",
	  "installations": { "a": {} },
	  "steps": [
	    { "on": "a", "perform": { "action": "ping" },
	      "expect": [ { "route": "home" }, { "equals": { "pointer": "/state/pings", "value": 1 } } ] }
	  ]
	}

	"""

	static let starterAdapter = """
	//
	//  HeadlessAdapter.swift
	//
	//  Written by `headless init`. Debug builds only: a Release build links the kit's modules empty.
	//  A starter adapter: one screen, "home", and one action, so the first `headless test` has
	//  something to check. Next, make the model your views read conform to HeadlessApplication
	//  instead, describe each screen's state and actions, and update HeadlessScenarios/smoke.json.
	//

	#if DEBUG
	import HeadlessKit

	@MainActor
	final class HeadlessStarter: HeadlessApplication {
		static let shared = HeadlessStarter()

		private(set) var pings = 0

		func currentScreen() -> any HeadlessScreen { HeadlessStarterHome(app: self) }

		func ping() { pings += 1 }
	}

	struct HeadlessStarterHome: HeadlessScreen {
		let app: HeadlessStarter

		var route: Route { "home" }

		func state() -> JSONValue { ["pings": JSONValue(app.pings)] }

		func actions() -> [HeadlessAction] {
			[HeadlessAction("ping", summary: "Count one ping.") { [app] in app.ping() }]
		}
	}
	#endif

	"""

	/// Writes `text` unless the file exists and `replacing` is false; whether it wrote.
	@discardableResult
	static func write(_ text: String, to file: URL, replacing: Bool) throws -> Bool {
		if replacing == false, FileManager.default.fileExists(atPath: file.path) { return false }
		try Data(text.utf8).write(to: file, options: replacing ? .atomic : .withoutOverwriting)
		return true
	}

	/// Let Git resolve inherited patterns and exceptions for this app, even before .build exists.
	/// A developer's global excludes file doesn't apply to others checking out the project.
	static func gitIgnoresBuild(in directory: URL, processes: any ProcessRunning) -> Bool? {
		var current = directory.standardizedFileURL
		while !FileManager.default.fileExists(atPath: current.appendingPathComponent(".git").path) {
			// Foundation can append ".." when deleting the root's last component.
			guard current.pathComponents.count > 1 else { return nil }
			current.deleteLastPathComponent()
		}
		let args = ["-C", directory.path, "-c", "core.excludesFile=/dev/null", "check-ignore", "--no-index", "--", ".build/"]
		return (try? processes.run(executable: "/usr/bin/git", arguments: args).isEmpty) == false
	}

	/// Outside a repository, honor the last explicit local .build rule.
	static func ignoresBuildLocally(_ text: String) -> Bool {
		let patterns = [".build", ".build/", "/.build", "/.build/", "**/.build", "**/.build/"]
		for line in text.split(whereSeparator: \.isNewline).reversed() {
			let entry = line.trimmingCharacters(in: .whitespaces)
			if patterns.contains(entry) { return true }
			if entry.hasPrefix("!"), patterns.contains(String(entry.dropFirst())) { return false }
		}
		return false
	}

	static func ignoringBuild(_ text: String, gitIgnored: Bool? = nil) -> String? {
		if gitIgnored ?? ignoresBuildLocally(text) { return nil }
		let separator = text.isEmpty || text.hasSuffix("\n") ? "" : "\n"
		return text + separator + ".build/\n"
	}

	/// Where the app's sources are by Xcode's default layout: a folder named like the scheme or the
	/// container; else the directory itself.
	static func sourceFolder(in directory: URL, scheme: String, container: String) -> URL {
		for name in [scheme, (container as NSString).deletingPathExtension] {
			guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { continue }
			var isDirectory: ObjCBool = false
			let folder = directory.appendingPathComponent(name, isDirectory: true)
			if FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue {
				return folder
			}
		}
		return directory
	}

	/// SwiftUI when a file declares an `App`, UIKit when one is an application or scene delegate.
	static func interface(of folder: URL) -> Interface {
		guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return .unknown }
		var found = Interface.unknown
		for name in names.sorted() where name.hasSuffix(".swift") {
			guard let text = try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) else { continue }
			if text.contains("@main"), text.contains(": App {") || text.contains(": App{") { return .swiftUI }
			if text.contains("UIApplicationDelegate") || text.contains("UIWindowSceneDelegate") { found = .uiKit }
		}
		return found
	}

	static func relative(_ file: URL, to directory: URL) -> String {
		let base = directory.standardizedFileURL.path
		let path = file.standardizedFileURL.path
		return path.hasPrefix(base + "/") ? String(path.dropFirst(base.count + 1)) : path
	}

	static func nextSteps(plan: Plan, adapterPath: String, interface: Interface) -> [String] {
		var lines = ["Next:"]
		lines.append("  1. Add the package to \(plan.container) (File > Add Package Dependencies…) and link HeadlessKit plus")
		lines.append("     HeadlessKitUI (SwiftUI) or HeadlessKitUIKit (UIKit) to the app target only. The app needs iOS 16. Serving requires iOS 17.")
		lines.append("  2. Verify \(adapterPath) belongs to the app target in Xcode. Add it if needed.")
		switch interface {
		case .swiftUI, .unknown:
			lines.append("  3. Serve it from the app's window, in a SwiftUI app (import HeadlessKitUI):")
			lines.append("       #if DEBUG")
			lines.append("       ContentView().headless { HeadlessStarter.shared }")
			lines.append("       #else")
			lines.append("       ContentView()")
			lines.append("       #endif")
			if interface == .unknown {
				lines.append("     A UIKit app calls HeadlessUIKit.serve { HeadlessStarter.shared } instead: docs/UIKIT.md.")
			}
		case .uiKit:
			lines.append("  3. Serve it once the window is up, in a UIKit app (import HeadlessKitUIKit; see docs/UIKIT.md):")
			lines.append("       #if DEBUG")
			lines.append("       HeadlessUIKit.serve { HeadlessStarter.shared }")
			lines.append("       #endif")
		}
		lines.append("  4. Check the setup, then run the smoke scenario:")
		lines.append("       headless doctor")
		lines.append("       headless test --session auto")
		return lines
	}
}

#endif
#endif
