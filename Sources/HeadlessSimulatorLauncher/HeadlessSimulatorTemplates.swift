//
//  HeadlessSimulatorTemplates.swift
//  HeadlessSimulatorLauncher
//

// Compiled only into Debug builds and host tools; see "Release footprint" in README.md.
#if DEBUG || HeadlessHost
#if os(macOS)

import CryptoKit
import Darwin
import Foundation

/// Simulator templates: one device per project, runtime and device type that has been through
/// first boot once and stays shut down, so each new or freshly reset device is a clone of it. A
/// clone starts from that data volume and boots in seconds; a created or erased device spends about
/// a minute on first boot. Each clone is a device of its own, as isolated as one created anew.
enum HeadlessSimulatorTemplates {

	/// `<prefix>template.<runtime>.<device type>`, e.g. `headless-template.iOS-27-3.iPhone-17`. It
	/// carries the project's prefix, so it is one of the tool's own devices; the dots keep it apart
	/// from every installation's (letters, digits and `-` only).
	static func name(prefix: String, runtime: String, deviceType: String) -> String {
		func last(_ identifier: String) -> String {
			String(identifier.split(separator: ".").last ?? Substring(identifier))
		}
		return "\(prefix)template.\(last(runtime)).\(last(deviceType))"
	}

	/// What this tool recorded making, by UDID: a template (`template`), a template past its first
	/// boot (`ready`), a staging clone not yet renamed (`staging`), a new device's clone being given
	/// the installation's name (`promoting`), and a session's device whose ownership record could
	/// not be restored after a failed replacement (`original`). The last two are how the next launch
	/// and cleanup recover a device a failure left. Each record holds the device's name, and counts
	/// only while the device still carries it.
	struct Records {
		enum Kind: String, CaseIterable {
			case template, ready, staging, promoting, original
		}

		let directory: URL

		func mark(_ kind: Kind, _ udid: String, name: String) throws {
			guard let file = file(kind, udid) else { throw CocoaError(.fileWriteInvalidFileName) }
			try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
			try Data(name.utf8).write(to: file, options: .atomic)
		}

		func has(_ kind: Kind, _ udid: String, name: String) -> Bool {
			guard let file = file(kind, udid), let data = try? Data(contentsOf: file) else { return false }
			return String(decoding: data, as: UTF8.self) == name
		}

		/// Every record of `kind`, as UDID and name.
		func all(_ kind: Kind) -> [(udid: String, name: String)] {
			let prefix = kind.rawValue + "-"
			let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
			return names.compactMap { entry in
				guard entry.hasPrefix(prefix) else { return nil }
				let udid = String(entry.dropFirst(prefix.count))
				guard let file = file(kind, udid), let data = try? Data(contentsOf: file) else { return nil }
				return (udid, String(decoding: data, as: UTF8.self))
			}
		}

		/// Drops every record of `udid`.
		func forget(_ udid: String) {
			for kind in Kind.allCases { forget(kind, udid) }
		}

		/// Drops `udid`'s record of `kind` alone.
		func forget(_ kind: Kind, _ udid: String) {
			if let file = file(kind, udid) { try? FileManager.default.removeItem(at: file) }
		}

		/// The record's file; nil unless `udid` is a UUID, so a record is never written elsewhere.
		private func file(_ kind: Kind, _ udid: String) -> URL? {
			guard UUID(uuidString: udid) != nil, udid.contains("/") == false else { return nil }
			return directory.appendingPathComponent("\(kind.rawValue)-\(udid)")
		}
	}

	/// One template's lock, waited for: a run that finds another preparing the template waits for
	/// it to finish instead of booting it twice or cloning it while it boots. Released when the
	/// value goes, or when the process exits, a crash included.
	final class Lock {
		private let descriptor: Int32

		init(_ name: String, directory: URL) throws {
			try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
			let key = SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
			let file = directory.appendingPathComponent("lock-\(key)")
			let fd = open(file.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
			guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
			guard flock(fd, LOCK_EX) == 0 else {
				let code = POSIXErrorCode(rawValue: errno) ?? .EIO
				close(fd)
				throw POSIXError(code)
			}
			descriptor = fd
		}

		deinit { close(descriptor) }
	}
}

#endif
#endif
