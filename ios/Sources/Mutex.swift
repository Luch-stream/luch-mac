// A tiny lock for code that runs inside async tasks, where NSLock's methods are unavailable.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import os

final class Mutex: @unchecked Sendable {
    private var state = os_unfair_lock_s()

    func lock() { os_unfair_lock_lock(&state) }
    func unlock() { os_unfair_lock_unlock(&state) }
}
