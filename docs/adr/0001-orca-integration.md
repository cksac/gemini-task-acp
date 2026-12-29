# ADR-0001: Orca Integration Architecture for `gemini-task-acp`

- **Status**: `accepted` *(Owner decided 2026-12-29, PM item `#80` `e755`: adopt Compatibility Path — hijack an existing built-in ACP slot per `stablyai/orca#38083` — while G0 stays FALSIFIED on installed Orca `1.4.324`; slot choice row pending `dispatch:ctx_499b5f2a833f`; G2-live/G3-live probes unverified)*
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
   - Orca's runtime already honors per-agent `Command` overrides (`agentCmdOverrides` via `resolveStructuredAgentCommand()` at `src/main/native-chat/structured-agent-command-resolution.ts:80`), then appends `spec.args({ fullAccess, pluginDir })` at `acp-structured-launch-resolution.ts:236`. `stablyai/orca#38083` documents hijacking a built-in ACP slot (`Settings → Agents → Grok → Command = /usr/local/bin/my-bridge-wrapper`) as the working path today.
   - **Correction to earlier drafts**: **Hermes is NOT a `Command`-swappable ACP slot in `ACP_LAUNCH_SPECS`**. Orca launches Hermes via its own `hermes acp` server (`/docs/agents/hermes`). All references below use the 5 `ACP_LAUNCH_SPECS` slots.
   - The only citable official doc passages are `orca.dev/docs/agents/supported` (`Command` full-path override when a CLI is outside `PATH`) and `orca.dev/docs/settings` (custom launch arguments treated as explicit override / opt-out).
2. **Deterministic adapter selection in `gemini-task-acp` (`ClientAdapter.swift`, `ClientAdapterTests.swift`)**:
   - `Adapters/` contains only `T3CodeClientAdapter` and `GenericClientAdapter`.
   - Setting `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` short-circuits `ClientAdapterRegistry.select` **before** every `clientTitle`/`clientName` heuristic and every `T3CODE_*` variable (`ClientAdapter.swift:85-97, 142-146`, verified in `ClientAdapterTests.swift:331-338`), and locks `adapterOverrideLocked = true` (`AcpServer.swift:1359`). Without that override, empty/placeholder `clientInfo` names (`"acp"`, `"client"`, `"agent"`, `"host"`, `ClientAdapter.swift:221-235`) plus inherited `T3CODE_*` env vars would hijack to `T3CodeClientAdapter`.
3. **Model discovery mismatch on Grok (`AcpServer.swift:347-402, 866-877` vs installed Orca `1.4.324`)**:
   - `gemini-task-acp` returns `models.{currentModelId, availableModels}` and `configOptions[id="model"]` on `session/new` (`initialize` returns no models; `modes` is omitted; `session/set_mode` is a no-op stub at `AcpServer.swift:266-271`). It does **NOT** return `_meta.modelState`.
   - PM verified in installed Orca `1.4.324`: the **Grok** slot parses `_meta.modelState.availableModels` from `session/new` and falls back to vendor RPC `x.ai/models/list` when missing/empty (failing with `"grok did not list its models"`); Cursor falls back to `cursor/list_available_models`. Thus **the Grok slot is expected to fail G3 model discovery** unless the fork adds `_meta.modelState` or another of the 5 `ACP_LAUNCH_SPECS` slots consumes standard ACP `models.availableModels`.
4. **CLI launch strictness (`CLI.swift:3-45`)**:
   - ACP stdio starts **only** with 0 args, `--mock` alone, or exact `["--acp"]`. Any appended `spec.args(...)` or unknown flag (`acp`, `serve`, `--stdio`) exits with code **`2`** — making a zero-arg wrapper mandatory on any hijacked slot.
5. **Multi-process concurrency & consent (`AXProcessLock.swift`, `SessionTurnLease.swift`, `TurnPermissionFlow.swift`)**:
   - Separate `gemini-task-acp` processes sharing `GEMINI_TASK_ACP_STATE_DIR` coordinate via `ax-ui.lock` priority queue and `session-leases/`, streaming DB replies and awaiting permissions in parallel (a single process serializes full turns on `AcpSessionServer.turnQueue`, `AcpServer.swift:38`).
   - Host-level consent (`actionField ∈ {4, 8, 10}`) is blocked across 4 layers (`host-level-allow-blocked`). In-task consent (`actionCardF24`/`toolConsentF13`) sends `session/request_permission` (`allow-once`/`reject-once`, timeout `min(600s, turnDeadline)`); client error / `-32601` / invalid payload / `{ outcome: "cancelled" }` stops Gemini and returns `stopReason: "cancelled"`, while a silent no-reply stalls up to 600s.

---

## Decision

