// `luchctl ask [name]`: the devices whose screen can be asked for, or the request to one, followed until its screen is
// here or it said no; Ctrl-C withdraws it.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

func askCommand(_ name: String?) {
    guard let name else {
        let r = call(["cmd": "ask_devices"])
        fail(r)
        let devices = r["devices"] as? [[String: Any]] ?? []
        if devices.isEmpty { print(r["none"] as? String ?? "") }
        for d in devices {
            let hint = d["hint"] as? String ?? ""
            print("\(d["name"] as? String ?? "?")\t\(d["address"] as? String ?? "")" + (hint.isEmpty ? "" : "\t\(hint)"))
        }
        return
    }
    fail(call(["cmd": "ask", "name": name]))
    signal(SIGINT, SIG_IGN)
    let stop = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    stop.setEventHandler {
        _ = call(["cmd": "ask_cancel"])
        exit(130)
    }
    stop.resume()
    var said = ""
    while true {
        let r = call(["cmd": "ask_state"])
        fail(r)
        let text = r["text"] as? String ?? ""
        if text != said { print(text) }
        said = text
        if r["last"] as? Bool == true { exit(r["ok"] as? Bool == true ? 0 : 1) }
        Thread.sleep(forTimeInterval: 0.3)
    }
}
