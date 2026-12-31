# AI integration roadmap

Development takes place on `feat/ai-integration`. The [design](design-ai.md) records the decisions and
defaults. A1–A12 are internal development milestones. Users of `main` receive
the complete, opt-in integration in one merge.

## Branch and merge policy

Keep all NimRAD AI implementation work on a dedicated integration branch.
Target that branch for any phase-specific pull requests. Bring changes from
`main` into the integration branch regularly. Do not merge individual phases
into `main`, even behind a disabled feature flag.

Open the final pull request to `main` only when all twelve phases are complete.
Before merging, verify the following on the combined branch.

- [x] Every phase passes its exit check. The full workflow works from opt-in
  through provider setup, form and code review, application, undo and disable.
- [x] Required nimvcl changes are released and pinned. User documentation and
  the changelog describe the complete feature.
- [ ] The branch is current with `main`, the full suite and Linux CI pass,
  and the final review covers both the standard and AI-free builds.
- [x] Fresh installs and upgrades leave AI off until the user enables it.

Merge once, preserving the individual commits.

## Checks for every development phase

- [x] **Off by default.** Test a fresh install, upgrade, missing or corrupt
  preferences, a saved AI panel layout and a project trying to enable AI.
  Assert zero AI provider probes, process starts, network calls, tool access,
  credential reads and AI data writes. Only the enable preference is visible.
- [x] Build with AI excluded and open the same projects and layouts. Check that
  disabling during a request stops child work, rejects late writes, removes
  commands and leaves accepted edits intact. Restart and confirm AI stays off.
- [x] Use a scripted backend, recorded sanitised responses and headless UI
  tests. No paid account, provider key or live network required in CI.
  Run trust-sensitive cases separately **without** `-d:nimradTrustAll`, which
  the normal [test runner](../../scripts/test.sh) sets.
- [x] Compare startup, idle CPU, memory, executable size, frame times during
  streaming and cancellation latency with the recorded baseline. Require zero
  active AI workers at idle. Investigate regressions before expanding scope.
- [x] Keep documentation and tests alongside the work on the integration branch.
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
| Executable size, until A5 | > 5% |
| AI's share of a release build, from A8 | > 12% over AI-free, 10% before 29 December 2026 |

The project owner agreed the 8% release budget on 28 December 2026, before A6
added provider code. It replaced the limit on debug executables. The owner raised
it to 10% for the finished integration on 28 December 2026, before A8. Each phase
still looks for savings first and reports its size.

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

- [x] Add scoped permissions, Agent and Debug workflows, file and hunk review,
  task checkpoints, rollback and optional automatic application. Integrate
  builds, tests and Messages fixes with retry and cost limits.
- [x] Prove external agent restrictions before enabling write-capable adapters.
  Capture command approvals and distinguish reversible edits from side effects.

**Exit check.** Partially accept a multi-file change with an unsaved buffer and
a closed file. Undo it without Git. Inject a write failure and an intervening
user edit. Verify recovery and conflict reporting without data loss.

### A4 scope and verification

The only edit transport is **text from the restricted offline ACP session**.
It receives inspected context and returns a JSON array of
`{"path":"src/app.nim","old":"exact text","new":"replacement"}` objects or
`[]` for no change. The IDE owns all writes. No write-capable adapter, ACP
filesystem or terminal capability, MCP edit tool or arbitrary command was
enabled. The Linux x86-64 sandbox fixture checks that the workspace, shell
and sentinel are unavailable, writes fail, socket and process creation fail
and protocol write and terminal requests are denied. A3's separate Linux
MCP grant, lexical symbol matching and best-effort masking are unchanged.

- Review is the default. Auto once is consumed on launch. Both are limited
  to explicitly inspected, existing project-relative `.nim` files up to
  16 KiB each, within A3's attachment limits. The IDE rejects ambiguous,
  overlapping or stale edits, incomplete turns, excluded paths, masked
  sources, replies above 64 KiB and more than 64 hunks. An open-buffer
  multiline hunk cannot start on the same line as an earlier hunk.
  Creation, renaming, deletion of files and designer edits are unavailable.
- One accepted reply creates one in-memory checkpoint. Undo task targets
  the latest batch. Closing a participating editor or losing its native
  history can prevent restoration. Closed targets must still be closed and
  byte-identical. A concurrent change is reported and preserved. Ordinary
  coordinated Undo remains available after disabling AI. Checkpoints do
  not provide crash recovery or transactions against concurrent processes.
- Build and Tests are explicit IDE actions. Approval covers Save All and
  execution outside the sandbox for that project and configuration. The
  in-memory transcript records decisions. Automatic import fixes are
  suppressed for these builds. Program Reset cancels verification. Undo
  cannot reverse saves, generated output or other external effects.
- Debug drafts use inspected diagnostics. Retry needs changed context and
  a fresh approval each time, with at most two retries per prompt. There
  is no autonomous retry loop. The provider spending limit is zero. Paid
  requests and unverified billing routes are unavailable. Project commands
  themselves are unrestricted and can incur external costs.

The native review test selects one hunk each in an unsaved editor and a
closed BOM/CRLF source outside Git. It checks Undo, Redo, an injected
second-write failure, editor and disk conflicts and recovery after
resolving a conflict. The chat fixture checks one-shot consent, interrupted
turns, expiry during history dialogs and trust revocation, and drives the
build and test controllers with a local recording compiler.

All 88 programs and groups passed with `scripts/test.sh`. The A3 trust
checks also passed with `--undef:nimradTrustAll -d:checkAiTrust`, as did
`taiedits`, `tacpjob`, `tacpprotocol` and `taipanel` with those flags.
The AI-free build passed the chat layout test with trust enforced. The
strict project check passed with existing warnings in unrelated code.

### A4 measurements

The A1 Linux host, sibling nimvcl revision and debug/offscreen configuration
were unchanged. Five fresh processes per variant produced these medians.

| Build | Startup (ms) | Idle CPU (ms/s) | Resident memory (KiB) | Executable (bytes) |
|---|---:|---:|---:|---:|
| Standard, AI off | 348.9 | 6.8 | 116780 | 31155512 |
| Standard, enabled idle | 355.9 | 7.3 | 117364 | 31155512 |
| AI-free | 345.2 | 7.2 | 116488 | 30192776 |

Standard executable size increased 3.2% over A1. All measurements stayed
below the A1 investigation thresholds. The harness found no idle chat job,
chat timer, MCP connection or MCP timer. Across five trust-enforced chat
runs the longest pump during the 100-chunk response was 3.49 ms. The
maximum across all fixture requests was 4.93 ms. Median cancellation took
0.40 ms for Stop, 1.47 ms for trust revocation and 0.70 ms for disable.
These figures cover the small offline fixture, with no paid service or
interactive desktop testing.