Adopt **Option 1 (Two-Stage Native Orca ACP Integration over Unmodified `GenericClientAdapter`)** with **Compatibility Path (Hijack an Existing `ACP_LAUNCH_SPECS` Slot) active now** per owner decision (`#80` `e755`), transitioning to the **Primary Path** once a build passing **G0** lands:

1. **Decided Path Today (Compatibility Path — while Gate G0 stays FALSIFIED on Orca `1.4.324`)**:
   - Hijack one selected slot from Orca's hardcoded 5-slot `ACP_LAUNCH_SPECS` array (`src/main/acp/acp-launch-specs.ts:300`: Grok, OpenCode, OpenCode 2, OMP, Antigravity — **never Hermes**) via `Settings → Agents → <Slot> → Command = <zero-arg wrapper>` (per `stablyai/orca#38083`).
   - **Classification**: **Undocumented override usage** of `/docs/agents/supported` (`Command` full-path override) and `/docs/settings` (launch-arg override), NOT an official Orca custom-agent feature.
   - **Mandatory wrapper contract**: The wrapper strips all `spec.args(...)` appended by `acp-structured-launch-resolution.ts:236` (avoiding `CLI.swift:38-44` exit `2`), exports `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` (closing G1 adapter-selection risk **deterministically** via `ClientAdapter.swift:85-97, 142-146`), exports `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` for headless fail-fast, preserves a single shared `GEMINI_TASK_ACP_STATE_DIR` (never per-worktree), and sets `GEMINI_TASK_ACP_DELETE_ON_CLOSE=all` for automated/ephemeral bots.
   - **Zero core/driver changes by default**: Keep `Core/`, `Driver/`, `Storage/`, `ACP/`, and `Adapters/` untouched unless live Gate **G3** proves none of the 5 `ACP_LAUNCH_SPECS` slots accepts standard ACP `models.availableModels` (in which case a minimal, bounded `_meta.modelState` compatibility shim or companion decision is evaluated explicitly).
2. **Target Primary Path (once an Orca build passing G0 lands)**:
   - When an Orca release containing native Custom ACP Agents (PR `#49643`/`#51062` or `stablyai/orca#38083`) ships and passes **G0**, register `gemini-task-acp` directly as a user-defined Custom ACP Agent with 0 args (or exact `--acp`) and shared `GEMINI_TASK_ACP_STATE_DIR`.
3. **Mandatory Exit Condition (unchanged)**:
   - **Undocumented override usage must not coexist long-term.** As soon as an Orca build passing **G0** lands and the Primary Path passes the identical live acceptance run (**G1–G3**), delete the hijacked-slot `Command` override and wrapper immediately.
4. **Consent truth rule**:
   - Visible Orca approval UI if G2-live passes; documented **cancel-by-default** (`stopReason: "cancelled"`, never silent Allow) if Orca returns `-32601`/cancel; if G2-live reveals a silent `> 30s` stall toward 600s, block rollout until Orca replies or an opt-in `deny-all` env policy lands.

### `ACP_LAUNCH_SPECS` Slot Selection Matrix (`src/main/acp/acp-launch-specs.ts:300`, Installed Orca `1.4.324`)

*(Designed so the slot-selection probe `dispatch:ctx_499b5f2a833f` fills its findings directly into one row without rewriting this ADR.)*

| Slot (`ACP_LAUNCH_SPECS`) | Model Discovery Mechanism (`1.4.324`) | Expected G3 Fit (`gemini-task-acp` returns `models.availableModels`) | History Dir / Side Effects | Selected? |
|---|---|---|---|---|
| **Grok** *(working hijack example in `stablyai/orca#38083`)* | Reads `session/new` `_meta.modelState.availableModels`; falls back to vendor RPC `x.ai/models/list` (`"grok did not list its models"` on failure) — *verified by PM in `1.4.324`* | **Expected FAIL** unless fork adds `_meta.modelState` (bridge does not emit `_meta.modelState` or answer `x.ai/models/list`) | Wrong UI label ("Grok"); scans `~/.grok` | Fallback only if no other slot passes |
| **OpenCode** | *Pending probe (`dispatch:ctx_499b5f2a833f`)* | *Pending* | Wrong UI label; slot history dir TBD | *Pending* |
| **OpenCode 2** | *Pending probe (`dispatch:ctx_499b5f2a833f`)* | *Pending* | Wrong UI label; slot history dir TBD | *Pending* |
| **OMP** | *Pending probe (`dispatch:ctx_499b5f2a833f`)* | *Pending* | Wrong UI label; slot history dir TBD | *Pending* |
| **Antigravity** | *Pending probe (`dispatch:ctx_499b5f2a833f`)* | *Pending* | Wrong UI label; slot history dir TBD | *Pending* |

*(Excluded: **Hermes** — not in `ACP_LAUNCH_SPECS`; launched by Orca via `hermes acp`, not a `Command`-swappable ACP chat slot. **Cursor** — uses `cursor/list_available_models`, not in the 5-slot `ACP_LAUNCH_SPECS` array.)*

