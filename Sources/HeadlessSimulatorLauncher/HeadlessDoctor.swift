//
//  HeadlessDoctor.swift
//  HeadlessSimulatorLauncher
//

// Compiled only into Debug builds and host tools; see "Release footprint" in README.md.
#if DEBUG || HeadlessHost
#if os(macOS)

import Foundation

/// `headless doctor`: checks the machine and the app's project for the setup problems the README
/// warns about, before a build or a run finds them the slow way.
///
/// It only reads. It runs `xcodebuild -version` and `simctl list`, and reads `headless.json`, the
/// `.xcodeproj` files beside it, lint configuration and the app's Swift sources. A `fail` line is
/// something a build or a run will trip on; a `warn` line is something adopters have tripped on.
struct HeadlessDoctor {
	enum Level: Sendable {
		case ok, warn, fail
	}

	struct Finding: Equatable, Sendable {
		let level: Level
		let text: String

		static func ok(_ text: String) -> Finding { Finding(level: .ok, text: text) }
		static func warn(_ text: String) -> Finding { Finding(level: .warn, text: text) }
		static func fail(_ text: String) -> Finding { Finding(level: .fail, text: text) }
	}

	/// Swift tools 6.1.
	static let minimumXcode = [16, 3]
	/// The package's platforms. They apply to every configuration of a target that links it.
	static let minimumIOS = [16, 0]
	static let minimumMacOS = [14, 0]
	/// The products an app target may link.
	static let kitProducts: Set<String> = ["HeadlessKit", "HeadlessKitProbes", "HeadlessKitUI", "HeadlessKitUIKit", "HeadlessKitTransport", "HeadlessScenario"]
	/// How many Swift files the source scan reads at most.
	static let sourceLimit = 5_000

	/// The app's directory: where `headless.json` is, or would be.
	let directory: URL
	let processes: any ProcessRunning
	/// The project, or why it could not be read.
	let project: Result<any HeadlessProject, any Error>

	/// Prints a line per finding and a summary; throws `Reported` when any finding is a failure.
	func run(write: (String) -> Void) throws {
		let found = findings()
		Self.render(found).forEach(write)
		let failures = found.filter { $0.level == .fail }.count
		let warnings = found.filter { $0.level == .warn }.count
		if failures > 0 {
			write("")
			write("\(failures) \(failures == 1 ? "problem" : "problems") to fix before a run\(warnings > 0 ? ", \(warnings) to look at" : "").")
			throw HeadlessTool.Reported()
		}
		write("")
		write(warnings > 0
			? "No blocking problems; \(warnings) \(warnings == 1 ? "warning" : "warnings") to look at. Next: headless test --lint, then headless test --session auto."
			: "No problems found. Next: headless test --lint, then headless test --session auto.")
	}

	func findings() -> [Finding] {
		[xcode()] + runtimes() + projectFile() + xcodeProjects() + sources() + gitignore()
	}

	static func render(_ findings: [Finding]) -> [String] {
		findings.map { finding in
			let tag = switch finding.level {
			case .ok: "ok  "
			case .warn: "warn"
			case .fail: "FAIL"
			}
			return "\(tag)  \(finding.text)"
		}
	}

	// MARK: - Machine

	func xcode() -> Finding {
		guard let data = try? processes.run(executable: "/usr/bin/xcrun", arguments: ["xcodebuild", "-version"]),
			  let text = String(data: data, encoding: .utf8) else {
			return .fail("no Xcode found: install Xcode 16.3 or later and select it with xcode-select -s")
		}
		guard let version = Self.xcodeVersion(text) else {
			return .warn("could not read the Xcode version from xcodebuild -version")
		}
		let name = "Xcode " + Self.dotted(version)
		return Self.isAtLeast(version, Self.minimumXcode)
			? .ok(name)
			: .fail("\(name) is selected; the package needs Swift tools 6.1: Xcode 16.3 or later")
	}