## A5. Native NIF designer integration

- [x] Deliver Design mode, component selection commands, complete NIF proposals,
  incremental changes, handler generation, side-by-side preview and coordinated
  undo. Add deterministic design review and Messages navigation.
- [x] Check inherited forms, frames, custom controls and layouts across sizes
  and themes. Keep foreign form importers outside this work.

**Exit check.** Add an email field and handler to a modified customer form.
Reject an invalid event, refine a valid preview and accept it. One Undo restores
both unsaved originals. Reopening the saved result preserves unrelated properties.

### A5 scope and verification

Design reuses the A4 transport, one-shot approval and in-memory checkpoint.
The restricted offline ACP session returns text and the IDE owns every change.
There is no new permission, tool, network access, background worker or paid
request. Design always needs Review. Auto once is refused.

The request covers exactly one active pair, inspected as `@form` then `@file`.
The reply is one JSON object, either a complete form in `{"nif":"..."}` or up to
64 operations in `{"edits":[...]}`. An operation adds a named component to a
parent or sets properties on a named component. Only `(.nif27)` native forms are
accepted. Strict JSON and NIF syntax are checked on the request thread. Component
metadata, the unit and live state are checked on the UI thread, which owns them.

- **Preservation.** Every component, class, parent, event binding and stored
  property must survive. Removal, renaming and reparenting are refused.
  A complete form cannot add unnamed components or change existing ones. The
  reviewed text is the normalised text the designer will write.
- **Inheritance, frames and custom controls** are left untouched by refusing
  the request. A proposal cannot be validated against an ancestor, a linked
  source or a project class without resolving code outside the inspected pair.
  This narrows the design's goal of editing them. Data modules, image
  properties, dialogs, shell views and `FormStorage` are refused too.
- **Handlers.** NimRAD writes the stubs and imports. A handler that exists
  must match the event signature. This check is lexical and does not see type
  aliases, included files or macro-generated code. A new handler name can still
  clash with a constant, variable or type, which the build reports.
- **Preview.** Both forms are detached copies of allowlisted stock controls,
  with timers and events inert. The dialog offers the design size, 80% and
  150%, in light and dark. Enter alone never accepts. Trust, project, mode,
  context, both buffers and both files are checked again after it closes.
- **Undo.** The code is applied first and the form last, so a form that cannot
  be built rolls the code back. A conflict is reported and changes nothing.
  Accepting rebuilds the designer and drops its earlier undo steps. A designer
  edit after Undo discards the group's Redo. A designer edit between two
  designs detaches the first. Undo then says so in the designer, and the code
  view offers to split the group. As with ordinary designer Undo, a form stays
  marked modified after Undo until it is saved.
- **Limits.** The form and unit are up to 16 KiB each, before and after, with
  at most 512 components and a 64 KiB reply. Secret-like text that would be
  masked blocks the request.
- **Design review** runs on demand without an agent and also annotates each
  proposal. Findings cover layout, accessibility, resizing, consistency,
  naming, handlers and enabled timers without a handler. It does not judge
  visual quality.

The customer-form fixture runs the exit check through the sandboxed agent. An
invalid event is rejected before review. A valid proposal is refined, accepted
and undone once, restoring both unsaved originals. The saved result is reopened
and compared. It also covers trust revocation, Stop and an edit made during
review, bookmarks across an accept, conflicts, stale Redo, a failed form build,
consecutive designs, Messages navigation, re-enabling AI, and refusal of
inherited forms and project controls. No commercial agent or model was used,
so the quality of real proposals is unmeasured.

```sh
export SDL_VIDEO_DRIVER=offscreen SDL_RENDER_DRIVER=software
for test in taidesign taidesignpreview taidesignproposal; do
  nim c --undef:nimradTrustAll -d:checkAiTrust -r tests/$test.nim
done
scripts/test.sh
```

All 91 programs and groups passed with `scripts/test.sh`. The three programs
above and the A3 and A4 trust checks passed with trust enforced, as did the
AI-free chat layout test. The strict project check passed for both build
variants with existing warnings in unrelated code.

### A5 measurements

The A1 Linux host, sibling nimvcl revision and debug/offscreen configuration
were unchanged. Five fresh processes per variant produced these medians.

| Build | Startup (ms) | Idle CPU (ms/s) | Resident memory (KiB) | Executable (bytes) |
|---|---:|---:|---:|---:|
| Standard, AI off | 345.2 | 7.1 | 117288 | 31799824 |
| Standard, enabled idle | 348.1 | 7.3 | 117800 | 31799824 |
| AI-free | 345.7 | 7.5 | 117036 | 30196928 |

**The standard executable is 5.3% larger than A1, above the 5% investigation
threshold.** Startup, idle CPU and memory stayed within theirs. By symbol size,
the A5 modules hold about 400 KB. The proposal checker accounts for 282 KB, the
preview for 76 KB and the request handling for 45 KB. It is ordinary validation
code in a debug build, with no new dependency. Sharing one raise site across
187 checks did not reduce the size and was not kept. In a release build all AI
features add 4.7% (20530760 bytes against 19610224 for AI-free). Agree on a new
size budget before A6 adds provider code.

The harness found no idle chat job, chat timer, MCP connection or MCP timer.
Across five trust-enforced chat runs the longest pump during the 100-chunk
response was 3.54 ms and the maximum across all requests was 5.09 ms. Median
cancellation took 0.98 ms for Stop, 2.35 ms for trust revocation and 0.70 ms
for disable. Proposal metadata checks and the preview run on the UI thread and
were not timed separately. These figures cover the small offline fixture.

## A6. Direct and local providers

- [x] Implement OpenAI-compatible endpoints first, then Anthropic Messages and
  Gemini coverage. Verify local model support. Add credential-store integration,
  authentication status, usage, pricing estimates and budget controls.
- [x] Reuse the tool policy and capability picker. Distinguish local and remote
  destinations and require consent before changing the billing source.

**Exit check.** Replay each supported format, including malformed streams,
tool requests, missing usage and cancellation. Verify that a failed local
request never silently sends project context to a cloud service.

### A6 scope and verification

One approved request starts one worker thread and one `curl` child per provider
turn. The address, key and body cross its standard input only. There is no new
library dependency, idle worker or stored conversation.

- **Formats.** OpenAI Chat Completions, Anthropic Messages (`2026-10-21`) and
  Gemini `streamGenerateContent`. OpenAI's Responses API is not implemented. Its
  documentation says some GPT-6 models accept tools only there, so leave
  the read tools off for those. Gemini's newer Interactions API is not used.
