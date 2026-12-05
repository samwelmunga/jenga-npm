# Changelog

All notable changes to this project are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Features

### Bug Fixes
- fix(tests): skip board validation test when project/board is absent (d68e780)
- fix(jenga): resolve skill catalog paths against canonical j-<name> directories (d600372)

### Other
- chore(publish): bump to v3.6.0 for staging (8a04ea4)
- chore(mirror): sync from private at bfb44ddc 2026-09-20T06:12:06Z (49fb25b)
- chore(mirror): sync from private at ab88b49a 2026-09-19T16:29:59Z (cbd3704)
- chore(mirror): sync from private at 75169d4b 2026-09-18T10:10:34Z (695ffee)
- chore(mirror): sync from private at 81b7f8b6 2026-09-18T00:09:12Z (4c7faa5)
- chore(mirror): sync from private at 1e808e7e 2026-09-16T15:30:19Z (c306b3e)
- chore(publish): bump to v3.5.0 for staging (c2f3837)
- chore(mirror): sync from private at ce3853e7 2026-09-15T19:39:32Z (46f8f58)
- chore(mirror): sync from private at ced290a0 2026-09-15T19:02:17Z (8d5f9c0)
- chore(mirror): sync from private at 20d79791 2026-09-15T15:41:38Z (0b79076)
- chore(mirror): sync from private at 1bce981 2026-09-15T10:19:23Z (60b8596)
- chore(mirror): sync from private at 6bda753 2026-09-14T18:42:41Z (ec4391c)
- chore(release): bump version to 3.4.0 (650192c)
- chore(mirror): sync from private at 98f1ece 2026-09-14T12:59:03Z (793bf12)
- chore(mirror): sync from private at 2d628e2 2026-09-13T18:04:06Z (8d67cb7)
- chore(mirror): sync from private at 885a6e1 2026-09-13T16:41:16Z (6ab2827)
- chore(mirror): sync from private at 885a6e1 2026-09-13T16:40:16Z (472e388)
- chore(mirror): sync from private at bcbd66d 2026-09-13T04:10:08Z (6aeb966)
- chore(mirror): sync from private at 64042d9 2026-09-13T01:55:37Z (8fd05f5)
- chore(mirror): sync from private at 324ae53 2026-09-12T15:32:21Z (c0fdc7d)
- chore(publish): update npm CI workflow for target npm-jenga (67ac115)
- chore(publish): bump to v3.3.0 for staging (39a719c)
- chore(mirror): sync from private at 9756884 2026-09-12T09:41:07Z (056ccd7)
- chore(mirror): sync from private at 2364c7d 2026-09-12T00:46:44Z (fa03536)
- chore(publish): bump to v3.2.0 for staging (5a15695)
- chore: sync local ledger state (78995f4)
- chore(mirror): sync from private at a211d75 2026-09-10T17:03:16Z (f405e55)
- chore(mirror): sync from private at 4fd82f4 2026-09-10T11:10:28Z (b8a9972)
- chore: sync session permission level and staged v3.1.2 ledger entry (711fd08)
- chore(mirror): sync from private at 58ca1c3 2026-09-09T12:55:06Z (88cd1e9)
- chore(publish): bump to v3.1.2 for staging (f79fa1d)
- chore(publish): record v3.1.1 release notes and ledger entry (6a4efad)
- chore(mirror): sync from private at fac03bb 2026-09-08T23:59:43Z (da2c517)

## [v5.4.0] — 2026-12-05

### Features
- None

### Bug Fixes
- fix(E107): exempt resolve-compute-command.sh from the consumer-install path rule (fd069335f)
- fix(E107,E44): sync tester.md mirrors, allow cleanup-session workflow and count jobs descriptor in tests (2ea3eba77)

