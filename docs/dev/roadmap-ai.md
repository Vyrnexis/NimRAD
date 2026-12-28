# AI integration roadmap

Development takes place on `feat/ai-integration`. The [design](design-ai.md) records the decisions and
defaults. A1–A11 are internal development milestones. Users of `main` receive
the complete, opt-in integration in one merge.

## Branch and merge policy

Keep all NimRAD AI implementation work on a dedicated integration branch.
Target that branch for any phase-specific pull requests. Bring changes from
`main` into the integration branch regularly. Do not merge individual phases
into `main`, even behind a disabled feature flag.

Open the final pull request to `main` only when all eleven phases are complete.
Before merging, verify the following on the combined branch.

- [ ] Every phase passes its exit check. The full workflow works from opt-in
  through provider setup, form and code review, application, undo and disable.
- [ ] Required nimvcl changes are released and pinned. User documentation and
  the changelog describe the complete feature.
- [ ] The branch is current with `main`, the full suite and Linux CI pass,
  and the final review covers both the standard and AI-free builds.
- [ ] Fresh installs and upgrades leave AI off until the user enables it.

Merge once, preserving the individual commits.

## Checks for every development phase

- [ ] **Off by default.** Test a fresh install, upgrade, missing or corrupt
  preferences, a saved AI panel layout and a project trying to enable AI.
  Assert zero AI provider probes, process starts, network calls, tool access,
  credential reads and AI data writes. Only the enable preference is visible.
- [ ] Build with AI excluded and open the same projects and layouts. Check that
  disabling during a request stops child work, rejects late writes, removes
  commands and leaves accepted edits intact. Restart and confirm AI stays off.
- [ ] Use a scripted backend, recorded sanitised responses and headless UI
  tests. No paid account, provider key or live network required in CI.
  Run trust-sensitive cases separately **without** `-d:nimradTrustAll`, which
  the normal [test runner](../../scripts/test.sh) sets.
- [ ] Compare startup, idle CPU, memory, executable size, frame times during
  streaming and cancellation latency with the recorded baseline. Require zero
  active AI workers at idle. Investigate regressions before expanding scope.
- [ ] Keep documentation and tests alongside the work on the integration branch.
  Run targeted checks during development and the full suite at phase completion.

## A1. Opt-in boundary and offline backend

- [x] Record baseline measurements on a fixed project, build mode and host.
  Add the build exclusion, user preference and lifecycle tests before any
  real transport.
- [x] Agree on investigation thresholds for all subsequent milestones.
- [x] Implement the smallest request, capability, event and cancellation
  contract. Script success, partial replies, errors, timeouts and late events.

**Exit check.** An offline harness completes and cancels requests, rejects
events from a previous session and returns to idle. Both build variants pass.

### A1 measurements

Linux x86-64, Core i7-11700F, Nim 2.4.4 debug build, sibling nimvcl
`cefb238`, SDL offscreen with software rendering. Medians of five fresh
processes per variant. The baseline used the same harness with the IDE sources
at `5b4da73`. Executable sizes are for the unstripped IDE, not the harness.

| Build | Startup (ms) | Idle CPU (ms/s) | Resident memory (KiB) | Executable (bytes) |
|---|---:|---:|---:|---:|
| Before A1 | 353.9 | 8.1 | 116396 | 30179800 |
| Standard, AI off | 339.9 | 7.0 | 116688 | 30188960 |
| AI-free | 351.5 | 8.0 | 116360 | 30184176 |

The [harness](../../scripts/bench_ai.nim) times SDL initialisation through
opening a fresh Demo project and one message pump at 1000 × 700, with the
language server disabled. It samples process CPU during the next second
and reads Linux RSS at the end. Small differences may be measurement noise.

```sh
export SDL_VIDEO_DRIVER=offscreen SDL_RENDER_DRIVER=software
mkdir -p build/bench
nim c --out:build/bench/nimrad src/nimrad.nim
wc -c < build/bench/nimrad
nim c --out:build/bench/bench_ai scripts/bench_ai.nim
for i in 1 2 3 4 5; do build/bench/bench_ai; done
```

Repeat with `-d:nimradNoAi` on both compiler commands.

For every subsequent milestone, compare each variant with its A1 baseline
under the same conditions. Investigate any increase above these limits before
expanding scope.