- **Models and effort** come from the endpoint's own list. The effort picker
  appears only for Anthropic and OpenRouter models that advertise levels.
- **Local servers** may use plain HTTP on a loopback address without a proxy.
  Remote endpoints need HTTPS. Redirects are refused. Ollama models that its
  tag list or name marks as cloud are treated as remote. LM Studio's remote
  devices and other forwarding servers cannot be detected, and the dialog says so.
- **Keys** belong to one origin. The four environment variables apply only to
  their own service. Every other origin needs the credential store, reached
  through `secret-tool`, macOS `security` or the Windows credential API.
  Changing a key needs a trusted project, like every other child process. A
  program running as the same user may be able to read a stored key. The
  Windows and macOS code passes a compile check and has never been run.
  Removing a key reports success when the store no longer returns it, which a
  locked store can also cause.
- **Consent.** The request is planned again after the dialog closes and must
  match what was shown. The billing source is the origin plus the key source,
  and a change since the last request is called out.
- **Spending.** Before sending, the ledger reserves the request size in bytes
  as input tokens plus the output limit. Reported usage replaces the
  reservation. Missing usage or Stop keeps it. A request that never connected
  or was rejected by its HTTP status is released. Prices are advertised or
  entered by the user, so all amounts are estimates. Cached-token discounts are
  not modelled. A model with conditional or per-request prices is shown without
  a price. Without a price, a nonzero
  budget and an explicit COST UNKNOWN approval are required.
- **Tools** are the read-only MCP definitions and policy, offered only in Ask
  and Plan with the read tools setting on. One approval covers at most 8 turns, 24 reads
  and 512 KiB. Each turn reserves its own maximum again. Edits and designs use
  the A4 and A5 text proposals and review.
- **Not kept.** Provider, prices and budget reset with the IDE. Spending is
  counted per IDE session, also across disabling AI. Profiles belong to A7.
  Each prompt is independent and carries no earlier messages.

`tapiprotocol` replays recorded-style streams for all three formats, whole and
split into chunks of 1 to 64 bytes. It covers malformed, truncated and oversized
input, tool requests and missing usage. `tapijob` runs the real `curl` against
loopback servers. Redirects, HTTP errors, closed ports, dropped streams and
proxy variables sent nothing to a second recording server. `taidirect` runs the
full IDE, including budget refusal, changed settings during approval, tool
turns, trust revocation and key storage. The fixtures were written from the
provider documentation. **No live service, local model or paid account was used.**

```sh
export SDL_VIDEO_DRIVER=offscreen SDL_RENDER_DRIVER=software
nim c -r tests/tapiprotocol.nim
nim c -r tests/tapijob.nim
nim c --undef:nimradTrustAll -d:checkAiTrust -r tests/taidirect.nim
scripts/test.sh
```

A second model family reviewed the diff and found eleven defects, all fixed
with regression tests except the Windows credential guard. They included a crash
on a tool request without input, partial usage accepted after a broken transfer,
cloud models treated as local in the Anthropic format, and a stalled child that
could block Stop.

All 94 programs and groups passed with `scripts/test.sh`. The A2 to A6 AI
programs passed with trust enforced, and the AI-free layout test passed. The
strict project check passed for both build variants without warnings from the
AI modules.

### A6 layout

The panel was reworked after the first hands-on trial, where the connection
steps and the reason a prompt was refused were hard to find.

- The conversation fills the panel. Setup shows until a model is loaded, and
  provider details, prices and limits sit behind **Settings**.
- Agent and Debug had the same permissions, so both became **Edit**. Mode names
  in the A4 and A5 notes predate this. Auto once is a checkbox in Settings that
  still clears after one use and is still refused in Design.
- Undo, Build, Run tests and Retry appear only when they apply. Refusals are
  written in the chat, and a refused prompt stays in the composer.
- The approval dialog folds everything after its first blank line under Details.
  The full text is still what gets compared after the dialog closes. Destination,
  billing source and its changes, cost and model are never folded.
- The MCP pairing window is three minutes instead of one, since the user now
  pastes a command into a terminal. The copied command names one random, private
  socket that accepts a single client, and access still needs approval.
- The setup dialog offers a $1 limit. The panel's own default is still $0.

All 94 programs and groups passed, as did the 15 AI programs with trust enforced,
the AI-free chat test and both strict checks. The release build is 20,862,072
bytes, so AI adds 6.4%. The A6 table below was measured before this change. The
layout was rendered offscreen in both themes. No live service was used.

### Claude Code accounts

`claudecli` holds the protocol, `acpjob` runs one process per message and
`tclaudecli` and `taiclaude` cover both with a stand-in program.

- NimRAD starts the unmodified program with `-p` and stream-json. `--tools=`,
  `--restricted`, `--safe-mode` and `--strict-mcp-config` turn off tools and all
  customisation. A run whose first report still lists a tool is ended.
- The `initialize` control request returns the account and models without a model
  request. The prompt is written only if that account matches the approved one.
  Authentication variables are left alone, because Anthropic does not allow
  products to restrict its sign-in methods. They are named as the billing source.
- `--resume` continues a conversation. The process gets up to five seconds to save it.
- `--name` is set because an inherited Claude Code environment otherwise made the
  program send a second request to invent a session title.
- Version 2.1.358 was checked against a loopback server with a dummy key and an
  empty profile. It made one model request per message and none for connecting,
  with no tools and no `CLAUDE.md`. **No prompt has been sent to a real account.**
