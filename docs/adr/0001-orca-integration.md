# ADR-0001: Orca Integration Architecture for `gemini-task-acp`

- **Status**: `accepted` *(Owner decided 2026-12-29, PM item `#80` `e755`: adopt Compatibility Path — hijack an existing built-in ACP slot per `stablyai/orca#38083` — while G0 stays FALSIFIED on installed Orca `1.4.324`; slot: **OpenCode 2** (`opencode2`), backup **OMP**; G1, G2-live [with full-access mode caveat], and G3-live [`opencode2`] **MEASURED PASS**; tightened non-full-access human-stop G2 check, G4, and G5 remain `unverified`)*
- **Date**: 2026-12-29
- **Decision Room**: `MacTeam` (`PM`, `Research`, `Architect` — per owner ruling `#84`, ADR/Spec rounds involve `PM`, `Research`, and `Architect` only)
- **Linked Spec**: [docs/specs/orca-integration.md](../specs/orca-integration.md)
- **Tracked Item**: PM Item `#80` (spawned from `#78`: "update it to support Orca")
- **External Reference**: [stablyai/orca#38083](https://github.com/stablyai/orca/issues/38083) (`[Feature]: Allow user-defined ACP agents in Chat UI`)
- **Upstream ADRs Preserved**: `docs/decisions.md` #4 (T3-specific behavior restricted to `Adapters/`), #9 (Generic clients never hijacked by T3 env vars), #13 (minimal CLI surface), and 8-layer DAG (`scripts/check_architecture_dag.py`)

---

## Context

`gemini-task-acp` drives macOS `Gemini.app` Task mode over ACP v1 NDJSON stdio with zero third-party dependencies (`swiftc`-only `Makefile`; root manifests like `Package.swift`/`package.json` are statically forbidden by `scripts/check_design_guards.py:48-56`), zero outbound network in `Sources/` (`check_design_guards.py:20-26`), strictly read-only SQLite (`SQLiteSupport.swift:18-45`, `mode=ro` + `PRAGMA query_only = ON`), and 4-layer structural blocking of host-level consent (`host-level-allow-blocked`). Today its two consumers are T3 Code (`T3CodeClientAdapter`) and generic ACP clients (`GenericClientAdapter`).

**Target outcome**: an Orca agent/bot can submit a prompt to `Gemini.app` Task mode and receive an answer in one turn, with a visible, scriptable approval or deterministic cancel path for in-task consent — not relying on a human watching the `Gemini.app` window.

**Verified evidence base (2026-12-29, exact scope checked)**:
1. **Installed Orca build (`1.4.324`, macOS `Info.plist`) & `stablyai/orca#38083` — Gate G0 is FALSIFIED today**:
   - No native Custom ACP Agent entry exists on installed Orca `1.4.324` (renderer assets contain no `"add custom agent"` / `"acp agent"` UI strings; `customAgentCommand` belongs to source-control AI actions, not ACP entries; `orca.dev/docs` 75-page scan + changelog `1.4.326` contain 0 custom-ACP or slot-borrowing pages). Owner-cited PR `#49643`/`#51062` are newer than both `1.4.324` and the `1.4.326` changelog.
   - Per `stablyai/orca#38083`, Orca's structured ACP chat launch catalog is a **hardcoded 5-element array** (`src/main/acp/acp-launch-specs.ts:300`, `ACP_LAUNCH_SPECS`): **Grok, OpenCode, OpenCode 2, OMP, and Antigravity** (closed union `TuiAgent` at `src/shared/agent-launch/catalog/tui-agent.ts:1`).
   - Orca's runtime already honors per-agent `Command` overrides (`agentCmdOverrides` via `resolveStructuredAgentCommand()` at `src/main/native-chat/structured-agent-command-resolution.ts:80`), then appends `spec.args({ fullAccess, pluginDir })` at `acp-structured-launch-resolution.ts:236`.
   - **Correction to earlier drafts**: **Hermes is NOT a `Command`-swappable ACP slot in `ACP_LAUNCH_SPECS`**. Orca launches Hermes via its own `hermes acp` server (`/docs/agents/hermes`).
   - The only citable official doc passages are `orca.dev/docs/agents/supported` (`Command` full-path override when a CLI is outside `PATH`) and `orca.dev/docs/settings` (custom launch arguments treated as explicit override / opt-out).
2. **Per-slot model discovery in installed Orca `1.4.324` asar (`out/main/chunks/packed-backend-B6Fyrzvm.js` + lazy-agents session schemas, verified via `dispatch:ctx_499b5f2a833f`)**:
   - Only `modelDiscovery.kind == "session"` slots work unmodified with `gemini-task-acp`: their session schema extends with an optional `models` object and consumers read `models.availableModels` / `models.currentModelId` from `session/new` — which matches `AcpServer.sessionResult` verbatim (`AcpServer.swift:347-402, 866-877`).
   - **OpenCode 2** (`agent: "opencode2"`, `command: "opencode2"`) is `kind: session`, and its sole launch argument is positional `acp` (stripped cleanly by our wrapper). **OMP** is also `kind: session`, but passes `--plugin-dir`/`--session-dir`/`--model` and enforces a `17.0.5` minimum version.
   - **Grok**, **OpenCode v1**, and **Antigravity** are ruled out without fork changes or unsafe side effects (details in the 5-row matrix and Alternatives Considered below).
   - **Two operational caveats verified in `1.4.324`**: (a) Orca maps the `OpenCode 2` slot to the `@opencode/cli` npm package (auto-update for that CLI must be disabled so the slot row does not mutate under us); (b) Orca probes `<Command> --version` and rejects a parsed `0.1.0` (emitted by local `make` builds from `Product.swift:6`, tracked as PM item `#78`) as too old, while accepting an unparsable answer as `unknown` — which our wrapper neutralizes directly.
3. **Adapter selection in `gemini-task-acp` (`ClientAdapter.swift`, `ClientAdapterTests.swift`) — G1 MEASURED**:
   - `Adapters/` contains only `T3CodeClientAdapter` and `GenericClientAdapter`.
   - Live capture on Orca `1.4.324` (`OpenCode 2` slot) measured `initialize.params.clientInfo = {"name":"orca","version":"1"}`, an explicit non-placeholder name that pins `GenericClientAdapter` natively (`isExplicitNonT3 == true`, `ClientAdapter.swift:102-104`, `adapterOverrideLocked = true` at `AcpServer.swift:1359`).
   - Setting `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` in the wrapper short-circuits `ClientAdapterRegistry.select` before all name/title heuristics and `T3CODE_*` variables (`ClientAdapter.swift:85-97, 142-146`, covered at `ClientAdapterTests.swift:331-338`) as **belt-and-braces** defense-in-depth rather than a workaround for a live placeholder hazard.
4. **CLI launch strictness (`CLI.swift:3-45`)**:
   - ACP stdio starts **only** with 0 args, `--mock` alone, or exact `["--acp"]`. Any appended `spec.args(...)` (such as OpenCode 2's positional `acp`) exits with code **`2`** — making the zero-arg wrapper mandatory.
5. **Multi-process concurrency & consent (`AXProcessLock.swift`, `SessionTurnLease.swift`, `TurnPermissionFlow.swift`) — G2-live MEASURED (with mode caveat)**:
   - Separate `gemini-task-acp` processes sharing `GEMINI_TASK_ACP_STATE_DIR` coordinate via `ax-ui.lock` priority queue and `session-leases/`, streaming DB replies and awaiting permissions in parallel (a single process serializes full turns on `AcpSessionServer.turnQueue`, `AcpServer.swift:38`).
   - Host-level consent (`actionField ∈ {4, 8, 10}`) is blocked across 4 layers (`host-level-allow-blocked`) inside `gemini-task-acp`, independent of Orca's permission mode.
   - In-task consent (`actionCardF24`/`toolConsentF13`) sends `session/request_permission` (`allow-once`/`reject-once`, timeout `min(600s, turnDeadline)`). Live capture on Orca `1.4.324` (`OpenCode 2`) proved Orca answers the reverse request (`{"outcome":"selected","optionId":"allow-once"}`, completing the tool and finishing `stopReason: end_turn`) — NOT `-32601`, NOT silent, and NOT a 600s stall. **Mode caveat**: that `allow-once` was **auto-granted** because the agent permission mode was `"new chats use full access"`; whether a human is prompted to stop and approve depends on tightening the Orca agent permission mode.

---

## Decision

Adopt **Option 1 (Two-Stage Native Orca ACP Integration over Unmodified `GenericClientAdapter`)** with **Compatibility Path (Hijack `OpenCode 2` slot, backup `OMP`) active now** per owner decision (`#80` `e755`), transitioning to the **Primary Path** once a build passing **G0** lands:

1. **Decided Path Today (Compatibility Path — while Gate G0 stays FALSIFIED on Orca `1.4.324`)**:
   - Hijack the **`OpenCode 2`** (`opencode2`) slot from Orca's hardcoded 5-slot `ACP_LAUNCH_SPECS` array (`src/main/acp/acp-launch-specs.ts:300`; backup: **`OMP`**) via `Settings → Agents → OpenCode 2 → Command = ~/.local/bin/gemini-task-acp-orca` on this machine (install doc `docs/orca-slot.md` uses `/usr/local/bin/gemini-task-acp-orca`; on this macOS host `/usr/local/bin` is root-owned, so `scripts/orca-slot-wrapper.sh` from `sc-lb/orca-slot-hijack` `60ecd7e` is installed under `$HOME/.local/bin/gemini-task-acp-orca` with `GEMINI_TASK_ACP_ORCA_BIN` pinned to `/Volumes/Data/Workspaces/gemini-task-acp/.build/gemini-task-acp`; mechanism per `stablyai/orca#38083`).
   - **Classification**: **Undocumented override usage** of `/docs/agents/supported` (`Command` full-path override) and `/docs/settings` (launch-arg override), NOT an official Orca custom-agent feature.
   - **Mandatory wrapper contract**:
     1. Intercepts `--version` / `-v` / `-V` and returns an unparsable token (`unknown`, exit `0`) so Orca accepts it as unknown rather than rejecting local `make` builds' `0.1.0` (`Product.swift:6`, mitigating PM item `#78`).
     2. Strips OpenCode 2's positional `acp` argument appended by `acp-structured-launch-resolution.ts:236` (avoiding `CLI.swift:38-44` exit `2`).
     3. Exports `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` as **belt-and-braces** (`ClientAdapter.swift:85-97, 142-146`; live G1 already verified `clientInfo = {"name":"orca","version":"1"}` pins `GenericClientAdapter` natively), `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` for headless fail-fast, preserves a single shared `GEMINI_TASK_ACP_STATE_DIR` (never per-worktree), and supports `GEMINI_TASK_ACP_DELETE_ON_CLOSE=all` for automated/ephemeral bots.
   - **Auto-update guardrail**: Turn off CLI auto-update for `@opencode/cli` in Orca so the `OpenCode 2` slot row is not overwritten under us.
   - **Zero core/driver changes**: `Core/`, `Driver/`, `Storage/`, `ACP/`, and `Adapters/` remain unmodified.
2. **Target Primary Path (once an Orca build passing G0 lands)**:
   - When an Orca release containing native Custom ACP Agents (PR `#49643`/`#51062` or `stablyai/orca#38083`) ships and passes **G0**, register `gemini-task-acp` directly as a user-defined Custom ACP Agent with 0 args (or exact `--acp`) and shared `GEMINI_TASK_ACP_STATE_DIR`.
3. **Mandatory Exit Condition (unchanged)**:
   - **Undocumented override usage must not coexist long-term.** As soon as an Orca build passing **G0** lands and the Primary Path passes the identical live acceptance run (**G1–G3**), delete both the borrowed-slot `Command` override and the wrapper immediately.
4. **Consent truth rule (measured on `1.4.324` `OpenCode 2`)**:
   - `session/request_permission` is a live, scriptable ACP reverse request channel (measured: Orca returned `{"outcome":"selected","optionId":"allow-once"}` — not `-32601`, not silent, not a 600s stall).
   - **Permission-mode dependency**: whether a human is asked to approve depends on the Orca agent's permission mode. Under `"new chats use full access"`, Orca auto-grants `allow-once` without stopping for a human. To require human-in-the-loop approval on in-task consent, tighten the agent's permission mode out of full-access. Never claim "a human always approves". Host-level consent (`actionField ∈ {4, 8, 10}`) remains 4-layer blocked inside `gemini-task-acp` regardless of Orca permission mode.

### `ACP_LAUNCH_SPECS` Slot Selection Matrix (Verified on Installed Orca `1.4.324`, `dispatch:ctx_499b5f2a833f`)

*(Source: `out/main/chunks/packed-backend-B6Fyrzvm.js` + lazy-agents session schemas in installed `1.4.324` asar.)*

| Slot (`ACP_LAUNCH_SPECS`) | Model Discovery (`1.4.324`) | Launch Args & Extra Requirements | G3 Fit with Unmodified `gemini-task-acp` | Verdict |
|---|---|---|---|---|
| **OpenCode 2** (`agent: "opencode2"`, `command: "opencode2"`) | `kind: session` — reads `models.availableModels` / `models.currentModelId` from `session/new` | Single positional arg `acp` (stripped by wrapper); mapped to `@opencode/cli` npm package (disable auto-update) | **Exact match** with `AcpServer.sessionResult` (zero fork changes; wrapper neutralizes `--version` probe) | **Chosen slot** |
| **OMP** | `kind: session` — reads `session/new` `models` | Injects `--plugin-dir`, `--session-dir`, `--model`; enforces `17.0.5` minimum version | Works with wrapper stripping args & neutralizing `--version`, heavier surface than OpenCode 2 | **Backup** |
| **Grok** *(example in `stablyai/orca#38083`)* | Needs `_meta.modelState` from `initialize`, or vendor RPC `x.ai/models/list` (`"grok did not list its models"`) | Scans `~/.grok` history dir | **Incompatible without fork work** (bridge emits `session/new` `models`, not `_meta.modelState` / `x.ai/models/list`) | **Rejected** |
| **OpenCode v1** | `kind: command` — runs `opencode models --verbose` | Non-ACP CLI model probe | **Incompatible without fork work** (bridge has no `models --verbose` CLI subcommand) | **Rejected** |
| **Antigravity** | `kind: session` | Injects `--gemini-dir` / `--app-data-dir` and relocates Antigravity conversation DBs (`prepareSessionStore`) before any turn | **Unsafe side effects** (mutates/relocates Antigravity DBs prior to turn execution) | **Rejected** |

*(Excluded outside `ACP_LAUNCH_SPECS`: **Hermes** — launched via `hermes acp`, not a `Command`-swappable ACP chat slot; **Cursor** — falls back to `cursor/list_available_models`, not in the 5-slot `ACP_LAUNCH_SPECS` array.)*

### Decision Matrix (Session Ownership, Consent Landing & Cost)

*(Day figures below are itemized engineering estimates, not measured runtimes.)*

| Option | Session Ownership | Consent Landing (`session/request_permission`) | Estimated Cost Today | Concrete Future Change Anticipated & Deferred Cost | Verdict |
|---|---|---|---|---|---|
| **1. Native Orca ACP + `GenericClientAdapter`** *(Decided: Compatibility Path hijacking `OpenCode 2` slot now on `1.4.324`, backup `OMP`; cut over to Primary Path when G0 passes)* | Orca native ACP runtime owns 1 `gemini-task-acp` process per session/tab/bot (shared `stateDir` for `ax-ui.lock` + parallel DB streaming) | Live ACP `session/request_permission` reverse request (measured on `OpenCode 2`: auto-grants `allow-once` under `"new chats use full access"`; tighten permission mode to stop for human); host-level consent 4-layer blocked | **~0.5–1 day** (install `~/.local/bin/gemini-task-acp-orca` on this host — or `/usr/local/bin/gemini-task-acp-orca` per `docs/orca-slot.md` — from `scripts/orca-slot-wrapper.sh` + disable `@opencode/cli` auto-update + live G1–G3 PASS + mock tests on `sc-lb/orca-slot-hijack`) | Protects against native Custom ACP Agent release (`stablyai/orca#38083` / PR `#49643`/`#51062`) & upstream `gemini-task-acp` updates; **~0 days** fork rebase cost while `Core/`/`Driver/`/`Storage/`/`ACP/` stay untouched | **Accepted** (owner `e755`) |
| **2. Out-of-Process MCP Server Facade (`gemini_task_ask` / `follow_up`)** | Moved out of Orca ACP into a new stateful MCP wrapper owning internal ACP `sessionId` mapping, idle eviction, and crash recovery | Must invent bespoke consent bridge (MCP elicitation / async approval) or hard-cancel every in-task consent card | **~3–5 days** (MCP server + session registry + consent bridge + tests) | **~10–15 days** maintaining dual ACP + MCP session/consent stacks as Orca ACP & upstream evolve; justified **only** if non-Gemini bots need Gemini as a mid-turn sub-tool or G3-live fails on both OpenCode 2 & OMP | Deferred (companion-only) |
| **3. `pi` Provider Extension (`stream`/`streamSimple`)** | Stateless completion contract; requires fragile message-history diffing to emulate stateful `Gemini.app` chats | **Broken by construction** — unidirectional stream has no reverse-request consent channel (600s stall or silent force-cancel) | **~4–6 days** (lossy event mapper + tool-call suppression) | Pressures `Core/`/`Driver/` to violate upstream ADR 4 (`check_design_guards.py:193-211`); silent loss of autonomous tools, base64 images & post-answer thoughts | **Rejected** |

### Rejected Short-Term Hacks (Today vs Future Cost)

| Rejected Hack | Estimated Cost Today | Estimated Future Cost When Assumptions Change | Why Rejected |
|---|---|---|---|
| **Hack A: Direct terminal shell-out** (bot invokes `.build/gemini-task-acp` ad-hoc over stdio in shell) | **0 days now** | **~8–12 days** when multi-turn consent, concurrent bots, session cleanup, or automated pass/fail checks are required | Orphaned sessions pile up in `Gemini.app`, consent has zero visible Orca path (600s stall or Keychain modal hang), and turn outcomes cannot be scripted. |
| **Hack B: Premature MCP-first wrapper ("works for all agents")** | **~3–5 days now** | **~10–15 days** once a G0-passing Orca build ships (maintaining two diverging session registries and two consent mechanisms across upstream updates) | Relocates session ownership out of Orca ACP and builds bespoke consent machinery instead of reusing Orca's existing ACP runtime. |

---

## Consequences

### Positive
- **Immediate path on Orca `1.4.324` with zero fork divergence**: `OpenCode 2` (`kind: session`) consumes `AcpServer.sessionResult`'s `models.{availableModels, currentModelId}` unmodified; `Core/`, `Driver/`, `Storage/`, `ACP/`, and `Adapters/` stay untouched (all 6 static guards across 134 Swift files and 8-layer DAG across 133 Swift files = 0 violations).
- **G1 measured & belt-and-braces + version-drift mitigation**: Live capture proved `clientInfo = {"name":"orca","version":"1"}` pins `GenericClientAdapter` natively; wrapper's `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` (`ClientAdapter.swift:85-97, 142-146`, `ClientAdapterTests.swift:331-338`) acts as belt-and-braces, and its unparsable `--version` answer (`unknown`) bypasses local `make` build `0.1.0` rejection (PM item `#78`).
- **Parallel streaming preserved**: Process-per-session over shared `GEMINI_TASK_ACP_STATE_DIR` avoids single-process `AcpSessionServer.turnQueue` full-turn serialization while `ax-ui.lock` guards short AX clicks.

### What Becomes Harder (Explicit Borrowed-Slot & Operational Costs)
- **Temporary maintenance lifecycle**: This path keeps a wrapper and a borrowed slot alive until a build passing G0 lands, and the exit condition deletes both.
- **Known borrowed-slot leaks (`stablyai/orca#38083`)**:
  1. **Wrong agent name & icon in Orca UI**: the chat displays "OpenCode 2" (or "OMP" on backup) instead of Gemini Task.
  2. **Wrong session-history directory scanned**: Orca scans the hijacked slot's history folder, which contains no `gemini-task-acp` sessions.
  3. **Injected slot launch arguments**: `acp-structured-launch-resolution.ts:236` appends positional `acp` on OpenCode 2 (and `--plugin-dir`/`--session-dir`/`--model` on OMP), making the zero-arg wrapper mandatory to avoid `CLI.swift:38-44` exit `2`.
  4. **`@opencode/cli` auto-update hazard**: Orca maps the `OpenCode 2` slot to the `@opencode/cli` npm package; agent CLI auto-update MUST be disabled so Orca does not silently overwrite or mutate the slot row under us.
- **Shared `GEMINI_TASK_ACP_STATE_DIR` is a hard invariant**: Per-bot or per-worktree isolation of `HOME` / `GEMINI_TASK_ACP_STATE_DIR` splits `ax-ui.lock` and causes concurrent AX/clipboard corruption.
- **Headless Keychain & TCC friction**: Accessibility TCC attaches to `Orca.app`; ad-hoc rebuilds invalidate Keychain ACL, requiring `authorize-keychain --json` + `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` for headless fail-fast.
- **Chat accumulation**: `.generic` sessions are skipped by `delete-on-close=delegated` (`SessionStore.swift:41-43`), requiring `GEMINI_TASK_ACP_DELETE_ON_CLOSE=all` for bots or periodic `gc-chats --all --apply`.

### Measured Live Evidence (2026-12-29, Installed Orca `1.4.324`, `OpenCode 2` Slot)

Captured from a real Orca session using `OpenCode 2` (`opencode2`) through a `tee`-instrumented wrapper (wrapper restored afterwards):
1. **G1 (`MEASURED PASS`)**: `initialize.params.clientInfo = {"name":"orca","version":"1"}` — explicit non-placeholder name pins `GenericClientAdapter` natively (`GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` in the wrapper is belt-and-braces).
2. **G3-live (`MEASURED PASS`, `slot = opencode2`)**: `session/new` returned `models.availableModels = [Neon, Helium]` + `configOptions[id=model]`; full turn completed with `stopReason: end_turn` and answer text streamed via `agent_message_chunk`.
3. **G2-live (`MEASURED PASS — full-access mode caveat`)**: `prompt` → two `tool_call` updates → `session/request_permission` (`allow-once`, `reject-once`) → Orca answered `{"outcome":"selected","optionId":"allow-once"}` → tool completed → `stopReason: end_turn`. Proves the reverse-request consent channel works end-to-end (not `-32601`, not silent, not a 600s stall). **Caveat**: approval was auto-granted under `"new chats use full access"`, so it was not a human pause; stopping for human approval requires tightening Orca's agent permission mode.

### Unverified Claims (Gated — Not Yet Measured)

Every item below has **NOT** been measured live and remains **`unverified`** until its named gate in [docs/specs/orca-integration.md](../specs/orca-integration.md) runs:

1. **Native Custom ACP Agent availability on a future Orca build** — **`unverified` (FALSIFIED on installed `1.4.324`; PR `#49643`/`#51062` & `stablyai/orca#38083` not in `1.4.324` / `1.4.326` changelog)** → **Gate G0** (`pre-cutover` to Primary Path, owner/install checker).
2. **Human-stop behavior of `session/request_permission` under a tightened (non-full-access) Orca permission mode** (live G2-live exercised `"new chats use full access"`, which auto-granted `allow-once`) — **`unverified`** → **Gate G2-tightened** (`post-implementation` / when human-gated consent is required, owner or `Dev` spike).
3. **`orca bot create --agent opencode2` bot-creation path** (live G3-live verified an interactive `OpenCode 2` Orca chat turn + model discovery; CLI bot creation on `opencode2` was not part of that capture) — **`unverified`** → **Gate G3-bot** (`post-implementation` if deploying an automated bot on `opencode2`, owner or `Dev` spike).
4. **Cross-process concurrency under real Orca multi-session spawning (shared `GEMINI_TASK_ACP_STATE_DIR`)** — **`unverified`** → **Gate G4** (`pre-implementation` offline mock + `post-implementation` live check, `Dev` / `Review`).
5. **Full regression suite (`run_unit_shards.py` 37 suites + `test_acp_mock.py` + `KEYCHAIN_INTERACTION=0` fail-fast)** — **`unverified`** until test suite runs on merged branches → **Gate G5** (`post-implementation`, CI / `Review`).

---

## Alternatives Considered

### Rejected Architecture Options
- **Option 2 (Out-of-Process MCP Server Facade)**: Rejected as primary integration (owner `e755`) because hijacking `OpenCode 2` reuses Orca's native ACP runtime today without duplicating session lifecycle or consent plumbing; kept solely as a companion fallback if both `OpenCode 2` and `OMP` fail G3/bot creation or non-Gemini bots need Gemini as a sub-tool.
- **Option 3 (`pi` Provider Extension)**: Permanently rejected — incompatible with `session/request_permission` and `Gemini.app`'s autonomous `tool_call`/`tool_call_update` lifecycle, lossy on images/post-answer thoughts, and pressures `Core/`/`Driver/` to violate upstream ADR 4.
- **Wait for G0-passing Orca build before integrating**: Rejected by owner (`e755`) in favor of shipping the time-bounded Compatibility Path today and cutting over when G0 passes.
- **Direct Terminal Shell-Out (Hack A) & Premature MCP-First Wrapper (Hack B)**: Rejected for the itemized deferred costs above.

### Rejected `ACP_LAUNCH_SPECS` Slots (Verified on Installed `1.4.324` asar)
- **Grok**: Rejected without fork work — expects `_meta.modelState` from `initialize` or an `x.ai/models/list` RPC handler (`"grok did not list its models"` on missing models), neither of which `gemini-task-acp` implements.
- **OpenCode v1**: Rejected without fork work — uses `modelDiscovery.kind = command` running `opencode models --verbose`, which `gemini-task-acp` does not implement.
- **Antigravity**: Rejected due to unsafe side effects — although `modelDiscovery.kind = session`, Orca injects `--gemini-dir` / `--app-data-dir` and relocates Antigravity conversation DBs (`prepareSessionStore`) before any turn executes.
- **Hermes** (not in `ACP_LAUNCH_SPECS`): Excluded — launched via `hermes acp`, not a `Command`-swappable ACP chat slot.