| Metric | Increase that triggers investigation |
|---|---:|
| Startup time | > 10% |
| Idle CPU time | > 5 ms per second |
| Resident memory (RSS) | > 5% |
| Executable size | > 5% |

**Any idle AI worker is a failure.**

A1 handles cancellation synchronously. A2 adds streaming and transport measurements.

## A2. Native chat and ACP

- [x] Add the dockable panel, keyboard navigation, streaming text, code blocks,
  activity, Stop, model picker and advertised reasoning controls. Discover
  local agents on demand and support a custom executable and arguments.
- [x] Establish folder trust, explicit launch consent, restricted agent access
  and credential isolation before connecting. Start with Ask and Plan.
  Publish tested adapter versions, authentication and limitations.

**Exit check.** A fake stdio agent advertises different effort levels for two
models. Switching refreshes the picker. A restricted chat cannot change a
workspace or run commands. A hung agent can be stopped without freezing the IDE.

### A2 adapter support

Tested with the [offline fixture](../../tests/fakeacp.nim) speaking ACP v1,
Nim 2.4.4 and Bubblewrap 0.13.1 on Linux x86-64. The fixture requires no
authentication, subscription or payment. No commercial adapter, provider
account or billing entitlement has been verified. Discovery looks up local
names only and makes no compatibility claims.

Each confirmed launch creates a new session with cwd `/`, no MCP servers,
no filesystem or terminal capabilities, and no permission grants. Only
`select` options advertised as `model` or `thought_level` are used. Reconnecting
or changing models requests the new defaults. Ask and Plan prefix the prompt.
No project files, transcript, credentials or prior session are attached.
Closing a project clears the transcript. No conversation is saved.

The launcher requires glibc 2.34+, `/usr/bin/prlimit`, `/usr/bin/bwrap` with
`--ro-bind-fd`, `--disable-userns` and seccomp support, and working unprivileged
user namespaces. It exposes only the selected executable, the ELF loader,
libc and libm in a read-only root. It clears inherited descriptors and the
environment and sets only the sandbox library path. Network access, process
creation and IDE tools are denied. Scripts, threaded runtimes, cloud adapters
and agents needing other files or login are incompatible. Other platforms
can draft locally. A failed launch never falls back to an unrestricted process.

Each launch has a three-minute deadline, a 512 MiB address-space limit, a
64 KiB JSON line limit and a 4 MiB output limit. The panel retains up to
256 KiB of message text. Stop terminates the process group, including during
startup. Closing the IDE, switching projects, revoking trust and disabling AI
also cancel active work.

Run the following on a supported host. The sandbox tests skip when Bubblewrap
is absent. The trust test explicitly overrides the test directory’s default.

```sh
export SDL_VIDEO_DRIVER=offscreen SDL_RENDER_DRIVER=software
nim c --undef:nimradTrustAll -d:checkAiTrust -r tests/taichat.nim
scripts/test.sh tacpjob tacpprotocol taipanel taibackend tideconfig toptions
```

### A2 measurements

Same host, debug build, nimvcl revision and five-process median as A1.
Pass `--enabled` to the standard benchmark executable to measure enabled
idle with the panel registered. Neither idle state had a chat job or timer.

| Build | Startup (ms) | Idle CPU (ms/s) | Resident memory (KiB) | Executable (bytes) |
|---|---:|---:|---:|---:|
| Standard, AI off | 344.1 | 6.5 | 116820 | 30485168 |
| Standard, enabled idle | 344.2 | 6.6 | 116508 | 30485168 |
| AI-free | 349.3 | 6.7 | 116484 | 30188336 |

All increases remained within the A1 investigation limits. With AI off,
startup increased by 1.2% and executable size by 1.0%. In five offscreen
runs of the trust test above, the longest message pump during a 100-chunk
response took 2.83 ms. Median times to cancel and join a hung agent were
0.80 ms for Stop, 1.94 ms for trust revocation and 0.71 ms for disabling AI.
These measure the small fixture response, not sustained large output.

## A3. Project context and read-only MCP

- [x] Add the context inspector, references, unsaved snapshots, symbols,
  diagnostics, form schemas and sensitive-file exclusions. Measure retrieval
  quality before considering an optional semantic index.
