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

A1 handles cancellation synchronously. Frame timing during output
and transport cancellation latency need the panel and agent in A2.

## A2. Native chat and ACP

- [ ] Add the dockable panel, keyboard navigation, streaming text, code blocks,
  activity, Stop, model picker and advertised reasoning controls. Discover
  local agents on demand and support a custom executable and arguments.
- [ ] Establish folder trust, explicit launch consent, restricted agent access
  and credential isolation before connecting. Start with Ask and Plan.
  Publish tested adapter versions, authentication and limitations.

**Exit check.** A fake stdio agent advertises different effort levels for two
models. Switching refreshes the picker. A restricted chat cannot change a
workspace or run commands. A hung agent can be stopped without freezing the IDE.

## A3. Project context and read-only MCP

- [ ] Add the context inspector, references, unsaved snapshots, symbols,
  diagnostics, form schemas and sensitive-file exclusions. Measure retrieval
  quality before considering an optional semantic index.
- [ ] Share read tools between the IDE and a separately authorised local MCP
  client. Bind each grant to the selected client, project and session.

**Exit check.** A client reads an unsaved selection and resolves its symbols.
Ignored files, symlink escapes, unauthorised clients and access after a trust
change or project switch are denied. No write tools are available yet.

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