	func runtimes() -> [Finding] {
		guard let data = try? processes.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "list", "runtimes", "-j"]) else {
			return [.fail("xcrun simctl list runtimes failed: is the selected Xcode's Simulator installed?")]
		}
		let names = Self.availableIOSRuntimes(data)
		guard names.isEmpty == false else {
			return [.fail("no iOS Simulator runtime is installed: add one in Xcode > Settings > Components (test --lint works without one)")]
		}
		guard let sdk = try? processes.run(executable: "/usr/bin/xcrun", arguments: ["xcodebuild", "-version", "-sdk", "iphonesimulator", "SDKVersion"]),
			  let version = String(data: sdk, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
			  Self.version(version) != nil else {
			return [.fail("could not read the selected iOS Simulator SDK version")]
		}
		do {
			_ = try HeadlessSimulatorChoice.choose(runtimesJSON: data, sdkVersion: version)
		} catch {
			return [.fail("cannot select a compatible iPhone Simulator. \(error)")]
		}
		return [.ok("iOS Simulator runtimes: " + names.joined(separator: ", "))]
	}

	/// `[16, 3]` from `xcodebuild -version`'s "Xcode 16.3" line; a suffix such as " beta 2" is dropped.
	static func xcodeVersion(_ text: String) -> [Int]? {
		for line in text.split(separator: "\n") where line.hasPrefix("Xcode ") {
			guard let token = line.dropFirst("Xcode ".count).split(separator: " ").first else { continue }
			if let parsed = version(String(token)) { return parsed }
		}
		return nil
	}

	/// `[17, 0]` from "17.0"; nil unless every component is a number.
	static func version(_ text: String) -> [Int]? {
		let parts = text.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
		guard parts.isEmpty == false, parts.allSatisfy({ $0 != nil }) else { return nil }
		return parts.compactMap { $0 }
	}

	static func isAtLeast(_ version: [Int], _ minimum: [Int]) -> Bool {
		for index in 0..<max(version.count, minimum.count) {
			let left = index < version.count ? version[index] : 0
			let right = index < minimum.count ? minimum[index] : 0
			if left != right { return left > right }
		}
		return true
	}

	static func dotted(_ version: [Int]) -> String {
		version.map(String.init).joined(separator: ".")
	}

	/// The names of the available iOS runtimes in `simctl list runtimes -j`, in its order.
	static func availableIOSRuntimes(_ data: Data) -> [String] {
		guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			  let runtimes = root["runtimes"] as? [[String: Any]] else { return [] }
		return runtimes.compactMap { runtime in
			guard runtime["isAvailable"] as? Bool == true,
				  let identifier = runtime["identifier"] as? String,
				  identifier.contains("SimRuntime.iOS") else { return nil }
			return runtime["name"] as? String ?? identifier
		}
	}

	/// Every device name in `simctl list devices -j`, sorted.
	static func deviceNames(_ data: Data) -> [String] {
		guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			  let byRuntime = root["devices"] as? [String: Any] else { return [] }
		return byRuntime.values
			.flatMap { ($0 as? [[String: Any]]) ?? [] }
			.compactMap { $0["name"] as? String }
			.sorted()
	}

	// MARK: - headless.json

	func projectFile() -> [Finding] {
		switch project {
		case .failure(let error):
			return [.fail("\(error)")]
		case .success(let project):
			do {
				_ = try HeadlessSimulator.checkedPrefix(project.devicePrefix)
			} catch {
				return [.fail("\(error)")]
			}
			var found: [Finding] = [.ok("\(HeadlessProjectFile.fileName) reads; the tool's devices are named \(project.devicePrefix)<installation>")]
			if let data = try? processes.run(executable: "/usr/bin/xcrun", arguments: ["simctl", "list", "devices", "-j"]) {
				let tools = Self.deviceNames(data).filter { HeadlessSimulator.isToolDevice(named: $0, prefix: project.devicePrefix) }
				// Templates are cloned from, never erased: listed apart.
				let isTemplate = { (name: String) in name.dropFirst(project.devicePrefix.count).hasPrefix("template.") }
				let names = tools.filter { isTemplate($0) == false }
				let templates = tools.filter(isTemplate)
				if templates.isEmpty == false {
					found.append(.ok("simulator templates, which new devices are cloned from: " + templates.joined(separator: ", ")))
				}
				if names.isEmpty == false {
					found.append(.ok("existing devices under that prefix, which test and reset erase: " + names.joined(separator: ", ")))
				}
			}
			return found
		}
	}

	// MARK: - Xcode project

	func xcodeProjects() -> [Finding] {
		let projects = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
			.filter { $0.pathExtension == "xcodeproj" }
			.sorted { $0.lastPathComponent < $1.lastPathComponent }
		guard projects.isEmpty == false else {
			return [.warn("no .xcodeproj in \(directory.path): the linking, deployment target and lint checks are skipped")]
		}
		let lint = LintConfiguration(
			swiftlint: Self.nearest(".swiftlint.yml", from: directory),
			swiftformat: Self.nearest(".swiftformat", from: directory)
		)
		return projects.flatMap { project -> [Finding] in
			let name = project.lastPathComponent
			guard let data = try? Data(contentsOf: project.appendingPathComponent("project.pbxproj")) else {
				return [.warn("\(name): could not read project.pbxproj")]
			}
			guard let model = XcodeProjectModel(data) else {
				return [.warn("\(name): could not parse project.pbxproj; its checks are skipped")]
			}
			return Self.check(model, name: name, lint: lint)
		}
	}

	/// What the lint and format tools are told to skip: each configuration file's text, if any.
	struct LintConfiguration: Equatable {
		var swiftlint: String?
		var swiftformat: String?
	}

	static func check(_ model: XcodeProjectModel, name: String, lint: LintConfiguration) -> [Finding] {
		let linking = model.targets.filter { Set($0.products).isDisjoint(with: kitProducts) == false }
		guard linking.isEmpty == false else {
			return [.warn("\(name): no direct HeadlessKit link found. Verify whether a local package supplies the integration.")]
		}
		var found: [Finding] = []
		for target in linking {
			let linked = Set(target.products).intersection(kitProducts).sorted()
			let list = linked.joined(separator: ", ")
			if target.isApplication == false {
				found.append(.warn("\(name): \(target.name) is not an app and links \(list); link the kit to the app target only, unless this target uses it"))
			} else if linked.contains("HeadlessKitUI") == false, linked.contains("HeadlessKitUIKit") == false {
				found.append(.warn("\(name): \(target.name) links \(list) but neither HeadlessKitUI (SwiftUI) nor HeadlessKitUIKit (UIKit), which serve the adapter from the app"))
			} else {
				found.append(.ok("\(name): \(target.name) links \(list)"))
			}
			let lowIOS = below(minimumIOS, in: target.iOSDeploymentTargets)
			if lowIOS.isEmpty == false {
				found.append(.fail("\(name): \(target.name) deploys to iOS \(lowIOS); the package needs iOS 16.0 in every configuration, Release included, though Release carries none of the kit"))
			}
			let lowMacOS = below(minimumMacOS, in: target.macOSDeploymentTargets)
			if lowMacOS.isEmpty == false {
				found.append(.warn("\(name): \(target.name) sets macOS \(lowMacOS); a macOS build of it needs 14.0"))
			}
			found += lintFindings(name: name, target: target.name, scripts: target.shellScripts, lint: lint)
		}
		return found
	}

	/// "16.0 (Debug, Release)" for the configurations whose version is below `minimum`; empty when none is.
	static func below(_ minimum: [Int], in targets: [String: String]) -> String {
		let low = targets.filter { _, value in version(value).map { isAtLeast($0, minimum) == false } ?? false }
		let byVersion = Dictionary(grouping: low.keys.sorted(), by: { low[$0] ?? "" })
		return byVersion.keys.sorted().map { "\($0) (\((byVersion[$0] ?? []).joined(separator: ", ")))" }.joined(separator: ", ")
	}

	/// A run-script phase that runs SwiftLint or SwiftFormat sees the package checkouts under
	/// `.build`, and one that fixes rewrites them: one adoption had about 80 files rewritten.
	static func lintFindings(name: String, target: String, scripts: [String], lint: LintConfiguration) -> [Finding] {
		var found: [Finding] = []
		if scripts.contains(where: { $0.contains("swiftlint") }), excludesBuild(lint.swiftlint, tool: .swiftlint) == false {
			found.append(.warn("\(name): \(target) runs SwiftLint, and no .swiftlint.yml excludes .build; add .build to its excluded list"))
		}
		if scripts.contains(where: { $0.contains("swiftformat") }), excludesBuild(lint.swiftformat, tool: .swiftformat) == false {
			found.append(.warn("\(name): \(target) runs SwiftFormat, and no .swiftformat excludes .build; add --exclude .build"))
		}
		return found
	}

	enum LintTool { case swiftlint, swiftformat }

	/// Recognize common whole-directory exclusions. Leave unfamiliar formats advisory.
	static func excludesBuild(_ configuration: String?, tool: LintTool) -> Bool {
		var inList = false
		for raw in (configuration ?? "").split(separator: "\n") {
			let line = raw.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
			if line.isEmpty { continue }
			let entries: Substring
			switch tool {
			case .swiftformat:
				guard line.hasPrefix("--exclude ") else { continue }
				entries = line.dropFirst("--exclude ".count)
			case .swiftlint:
				if line.hasPrefix("excluded:") {
					entries = line.dropFirst("excluded:".count)
					inList = entries.trimmingCharacters(in: .whitespaces).isEmpty
				} else if inList && line.hasPrefix("- ") {
					entries = line.dropFirst(2)
				} else {
					inList = false
					continue
				}
			}
			for entry in entries.split(separator: ",") {
				let path = entry.trimmingCharacters(in: CharacterSet(charactersIn: " \t[]'\""))
				if [".build", ".build/", "./.build", "./.build/", ".build/**", "**/.build"].contains(path) { return true }
			}
		}
		return false
	}

	/// The text of the nearest file named `name` in `directory` or a parent, up to the repository's
	/// root (the first directory with a `.git`) or the volume's.
	static func nearest(_ name: String, from directory: URL) -> String? {
		var current = directory.standardizedFileURL
		for _ in 0..<32 {
			if let text = try? String(contentsOf: current.appendingPathComponent(name), encoding: .utf8) {
				return text
			}
			let parent = current.deletingLastPathComponent()
			if FileManager.default.fileExists(atPath: current.appendingPathComponent(".git").path) || parent.path == current.path {
				return nil
			}
			current = parent
		}
		return nil
	}

	// MARK: - Sources

	/// An app file that uses the kit's API outside `#if DEBUG` builds in Debug and fails in Release,
	/// where the kit's modules are empty. Importing them outside it is fine.
	func sources() -> [Finding] {
		let skipped: Set<String> = [".build", ".git", "DerivedData", "Pods", "Carthage", "node_modules"]
		guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
			return []
		}
		let base = directory.resolvingSymlinksInPath().path
		var offending: [String] = []
		var read = 0
		while let url = walker.nextObject() as? URL {
			let last = url.lastPathComponent
			if skipped.contains(last) || last.hasSuffix(".xcodeproj") || last.hasSuffix("Tests") {
				walker.skipDescendants()
				continue
			}
			guard url.pathExtension == "swift" else { continue }
			read += 1
			if read > Self.sourceLimit { break }
			guard let text = try? String(contentsOf: url, encoding: .utf8),
				  let line = Self.kitUseOutsideDebug(text) else { continue }
			// Relative to the directory; both resolved, as /var is /private/var.
			let path = url.resolvingSymlinksInPath().path
			offending.append((path.hasPrefix(base + "/") ? String(path.dropFirst(base.count + 1)) : path) + ":\(line)")
		}
		guard offending.isEmpty == false else { return [] }
		return [.warn("kit API used outside #if DEBUG, which may fail a Release build: " + offending.sorted().joined(separator: ", "))]
	}

	/// Names only the kit declares. A file is looked at only when it imports the kit.
	static let kitSymbols = [
		"HeadlessApplication", "HeadlessScreen", "HeadlessAction", "HeadlessUIKit.", "HeadlessServerView",
		"ActionSpec", "RouteDeclaration", "WaitCondition", "HeadlessLaunch", ".headlessProbes(", ".headlessProbes {", ".headless {", ".headless{", ".headless("
	]

	/// The first line (1-based) of `source` that uses a kit name where no enclosing `#if` branch
	/// requires `DEBUG`; nil when there is none, or when the file does not import the kit.
	static func kitUseOutsideDebug(_ source: String) -> Int? {
		let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
		guard lines.contains(where: { isKitImport($0.trimmingCharacters(in: .whitespaces)) }) else { return nil }
		// One entry per open #if: whether its current branch requires DEBUG.
		var branches: [Bool] = []
		func requiresDebug(_ condition: Substring) -> Bool {
			// Only accept a standalone DEBUG term in a conjunction. A disjunction
			// can be true in Release even when one operand is DEBUG.
			let expression = String(condition).components(separatedBy: "//")[0]
			return !expression.contains("||") && expression.components(separatedBy: "&&")
				.contains { $0.trimmingCharacters(in: .whitespaces) == "DEBUG" }
		}
		for (index, raw) in lines.enumerated() {
			let line = raw.trimmingCharacters(in: .whitespaces)
			if line.hasPrefix("#if ") {
				branches.append(requiresDebug(line.dropFirst(4)))
			} else if line.hasPrefix("#elseif ") {
				if branches.isEmpty == false { branches[branches.count - 1] = requiresDebug(line.dropFirst(8)) }
			} else if line.hasPrefix("#else") {
				if branches.isEmpty == false { branches[branches.count - 1] = false }
			} else if line.hasPrefix("#endif") {
				_ = branches.popLast()
			} else if branches.contains(true) == false, line.hasPrefix("//") == false, isKitImport(line) == false {
				let code = line.components(separatedBy: "//").first ?? line
				if kitSymbols.contains(where: { code.contains($0) }) { return index + 1 }
			}
		}
		return nil
	}

	/// `import HeadlessKit`, `@testable import HeadlessKitUI`, `import struct HeadlessKit.Route`.
	static func isKitImport(_ line: String) -> Bool {
		let words = line.split(separator: " ").filter { $0.hasPrefix("@") == false }
		guard words.first == "import", words.count >= 2 else { return false }
		let kinds: Set<String> = ["struct", "class", "enum", "protocol", "func", "var", "let", "typealias"]
		let module = words.count >= 3 && kinds.contains(String(words[1])) ? words[2] : words[1]
		let name = module.split(separator: ".").first.map(String.init) ?? ""
		return kitProducts.contains(name)
	}

	// MARK: - .gitignore

	func gitignore() -> [Finding] {
		guard let text = Self.nearest(".gitignore", from: directory) else {
			return [.warn("no .gitignore: add .build/, where the tool builds the app and keeps the kit's checkout")]
		}
		let ignored = text.split(separator: "\n").contains { line in
			let entry = line.trimmingCharacters(in: .whitespaces)
			return entry == ".build" || entry == ".build/" || entry == "/.build" || entry == "/.build/" || entry == "**/.build/"
		}
		return ignored ? [] : [.warn(".gitignore does not ignore .build/, where the tool builds the app and keeps the kit's checkout")]
	}
}

