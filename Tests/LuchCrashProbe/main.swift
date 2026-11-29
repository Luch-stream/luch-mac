// Crashes on purpose, for CrashCatcherTests: `LuchCrashProbe <record file> segv|trap|abort|exception|overflow`.
// The catcher exits with 70 after writing, so macOS writes no crash report of its own for it; with
// LUCH_PROBE_SYSTEM=1 the crash goes on to the system's handler, as in the app.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import LuchCrash

let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write(Data("usage: LuchCrashProbe <record> segv|trap|abort|exception|overflow\n".utf8))
    exit(2)
}
let header = CrashRecord.header(version: "9.8", build: "76", pid: getpid(), launched: Date())
guard CrashCatcher.install(file: URL(fileURLWithPath: args[1]), header: header, exitCode: ProcessInfo.processInfo.environment["LUCH_PROBE_SYSTEM"] == "1" ? 0 : 70) else { exit(3) }

@inline(never)
func crashHere(_ mode: String) {
    switch mode {
    case "segv":
        let p = UnsafeMutablePointer<Int>(bitPattern: 8)!
        p.pointee = 1
    case "trap":
        let empty: [Int] = Array(CommandLine.arguments.prefix(0)).map { _ in 0 }
        print(empty[1])
    case "abort":
        abort()
    case "exception":
        NSException(name: .rangeException, reason: "index 3 beyond bounds in /Users/someone/probe", userInfo: nil).raise()
    case "overflow":
        var n = Int.max - Int(CommandLine.arguments.count > 99 ? 1 : 0)
        n += Int(CommandLine.arguments.count)
        print(n)
    default:
        exit(4)
    }
}

crashHere(args[2])
exit(0)
