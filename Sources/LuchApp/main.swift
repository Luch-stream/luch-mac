// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

// LuchApplication (AppDelegate+AutoReports.swift) hears of the exceptions AppKit catches.
let app = LuchApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