/// The parts of an Xcode project the doctor checks, read from `project.pbxproj` (an old-style
/// property list, which `PropertyListSerialization` reads).
struct XcodeProjectModel: Equatable {
	struct Target: Equatable {
		var name: String
		var productType: String
		/// The Swift package products the target links, by name.
		var products: [String]
		/// `IPHONEOS_DEPLOYMENT_TARGET` by configuration name, the project's where the target sets none.
		var iOSDeploymentTargets: [String: String]
		/// `MACOSX_DEPLOYMENT_TARGET` likewise.
		var macOSDeploymentTargets: [String: String]
		/// Each run-script phase's script.
		var shellScripts: [String]

		var isApplication: Bool { productType == "com.apple.product-type.application" }
	}

	var targets: [Target]

	init(targets: [Target]) {
		self.targets = targets
	}

	init?(_ data: Data) {
		guard let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
			  let objects = root["objects"] as? [String: Any],
			  let rootID = root["rootObject"] as? String,
			  let project = objects[rootID] as? [String: Any] else { return nil }
		func object(_ id: Any?) -> [String: Any]? {
			(id as? String).flatMap { objects[$0] as? [String: Any] }
		}
		struct Settings {
			let inline: [String: Any]
			let hasBase: Bool
		}
		func settings(_ listID: Any?) -> [String: Settings] {
			var result: [String: Settings] = [:]
			for id in (object(listID)?["buildConfigurations"] as? [String]) ?? [] {
				guard let configuration = object(id), let name = configuration["name"] as? String else { continue }
				result[name] = Settings(
					inline: configuration["buildSettings"] as? [String: Any] ?? [:],
					hasBase: configuration["baseConfigurationReference"] != nil || configuration["baseConfigurationReferenceAnchor"] != nil
				)
			}
			return result
		}
		let projectSettings = settings(project["buildConfigurationList"])
		targets = ((project["targets"] as? [String]) ?? []).compactMap { id -> Target? in
			guard let target = object(id), target["isa"] as? String == "PBXNativeTarget",
				  let name = target["name"] as? String else { return nil }
			let own = settings(target["buildConfigurationList"])
			func values(_ key: String) -> [String: String] {
				var result: [String: String] = [:]
				for (configuration, settings) in own {
					// An xcconfig can override the project setting. Only report known values.
					let inherited = settings.hasBase ? nil : projectSettings[configuration]?.inline[key]
					if let value = (settings.inline[key] ?? inherited) as? String {
						result[configuration] = value
					}
				}
				return result
			}
			let products = ((target["packageProductDependencies"] as? [String]) ?? []).compactMap { object($0)?["productName"] as? String }
			let scripts = ((target["buildPhases"] as? [String]) ?? []).compactMap { id -> String? in
				guard let phase = object(id), phase["isa"] as? String == "PBXShellScriptBuildPhase" else { return nil }
				return phase["shellScript"] as? String
			}
			return Target(
				name: name,
				productType: target["productType"] as? String ?? "",
				products: products,
				iOSDeploymentTargets: values("IPHONEOS_DEPLOYMENT_TARGET"),
				macOSDeploymentTargets: values("MACOSX_DEPLOYMENT_TARGET"),
				shellScripts: scripts
			)
		}
	}
}

#endif
#endif