### Other
- chore(mirror-public): auto-reconcile version 5.3.0 and 3 ledger entries from public 74b2761 (df1b33742)
- chore(self-sync): mirror jobs command and scripts into .claude/.agents (E107) (2a00178a6)
- chore(self-sync): mirror generalised stalled wait-loop detection (E44_S15) (f9a30263d)
- task(E44_S15_T03): give the five scratchpad-less unit rows a scratchpad path so the classifier lists them (f32889acb)
- task(E44_S15_T03): iterate the grammar probes from an array so the classifier never inherits the loop's stdin (7fe5569a3)
- task(E44_S15_T03): document the stalled wait-loop grammar, platform notes, known limits and a manual reproduction recipe (ac37ff0d4)
- task(E44_S15_T03): tests for the generalised stalled wait-loop detection (d524e1b32)
- task(E44_S15_T02): portable scratchpad root, explicit bsd/procps pgrep models, while loops reapable only when proven stalled (df629cdf9)
- task(E44_S15_T01): generalise the until/while condition grammar in scratchpad-loops.sh (9a3589d66)
- chore(E44_S14_T03): trivial fix — make the liveness retry in j-reap.bats case 2 errexit-safe (8e7da0d47)
- chore(E44_S14_T03): trivial fix — wait for the orphan fixture loop's first evaluation before ending its matcher (3f4e08ac7)
- task(E44_S14_T03): document the live-session reversal for proven-stalled wait loops (9c5dc8b6e)
- task(E44_S14_T03): real-process and parser tests for stalled wait-loop reaping (22daaf0c0)
- task(E44_S14_T02): marked notice and scratchpad_loop_stalled_reaped event for stalled wait loops in reap.sh (24a3119b0)
- task(E44_S14_T01): classify self-matching wait loops in scratchpad-loops.sh (fd4d089d3)
- chore(E107): add jenga jobs story E107_S06 and re-close epic E107 (c4aa386ff)
- test(E107_S06): config-command jobs case compares entries before and after a set (096d60f48)
- task(E107_S06_T04): case 3c asserts no mutating stub call (the wizard's status step makes a read-only launchctl print) (3959ab58c)
- task(E107_S06_T07): count scripts/workflow shell scripts recursively in the tarball check (9f5dc59de)
- task(E107_S06_T04): add tests/jobs-command.bats for the jenga jobs wizard with an anti-vacuity probe (103931f6e)
- task(E107_S06_T07): add jenga jobs consumer-install and package-contents suite, record unverified limits (e428729f7)
- task(E107_S06_T06): document jenga jobs (Guided setup section, CLAUDE.md, README.md) (58ba904dd)
- task(E107_S06_T05): add tests/doctor-jobs-hint.bats for the jenga doctor jobs hint (965a2276d)
- task(E107_S06_T02): add the jenga jobs wizard (entry offer, installer hand-off, no-terminal path) (0e3c93edc)
- task(E107_S06_T03): add read-only jobs hint to jenga doctor (7f907906a)
- task(E107_S06_T01): add jenga jobs read-only core, status, --dry-run and dispatch (2ebbbb950)
- chore(E107): close recurring-jobs epic and E44_S13 on the board (60d05acbb)
- task(E107_S04_T03): document the cleanup-session job and update the jobs default test (61ab762ed)
- task(E107_S04_T03): add the cleanup-session end-to-end tick test (b725eca33)
- task(E107_S04_T03): add the cleanup-session entry to project/configs/jobs.json (47532ab83)
- task(E107_S04_T03): resolve consumer-prefixed compute commands in the source checkout (a5353667e)
- task(E107_S03_T04): author project/documentation/recurring-jobs.md (7c51a802f)
- task(E107_S03_T03): add tests/jobs-install.bats with stub launchctl/crontab and an anti-vacuity probe (2403b4c93)
- task(E107_S03_T02): add the cron backend and platform selection to jobs-install.sh (9cf207f8f)
- task(E107_S04_T02): add the cleanup-session playbook (a102ed736)
- task(E107_S02_T03): add tests/jobs-tick.bats with a lock-disabled overlap probe (c3c33adf9)
- task(E107_S04_T01): add the builtin cleanup-session workflow and its step wrapper (dd6d7fefa)
- task(E107_S03_T01): add jobs-install.sh with the launchd backend (dry-run, typed-yes install, uninstall, status) (087aac08a)
- task(E107_S02_T02): fix watcher race that could mark a finished entry as timed out; add execution summary (a640ffb15)
- task(E107_S02_T02): run due entries in jobs-tick.sh with timeout, process-group kill and isolation (f86005efc)
- chore(self-sync): mirror E44_S13, E107_S01 and E107_S05 deliverables (2f24f8b24)
- task(E107_S02_T01): add scripts/jobs-tick.sh core (counters, non-blocking lock, dry-run, tick event) (6fa50598c)
- task(E107_S01_T04): add tests/jobs-registry.bats for the jobs validator and entry tool (0c024d458)
- task(E107_S05_T03): keep the live fixture process alive for the whole run (4deb5ad9a)
- task(E107_S01_T03): add jobs-entry.sh, the validated jobs registry entry tool (f2e51f454)
- task(E44_S13_T03): make kill_fixtures tolerate an already-gone pid under errexit (2d6795a16)
- task(E107_S01_T02): add validate-jobs.sh, the jobs registry validator (5626dd8e2)
- task(E44_S13_T03): document j.reap scratchpad mode and add tests/j-reap-scratchpad.bats with an anti-vacuity probe (d44876232)
- task(E107_S05_T03): add tidy-auto-safe.bats with retained-entry cases and anti-vacuity probe (7cf46f66a)
- task(E107_S01_T01): fix stale test expectations after registering jobs (d3899750a)
- task(E44_S13_T02): add --scratchpad mode to reap.sh and extend the process_reap event (d006373d9)
- task(E107_S05_T02): add auto-safe.sh, the unattended j.tidy --auto-safe entry point (d3320d19e)
- task(E107_S01_T01): add execution summary and fix e2e test titles (52a048f33)
- task(E107_S01_T01): add jobs registry default, project instance, tick_minutes descriptor and README section (25b4baeb6)
- task(E44_S13_T01): add execution summary and executable bit (1b3efef84)
- task(E44_S13_T01): add scratchpad-loops.sh, the read-only scratchpad wait-loop classifier (338b13b43)
- task(E107_S05_T01): add execution summary; avoid unresolved script path in SKILL.md (d9f4f4233)
- task(E107_S05_T01): record the reversal of the E56_S06 unwatched-deletion non-goal (c81f51512)
- chore(board): roll up E44 to Passed with remarks after E44_S12, consume its story_rollup trigger (2dbde0e42)
- task(E44_S12_T05): make the probe's expected-failure capture errexit-safe (1badb1bd4)
- task(E44_S12_T05): add tests/j-reap.bats with safety cases and anti-vacuity probe (41efbee1f)
- task(E44_S12_T04): wire j.reap into Tester post-status step, j.close-task and j.check-in F2 (cea44dfe4)
- task(E44_S12_T03): add j.reap SKILL.md and register it in CLAUDE.md (3ae3cd9dd)
- task(E44_S12_T02): add j-reap reap.sh termination ladder, report-only default and process_reap event (639be1237)
- task(E44_S12_T01): add j-reap classify.sh process-residue classifier (9d61aa0e1)

### Completed tasks
- E44_S12_T02 — Implement reap.sh, graceful termination with a report-only default and one event per reap
- E44_S14_T03 — Test self-matching-wait reaping with real processes and document the reversal
- E99_S01_T10 — "Update the j-smoke-test SKILL.md and the execution-phase documentation to the implemented behaviour"
- E107_S01_T04 — Add tests/jobs-registry.bats for the validator and the entry tool
- E107_S03_T03 — Add tests/jobs-install.bats with stubbed launchctl and crontab and an anti-vacuity probe
- E107_S03_T04 — Author project/documentation/recurring-jobs.md
- E107_S06_T02 — "Implement the jenga jobs wizard: cleanup-session entry offer and trigger install handoff"
- E107_S06_T03 — Add a read-only advisory hint to jenga doctor when jobs exist but no trigger is installed
- E107_S06_T04 — Add tests/jobs-command.bats for the wizard with an anti-vacuity probe
- E107_S06_T05 — Add tests/doctor-jobs-hint.bats for the jenga doctor advisory hint
- E107_S06_T06 — Document jenga jobs in recurring-jobs.md, CLAUDE.md and README.md


## [v3.1.1] — 2026-09-08

### Features

### Bug Fixes

### Other
- chore: sync local settings and publish log state (5c95cb6)
- chore(mirror): sync from private at 243de17 2026-09-08T21:53:54Z (8269652)
- chore(mirror): sync from private at 646b09e 2026-09-08T14:08:34Z (171c630)
- chore(publish): bump version to 3.1.0 for minor stage (9ccdf19)
- chore(mirror): sync from private at 76c4b85 2026-09-08T02:00:43Z (8c6f988)
- chore(mirror): sync from private at e8c25f3 2026-09-07T23:46:12Z (3f1fe80)
- chore(mirror): sync from private at bb0cbb6 2026-09-07T10:13:29Z (c39859d)
- chore(mirror): sync from private at 249dedc 2026-09-06T15:53:37Z (e35f69f)
- chore(mirror): sync from private at 79c9e89 2026-09-06T13:17:29Z (9591aa3)
- chore(mirror): sync from private at c7a3fe1 2026-09-06T05:03:28Z (e46f377)
- chore(mirror): sync from private at 573d913 2026-09-06T05:00:31Z (8dfd22c)

## [v1.3.0] — 2026-09-01

### Features

### Bug Fixes

### Other
- chore(publish): bump to v1.3.0 for staging (c837664)
- chore(publish): regenerate npm CI workflow with stage-mode dispatch (4f58ef7)
- chore(mirror): sync from private at 05fb8dd 2026-09-01T13:17:29Z (089921f)
- chore(mirror): sync from private at 01094b6 2026-09-01T12:50:22Z (25f439b)
- chore(mirror): sync from private at 001a298 2026-09-01T07:49:47Z (b9ce543)
- chore(mirror): sync from private at beace6b 2026-09-01T05:01:55Z (1645cc1)
- chore(mirror): sync from private at cacbd13 2026-08-31T15:13:46Z (4525ac6)
- chore(publish): record v1.2.4 release notes and ledger entry (21a92f0)

## [v1.2.4] — 2026-08-30

### Features

### Bug Fixes

### Other
- chore(publish): record v1.2.3 release notes and ledger entry (52b1fbf)
- chore(mirror): sync from private at aa303ac 2026-08-30T23:48:56Z (e4b5dd9)

## [v1.2.3] — 2026-08-30

### Features

### Bug Fixes

### Other
- chore(mirror): sync from private at dcc4037 2026-08-30T20:49:18Z (2ac6f6a)

## [v1.2.2] — 2026-08-29

### Features

### Bug Fixes

### Other
- chore(mirror): sync from private at 6fe62cf 2026-08-29T18:51:11Z (07c9bf8)

## [v1.2.1] — 2026-08-29

### Features

### Bug Fixes

### Other
- chore(mirror): sync from private at b910bf4 2026-08-29T09:28:59Z (1333144)

## [v1.2.0] — 2026-08-28

### Features

### Bug Fixes

### Other

## [v1.1.1] — 2026-08-28

### Features

### Bug Fixes
- fix(publish): add repository field to satisfy npm provenance verification (aeb657b)
- fix(publish): correct package name to @jenga-ai/agent (cd17282)
- fix(publish): extend npm-ci pipeline with version bump and push phase (4ba2079)
- fix(publish): add repository.url required for npm provenance (1dce8ae)
- fix(E26): consumer install layout + node_modules sourcing (ad28133)

### Other
- chore(mirror): sync from private at b05d41c 2026-08-28T21:37:55Z (6c50f85)
- chore(mirror): sync from private at 27f41dc 2026-08-28T11:48:07Z (6792eb7)
- chore(mirror): sync from private at 27f41dc 2026-08-28T10:30:42Z (7c788a1)
- chore(publish): record v1.1.0 ledger entry and ignore publish-tmp (ce48552)
- chore(publish): bump to v1.1.0 and update npm CI workflow (277f96c)
- chore(publish): update settings, npmignore, and publish history (66722ab)
- chore(mirror): sync from private at 4fc6fe9 2026-08-16T08:58:04Z (339ec40)
- chore(publish): bump to v1.0.1 and update npm CI workflow (e04c4bf)
- chore(publish): update npm CI workflow for target npm-jenga (cb832f9)
- chore(mirror): sync from private at da7248e 2026-08-09T18:40:16Z (c8517f3)
- chore(mirror): sync from private at fc4d320 2026-08-09T08:05:03Z (15ced58)
- chore(mirror): sync from private at 681fc84 2026-08-07T16:04:36Z (3bf48f7)
- chore(mirror): sync from private at 681fc84 2026-08-07T01:57:58Z (1261fd4)
- chore: direct test commit (public-ahead) (75484b4)
- chore(mirror): sync from private at 681fc84 2026-08-07T01:53:29Z (5d61d60)
- chore(mirror): sync from private at 8a5ee18 2026-08-07T01:33:14Z (ec7d241)
- initial commit (77f6132)
