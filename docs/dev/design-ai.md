# Opt-in AI integration for NimRAD

The design that the AI integration follows. The feature is optional and off by default.
See the [delivery roadmap](roadmap-ai.md) for milestones and release checks.
Q48 sets the development order. All eleven phases stay on a dedicated
integration branch until the complete feature passes the
[final merge checks](roadmap-ai.md#branch-and-merge-policy). Users of `main`
receive the full integration in one merge.

**AI is off by default, including after an upgrade.** A user can build, design,
edit and test Nim programs without enabling AI, installing an agent or
creating an account. The main use case for enabling it is working with a live
nimvcl form and its Nim code together.

## Enabling and disabling AI (Q34, Q43, Q47)

| State | Observable behaviour |
|---|---|
| AI-free build | A compile-time option excludes AI modules, dependencies, resources and settings UI. Existing projects and layouts still open. |
| Standard build, off | Only an **Enable AI integration** preference in Tools > Options is available. No AI commands, panel, shortcuts, restored tabs, provider probes, credential reads, skills scans, workers, listeners, network activity or AI storage. |
| Enabled, idle | Native UI is available. No background agent, polling, model request or active AI worker. A saved conversation can be read locally. |
| Active | A user action starts only the required work. Show the destination, context, activity, approvals and Stop control. Release workers and child processes when work ends. |

Keep the opt-in bit in the user's existing IDE preferences. Missing or invalid
means off. No project, model installation, environment variable, restored session
or external client can grant consent. Check the preference before loading AI
configuration. Enabling alone sends nothing. Opening provider setup can discover
installed executables locally. Launch or authenticate only on an explicit connect
or request. External MCP access and automatic inline requests need separate opt-ins.

The settings of AI Chat are on the AI page of Tools > Options. They are the chat's own controls,
which move into the dialog while it is open, so no state exists twice. Connecting, signing in and
storing a key act at once. OK keeps the limits and Cancel brings the old ones back.

Turning AI off immediately blocks new work, revokes tool access, cancels requests
and queued tasks, stops owned processes, discards late events and removes AI UI
and bindings. Preserve accepted edits. Offer explicit deletion of local history
and memory. Disabling cannot recall data already sent to a provider.

## What working with a form looks like (Q1–4, Q24–33)

A user selects a customer form with unsaved changes and asks for an email field,
validation and a Save handler. NimRAD shows the selected form and relevant Nim
symbols in the context inspector. The agent proposes controls and a handler
against that snapshot. The user compares the two renders and the Nim diff,
refines the placement, accepts the related edits together and runs a build.
One Undo restores the original unsaved form and code.

1. **Describe the live design.** Use the Tool Palette and Object Inspector's
   component registrations and published metadata. Include parent constraints,
   align, anchors, margins, padding, tab order, events and signatures. Account
   for frames, inherited forms, overrides and project-defined controls. Cache
   schemas by registration version. Never instantiate arbitrary project code
   just to discover properties.
2. **Propose a complete native NIF form or structured edits.** Resolve operations
   against stable targets in a versioned snapshot. Preserve custom properties,
   existing handlers and unrelated code. Check names, classes, parents, property
   types, event bindings and handler resolution against the proposed unit.
   Report unsupported constructs without silently removing them.
3. **Validate before mutation.** Parse and check data away from the UI thread.
   Use the IDE thread for live controls and isolated preview surfaces. Check
   overlap, clipping, alignment, resizing, focus order, labels and contrast
   locally first. Test representative sizes and both themes. Return actionable
   diagnostics for a bounded revision or let the user refine the proposal.
4. **Review together.** Show current and proposed forms side by side, component
   and property changes, and the code diff. Group dependent edits such as a
   button and its new handler. Revalidate after partial acceptance. Apply only
   the reviewed result through the designer and coordinated editor history.
5. **Verify.** Offer permission-checked builds and tests. A Fix action in
   Messages can feed relevant diagnostics into a bounded repair cycle. Stop
   on success, cancellation, budget exhaustion or lack of progress.

**Design review** runs independently of editing. Group findings by layout,
accessibility, resizing, consistency, naming, handlers and runtime risk in
Messages. Navigate to the affected control and offer a separate fix proposal.
Selected controls support layout, validation, naming, accessibility, handler
generation, explanation and free-form instructions.

**Optional visual input** includes screenshots, sketches, wireframes and mockups.
Preview the exact image before sharing it with a vision-capable model. A rendered
form may expose live data. Prefer sample data. Produce editable native controls.
For a missing component, try composition, a reusable project component, then a
separate package. Changing nimvcl or proposing an upstream contribution requires
explicit approval.

Pictures are decoded, scaled and encoded again on a worker, so the bytes on show are the
bytes that are sent and carry no metadata. Text in a picture is untrusted data. A model gets
pictures only if its provider, or else the user, says that it accepts them.

**Whole applications** start with a reviewable plan for forms, navigation,
storage, dependencies, business logic, configuration, tests and documentation.
Show the files and commands involved before implementing in verifiable steps.
See [Plan and the way back to Edit](#plan-and-the-way-back-to-edit).

**New files** use the same proposal, review, change set and undo as edits. An entry says
that the file must not exist, and publishing refuses a name that was taken meanwhile. Files
that depend on each other, with the project registration, are applied together or not at all.

**Scope decision Q31.** Target Nim today and keep future Nimony support in view.
The sole form format for AI is native NIF (`.nif`). Exclude foreign RAD imports,
Pascal translation, legacy form writers and converter dependencies. Retiring
the current `.nfm` converter is [separate work](roadmap.md#project--delivery-workflows).

## Interaction and sessions (Q6, Q10, Q19–23, Q39–42)

Use a native dockable chat panel with project conversations, streaming Markdown,
highlighted code, collapsible tool output, progress, approvals, task lists and
changed files. Keep provider, model, reasoning, mode and permissions visible by
the composer. Show keyboard-accessible actions for steering, queuing, answering
questions, pausing, resuming and cancelling individual tasks or the whole run.
Hide unsupported controls and explain unavailable actions. Bind Ctrl+K in the
editor and designer only when enabled and available in the user's keymap.

Three modes say what may happen, not which part of NimRAD does it. They are listed in this
order. NimRAD chooses the form or the code review from the proposal itself.

| Mode | Hint in the list | What it does |
|---|---|---|
| Ask | Answers only. Changes nothing. | Explains, reviews and suggests, with code to copy if that helps |
| Plan | Decide what to do. Changes nothing. | Reads the project, asks what it must know and writes a plan for Edit |
| Edit (default) | Changes code or forms. You review everything. | Answers questions too, and proposes changes to Nim sources, forms and new files |

These replace Ask, Plan, Edit, Design and Chat. Edit takes over Chat and Design. The **AI
Design** commands of the designer stay and use Edit. The option to skip the review once goes
away, so every change is reviewed without exception.

**A change requested in Ask** is not made. The answer says briefly what would change, and the
chat offers **Do it in Edit** and **Plan it first**. Either one switches the mode and sends the
same message again with the same context, under the normal approval. The model can only ask for
this offer. It cannot switch the mode, and asking gives it no access.

Without a choice of the user, a message takes along what is open: the form in the
designer with its unit, or the active file. The approval names it, the user can remove
it, and exploration replaces it. A file that AI may not read is left out.

Each mode has its own instructions, kept as `ask.md`, `plan.md` and `edit.md` in the source
and built into the program. They say how to work, and Edit adds the reply format that NimRAD
can review. A user can later add to them with files of the same names in `ai/modes` beside the
settings. These are added to the built-in text, never put in its place, and the approval names
them. Like all text, they grant nothing. NimRAD itself keeps Ask and Plan from changing files.
A skill is separate: it adds knowledge for one task and works in any mode.

The model and effort stay as the user picked them when the mode changes. Any mode works with
any model. Inline completion has its own light model.

**Read-only and review before applying** are the only two ways to work. Nothing is applied
without a review. A mode or profile cannot widen a permission. Inline completion is separately enabled,
cancellable and subordinate to normal editor completion. Discard stale results.

Profiles combine instructions, preferred model and effort, permitted tools,
skills and test expectations. Discover compatible `AGENTS.md` and `SKILL.md`
files in trusted projects and user-selected skill directories. Show sources,
conflicts and activation in a skills manager. Use the same mechanism for
Markdown workflows and slash commands such as `/plan`, `/grill-me`, `/review`,
`/design`, `/test`, `/debug`, `/commit` and `/release`. Commands still require
normal approvals. Provide local `/compact` and `/clear` actions.

Keep multiple local conversations per project, associated with a branch or
worktree where relevant. Support search, resume, fork from a message, Markdown
export and deletion. Switching providers requires review of the context being
transferred. Start a fresh session with an approved summary if native resume is
unavailable. A private session writes no NimRAD transcript or durable memory.
Explain provider retention separately. Recovery of accepted file changes follows
normal IDE policy.

Memory has three scopes. Keep temporary decisions in the session. Save explicit
user-approved facts in editable project or personal Markdown. Never promote a
conversation to permanent instructions automatically.

### Plan and the way back to Edit

Plan decides what to do and Edit does it. Plan never proposes a change to a file.

1. **Read first.** With **Explore project** on, the model reads what it needs, so that it does
   not ask what the code already answers. Otherwise it has the attached files only.
2. **Ask when it matters.** It asks only what would change the plan, up to five questions at a
   time, each with a recommended answer. The user picks an answer, types one or chooses **Use
   your recommendations**. A small job may need no question. **Grill me** asks for a thorough
   interview, one decision after another, until nothing important is open. The user can end it
   at any time and gets a plan from the answers so far.
3. **Show the plan** as a card with the goal, the decisions, the steps, the files of each step
   and how to check the result. The user can edit it or ask for changes.
4. **Start in Edit** switches the mode and shows the steps as a checklist above the message box.

One model writes the plan. Several would cost more and leave plans to merge. Orchestration
belongs to the work itself. A plan may later suggest a route for each step, which the user sees
and can change.

In Edit, each step is a normal request, limited to the files that the plan names for it, with
its own approval, review and undo. It carries the plan, the current step and the current text of
its files, not the planning conversation. That saves tokens and lets another provider do the
work. NimRAD stops after every step, because the next one builds on what was accepted. An
accepted step is ticked off. **Next step**, **Skip** and **Back to Plan** are buttons, and
Undo makes its step open again.

**Back to Plan** keeps the finished steps and plans only the rest. It sends the plan, what was
done and what the user says went wrong.

The questions and the plan are data that NimRAD checks. They grant nothing. An external package
or a change to nimvcl still needs its own answer from the user. A plan works the same for a new
application and for a change to an existing project, so `/app` and `/step` become shortcuts for
Plan and for the next step.

A plan is saved with its conversation, including the answers and finished steps, and can be
continued after a restart. Files may have changed by then, so a step checks them again. A
private conversation saves nothing. **Save to project** writes the plan as a new Markdown file
after showing it. NimRAD never reads that file as permission.

## Provider boundary and IDE tools (Q2, Q5, Q7, Q17–18, Q44–46)

Keep provider-specific details behind a small `AgentBackend` contract. Start
a request with an immutable context snapshot and policy, cancel by request ID
and deliver typed events for text, tool calls, approval, proposals, usage,
errors and completion. Tag events by session and request. End each request once.
A scripted backend exercises the same path offline.

| Path | Responsibility |
|---|---|
| Agent Client Protocol (ACP) | Launch an approved external command over stdio. The agent owns sign-in. Target Claude, Codex and Gemini or Antigravity through compatible adapters, plus user-configured commands. Verify subscription eligibility per adapter. |
| Direct API | Start with OpenAI-compatible endpoints, including compatible local Ollama and LM Studio servers. Add Anthropic Messages and Gemini support. Use the platform credential store or environment variables for keys. |
| Model Context Protocol (MCP) | Expose permitted NimRAD tools to an agent. Separately authorised external clients such as T3 Code may connect to a selected running IDE instance. |

Support multiple configured providers. Display authentication method, billing
source, model and actual capabilities. Discover models and supported reasoning
values per selection. Use ACP `thought_level` when advertised. Respect provider
defaults, refresh choices on model change and omit unsupported settings. Never
hardcode model IDs or equate effort labels across providers.

Define each tool once. Direct providers receive matching tool definitions.
ACP agents can use a session-scoped MCP bridge. Prefer local stdio with explicit
client and workspace binding, revocable access and no public listener. External
access ends on disconnect, project switch, trust revocation or disable.

| Tools | IDE source and effect |
|---|---|
| `get_selection`, `read_symbol`, `find_references`, `get_diagnostics` | Current buffers, LSP or nimsuggest, symbol index and Messages |
| `get_form`, `component_schema`, `render_form` | Snapshot the live designer, describe registered controls or return an approved preview |
| `edit_code`, `apply_form` | Stage versioned proposals through the same review and permission checks as the UI |
| `build_project`, `run_tests` | Use the existing build and test controllers with cancellation and bounded output |

Start retrieval with selection, open buffers, symbol lookup, ordinary text
search and diagnostic locations. Support `@file`, `@symbol`, `@form` and
`@diagnostics`. Let users inspect, add and exclude context before sending.
Prefer unsaved snapshots over stale disk text. Reuse unchanged context when
supported, bound tool output and summarise long sessions visibly. Consider
optional embeddings only after measuring retrieval failures.

Use NIF for AI configuration, agent profiles, routing rules and session metadata.
Keep bounded, append-friendly transcripts in user-local storage. Use Markdown
for portable instructions and JSON where protocols require it. Keep prompts,
credentials and transcripts out of project files and diagnostic logs.

## Routing and delegation (Q8–16)

NimRAD owns routing. **Auto** is the default execution strategy after opt-in.
**Single agent** pins execution to one agent. **Orchestrated** uses a configured
coordinator and eligible specialists. Execution strategy is independent of
permission level. A single configured model must suffice for ordinary use.

1. Honour a manual selection. Otherwise classify clear tasks locally using
   user rules. For uncertain work, allow a lightweight classifier within budget.
2. Match required capabilities, task fit, permitted billing source, available
   quota and user preferences. Avoid an orchestration call for routine work.
3. Escalate only on evidence such as failed verification, within retry, cost,
   time and concurrency limits. Ask before switching to a more expensive billing
   source. Stop and explain when no authorised route remains.
4. Show each task's owner, effort, reason for routing, status, output and usage.
   Let the user inspect, cancel, pause where supported or reassign pending work.
   Bound delegation depth and propagate cancellation and permission limits.

Example preferences, applicable only when the user has those models and levels:

| Request | Route |
|---|---|
| Bump a version | Helium Low directly. Review the diff and verify metadata. |
| Explore symbols or generate tests | Helium Low for lookup, Medium for tests. |
| Design a form and implement storage | Neon Medium may coordinate design and delegate a bounded storage task to Helium High. |
| Investigate repeated failures | Escalate effort or request a configured debugging specialist. Use independent review for risky changes. |

Share read-only exploration. Permit disjoint small writes in a shared workspace.
Use isolated Git worktrees for independent writers when available. Identify
the starting commit and account for unsaved changes explicitly. Otherwise run
writes sequentially. Review each diff, resolve conflicts and test the combined
result before integration. Preserve unfinished work on cancellation.

**Consent.** A routed single request has its own approval, naming the route, and
starts a separate conversation. An orchestrated job is approved once as a whole.
The dialog lists every seat (role, profile, model, effort, destination, billing
source) and the limits on tasks, requests, retries, concurrency, time and money.
The coordinator's plan can only name those seats and the attached files. With
Explore project on, the dialog says that it can also choose other Nim files of the
project, and each goes through the same checks as an attachment. Its output
confers nothing else. Allow chat covers neither. A classifier can be allowed for
the rest of the chat, because it gets only the message and its answer is only a
route. A missing model, connection or price stops the request, or leaves that seat
out of the job with a note in the dialog. Nothing falls back.

**Edits by several agents** are staged in memory on one snapshot of the attached
files, not in the working copy or in one worktree per agent. Tasks that share a
file run in plan order, each on the previous result. The combined text goes
through the normal review as one change with one checkpoint. A worktree is made
only to build and test that combined text. It starts from HEAD plus the user's
uncommitted files. NimRAD records what it wrote there, and deletes a worktree with
any other change only after asking.

Track session and project tokens, context remaining, estimated costs and
subscription limits when available. A spending limit in dollars is only for services billed by
use. For a Claude plan, NimRAD asks Claude Code for the 5-hour and weekly usage after connecting
and after each reply. Claude Code calls that request experimental, so a missing or unknown answer
changes nothing else. Antigravity offers no supported way to read its quota. Label estimates and unknowns. Enforce
configured budgets across descendants. When a hard cap cannot be verified,
pause for a decision before incurring unknown charges.

## Trust, privacy and recovery (Q34–38)

Reuse [folder trust](modules.md). Recheck trust and scope at execution time,
including for subagents, MCP, slash commands and builds. Untrusted projects
cannot start agents, run tools, activate project instructions or supply automatic
context. Users can still draft a question without project context.

| Operation in a trusted project | Default |
|---|---|
| Read in-scope project files | Allow subject to exclusions and context visibility |
| Modify code or forms | Review before applying |
| Build or test | Ask initially for the scoped action |
| Run arbitrary commands, install dependencies, access outside the project, delete files, commit or push | Ask explicitly for the operation and target |

In Chat, Ask and Plan, allow the user to approve ordinary follow-ups within a
single live subscription conversation. Bind approval to the trusted project,
program, billing source, model, effort, mode, privacy and exact attachments.
New chat ends that grant. Always preview transfers from local history, memory
and instructions. Follow-up consent never grants permission to apply a change.
When the user enables Explore project and approves chat-wide reads, each new
question can request fresh project data within the same scope. Keep the native
program's file and execution tools disabled. Resolve references through the
IDE's read policy and show what was requested.

**Explore project is remembered per project** by an empty file beside the user's
settings, named after a hash of the project path. Only the user's own click writes
it, so nothing inside a project can enable it. Switching it off removes it, and so
does losing trust in the open project while AI is on. It never replaces the
approval at the start of each chat, which names the reads and the changes.

**Changes to files the AI found.** In Chat and Edit it may propose changes to any
Nim file or form that it read during the same question. NimRAD records each read with
the state of that file. At the reply it refuses a path that was not read or that has
changed since, captures the rest like an attachment and always shows the review.

**Inline suggestions have two approvals of their own**, one for asking by hand and one
for sending while the user types. Both live in memory, belong to one project and cover
exact terms: route, destination, billing source, model, effort, output limit, prices and
budget. NimRAD compares the terms before every request. They never use the chat's approval,
and an inline request leaves the chat's session and billing warning alone. The destination
comes only from the user's `inline` route, which no chat message or job can select.
Programs that use a plan are limited to asking by hand, because NimRAD cannot see or
bound what they consume.

Allow session, project and user grants. Show the effective scope and support
revocation. Full access requires deliberate user selection. Project files and
model output cannot confer privileges. Resolve paths including symlinks before
access. Apply sensitive-file exclusions and `.aiignore` to automatic retrieval,
attachments, subprocess output and tool responses. Redact secrets from previews
and logs. Explain that filtering cannot detect every secret.

**External processes have their own permissions.** Verify that an adapter can
enforce the selected restrictions before giving it workspace access. Use an
isolated environment or refuse incompatible modes when an agent can bypass
IDE tools through its own filesystem or shell. A Git worktree isolates edits
only. Show what the IDE can actually monitor and stop.

Before mutation capture affected buffers, designer state and disk versions,
including newly created paths. Reuse [change review](design-review-changes.md)
and [recovery and local history](design-recovery-history.md). Support Accept All,
Reject All, file and hunk choices, independent form changes and task rollback
without Git. Recheck versions before applying or restoring. Preserve newer user
edits, report conflicts and identify any incomplete rollback. External side
effects such as a push or package installation cannot be undone by a checkpoint.

## Implementation constraints and references

Prefer Nim and existing nimvcl controls. Keep live UI objects on the UI thread.
Run transport and expensive processing on demand behind bounded channels.
Coalesce streamed text once per frame and preserve ordered tool and terminal
events. No required browser, Node.js, Python, database service or embedding
engine. Optional external agents may have their own prerequisites.

- [Drift](https://github.com/drift-editor/drift/blob/main/README.md#ai-assistant)
  combines ACP and direct HTTP with model routing. Adopt the choice of transport
  and keep routing rules editable.
- [Kosmo](https://github.com/elcritch/kosmo/blob/main/docs/agent-sessions.md)
  groups sessions by project and supports reading history offline. Keep local
  review independent of provider sign-in.
- [Nev](https://github.com/Nimaoth/Nev/blob/main/docs/docs.md#agent-chat-providers)
  describes configurable stdio agents with no automatic startup. Follow that
  lifecycle and allow custom commands.

Use these projects for design ideas only. Follow the [licensing guidance](roadmap.md)
when evaluating libraries such as [ACPort](https://github.com/elcritch/ACPort).