### Decision Matrix (Session Ownership, Consent Landing & Cost)

*(Day figures below are itemized engineering estimates, not measured runtimes.)*

| Option | Session Ownership | Consent Landing (`session/request_permission`) | Estimated Cost Today | Concrete Future Change Anticipated & Deferred Cost | Verdict |
|---|---|---|---|---|---|
| **1. Native Orca ACP + `GenericClientAdapter`** *(Decided: Compatibility Path hijacking an `ACP_LAUNCH_SPECS` slot now on `1.4.324`; cut over to Primary Path when G0 passes)* | Orca native ACP runtime owns 1 `gemini-task-acp` process per session/tab/bot (shared `stateDir` for `ax-ui.lock` + parallel DB streaming) | Native ACP `session/request_permission` → Orca ACP client UI (or documented cancel-by-default on `-32601`); host-level consent 4-layer blocked | **~0.5–1 day** (slot probe + zero-arg wrapper + live G1–G3 + offline mock tests & setup doc) | Protects against native Custom ACP Agent release (`stablyai/orca#38083` / PR `#49643`/`#51062`) & upstream `gemini-task-acp` updates; **~0 days** fork rebase cost while `Core/`/`Driver/`/`Storage/`/`ACP/` stay untouched | **Accepted** (owner `e755`) |
| **2. Out-of-Process MCP Server Facade (`gemini_task_ask` / `follow_up`)** | Moved out of Orca ACP into a new stateful MCP wrapper owning internal ACP `sessionId` mapping, idle eviction, and crash recovery | Must invent bespoke consent bridge (MCP elicitation / async approval) or hard-cancel every in-task consent card | **~3–5 days** (MCP server + session registry + consent bridge + tests) | **~10–15 days** maintaining dual ACP + MCP session/consent stacks as Orca ACP & upstream evolve; justified **only** if non-Gemini bots need Gemini as a mid-turn sub-tool or all 5 slots fail G3/bot creation | Deferred (companion-only) |
| **3. `pi` Provider Extension (`stream`/`streamSimple`)** | Stateless completion contract; requires fragile message-history diffing to emulate stateful `Gemini.app` chats | **Broken by construction** — unidirectional stream has no reverse-request consent channel (600s stall or silent force-cancel) | **~4–6 days** (lossy event mapper + tool-call suppression) | Pressures `Core/`/`Driver/` to violate upstream ADR 4 (`check_design_guards.py:193-211`); silent loss of autonomous tools, base64 images & post-answer thoughts | **Rejected** |

### Rejected Short-Term Hacks (Today vs Future Cost)

| Rejected Hack | Estimated Cost Today | Estimated Future Cost When Assumptions Change | Why Rejected |
|---|---|---|---|
| **Hack A: Direct terminal shell-out** (bot invokes `.build/gemini-task-acp` ad-hoc over stdio in shell) | **0 days now** | **~8–12 days** when multi-turn consent, concurrent bots, session cleanup, or automated pass/fail checks are required | Orphaned sessions pile up in `Gemini.app`, consent has zero visible Orca path (600s stall or Keychain modal hang), and turn outcomes cannot be scripted. |
| **Hack B: Premature MCP-first wrapper ("works for all agents")** | **~3–5 days now** | **~10–15 days** once a G0-passing Orca build ships (maintaining two diverging session registries and two consent mechanisms across upstream updates) | Relocates session ownership out of Orca ACP and builds bespoke consent machinery instead of reusing Orca's existing ACP runtime. |

---

## Consequences

### Positive
- **Immediate path on Orca `1.4.324` with zero fork divergence**: `Core/`, `Driver/`, `Storage/`, `ACP/`, and `Adapters/` remain untouched; all 6 static guards (`check_design_guards.py`: 0 violations across 134 Swift files) and the 8-layer DAG (`check_architecture_dag.py`: 0 violations across 133 Swift files) stay green.
- **Deterministic G1 closure**: `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` in the wrapper eliminates `clientInfo` / `T3CODE_*` adapter-selection uncertainty by construction (`ClientAdapter.swift:85-97, 142-146`, `ClientAdapterTests.swift:331-338`).
- **Parallel streaming preserved**: Process-per-session over shared `GEMINI_TASK_ACP_STATE_DIR` avoids single-process `AcpSessionServer.turnQueue` full-turn serialization while `ax-ui.lock` guards short AX clicks.

