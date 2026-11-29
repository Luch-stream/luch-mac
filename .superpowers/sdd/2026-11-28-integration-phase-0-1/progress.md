# SDD ledger — plan: docs/superpowers/plans/2026-11-28-integration-phase-0-1.md
Spec: docs/superpowers/specs/2026-11-28-luch-mac-integration-design.md

Pre-flight: shared-interface scan across Tasks 1-8 found no cross-task interface dependencies.
Task 5 produces Proto.webPort/Proto.caPort, consumed by the phase-3 receiver (later plan), not by anything here.
Ruling: in-place branch integration/protocol-v1 instead of a git worktree — the checkout is clean, the plan names the branch as the isolation; cost if wrong: the ios working tree is disturbed, recoverable from tag pre-integration-2026-11-28.
Task 1: complete (commits 21b8c8d..21b8c8d, tests: git rev-parse --abbrev-ref HEAD → integration/protocol-v1)
Task 1: Ruling: plan expected HEAD 21b8c8d (the spec commit), actual aebf62d (the plan commit landed after it) — same branch state, no cost.
Task 1: complete (commits 21b8c8d..9c2c813, tests: git rev-parse --abbrev-ref HEAD → integration/protocol-v1; git tag -l → pre-integration-2026-11-28)
Task 2: Ruling: user asked for an archive before replacement — Sources/Tests/Tools/Package.swift archived to .tmp/standalone-sources-pre-integration.tar.gz (116K); cost if wrong: none.
Task 2: complete (commits 9c2c813..c19c5de, tests: ls Sources | wc -l → 17; git show pre-integration-2026-11-28:Sources/LuchReceive/Receiver.swift → present)
Task 3: complete (commit f2a476a, tests: wc -l docs/PROTOCOL.md → 932)
Task 4: Ruling: upstream tests need sibling luchd/ and gnome-extension/ — created symlinks luch-mac/luchd → luch-linux/luchd and luch-mac/gnome-extension → luch-linux/gnome-extension (outside the repo, not committed); cost if wrong: a machine without that checkout sees 5 extra test failures.
Task 4: complete (commit 577a7a5, tests: swift test --disable-sandbox → 305 tests, 2 skipped, 1 known flake PairingFlowTests.testReportsAreKeptAndTaken)
Task 5: complete (commit ef52755, tests: swift test --filter WebPortsTests → 2/2 GREEN after RED "type Proto has no member webPort"; swift build --build-tests → Build complete)
Task 6: complete (commit c74cf20, tests: bylaws lint --skip-tests → Checked 2 rules: 0 violations, 3 warnings for C/ObjC targets without Swift files (COpus, CVirtualDisplay, LuchNowPlaying))
Task 7: complete (commit 95b6143, tests: ./Tools/make-app.sh → built .build/Luch.app; codesign -dv → Identifier=dev.luch.mac (ad-hoc))
Task 7: Ruling: make-app.sh needs ../assets/AppIcon.icns — linked luch-mac/assets → luch-linux/assets instead of editing the upstream script; vendoring assets is deferred to phase 5; cost if wrong: bundle build needs the sibling repo until phase 5.
Task 8: deferred (owner decision 2026-11-28: keep luch-mac/Luch until phase 3 returns the receiver into the new tree). Archive already made: .tmp/luch-copy-2026-11-28.tar.gz (20M, build artifacts excluded).
Ruling: final review package scoped to c19c5de..HEAD (our changes after the vendor import) plus the import commit metadata — a 30k-line upstream import is reviewed upstream, and a reviewer cannot meaningfully re-read it here; cost if wrong: a defect introduced by the import itself is attributed to upstream, not caught here.
Final: fixed (review) caPort 47802 collides with PROTOCOL.md 1a TLS control port — WebPortsTests RED ("47802 is not equal to 47803") → GREEN; commit 00c815d.
Final: fixed (review) layer-boundaries was inert in --skip-tests because layer names must equal module names — proved by injection: 0 violations with layers "Cast"/"TV" and a declared LuchCast→LuchTV dependency, 1 violation after renaming layers to module names, 0 after revert; commit 687c80b.
Final: Ruling: test WebPortsTests is a change-detector and cannot catch a semantic port conflict — that is what the review itself is for; cost if wrong: a future port conflict ships silently.
Final: Ruling: no-ui-in-engine stays deleted — spec §9 says AppKit in LuchEngine is official now; cost if wrong: screen/window calls can creep back into the engine, caught by review rather than lint.
Final: minor (deferred): Tests are outside the layer rules by design — a test target may import any module.
Final: minor (deferred): COpus, CVirtualDisplay and LuchNowPlaying match no layer — all three are C/Objective-C with no Swift imports; documented in Bylaws.swift.
Final review: self-review performed on the reviewer's findings (subagent agent-1 failed; agent-2 answered the narrow questions; the Important findings were verified and fixed by me).
Merged: integration/protocol-v1 fast-forwarded into ios at 1ad024c; feature branch deleted; tag pre-integration-2026-11-28 kept.
Merged-tree verification: swift test --disable-sandbox → 307 tests, 2 skipped, 1 failure = the accepted flake PairingFlowTests.testReportsAreKeptAndTaken (owner decision 2026-11-28).
