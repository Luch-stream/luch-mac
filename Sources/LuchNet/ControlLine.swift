// Framing of the control channel: one JSON object per line, at most MAX_LINE bytes (PROTOCOL.md 3).
// The rules are luch-proto's `parse_line`: a line must end in `\n`, must fit in MAX_LINE, and carries
// exactly one message.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchProto

public enum ControlLineError: Error, Sendable, Equatable {
    /// Longer than `Proto.maxLine`, no trailing newline, or more than one line in the bytes.
    case tooLongOrTruncated
    case json(String)
}

public enum ControlLine {
    /// One message from the bytes of one line, its `\n` included.
    public static func parse(_ line: Data) -> Result<Message, ControlLineError> {
        guard !line.isEmpty, line.last == 0x0a, line.count <= Proto.maxLine else {
            return .failure(.tooLongOrTruncated)
        }
        let body = Data(line.dropLast())
        guard body.firstIndex(of: 0x0a) == nil else {
            return .failure(.tooLongOrTruncated)
        }
        do {
            return .success(try JSONDecoder().decode(Message.self, from: body))
        } catch {
            return .failure(.json(String(describing: error)))
        }
    }

    /// The bytes of one message: compact JSON and `\n`; nil when it would not fit.
    public static func encode(_ message: Message) -> Data? {
        guard var data = try? JSONEncoder().encode(message), data.count + 1 <= Proto.maxLine else {
            return nil
        }
        data.append(0x0a)
        return data
    }
}