- [x] Share read tools between the IDE and a separately authorised local MCP
  client. Bind each grant to the selected client, project and session.

**Exit check.** A client reads an unsaved selection and resolves its symbols.
Ignored files, symlink escapes, unauthorised clients and access after a trust
change or project switch are denied. No write tools are available yet.

### A3 scope and verification

Use [AI Chat](../../README.md#ai-integration-branch) to inspect explicit references.
The dispatcher powers the inspector and the Linux MCP endpoint. Ask and Plan
attach only the inspected text, rechecked after confirmation. Discovery gets no
context. The ACP sandbox still has no MCP server, workspace, network or shell.

On Linux the user opens a private, single-connection Unix socket with a
60-second pairing window. MCP uses newline-delimited JSON-RPC, protocol
`2025-06-18`. The panel shows an optional stdio relay command. Approval binds
to the same-user socket peer, project object, root, folder trust and connection.
Verify the kernel-reported PID and executable. A relay is the peer, and the
client name is self-reported. This does not authenticate software behind a
relay. Disconnect, End MCP, close, trust changes, project switch and disable
discard pending responses. There is no public listener or idle MCP worker.

- The offscreen Demo fixture found the expected result in **8 of 8** explicit
  queries covering selection, file, symbol, references, text, diagnostics,
  form and schema. This measures fixture coverage only. Style-insensitive
  lexical matching skips comments and strings for references. It cannot
  disambiguate overloads or shadowing. No semantic index was added.
- Search checks the active tab, open editors and project Nim sources in that
  order. It stops after 48 paths or after consuming a 256 KiB budget.
  Reads use up to 64 KiB of disk text. Larger open buffers can be unavailable.
  Results are normally limited to 16 KiB, schemas to 64 KiB and inspected
  attachments to eight references totalling 24 KiB. Large designer trees
  can omit trailing components. Schemas are rebuilt on demand as stand-in
  registrations can change. Closed forms return NIF text.
- POSIX path checks reject symlinks below the project root, hard-linked
  files, special files, sensitive names and excluded paths. Nested
  `.aiignore` uses the Git matcher with extra validation. Unreadable,
  oversized and unsupported rules such as POSIX character classes block
  retrieval. Non-POSIX file reads fail closed. Masking common secrets cannot
  guarantee detection. The client may retain data already sent.
- The fixture exercises the socket directly, including rejected consent,
  calls before initialization, ignored buffers, symlink escapes, unavailable
  write tools and revocation. No commercial provider or third-party MCP
  client was tested. All retrieval runs on demand on the UI thread. Large
  projects and slow filesystems may cause pauses.

```sh
export SDL_VIDEO_DRIVER=offscreen SDL_RENDER_DRIVER=software
for test in taipaths taiforms taicontext taichat tfoldertrust; do
  nim c --undef:nimradTrustAll -d:checkAiTrust -r tests/$test.nim
done
nim c -d:nimradNoAi --undef:nimradTrustAll -d:checkAiTrust -r tests/taichat.nim
scripts/test.sh
```

All 87 programs and groups passed in the full Linux run. The separate
trust-enforced runs above also passed, including the AI-free layout check.

### A3 measurements

Same Linux host, Nim 2.4.4 debug build, nimvcl revision and five-process
median as A1. All increases stayed below the investigation thresholds.
The idle checks found no chat job, chat timer, MCP client or MCP timer.

| Build | Startup (ms) | Idle CPU (ms/s) | Resident memory (KiB) | Executable (bytes) |
|---|---:|---:|---:|---:|
| Standard, AI off | 339.1 | 7.1 | 116916 | 30934232 |
| Standard, enabled idle | 341.4 | 8.2 | 117248 | 30934232 |
| AI-free | 346.0 | 8.7 | 116576 | 30188336 |

The standard executable grew 2.5% from A1. In five trust-enforced ACP runs
with an inspected attachment, the longest message pump took 3.49 ms. Median
cancellation times were 1.19 ms for Stop, 1.74 ms for trust revocation and
0.91 ms for disable. These samples use the small offline fixture.

## A4. Reviewed code changes and recovery

- [ ] Add scoped permissions, Agent and Debug workflows, file and hunk review,
  task checkpoints, rollback and optional automatic application. Integrate
  builds, tests and Messages fixes with retry and cost limits.
- [ ] Prove external agent restrictions before enabling write-capable adapters.
  Capture command approvals and distinguish reversible edits from side effects.

**Exit check.** Partially accept a multi-file change with an unsaved buffer and
a closed file. Undo it without Git. Inject a write failure and an intervening
user edit. Verify recovery and conflict reporting without data loss.

## A5. Native NIF designer integration

- [ ] Deliver Design mode, component selection commands, complete NIF proposals,
  incremental changes, handler generation, side-by-side preview and coordinated
  undo. Add deterministic design review and Messages navigation.
- [ ] Check inherited forms, frames, custom controls and layouts across sizes
  and themes. Keep foreign form importers outside this work.

**Exit check.** Add an email field and handler to a modified customer form.
Reject an invalid event, refine a valid preview and accept it. One Undo restores
both unsaved originals. Reopening the saved result preserves unrelated properties.

## A6. Direct and local providers

- [ ] Implement OpenAI-compatible endpoints first, then Anthropic Messages and
  Gemini coverage. Verify local model support. Add credential-store integration,
  authentication status, usage, pricing estimates and budget controls.
- [ ] Reuse the tool policy and capability picker. Distinguish local and remote
  destinations and require consent before changing the billing source.

**Exit check.** Replay each supported format, including malformed streams,
tool requests, missing usage and cancellation. Verify that a failed local
request never silently sends project context to a cloud service.

## A7. Sessions, skills and memory

- [ ] Add local project history, search, resume, branching, export, deletion,
  private sessions, user-approved memory and context compaction.
- [ ] Add NIF profiles, editable routing preferences, skills management,
  compatible project instructions and reusable Markdown slash commands.

**Exit check.** Read history offline, fork a conversation and approve a summary
before changing providers. Confirm private chat leaves no transcript and
untrusted project instructions cannot activate skills or override grants.

## A8. Task routing and subagents

- [ ] Deliver Single agent, Auto and Orchestrated strategies. Add local rules,
  optional lightweight classification, bounded escalation, shared budgets,
  activity inspection and controls for individual agents.
- [ ] Support read-only exploration, disjoint edits and isolated worktrees.
  Review and verify results together. Fall back to serial work when necessary.

**Exit check.** A version bump uses one configured lightweight model with no
coordinator call. A larger job can use Neon to coordinate Helium tasks when
configured. Test missing models, conflicts, cancellation, budget exhaustion
and refusal to switch billing sources. A one-model setup remains usable.

## A9. Inline assistance

- [ ] Add separately enabled inline suggestions and contextual Ctrl+K actions
  in code and design views. Respect existing shortcuts and completion settings.

**Exit check.** Typing invalidates stale suggestions. Explicit acceptance is
undoable. Ordinary completion works with AI off and makes no AI requests.

## A10. Visual feedback and application generation

- [ ] Add approved image attachments, offscreen form inspection, sketch and
  screenshot to editable controls, and optional vision-assisted review.
- [ ] Plan multi-form applications before generating navigation, persistence,
  validation, tests and documentation. Prefer composition and project-local
  extensions. Ask separately before changing external packages or nimvcl.

**Exit check.** From a sample mockup, produce a native customer form, review
its layout, build the approved application and run its tests. Verify the same
workflow can proceed from a text description without vision support.

## A11. Performance and advanced automation

- [ ] Profile long conversations, large projects, concurrent tasks and repeated
  enable/disable cycles. Optimise measured bottlenecks. Revisit retrieval and
  advanced workflows against real failures and cost data.
- [ ] Verify accessibility, keyboard-only use, high DPI, process cleanup and
  recovery on target desktops. Publish the measured overhead and limitations.

**Exit check.** Compare both build variants and enabled idle and active states
against A1. Demonstrate bounded memory and queues under sustained output,
responsive cancellation and no orphaned workers after repeated shutdowns.

## Where changes belong

Keep provider logic, permissions, orchestration, snapshots and project policy
in NimRAD. First test existing nimvcl docking, text rendering, property metadata,
designer operations and offscreen rendering. Possible gaps include efficient
streaming text, access to component schemas without instantiation and isolated
preview rendering. Demonstrate a gap with a small test before adding a general
nimvcl API. Ship and pin any required nimvcl release before the dependent
NimRAD release. No AI provider dependency belongs in generated applications.
