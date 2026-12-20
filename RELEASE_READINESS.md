# SettingSync release verification

## 0.2.1 patch candidate · 2026-12-20

Corrected singular and plural counts in the review title, conflict prompt, sync results, profile listings and gesture details. The folder supplies the plugin ID, so the metadata now omits the deprecated name field. Both Chinese catalogs cover all 159 messages. Luacheck passed, all 33 installed regression tests passed and both loopback WebDAV adapters passed. Two assemblies matched SHA-256 `ac68b832568d3cfade03b2624e0078555a295a92e21f486dd3bcac7762ebf81a`.

The first-run overlap seen during 0.2.0 testing was caused by the automation invoking a menu callback while CoverBrowser's modal cache notice was active. Wait for the modal to close before navigating. Leave the host notification and normal user input handling intact.

All six 0.2.1 launches passed with the sibling KOReader frontend at `26bcacf80` and Linux x86_64 native libraries from nightly `abc1062` in a temporary QEMU guest. The SDL emulator used the dummy video driver and captured its framebuffer. No SettingSync metadata warning appeared. All ten screenshots were inspected.

- File Manager ran `./luajit reader.lua /books` at 540 × 720 with separate `KO_HOME` directories sharing a disposable WebDAV profile. The automation waited for the startup dialog on both first launches. Advanced was unobstructed. A uploaded Modern, B reviewed and pulled it, reopened and pushed Letters, then A resolved the conflict with Keep cloud. A reopened with Letters and repeated sync without another upload. The screenshots show “Language (1 change)” and “1 setting differs”.
- Reader ran `./luajit reader.lua /books/Test.txt` at 1072 × 1448 in Simplified Chinese. A refused connection reported one failed group and left the timestamp unset. The tests invoked native widget callbacks with a preconfigured account. Physical input, e-ink refresh and account entry remain unverified.

## 0.2.0 verification history

