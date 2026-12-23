# NimRAD and nimvcl execution plan

Baseline 22 December 2026, NimRAD 0.12.2 and nimvcl 0.9.3. This plan groups the two reviews by user outcome. The active [IDE roadmap](roadmap.md) and [framework roadmap](https://github.com/Vyrnexis/nimvcl/blob/main/docs/dev/roadmap.md) retain the longer-term feature backlog. Numbers are developer hours and materially changed lines, including tests and documentation. Re-estimate after each milestone using the actual diff. Do not add overlapping GUI and framework estimates.

## 1. Restore reliable controls and project boundaries

| Owner | Work | Acceptance | Hours | Lines |
|---|---|---|---:|---:|
| nimvcl | V1 inspector header and V2 toolbar overflow | At 194 px sorting does not switch tabs. Choose all three editor modes from overflow. Check focus after resizing. | 12–21 | 205–395 |
| nimvcl | V3 popup sizing and V4 empty picture conversion | Preserve requested logical dimensions at 1×, 1.25× and 2×. A cleared picture emits nil and a real path still loads. | 8–14 | 135–265 |
| nimvcl | V5 configurable long-line guard from the roadmap | Bound token creation for a dense 1 MiB line. Test multiline state, UTF-8, direct rendering and edits below the limit. | 6–11 | 100–200 |
| NimRAD | C1–C3 terminal submission, private storage and deletion | Run and Enter agree. Project B never inherits A's pending command. New history is private on POSIX. Count one deletion once and report failures. | 10–17 | 170–330 |
| NimRAD | C4–C5 process shutdown and settings migration | Stop LSP before the last process cleanup. Preserve the destination on failed migration. Check lifecycle and settings suites. | 8–15 | 115–255 |

The first cut is 44–78 hours and 725–1,445 lines. Use patch versions 0.9.4 and 0.12.3 if changes stay compatible. Prepare independent IDE fixes locally. Ship the framework first. Validate the IDE against the released dependency before publishing it. Keep commits atomic and preserve the local review reports outside the release.

### First implementation checkpoint

The branches include V1–V5 and C1–C5, the compact view switch and empty palette state from milestone 2, and corrections to designer and IDE documentation. Keep the remaining Tests panel and discovery changes together. The keyboard and screen reader checks still need a desktop session.

| Compared with baseline | Source added / removed | Tests added / removed | Docs and metadata added / removed |
|---|---:|---:|---:|
| nimvcl through `cb0380e` | 453 / 62 | 568 / 6 | 54 / 10 |
| NimRAD through `14e7647` | 224 / 49 | 255 / 11 | 100 / 17 |

The branches added 1,654 lines and removed 155 before this checkpoint and the IDE version bump. Tests account for 823 additions, including custom highlighters, incremental edits, keyboard overflow and history failures. Estimate regression tests separately for later milestones. The original hours are planning estimates.

## 2. Compact IDE and accessibility

1. Recheck the desktop and compact captures with the released toolkit. Keep the view switch accessible before secondary build information. Collapse empty Tests details and leave at least three tree rows. Distinguish discovery, failure and no matches. Handle C7 with an explicit pending operation and cancel on project close. Budget 18–31 hours and 290–560 lines for the toolbar, Tests and discovery before deducting work already provided by V2.
2. Fix Options wrapping, keyboard focus, palette empty state, build details and clipped labels. Coordinate V6 and V15 with IDE keyboard navigation. Verify the accessibility snapshot, then Orca on Linux. Reuse existing draggable columns. Only introduce V14 per-pane sizing if another application demonstrates the same need.
3. Trial first-run guidance, temporary Split focus, Code layout and independent preview backgrounds without changing saved layouts or form bytes. Test at 1024×720 and 1360×860 with larger fonts and long translated labels. Check V12 showcase reflow at 860×600 and V13 theme boundaries in both modes. Preserve manual layouts and existing shortcuts.

### Milestone 2 implementation checkpoint

- 2A covers compact Tests details, discovery states and cancellation on close.
- 2B adds keyboard panel navigation, Options and Messages changes, inspector
  hints and an opt-in Linux AT-SPI bridge. A live Orca session is still due.
- 2C adds starter guidance, temporary Split focus, reversible Code Layout,
  tree hints and independent designer preview themes. Keep the workspace
  changes opt-in. Compact and desktop captures were checked offscreen,
  including a desktop run at 125% font size with a long translated tree label.
  At 1024×720 the form can still scroll with the side docks open. Focus Mode
  releases the full editor width.
- The 2C framework branch adds 404 lines and removes 4, including 303 new
  test lines. The corresponding IDE changes before this checkpoint add 711
  lines and remove 26, including 418 new test lines. Allow for GUI harnesses
  and failure-path tests when estimating milestone 3.

## 3. Platform reliability and maintenance

- Reproduce V7 timer reuse and V8 late wakeups with controlled callbacks before changing synchronization. Escalate confirmed lost events or teardown failures ahead of feature work. Cover V9 renderer ownership and V10 allocation retry with close/reopen and forced failures. Include V16 calibration and damage checks with renderer tests. Test V11 native dialog allocation failure independently.
- Add compiler warning baselines per repository (V17 and C6), deduplicate by location and clean ProveInit paths first (V18). Keep the Nimony port separate. Add V20 generated example checks and release coverage. Verify docs against the property registry and generated examples (V19).
- Test Linux D-Bus and nested dmon changes, then real Windows and macOS input, scaling, popup, clipboard, terminal, file watching and process exit. Track hardware-specific results separately from offscreen checks.

### 3C checkpoint

The [quality checks](quality.md) compare warnings per module and category
on Linux with Nim 2.4.4. Deduplicating before and after the first pass gives
the following counts.

| Scope | All warnings before | After | ProveInit before | After |
|---|---:|---:|---:|---:|
| nimvcl, six entry points | 1,042 | 955 | 205 | 166 |
| NimRAD, IDE entry point | 1,551 | 1,377 | 312 | 268 |

Explicit sequence results across 21 framework modules removed 87 diagnostics
with 39 initializers. That ratio applies to this sample only. Review remaining
paths individually, especially ownership and early exits. The IDE pass covers
project loading, build profiles and file operations. Keep lowering the baselines
with each cleanup.

Linux checks cover a private D-Bus tray host, an invalid menu request,
notification subscription failure and writes in a new nested directory.
The generator produced 65 component pages and 130 type-checked examples.
Real Windows and macOS device checks, physical DPI transitions and live screen
reader checks remain separate from headless CI.

## 4. Paired roadmap sessions

| Framework first | IDE follow-up | Boundary |
|---|---|---|
| Shortcut profiles and conflict validation | keybindings.json, reset and unbind | Coordinate with keyboard navigation. Keep keyboard hints separate. |
| JSON, XML/HTML and CSS highlighters | File association and preview | Reuse V5. Toast notifications have a separate accessibility contract. |
| Frame references and overrides | Live insertion, edit and revert | Require NIF round trips. Scope custom control placeholders separately. |
| DataModule and reference resolution | Nonvisual designer and picker | Require cross-unit loading and lifetime tests. |
| AnchorSides | Visual anchor editor | Validate cycles and persistence independently from ordinary dock resizing. |
| Each new control family | Palette, icons, imports and designer support | Require registration, reference examples, light/dark previews and tests per family. |

Keep drag/drop, clipboard formats, binding, validation, printing, vector graphics, native bridges and RTL in separate framework sessions. Keep terminal modes, bounded Git and scroll restoration, CLI IPC, Lock Controls and tab order, templates, packaging, symbols, translation extraction, debugger and AI milestones in dedicated IDE sessions. Share test fixtures when useful. Revisit priorities after each release.

## Release timing

Milestone 1 shipped as nimvcl v0.9.4 and NimRAD v0.12.3. Keep both package
versions and release tags unchanged throughout the remaining milestones.
Use feature branches and CI for intermediate changes. Defer the following
release checklist until all milestones are complete.

## Release checklist

At final release run targeted tests, full scripts/test.sh with SDL offscreen and software, then review diffs and release metadata. Push the framework branch, open its PR, require Linux green, merge without squash and tag. Update the IDE package range, CI pin, status, changelog and affected generated symbols. Repeat the tests and PR process on the IDE. Record the release tags and remaining device checks here.
