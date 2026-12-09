// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Where Recovery is asked to reboot.
public enum RecoveryRebootTarget: String, Equatable, Sendable {
    /// Normal Android (`"reboot:"`).
    case system = "reboot:"
    /// Back into Recovery (`"reboot:recovery"`).
    case recovery = "reboot:recovery"

    /// Opens the ADB reboot service; works in both Recovery's `adbd` and
    /// `minadbd` (sideload mode). If the daemon drops the stream immediately
    /// after accepting `OPEN`, the reboot is already under way.
    public static func reboot(_ target: RecoveryRebootTarget, on connection: AdbConnection) throws {
        var requestSent = false
        do {
            let stream = try connection.open(target.rawValue, outputLimit: 4096) {
                requestSent = true
            }
            _ = try? stream.readToEnd(limit: 4096)
            stream.close()
        } catch let error as AdbError {
            if requestSent {
                switch error {
                case .guestGone, .streamClosed, .io(ECONNRESET), .io(EPIPE):
                    return
                default:
                    break
                }
            }
            throw error
        }
    }
}

/// Errors specific to Recovery host controls.
public enum RecoveryOperationError: Error, Equatable, Sendable {
    /// Recovery is in `Apply from ADB` (`minadbd`) mode, which has no shell
    /// service for `reboot -p`.
    case sideloadActive
}

/// Powers off the Recovery guest via `reboot -p` in Recovery's `adbd` shell.
public enum RecoveryPowerOff {
    public static let command = "reboot -p"

    public static func powerOff(on connection: AdbConnection) throws {
        if connection.banner.text.hasPrefix("sideload") {
            throw RecoveryOperationError.sideloadActive
        }
        do {
            let result = try connection.runShell(command, limit: 16_384)
            if let code = result.exitCode, code != 0 {
                throw AdbError.remote(result.text)
            }
        } catch let error as AdbError {
            switch error {
            case .serviceRefused where connection.banner.text.hasPrefix("sideload"):
                throw RecoveryOperationError.sideloadActive
            case .guestGone, .streamClosed:
                return
            default:
                throw error
            }
        }
    }
}

/// Diagnostic texts read from Recovery's ramdisk over ADB shell when available.
public struct RecoveryGuestLogs: Equatable, Sendable {
    public static let shellCommand =
        "printf '=== CMDLINE ===\\n'; cat /proc/cmdline 2>/dev/null || true; "
        + "printf '\\n=== LAST_INSTALL ===\\n'; cat /tmp/last_install 2>/dev/null || true; "
        + "printf '\\n=== RECOVERY_LOG ===\\n'; tail -c 262144 /tmp/recovery.log 2>/dev/null || true"
    public static let maxOutputBytes = 300_000

    public var commandLine: String?
    public var lastInstall: String?
    public var recoveryLog: String?

    public init(commandLine: String? = nil, lastInstall: String? = nil, recoveryLog: String? = nil) {
        self.commandLine = commandLine
        self.lastInstall = lastInstall
        self.recoveryLog = recoveryLog
    }

    public static func parse(_ output: String) -> RecoveryGuestLogs {
        func extract(between start: String, and end: String?) -> String? {
            guard let startRange = output.range(of: start) else { return nil }
            let afterStart = startRange.upperBound
            let endBound = end.flatMap { output.range(of: $0, range: afterStart..<output.endIndex)?.lowerBound }
                ?? output.endIndex
            let trimmed = output[afterStart..<endBound].trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return RecoveryGuestLogs(
            commandLine: extract(between: "=== CMDLINE ===", and: "=== LAST_INSTALL ==="),
            lastInstall: extract(between: "=== LAST_INSTALL ===", and: "=== RECOVERY_LOG ==="),
            recoveryLog: extract(between: "=== RECOVERY_LOG ===", and: nil)
        )
    }

    public static func collect(on connection: AdbConnection) -> RecoveryGuestLogs {
        guard !connection.banner.text.hasPrefix("sideload") else { return RecoveryGuestLogs() }
        guard let result = try? connection.runShell(shellCommand, limit: maxOutputBytes) else {
            return RecoveryGuestLogs()
        }
        return parse(result.text)
    }
}

/// Builds a masked plain-text diagnostic report for Recovery sessions.
public enum RecoveryLogReport {
    public static func text(
        appVersion: String, system: SystemInfo, sessionRecord: String?, guestLogs: RecoveryGuestLogs,
        containers: [String] = [], identifiers: GuestIdentifiers = .none, now: Date = Date()
    ) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)