### What Becomes Harder (Explicit Borrowed-Slot & Operational Costs)
- **Known borrowed-slot leaks (`stablyai/orca#38083`)**:
  1. **Wrong agent name & icon in Orca UI**: the chat displays the hijacked slot's name (e.g., "Grok") rather than Gemini Task.
  2. **Vendor-specific model probes hit `gemini-task-acp`**: e.g., Grok expects `_meta.modelState.availableModels` and falls back to `x.ai/models/list` (`"grok did not list its models"`), which `gemini-task-acp` does not answer — risking G3 failure unless a standard-ACP slot is chosen or the fork adds compatibility.
  3. **Wrong session-history directory scanned**: Orca scans the hijacked slot's history folder (e.g., `~/.grok`), which contains no `gemini-task-acp` sessions.
  4. **Injected slot launch arguments**: `acp-structured-launch-resolution.ts:236` appends `spec.args(...)`, making the zero-arg wrapper mandatory to avoid `CLI.swift:38-44` exit `2`.
- **G0 remains FALSIFIED on `1.4.324`**: Compatibility Path is a time-bounded workaround; removing it cleanly when a G0-passing Orca build lands requires discipline.
- **Shared `GEMINI_TASK_ACP_STATE_DIR` is a hard invariant**: Per-bot or per-worktree isolation of `HOME` / `GEMINI_TASK_ACP_STATE_DIR` splits `ax-ui.lock` and causes concurrent AX/clipboard corruption.
- **Headless Keychain & TCC friction**: Accessibility TCC attaches to `Orca.app`; ad-hoc rebuilds invalidate Keychain ACL, requiring `authorize-keychain --json` + `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` for headless fail-fast.
- **Chat accumulation**: `.generic` sessions are skipped by `delete-on-close=delegated` (`SessionStore.swift:41-43`), requiring `GEMINI_TASK_ACP_DELETE_ON_CLOSE=all` for bots or periodic `gc-chats --all --apply`.

### Unverified Claims (Gated — Not Yet Measured)

Every item below has **NOT** been measured live and remains **`unverified`** until its named gate in [docs/specs/orca-integration.md](../specs/orca-integration.md) runs:

1. **Native Custom ACP Agent availability on target Orca build** — **`unverified` (FALSIFIED on installed `1.4.324`; PR `#49643`/`#51062` & `stablyai/orca#38083` not in `1.4.324` / `1.4.326` changelog)** → **Gate G0** (`pre-cutover` to Primary Path, owner/install checker).
2. **Which of the 5 `ACP_LAUNCH_SPECS` slots consumes standard ACP `models.availableModels`** (OpenCode / OpenCode 2 / OMP / Antigravity vs Grok `_meta.modelState`) — **`unverified`** → **Slot-selection probe (`dispatch:ctx_499b5f2a833f`) + Gate G3-live** (`pre-implementation`, `Dev` spike / owner).
3. **Exact `initialize.params.clientInfo` and `spec.args(...)` sent by Orca on the selected slot** (diagnostic record; adapter routing itself is already closed deterministically by `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic`) — **`unverified`** → **Gate G1-record** (`pre-implementation`, owner or `Dev` spike).
4. **Orca ACP client handling of `session/request_permission`** (visible Allow/Reject UI vs immediate `-32601`/cancel vs silent 600s stall) — **`unverified`** → **Gate G2-live** (`pre-implementation`, owner or `Dev` spike).
5. **End-to-end 1-turn execution & model discovery on the named hijacked slot (and `orca bot create --agent <slot>` reachability)** — **`unverified`** → **Gate G3-live** (`pre-implementation`, owner or `Dev` spike).
6. **Cross-process concurrency under real Orca multi-session spawning (shared `GEMINI_TASK_ACP_STATE_DIR`)** — **`unverified`** → **Gate G4** (`pre-implementation` offline mock + `post-implementation` live check, `Dev` / `Review`).
7. **Full regression suite (`run_unit_shards.py` 37 suites + `test_acp_mock.py` + `KEYCHAIN_INTERACTION=0` fail-fast)** after adding Orca mock tests — **`unverified`** until test PR runs → **Gate G5** (`post-implementation`, CI / `Review`).

---

## Alternatives Considered

- **Option 2 (Out-of-Process MCP Server Facade)**: Rejected as primary integration (owner `e755`) because hijacking an existing ACP slot reuses Orca's native ACP runtime today without duplicating session lifecycle or consent plumbing; kept solely as a companion fallback if all 5 slots fail G3/bot creation or non-Gemini bots need Gemini as a sub-tool.
- **Option 3 (`pi` Provider Extension)**: Permanently rejected — incompatible with `session/request_permission` and `Gemini.app`'s autonomous `tool_call`/`tool_call_update` lifecycle, lossy on images/post-answer thoughts, and pressures `Core/`/`Driver/` to violate upstream ADR 4.
- **Wait for G0-passing Orca build before integrating**: Rejected by owner (`e755`) in favor of shipping the time-bounded Compatibility Path today and cutting over when G0 passes.
- **Direct Terminal Shell-Out (Hack A) & Premature MCP-First Wrapper (Hack B)**: Rejected for the itemized deferred costs above.