The original assessment below preceded the [0.2.0 release](https://github.com/Cusanity/settingsync.koplugin/releases/tag/v0.2.0). Publication was approved with physical device testing outstanding.

## Release notes and compatibility

This release protects unselected settings during conflict review and cross-profile restore, checks writes before reporting success, and distinguishes missing backups from failed transfers. It supports local-network WebDAV, reports incomplete device listings and improves the bilingual setup and recovery guides. See [English](README.md) and [简体中文](README_zh.md) for installation, updates, logs and rollback.

Keep the current Lua plugin, native widgets, WebDAV picker and per-category backups. They let users keep existing accounts, scope, credentials and cloud files across upgrades. No data conversion, deletion inference, new runtime dependency or change to default credential groups. A different profile selects a separate backup. Reviewed writes recheck the comparison, and uploads use the server validator when available. Force upload still replaces a group intentionally. Concurrent first creation or writes without a validator can race. Finish on one reader before starting the next.

## Evidence and decisions

Started at clean master `af35c1a`, version 0.1.0. The original source passed lint and translation coverage but had no behavior suite, package script or CI workflow. The final isolated suite on that revision passed 11 of 31 cases. Some checks exercise newly introduced behavior. The installed candidate passed 31 of 31. No automated CI run is claimed.

| ID and priority | Workflow, reproduction and impact | Owner, decision and acceptance evidence |
| --- | --- | --- |
| S1 P0 | A timeout, 503 or malformed backup could turn a comparison into a replacement upload. | Sync lead, medium. Share category reads between review and smart sync. Only confirmed 404 permits creation. Failed reads produce zero PUTs and no success timestamp. |
| S2 P0 | Mix local-only and cloud-only keys with conflicts, then choose per key. The second upload lost the first. Restore also seeded profile A from B. | Sync lead, medium. Keep committed snapshots and fetch the actual destination. Mixed, stale, retry and cross-profile tests preserve every other value, including false. |
| S3 P1 | A failed write leaked into later groups or left a stale profile active. Reader style tweaks reverted on close. | Sync lead, medium. Host flush, verified staging and rename, in-place live table updates, saved configuration before activation. Failure fixtures and independent ReaderStyleTweak save/reopen passed. Non-reader host owners still need physical testing. |
| S4 P1 | Skip, cancel or a failed PUT advanced status or counted incomplete work. | Sync lead, small. Report committed keys, leave last successful time intact, refresh the open menu after success. Tested partial failures, retry, skip, close and cancel. |
| S5 P1 | Two local plugin files flattened to the same name and uploaded over each other. | Settings owner, small. Refuse ambiguous groups and label them. Zero uploads in regular and force paths. Cross-device-only collisions remain possible. A new naming scheme needs a migration. |
| W1 P1 | A LAN without public Internet could suppress the callback. A folder containing spaces produced a phantom device. | Transport owner, medium. Follow the host connected-network gate and use decoded Depth-1 listings. LAN fixture and real HTTP listing passed. Keep the eight-request cap per profile with explicit incomplete results. |
| U1 P1 | A mixed-key plugin dump failed sorting. Nested false values disappeared and the cloud-only row skipped a direction. | Settings and UX owners, small. Sort heterogeneous keys, retain JSON bytes and false leaves, cycle both directions and clear. Unit and widget fixtures passed. |
| U2 P2 | Old instructions led to obsolete controls. Long rows could run under the scrollbar. | Product and UX, small. Rewrote both guides, reserved scrollbar space, wrapped the summary and added hardware Back. Simulated setup passed. Visual acceptance is open. |

Two fresh reviewers exercised extracted candidates. Their extra probes reproduced S2, S3, S5 and W1. Retests confirmed the fixes, including an active reader owner saving its original table, a stale review, a failed host flush and a failed profile change. Product trials used both picker callbacks and synthetic readers in English and both Chinese locales. The lead session had no reasoning control. Specialist sessions requested Ultra.

## Reproduction

Run from the plugin root with Git, the sibling `../koreader` checkout (tested at `26bcacf80`, including tag `v2026.07.2`), and the original plugin revision available. Test dependencies used Windows, Python 3.14.11, Lupa 2.9 with LuaJIT 2.1, standalone LuaJIT 2.1.1795877850, LuaSocket v3.1.0, WsgiDAV 4.4.1 and Luacheck 1.2.0. Put the executables on PATH and make the Python packages and LuaSocket modules importable. No reader data or live account is required.

| Command | Verified result |
| --- | --- |
| `luacheck -q .` | 11 files, zero warnings or errors |
| `python check_i18n.py` | 149 messages in each catalog |
| `python tests/run.py` | 31 tests using host dump and LuaSettings, disposable files, simulated UI, clock-independent callbacks and in-memory transport |
| `python tests/install.py` | Two identical ZIPs, extracted suite, actual translation loader and format checks, 0.1.0 → 0.2.0 → 0.1.0 → 0.2.0 with persisted settings in one Lua runtime |
| `python tests/webdav.py` | Loopback WsgiDAV, 36 requests per adapter including 25 PROPFIND, 4 MKCOL, 3 GET and 4 PUT. Includes a truncated body, 503, retry, 404, 405, stale ETag 412, successful conditional replacement and incomplete listings. |
| `python tests/package_plugin.py ../settingsync.koplugin-0.2.0.zip` | Use a fresh destination. 13 files including the AGPL v3 license under one plugin directory. SHA-256 `c9da82064f01f7d110a884c728d1e6b5ac5775a531c37021cb818d35a33cac13`. |

Independent partial-copy recovery extracted six members, verified the missing viewer, then re-extracted and verified all 13 files before launch. On Windows, a connection refused before headers can leave a legacy host adapter file open until garbage collection. The bundled adapter closes it promptly. The filesystem bridge uses POSIX replacement semantics. No claims about Windows as a supported reader.

For five paired profile and single-file listings per adapter, the proposed loopback budget was two requests and under 150 ms per pair. Baseline median/worst in ms were 86.89/129.92 bundled and 56.30/64.17 legacy. The final run measured 15.23/19.13 and 17.28/20.70 respectively. Host load and networking vary. These are local observations, not device latency estimates. Repeated MKCOL calls are cached per run. Human-delayed writes incur a fresh GET to avoid overwriting changes.

## Research and open release gates

Sources checked on 2026-12-20 include the [KOReader guide](https://koreader.rocks/user_guide/) for Cloud storage and Progress sync conventions, [UIManager](https://koreader.rocks/doc/modules/ui.uimanager.html) and sibling source for flush and repaint behavior, [v2026.07.2](https://github.com/koreader/koreader/releases/tag/v2026.07.2) for the older API, [WebDAV](https://www.rfc-editor.org/rfc/rfc4918.html) for listings and [LuaJIT status](https://luajit.org/status.html) for runtime selection. Context7 returned monthly quota errors. No Context7 answers were verified. Confirm current stable platform assets before release. No minimum host version is established here.

**Next step for the release engineer** — launch the verified ZIP on two disposable KOReader installations. This Windows session lacked a runnable KOReader host, WSL, Android emulator and physical Kindle/Kobo. Use each guide independently, run the shared-profile Language example from both Tools menus, compare unchanged retry, interrupt Wi-Fi, repeat conflicts, verify separate-profile restore and exercise upgrade, interruption and rollback on device. Verify gestures and defaults with live owners after accepting and deferring restart, then reopen twice.

UX reviewers must open matched before/after captures of setup, validation, empty scope, listings, progress, conflicts, long diffs, errors, retry, summary and restart. Check portrait/landscape, scaling, both themes, all three locales, touch, focus, keys and available assistive technology. Require no clipped essential controls, no lost row position, accurate direction and counts, and one tap to start repeat sync. Measure tap feedback, redraw, blocking time, discovery, peak memory and total sync against the original on equivalent hardware. Establish device budgets from those measurements before sign-off. Screenshots, e-ink refresh, human comprehension and real device timings are unverified.

Provisional scores out of ten are setup 8 (guide fixtures), correctness 8 (31 tests and residual races), recovery 8 (failure and restart fixtures), accessibility and localization 6 (catalogs verified, physical interaction open), responsiveness 6 (HTTP measured, synchronous UI work remains), compatibility 7 (two adapters, no native launches) and installation 8 (reproducible archive, device upgrade pending). No reproduced P0/P1 remains open in exercised cases. Keep public release blocked until independent native verification resolves the open gates and any new major findings.