- [Anthropic's terms](https://code.claude.com/docs/en/legal-and-compliance),
  read on 28 December 2026, let users sign in to the unmodified program with their
  own plan. They also bar products from offering claude.ai login or routing requests
  through plan credentials, and do not name this case. Ask Anthropic before a release.

### Antigravity accounts

`antigravity` holds the sandbox, agent file and sign-in link, and `acpprotocol`
gained sign-in, resume, usage and a tool stop. `tantigravity` covers both, and
`taiantigravity` runs the full IDE and the real Bubblewrap with a stand-in `agy`.

- An agent file with `excludeDefaultComponents` leaves only `manage_task`, which
  lists background tasks. A missing agent file **silently restores every tool**, and ACP does not
  list the tools on offer. So the file is checked before each run and mounted
  read-only, any other tool call kills the program, and every permission is refused.
- Personal MCP servers start whatever the flags say. An empty mount over
  `.gemini/config` keeps them, hooks and global rules out.
- The desktop bus stays outside, since it could start programs beyond the sandbox.
  Antigravity then keeps its sign-in in a file in its private home, not the keyring.
- `authenticate` serves a page on a local port. A small `xdg-open` in the sandbox
  leaves the link in a file. NimRAD accepts only local or Google addresses, and only
  while connecting. A message never opens a browser.
- The network is shared, so the program can reach services on this computer.
  Proxy variables are not passed in.
- Each new conversation sends the first message again to a small model for a title.
  No setting for it was found, so the approval and README say so.
- Version 1.6.4 was checked with NimRAD's own arguments, offline against a fake
  Gemini server and online up to the sign-in link. The project owner then signed in
  and sent one Ask message. The model and effort lists, formatted reply and token
  counts worked. Follow-up messages, Edit, Design, plan limits and sign-out are
  **not yet proven with a real account**.
- [Google's terms](https://antigravity.google/terms), read on 28 December 2026,
  allow other interfaces over ACP and bar using its tokens in other software.

All 98 programs and groups passed, as did the 19 AI programs with trust enforced, four
AI-free tests, both strict checks and the warnings script. The release build is
20,983,480 bytes, so AI adds 7.0% of the agreed 8%.

### A6 measurements

The A1 Linux host, sibling nimvcl revision and offscreen configuration were
unchanged. Five fresh processes per variant produced these medians.

| Build | Startup (ms) | Idle CPU (ms/s) | Resident memory (KiB) | Debug executable (bytes) | Release executable (bytes) |
|---|---:|---:|---:|---:|---:|
| Standard, AI off | 321.5 | 6.1 | 117780 | 32203752 | 20771216 |
| Standard, enabled idle | 322.8 | 6.4 | 118352 | 32203752 | 20771216 |
| AI-free | 323.3 | 6.6 | 116948 | 30196984 | 19614376 |

AI features add 5.9% to a release build, within the agreed 8%. A6 accounts for
1.2 points of that. Startup, idle CPU and memory stayed within the A1 limits.
The harness found no idle chat job, chat timer, MCP connection or MCP timer.

Across five trust-enforced `taidirect` runs the longest pump was 10.1 ms,
including starting and joining tool turns. Median cancellation in `tapijob` took
19.8 ms while a reply was streaming and 1.1 ms while waiting for one. These
figures cover small loopback fixtures and exclude real network latency.

## A7. Sessions, skills and memory

- [x] Add local project history, search, resume, branching, export, deletion,
  private sessions, user-approved memory and context compaction.
- [x] Add NIF profiles, editable routing preferences, skills management,
  compatible project instructions and reusable Markdown slash commands.

**Exit check.** Read history offline, fork a conversation and approve a summary
before changing providers. Confirm private chat leaves no transcript and
untrusted project instructions cannot activate skills or override grants.

### 7A. Local conversations

History uses the canonical project folder, so worktrees are separate. Each
completed exchange is one checksummed NIF27 line. A project lock serializes
writes. Append and deletion compare the loaded revision under that lock.
A torn final line leaves earlier records readable. Windows uses atomic
replacement. Histories hold up to 1,024 turns, 256 KiB per field and 4 MiB
encoded. Search pages through 20 matches or 512 files at a time. The chat
view still bounds rendered text, and Markdown export includes all saved turns.

Only the prompt and answer are recorded. The credential store, session IDs,
attachments and tool events are outside the format. Filtering catches common
secrets and the direct worker masks its key across chunks. Arbitrary secrets
in pasted text cannot reliably be recognized. Local files are plaintext.
Markdown notes require confirmation and are staged explicitly for one send.
Private mode disables transcript storage, export and durable memory.

The Claude Code and Antigravity copies remain under those programs' control,
including after deletion or private chat. Only an in-process native continuation
uses their session ID. Resume, fork and compact start a fresh provider session
with a visible, replaceable extract. No historical context follows a provider
change unless staged and approved. See [the commands](../../README.md#conversations-and-memory).

`taihistory` covers torn writes, corruption, links, paging, locking and stale
windows. `taiclaude` and `taidirect` exercise offline resume, approval refusal,
fork, private storage, memory, export, deletion and a billing change with fakes.
The independent review led to non-cancellable final saves, conflict recovery,
pagination and deletion of corrupt copies. No live account was used.
The 7A release was 21,091,152 bytes against 19,618,472 AI-free (+7.51%).

### 7B. Customisation

Profiles and routing preferences are user-local NIF records, written atomically
under the same locking and revision policy. Loading is explicit and does not
connect or grant tools. Reconnect to restore supported model choices. Only A8
will consume routing preferences. The [command list](../../README.md#profiles-skills-and-commands)
describes the directory layout, selection rules and limits.

Instructions are one reviewed Markdown snapshot per request. The project
root's AGENTS.md, one level of SKILL.md directories and named Markdown
commands use the POSIX context reader. Discovery is explicit, lists up to
128 names, and reports conflicts. No recursive rules, package installation,
script execution or automatic skill activation. The user-selected directory
lasts until the project closes. The Windows protected context reader remains
unavailable. Local storage is separate from project files.

`taicustom` exercises restricted projects and subfolders, ignored files,
links, malformed text, source conflicts, hostile instructions, profile
updates, prices and routing preferences. Independent review caught stale
prices overriding current quotes, reconnect settings being lost on save,
native resume after one-shot instructions, malformed UTF-8 and draft loss.
The fixes include regression tests and a second fake Claude Code turn.

### A7 measurements

Linux x86-64, Nim 2.4.4, offscreen SDL with software rendering. Five fresh
A1 harness processes per variant, medians shown. No idle AI jobs or timers.

| Build | Startup (ms) | Idle CPU (ms/s) | Resident memory (KiB) | Release executable (bytes) |
|---|---:|---:|---:|---:|
| Standard, AI off | 325.8 | 6.0 | 117128 | 21147136 |
| Standard, enabled idle | 348.7 | 5.7 | 118064 | 21147136 |
| AI-free | 329.9 | 6.8 | 114860 | 19618472 |

All 100 programs and groups passed with `scripts/test.sh`, plus 21 AI tests
with trust enforced, four AI-free tests, both strict project checks and the
warning baseline. Across five separate trust-enforced loopback runs after
compilation, the longest `taidirect` pump was 9.1 ms. Median `tapijob` Stop
latency was 19.8 ms while streaming and 1.2 ms waiting for a reply.

The combined integration after 7B adds 7.79% over AI-free, leaving 40,813 bytes under the 8% limit.
Recheck the budget before extending the integration. No live services,
paid requests, real sign-ins or Windows and macOS runtime tests.

### A7 chat usability follow-up

Chat is the default. With an eligible attached unit or native form and unit,
the same request can return a normal answer or a marked proposal. An array
goes to code review and an object to form review after worker validation.
Chat never applies changes automatically. The earlier mode indices still work
in profiles. Answers with editable attachments wait for the complete reply
(up to 64 KiB) so partial proposals cannot reach review.

**Allow chat** reuses consent only for follow-ups with the same files or otherwise unchanged attachments in the same live
Antigravity or Claude plan conversation, whatever the model, effort and mode. **Just once**
keeps per-message approval. A local summary, memory, command or skill always
requires approval. New chat, lost trust and changing providers end the grant.
A reported plan-limit warning requires approval on the next send. If extra
attachments rule out a form proposal, Chat explains the restriction and
still offers review for eligible Nim files. No grant is saved to a profile
or transcript.

A1 harness medians over five fresh processes, same Linux setup as above.

| Build | Startup (ms) | Idle CPU (ms/s) | Resident memory (KiB) | Release executable (bytes) |
|---|---:|---:|---:|---:|
| Standard, AI off | 341.0 | 7.3 | 117356 | 21162208 |
| Standard, enabled idle | 338.2 | 6.9 | 117884 | 21162208 |
| AI-free | 336.9 | 6.7 | 116656 | 19622568 |

Release overhead is 7.85%, leaving 30,165 bytes under the 8% limit.
All 100 test programs and groups passed, plus 21 trust-enforced and four
AI-free tests, both strict checks and the warning baseline. Subscription
tests used fake programs. The three-button dialog was not exercised manually.

### A7 project exploration follow-up

**+ Context > Explore project** lets Antigravity and Claude Code plans ask for
project files. Their own tools stay disabled. The model writes one
`NIMRAD_READ` line, NimRAD resolves it through the same trust, `.aiignore`,
symlink and redaction checks as an attachment, and sends the result as the next
message. The request is recognised on any line, because models add remarks and
code fences around it. The first request wins and later text is dropped. A
question can use up to seven reads in eight messages. New chat, lost trust and
changing accounts or providers turn exploration off. A stopped or failed
exploration is never resumed.

Exploration was read-only at first. See the follow-up after A8.

A1 harness medians over five fresh processes, same Linux setup as above.

| Build | Startup (ms) | Idle CPU (ms/s) | Resident memory (KiB) | Release executable (bytes) |
|---|---:|---:|---:|---:|
| Standard, AI off | 327.4 | 6.6 | 117640 | 21172456 |
| Standard, enabled idle | 329.1 | 6.7 | 118412 | 21172456 |
| AI-free | 325.4 | 6.5 | 116856 | 19622568 |

Release overhead is 7.90%, leaving 19,917 bytes under the 8% limit. A8 to A11
will need savings elsewhere or a new limit agreed with the user.
All 100 test programs and groups passed, plus 21 trust-enforced and four
AI-free tests, both strict checks and the warning baseline. The longest UI pump
over five runs was 9.8 ms. Subscription tests used fake programs, so how
reliably live models follow the request format is unverified.

## A8. Task routing and subagents

- [x] Deliver Single agent, Auto and Orchestrated strategies. Add local rules,
  optional lightweight classification, bounded escalation, shared budgets,
  activity inspection and controls for individual agents.
- [x] Support read-only exploration, disjoint edits and isolated worktrees.
  Review and verify results together. Fall back to serial work when necessary.

**Exit check.** A version bump uses one configured lightweight model with no
coordinator call. A larger job can use Neon to coordinate Helium tasks when
configured. Test missing models, conflicts, cancellation, budget exhaustion
and refusal to switch billing sources. A one-model setup remains usable.

### A8 design

Routes are the saved `/route` preferences. Without them Auto behaves as before.
`airoute` matches a request locally and only a single unambiguous destination
counts. `aichat` then sends one request with its own approval. Unclear requests
can go to a `classifier` first, which receives only the message.

`aiteam` runs an orchestrated job on the UI thread with one timer and one worker
per running agent. The coordinator returns a strict JSON plan. It can name only the
approved seats and attached files, and a task can wait only for earlier ones. Fixed
limits cover the whole job: 6 tasks, 20 requests including reads, 2 retries, 2
agents at a time, 20 minutes and the session budget. The ledger reserves each
metered request before it starts. Antigravity runs one process at a time, because
sharing its private folder between processes is unproven. Timers and workers end
with the job, and during a pause once the running replies finish.

A task is retried only when NimRAD rejects the reply, or when an approved worktree
check reports a compile error in an edited file. It goes to `escalate` if set.
Provider failures are reported, and moving the task is the user's decision.
See the [design](design-ai.md) for consent and edit staging.

Savings found before A8 took AI's share from 7.90% to 6.72%. Optimised builds
compile the AI modules for size, and edits and designs share one JSON reader.
Token masking no longer allocates a substring per rule, so it stays faster than
before at that setting.

Gemini Neon reviewed the diff and found nine defects, all fixed. They include
trials building into a profile's external output folder, ignored files missed
before deleting a worktree, staged edits dropped before the new job was approved,
and advertised prices in a format that blocked routing. One suggestion was not
taken. A request to another billing source does not end the classifier's remembered
approval, because that approval already names its own billing source.

Limitations:

- Form design stays with one agent.
- Profiles for local ACP agents cannot be routed to. Every other destination must be
  connected once per IDE session.
- The phrase rules are English. Remaining plan quota is unknown to NimRAD.
- A worktree check needs Git with a commit. Projects that use relative paths outside
  the repository, or submodules, may not build there. Git filters can still run.
- Unreviewed edits survive Stop, but not closing the project or disabling AI. Except
  in private chats, a stopped or finished job's edits stay in the history as text.
- Tests used stand-ins for Claude Code. How well live models plan, and Antigravity
  as part of an orchestrated job, are untested. So are Windows and macOS.

### A8 measurements

A1 harness medians over five fresh processes, same Linux setup as above.

| Build | Startup (ms) | Idle CPU (ms/s) | Resident memory (KiB) | Release executable (bytes) |
|---|---:|---:|---:|---:|
| Standard, AI off | 337.9 | 6.4 | 118644 | 21192728 |
| Standard, enabled idle | 340.3 | 6.6 | 118996 | 21192728 |
| AI-free | 339.8 | 6.6 | 116936 | 19626664 |

Release overhead is 7.98%, leaving 396,602 bytes under the 10% limit. A8 added about
250 KB. The longest UI pump was 9.7 ms over three runs of the team and routing tests.
Median `tapijob` Stop latency was 20.0 ms while streaming and 1.0 ms waiting for a reply.
All 104 test programs and groups passed, plus 26 AI tests with trust enforced, three
AI-free tests and a full AI-free check, both strict checks and the warning baseline.

### A8 project editing follow-up

**Explore project** is remembered per trusted project, and Chat and Edit can propose
changes to the Nim files and NIF forms that the AI read by itself. The coordinator of
an orchestrated job can choose unattached Nim files too. The [design](design-ai.md)
has the consent and staleness rules. A closed form is opened in the designer, so its
review and Undo are the same as for an attached pair.

Gemini Neon reviewed the diff and found six defects, all fixed. They include a
remembered choice that survived losing trust while AI was off, a stale trust snapshot
when a coordinator added files, a settings switch that worked for local agents, and
answers hidden because a line only resembled the proposal marker.

Limitations:

- A file must be read again in each question that changes it. A session that remembers
  an older read is refused with a message.
- One reply changes code or one form. Files cannot be created, renamed or deleted.
- A file that was not open can be refused as changed if its form is opened mid-question.
- Trust that is removed and given back while NimRAD does not have the project open
  with AI on leaves the remembered choice in place. The first message still asks.
- Reads are limited to 16 KiB per result, so large files may be edited from a part.
- Tests used stand-ins. How reliably live models follow the format is untested.

A1 harness medians over five fresh processes, same Linux setup as above.

| Build | Startup (ms) | Idle CPU (ms/s) | Resident memory (KiB) | Release executable (bytes) |
|---|---:|---:|---:|---:|
| Standard, AI off | 342.0 | 6.9 | 118492 | 21224512 |
| Standard, enabled idle | 342.3 | 6.9 | 118888 | 21224512 |
| AI-free | 342.5 | 6.9 | 116648 | 19626664 |

Release overhead is 8.14%, leaving 364,818 bytes under the 10% limit. The follow-up
added about 32 KB. The longest UI pump was 21 ms in the new test, which opens a form in
the designer, and 10 ms in the team test. All 105 test programs and groups passed, plus
27 AI tests with trust enforced, a full AI-free check, the strict check and the warning
baseline.

## A9. Inline assistance

- [x] Add separately enabled inline suggestions and contextual Ctrl+K actions
  in code and design views. Respect existing shortcuts and completion settings.

**Exit check.** Typing invalidates stale suggestions. Explicit acceptance is
undoable. Ordinary completion works with AI off and makes no AI requests.

### A9 design

`aiinline` owns everything: the approvals, one worker, one timer and the suggestion. The
editor calls it through three hooks that are nil while AI is off. An edit cancels the
request by signalling the worker, and the timer joins it once it has ended. The timer
exists only while a request waits or runs.

Keys were checked before binding any. In the editor `Ctrl+K` was already the first key
of a chord (comment, uncomment, fold, unfold) and is reserved from customisation, so
the AI keys are second keys that did nothing. `Ctrl+K`, `Ctrl+I` gives way to a command
that the user bound to `Ctrl+I`. In the designer `Ctrl+K` was unused. `Tab` and `Esc`
cannot be reassigned, and change meaning only while a suggestion is visible. Completion,
templates and parameter hints see keys first, and no suggestion starts or shows while
one is open.

The suggestion is painted by the editor's existing `onPaint`, so nimvcl did not change.
Commands in the menus only draft messages, which use A8 routing, A4 review and A5
proposals.

| Limit | Value |
|---|---|
| Pause before a request | 600 ms plus the completion delay |
| Distance between automatic requests | 3 s, one at a time |
| Automatic requests per approval | 200, not counted for local models |
| Context | 4 KiB before and 1 KiB after the caret, whole lines |
| Output | 512 tokens, 8 KiB, 12 lines |
| Failures in a row | 2 |

**Claude Code and Antigravity.** Starting them is not slow. The first protocol answer took
52–54 ms for Claude Code 2.1.358 and 69–76 ms for Antigravity 1.6.4, over six runs each,
in a sandbox without a network and without sending a prompt. That excludes sign-in,
session creation and the reply, which were not measured. They are limited to asking by
hand because every suggestion would run a whole agent with its own instructions, count
toward plan limits that NimRAD cannot see, have no output limit and leave a saved
conversation. Antigravity also sends each first message twice.

Limitations:

- Suggestions need a caret at the end of a line in a Nim file of up to 64 KiB.
- Typing discards the suggestion, even when the letter matches it.
- Lines after the first cover the code below and can run past the edge of the view.
- Reasoning models can spend the 512 tokens before answering, which counts as a failure.
- Text from an input method does not start an automatic request.
- Tests used a loopback server and a stand-in for Claude Code. The quality and delay of
  live models are untested, and so are Windows and macOS.

Decisions made during the work: Claude Code and Antigravity suggest only on request,
and a `/route` or profile edit ends the approval for typing only if it changes the terms
of the `inline` route.

Gemini Neon reviewed the diff, because the Codex reviewer was out of usage. Its verified
findings are fixed, and a second pass confirmed it. They include an approval that could carry over to another project
opened behind the dialog, a menu that reset the limit of 200 requests, a caret move that
did not cancel a waiting request, and a suggestion that outlived its closed tab. One
finding is left open: a sent file that contains a Markdown fence is shown with broken
formatting in **Show last suggestion request**, but with its full text.

### A9 measurements

A1 harness medians over five fresh processes, same Linux setup as above.

| Build | Startup (ms) | Idle CPU (ms/s) | Resident memory (KiB) | Release executable (bytes) |
|---|---:|---:|---:|---:|
| Standard, AI off | 327.0 | 6.4 | 116236 | 21305328 |
| Standard, enabled idle | 326.8 | 6.3 | 116936 | 21305328 |
| AI-free | 328.0 | 6.6 | 114660 | 19630760 |

Release overhead is 8.53%, leaving 288,508 bytes under the 10% limit for A10 and A11.
A9 added about 81 KB. The harness also checks that no suggestion worker or timer exists
when idle.

In a debug build, a key press took a median of 89 µs with suggestions while typing on and
88 µs with them off. One that cancels a running request took 121 µs at most. Preparing
the context of a 62 KB file took 4.4 ms in a release build, once per request after the
pause. The longest UI pump in the new test was between 11 and 12 ms in most runs, and
49 ms once.

All 106 test programs and groups passed, plus 26 AI tests with trust enforced, three
AI-free tests, both strict checks and the warning baseline. An earlier full run hung in
`tapijob`, because the fake provider looped forever when a client left before sending its
whole request. That fault was older than A9 and is fixed.

## A10. Visual feedback and application generation

- [x] Add approved image attachments, offscreen form inspection, sketch and
  screenshot to editable controls, and optional vision-assisted review.
- [x] Plan multi-form applications before generating navigation, persistence,
  validation, tests and documentation. Prefer composition and project-local
  extensions. Ask separately before changing external packages or nimvcl.

**Exit check.** From a sample mockup, produce a native customer form, review
its layout, build the approved application and run its tests. Verify the same
workflow can proceed from a text description without vision support.

`tests/taiapp.nim` runs the exit check twice through the full IDE, once from a mockup and
once from words. A stand-in for Claude Code gives the recorded answers. The plan makes a
storage unit with a test, a customer form with documentation, its save handler, a button on
the main form and the code that opens the new form. The real compiler builds the result, the
program starts and keeps running until the test ends it, and its own tests pass. What a live
model makes of a mockup was not tested.

### A10 design

- **New files** extend the existing path. `aiedits.captureNew` adds entries that must not
  exist, `changebatch` publishes them without replacing and removes them on undo, and
  `prepareTexts` adds the main file and project file to the same review. Orchestrated jobs
  use the same procedures and check new files in their worktree.
- **Pictures** live in `aiimage`. A body holds a placeholder until the worker sends it, so
  cost and size checks see the text, and a fixed reservation covers each picture.
- **Applications** live in `aiapp`, which only parses the plan and writes prompts. A step is
  a normal request with a fixed list of files.

| Limit | Value |
|---|---|
| Pictures | 3 per message, PNG or JPEG, up to 20 MB and 40 megapixels |
| Sent picture | 1568 pixels at most, 1.5 MB |
| Reservation per picture | 40,000 tokens |
| New files | 12 per change, 16 KiB each |
| Plan | 12 steps with 6 files each, 8 packages |

Limitations:

- The plan lives in memory. A new chat, another project, revoked trust or a restart ends it.
- A step changes either one existing form, or code and new files. Existing Markdown files
  cannot be edited, and orchestrated jobs cannot create forms.
- A main file without marker blocks is not changed. The review says so.
- The question about external code reads import lines. It is a reminder on top of the
  review and not a security boundary. NimRAD installs nothing and never changes nimvcl.
- NimRAD cannot find private text in a picture.
- On Windows a clipboard picture is decoded on the UI thread, because nimvcl offers it only
  as a finished image.
- Creation checks each folder just before it is used. Like every other write of the IDE, it
  does not hold folders open against a hostile program of the same user.
- Changing files through AI needs POSIX path checks, so it is not available on Windows.
- No live model saw a picture. Tests cover the four wire formats, a loopback server and a
  stand-in for Claude Code. Antigravity gets pictures only if it says that it accepts them.

Decisions made during the work, with the owner's delegation: the plan is approved once but
every step still asks, because a plan says nothing about the bytes that a step sends.
A new file is never applied automatically. Pictures always go to the model on show and need
a new approval each time. nimvcl did not change.

GPT-6.3 Astra reviewed the diff. All twelve findings were checked, and the fixes include an
undo that could race with another program, project file names and rejected text that were
sent without being shown, two crashes and clipboard pictures decoded on the UI thread.
A second pass found two gaps in the undo of new files, which are fixed as well.

### A10 measurements

A1 harness medians over five fresh processes, same Linux setup as above.

| Build | Startup (ms) | Idle CPU (ms/s) | Resident memory (KiB) | Release executable (bytes) |
|---|---:|---:|---:|---:|
| Standard, AI off | 315.8 | 6.1 | 116288 | 21504632 |
| Standard, enabled idle | 317.4 | 5.8 | 117332 | 21504632 |
| AI-free | 316.0 | 6.0 | 115004 | 19634912 |

Release overhead is 9.52%, leaving 93,771 bytes under the 10% limit for A11. A10 added
about 199 KB, more than the 120 KB aimed for. Most of it is code for new files, the plan and
the dialogs. Keeping the encoded picture for the preview avoided linking a Base64 decoder,
which saved about 10 KB. Preparing a picture was not timed. It runs on a worker, except for
painting a form and the Windows clipboard.

All 108 test programs and groups passed, plus 28 test programs with trust enforced, three
AI-free tests, both strict checks and the warning baseline, which is one lower.

One full run before that failed in `taiinline`. The fake provider hung up on clients that
needed over 3 seconds to send a request, which happens when every core is busy. It now waits
30 seconds. A letter now also has 1 second instead of 250 ms to reach the text and count as
typing. With 40 busy loops and low priority the test can still fail, because a wait in it
is shorter than the machine needs.

## A11. Performance and advanced automation

- [ ] Profile long conversations, large projects, concurrent tasks and repeated
  enable/disable cycles. Optimise measured bottlenecks. Revisit retrieval and
  advanced workflows against real failures and cost data.
- [ ] Verify accessibility, keyboard-only use, high DPI, process cleanup and
  recovery on target desktops. Publish the measured overhead and limitations.

**Exit check.** Compare both build variants and enabled idle and active states
against A1. Demonstrate bounded memory and queues under sustained output,
responsive cancellation and no orphaned workers after repeated shutdowns.

The exit check passes on Linux with fakes and recorded replies. Both boxes above stay open,
because part of each needs a person or an account. No failures or costs from real use exist
yet to revisit retrieval with, and nobody has tried Windows, macOS, a real high-DPI desktop
or a screen reader.

### A11 results

`tests/taiload.nim` measures load, shutdown and disabling. `tests/taiaccess.nim` checks names,
Tab order, keyboard-only use, focus and layout at 1x, 1.5x and 2x. `tests/taiteam.nim` also
stops two agents twelve times. The numbers below are from a release build on the A1 machine.

| Case | Result |
|---|---|
| 4 MiB reply without a pause | Shown in 2.1 s. The transcript keeps 256 KiB and memory grew 24 MB |
| UI pump during that reply | Median 1.2 ms, 99th percentile 14.1 ms, longest 14.4 ms |
| Stop during that reply | Median 2.2 ms, longest 2.4 ms |
| Chat of 600 turns | 2.3 ms per turn early, 2.2 ms at the end |
| Disabled 60 times during a request | 2.8 ms at most. Threads stay at 14, open files at 20, memory level after 20 |
| Two agents stopped 12 times | 19 ms at most in a debug build, nothing left running |
| Project with 5,000 files | List 1.1 ms, search 6.8 ms, symbol 11.2 ms, references 8.9 ms |
| Close, exit, SIGTERM and SIGKILL during a request | 24 of 24 left no process |

Replies wait in a queue of 16 entries per request, and a full queue makes the worker wait.
Rendering a stream was not optimised, because the longest pump stays within one frame at
60 Hz. The UI thread is busy for about 80% of the time during such a flood. In a debug
build a pump near the transcript limit takes about 100 ms.

Defects that the measurements and two reviews found, all fixed:

- `curl` and Claude Code could outlive a NimRAD that crashed, was killed or quit during a
  request. On Linux they now end with it, through `setpriv`. Requests also stop after 11 minutes.
- Undo in the designer crashed after **Replace in Files** changed only closed files. This
  also affected users without AI.
- A trial worktree with staged edits could be removed as if it were unchanged.
- **Check…** did not run a proposed test, and kept running after trust ended.
- Trust, the project or the chat could change behind a question, and the old answer still
  counted. A finished proposal could open its review over another dialog.
- Two Antigravity programs could share its private folder. NimRAD now runs one at a time.
- Some chat controls had no name, and Stop lost the keyboard focus.

Limitations:

- **No live model or paid service was ever used**, for any provider, by the project's tests.
- Without `setpriv`, and on macOS and Windows, a crash can leave `curl` running for up to
  11 minutes and Claude Code until it notices its closed input.
- Programs started by a build or test in a worktree check can outlive a crash of NimRAD, as
  with any other build in the IDE.
- The names of controls were checked in code, not with a screen reader.
- CI has no Bubblewrap, so the tests of the offline agent and Antigravity skip the sandbox
  there. They pass locally, where it is installed.
- On Windows only the automated tests in CI ran. Most AI tests need Linux or macOS and skip there.
- Commits `68c3353`, `d1604c5` and `fd5b8b1` do not compile on their own, because a fix was
  split wrongly. `53367f3`, the next one, does. Skip them with `git bisect skip`.

GPT-6.3 Astra reviewed files, processes, trust and the AI-free build, and Gemini Neon reviewed
consent, lifecycle and orchestration. Astra then reviewed the fixes and found four more defects.
Those last fixes have tests, except for the case that the timer cannot start. A final check
found nothing left in them. It noted one change that also applies with AI off, also in AI-free
builds: the text view of a form keeps its undo history while the form is unchanged. That is
kept, because joint undo of form and code needs it and undoing there only makes a pending edit.

### A11 measurements

A1 harness medians over seven interleaved runs. `main` is `5b4da73`, the baseline of A1, built
and run again beside the others, so both columns of a comparison share the same conditions.

| Build | Startup (ms) | Idle CPU (ms/s) | Resident memory (KiB) |
|---|---:|---:|---:|
| `main` before AI, debug | 329.9 | 6.9 | 115012 |
| AI-free, debug | 329.6 | 6.9 | 116912 |
| Standard, AI off, debug | 331.5 | 6.9 | 118788 |
| Standard, enabled idle, debug | 341.2 | 6.7 | 119780 |
| AI-free, release | 133.8 | 4.3 | 108112 |
| Standard, AI off, release | 134.9 | 4.2 | 108988 |
| Standard, enabled idle, release | 133.4 | 4.7 | 109572 |

Compared with `main`, startup rose 3.4% at most, memory 4.1% at most and idle CPU not
measurably. All are below the A1 limits. The harness finds no AI worker or timer when idle.

| Release executable | Bytes |
|---|---:|
| `main` before AI | 19605296 |
| AI-free | 19634912 |
| Standard | 21520784 |

The AI features add 9.60%, which leaves 77,619 bytes under the 10% limit.

All 110 test programs and groups passed, plus 32 programs with trust enforced, five AI-free
tests, both strict checks and the warning baseline.

## A12. Three modes and planning

Live use showed that five modes were hard to tell apart, and that Plan was only Ask with
another name. The [design](design-ai.md#interaction-and-sessions-q6-q10-q1923-q3942) has the details.

### 12A. Ask, Plan and Edit

- [x] Offer Ask, Plan and Edit in this order, each with a one-line hint. Edit is the default
  and takes over Chat and Design. The **AI Design** commands use Edit.
- [x] Until 12B is done, leave Plan out of the list and keep `/app` and `/step` as they are.
- [x] Remove the option to skip the review once.
- [x] Offer **Do it in Edit** when a message in Ask wants a change, without retyping it.
- [x] Keep the instructions of Ask and Edit as Markdown files that are built into the program.
- [x] Keep saved profiles, routes and conversations that name an old mode working.

**Result of 12A.** All 110 test programs pass. `ide_editing` missed a 12 s completion wait in
the parallel run and passed when run again. The trust-enforced AI tests, the warnings check and
the AI-free build pass too. The release executable is 21,535,248 bytes, 9.68% over the AI-free
one, so 63 KB are left. No live provider was used.

### Settings in the Options dialog

- [x] Move the settings from the chat to an AI page in Tools > Options, with the opt-in switch.
- [x] Remember the spending limit, and hide it for subscriptions.
- [x] Show the 5-hour and weekly usage of a Claude plan in the chat.
- [ ] Add lists for profiles and routes, and the options for suggestions.

### 12B. Questions and the plan card

- [x] Write the instructions of Plan as a third file.
- [x] Ask only when needed, up to five questions at a time with recommended answers. Add
  **Use recommendations** and **Grill me**.
- [x] Show the plan as a card that the user can edit. Offer **Plan it first** in Ask.
- [x] Save plans with the conversation. Add **Save to project**.

### 12C. From Plan to Edit and back

- [x] Add **Start in Edit** and the checklist with **Next step**, **Skip** and **Back to Plan**.
- [x] Send each step the plan and its files only. Allow a different model and provider.
- [x] Turn `/app` and `/step` into shortcuts for the same flow.
- [x] Add the user's own instructions for each mode, from `ai/modes` beside the settings.

**Exit check.** With offline agents, one request goes from Ask to Edit without retyping. Another
is planned by one provider, built by a second, replanned halfway, continued after a restart and
undone step by step. A plan cannot change a file, and an edited or saved plan grants nothing.
The user has done both once with a live model.

**Result of 12B and 12C.** All 112 test programs pass, `taiantigravity` after its expectation was
updated: going back to attachments that **Allow chat** already covers no longer asks again. The
trust-enforced AI tests, the warnings check and the AI-free build pass. `tests/taiplan.nim` runs
the exit check with offline agents, except for the part with a live model. The release executable
is 21,674,096 bytes, 10.39% over the AI-free one.

With 12A and the settings page the release executable is 21,566,112 bytes, 9.84% over the AI-free
one. The user raised the limit to 12% on 29 December 2026 for Plan mode. An optimisation run
follows after A12 and should bring the share down again.

## Where changes belong

Keep provider logic, permissions, orchestration, snapshots and project policy
in NimRAD. First test existing nimvcl docking, text rendering, property metadata,
designer operations and offscreen rendering. Possible gaps include efficient
streaming text, access to component schemas without instantiation and isolated
preview rendering. Demonstrate a gap with a small test before adding a general
nimvcl API. Ship and pin any required nimvcl release before the dependent
NimRAD release. No AI provider dependency belongs in generated applications.