        var sections: [String] = [
            """
            Andarium Recovery Log
            Captured: \(formatter.string(from: now))
            App: \(appVersion)
            System: Android \(system.version) (\(system.release))
            Kernel: \(system.kernel)
            """
        ]

        sections.append("""
            == Kernel Command Line ==
            \(guestLogs.commandLine ?? "(unavailable over adb shell)")
            """)

        if let lastInstall = guestLogs.lastInstall {
            sections.append("""
                == /tmp/last_install ==
                \(lastInstall)
                """)
        }

        sections.append("""
            == /tmp/recovery.log ==
            \(guestLogs.recoveryLog ?? "(unavailable — Recovery may be in Apply from ADB mode)")
            """)

        if let sessionRecord, !sessionRecord.isEmpty {
            sections.append("""
                == Host Session Record ==
                \(sessionRecord.trimmingCharacters(in: .newlines))
                """)
        }

        let joined = sections.joined(separator: "\n\n") + "\n"
        return masked(joined, containers: containers, identifiers: identifiers)
    }

    public static func masked(
        _ text: String, containers: [String] = [], identifiers: GuestIdentifiers = .none
    ) -> String {
        var result = text
        for (pattern, template) in [
            (#"(adb_key=)\S*"#, "$1<masked>"),
            (#"(adb_key\]: \[)[^\]]*"#, "$1<masked>"),
            (#"(serialno=)\S*"#, "$1<masked>"),
            (#"(serialno\]: \[)[^\]]*"#, "$1<masked>"),
            (#"(timezone=)\S*"#, "$1<time zone>"),
            (#"(timezone\]: \[)[^\]]*"#, "$1<time zone>"),
        ] {
            result = result.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        if let key = identifiers.adbKey, key.utf8.count >= 8 {
            result = result.replacingOccurrences(of: key, with: "<masked>")
        }
        if let serial = identifiers.serial, serial.utf8.count >= 4 {
            let escaped = NSRegularExpression.escapedPattern(for: serial)
            result = result.replacingOccurrences(
                of: "(?<![A-Za-z0-9])\(escaped)(?![A-Za-z0-9])", with: "<masked>", options: .regularExpression)
        }
        for zone in identifiers.timeZones where zone.contains("/") {
            let escaped = NSRegularExpression.escapedPattern(for: zone)
            result = result.replacingOccurrences(
                of: "(?<![A-Za-z0-9_/+-])\(escaped)(?![A-Za-z0-9_/+-])", with: "<time zone>",
                options: .regularExpression)
        }
        for address in identifiers.hardwareAddresses where address.count == 6 {
            let hex = address.map { String(format: "%02x", $0) }
            for separator in [":", "-", ""] {
                let literal = NSRegularExpression.escapedPattern(for: hex.joined(separator: separator))
                result = result.replacingOccurrences(
                    of: "(?<![0-9A-Fa-f])\(literal)(?![0-9A-Fa-f])", with: "<address>",
                    options: [.regularExpression, .caseInsensitive])
            }
        }
        for salt in identifiers.bluetoothSalts where salt.utf8.count >= 32 {
            result = result.replacingOccurrences(of: salt, with: "<masked>", options: .caseInsensitive)
        }
        result = result.replacingOccurrences(
            of: #"\b[0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5}\b"#, with: "<address>", options: .regularExpression)
        result = DiagnosticRedaction.redact(result, containers: containers)
        return result.replacingOccurrences(
            of: "(?<![0-9A-Za-z])[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}(?![0-9A-Za-z])",
            with: "<uuid>", options: .regularExpression)
    }
}
