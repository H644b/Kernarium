// SPDX-License-Identifier: GPL-2.0-or-later

#if FEEDBACK_MAIL

import AndariumCore
import Foundation

/// The log a sheet opened during a start attaches by itself: a small text file
/// with the step the start has reached, the time on the notice's clock, the
/// kind of start and what the virtual machine printed while starting, for this
/// boot only. It is in English, for whoever reads the mail, as the information
/// block is, and the person sees it as a row they can remove.
nonisolated enum SendFeedbackStartLog {
    /// The most of the printed output the file holds. The runtime's session
    /// record keeps 4 KiB of a boot's output (`session_kernel_output_bytes`); a
    /// longer text is cut from its start, to the last whole line.
    static let outputLimit = 4096

    static func kindName(_ kind: BootKind) -> String {
        switch kind {
        case .normal: "ordinary start"
        case .firstStart: "first start"
        case .upgrade: "first start after an update"
        case .recovery: "Recovery start"
        case .restart: "restart"
        }
    }

    /// The file's text. `output` is what the virtual machine printed in this
    /// boot, as the runtime's record last quoted it (nil where it has none yet);
    /// `containers` are the application's own folders, which the output may
    /// name, and `identifiers` the values of this installation that are taken
    /// out wherever they stand.
    static func text(
        step: String, seconds: Int, kind: BootKind, restarts: Int, output: String?, containers: [String] = [],
        identifiers: GuestIdentifiers = .none
    ) -> String {
        var lines = [
            "Start log",
            "Step: \(step)",
            "Time: \(Formats.elapsed(seconds))",
            "Start: \(kindName(kind))",
        ]
        if restarts > 0 { lines.append("Restarts in this start: \(restarts)") }
        lines.append("")
        lines.append("Printed while starting, this boot only (the last \(outputLimit) bytes at most):")
        let printed = (output.map { masked(limited($0), containers: containers, identifiers: identifiers) } ?? "")
            .trimmingCharacters(in: .newlines)
        lines.append(printed.isEmpty ? "(nothing yet)" : printed)
        return lines.joined(separator: "\n") + "\n"
    }

    /// `output` cut from its start to at most `outputLimit` bytes, at a line.
    /// The cut falls between two characters: a character it would split is
    /// left out whole, not replaced by U+FFFD, which is longer than the bytes
    /// it stands for.
    static func limited(_ output: String) -> String {
        guard output.utf8.count > outputLimit else { return output }
        var bytes = Array(output.utf8.suffix(outputLimit))
        while let first = bytes.first, first & 0xC0 == 0x80 { bytes.removeFirst() }
        var tail = String(decoding: bytes, as: UTF8.self)
        if let newline = tail.firstIndex(of: "\n") { tail = String(tail[tail.index(after: newline)...]) }
        return tail
    }

    static func masked(_ text: String, containers: [String] = [], identifiers: GuestIdentifiers = .none) -> String {
        GuestLogMasking.masked(text, containers: containers, identifiers: identifiers)
    }
}

#endif
