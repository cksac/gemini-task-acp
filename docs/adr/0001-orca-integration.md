# ADR-0001: Orca Integration Architecture for `gemini-task-acp`

- **Status**: `proposed` *(Pending owner decision on G0 fallback path; G0 is currently FALSIFIED on installed Orca `1.4.324`; G1/G2/G3 live probes unverified)*
- **Date**: 2026-12-29
- **Decision Room**: `MacTeam` (`PM`, `Research`, `Architect` — per owner ruling `#84`, ADR/Spec rounds involve `PM`, `Research`, and `Architect` only)
- **Linked Spec**: [docs/specs/orca-integration.md](../specs/orca-integration.md)
- **Tracked Item**: PM Item `#80` (spawned from `#78`: "update it to support Orca")
- **Upstream ADRs Preserved**: `docs/decisions.md` #4 (T3-specific behavior restricted to `Adapters/`), #9 (Generic clients never hijacked by T3 env vars), #13 (minimal CLI surface), and 8-layer DAG (`scripts/check_architecture_dag.py`)

---

## Context

`gemini-task-acp` drives macOS `Gemini.app` Task mode over ACP v1 NDJSON stdio with zero third-party dependencies (`swiftc`-only `Makefile`; root manifests like `Package.swift`/`package.json` are statically forbidden by `scripts/check_design_guards.py:48-56`), zero outbound network in `Sources/` (`check_design_guards.py:20-26`), strictly read-only SQLite (`SQLiteSupport.swift:18-45`, `mode=ro` + `PRAGMA query_only = ON`), and 4-layer structural blocking of host-level consent (`host-level-allow-blocked`). Today its two consumers are T3 Code (`T3CodeClientAdapter`) and generic ACP clients (`GenericClientAdapter`).

**Target outcome**: an Orca agent/bot can submit a prompt to `Gemini.app` Task mode and receive an answer in one turn, with a visible, scriptable approval or deterministic cancel path for in-task consent — not relying on a human watching the `Gemini.app` window.

**Verified evidence base (2026-12-29, exact scope checked)**:
1. **Installed Orca build (`1.4.324`, macOS `Info.plist`, verified by PM) & official docs (`orca.dev/docs`, 75 pages scanned by Research, changelog up to `1.4.326`)**:
   - **No native Custom ACP Agent entry exists on the installed build (`1.4.324`)**: renderer assets contain no `"add custom agent"` or `"acp agent"` UI strings. `customAgentCommand` (previously misattributed to Custom ACP Agents in an earlier draft) was traced by Research to **source-control AI actions** (`commitMessage` / `pullRequest` / `branchName` instructions), NOT ACP agent entries.
   - **No Custom ACP Agent or slot-borrowing doc exists on `orca.dev/docs`** (75 pages scanned, changelog `1.4.326`, 2026-12-29). The only citable official doc passages are:
     - `orca.dev/docs/agents/supported`: *"If an agent CLI is installed outside PATH, expand its row in Settings → Agents and enter the executable full path in Command"*.
     - `orca.dev/docs/settings`: custom launch arguments are an acknowledged override/opt-out.
   - Owner-cited Orca PR `#49643` and `#51062` (native Custom ACP Agents) are therefore **newer than installed Orca `1.4.324` and newer than the `1.4.326` changelog**.
2. **Adapter selection in `gemini-task-acp` (`ClientAdapter.swift:88-109, 221-235`; `AcpServer.swift:1345-1362`)**:
   - `Adapters/` contains **only two** adapters (`T3CodeClientAdapter` and `GenericClientAdapter` — no `HermesAdapter`).
   - `ClientAdapterRegistry.select` pins `GenericClientAdapter` (`adapterOverrideLocked = true`, ignoring `T3CODE_*`) **only** when `initialize.params.clientInfo.name` is explicit and NOT in the placeholder list (`""`, `"client"`, `"acp"`, `"acp client"`, `"acpclient"`, `"agent"`, `"unknown"`, `"generic"`, `"default"`, `"test"`, `"user"`, `"app"`, `"application"`, `"host"`, `ClientAdapter.swift:221-235`). A client reporting `"acp"` or empty/placeholder plus inherited `T3CODE_*` env vars routes to `T3CodeClientAdapter`. **What Orca actually sends on `initialize` is unverified live (Gate G1).**
3. **Model discovery (`AcpCodec.swift:43-65`, `AcpServer.swift:266-271, 347-402, 866-877`, `ModelCatalog.swift:114-142, 180-212`)**:
   - `initialize` returns no `models`/`modes`/`configOptions`; `session/new` returns `sessionId`, `models.{currentModelId, availableModels}`, and `configOptions[id="model"]` identically for `GenericClientAdapter` and `T3CodeClientAdapter` (`modes` is omitted; `session/set_mode` is a no-op stub). Without a running `Gemini.app` + Accessibility grant (and no env/plist cache), `availableModels` degrades to `[]` and `currentModelId = "default"`. **Whether Orca consumes these fields into its model selector is unverified live (Gate G3).**
4. **CLI launch strictness (`CLI.swift:3-45`)**:
   - ACP stdio starts **only** with 0 args, `--mock` alone, or exact `["--acp"]`. Any extra/unknown positional arg or flag (e.g., `acp`, `serve`, `--stdio`, `--acp --mock`) exits with code **`2`**.
5. **Multi-process concurrency**:
   - Separate `gemini-task-acp` processes sharing the same `GEMINI_TASK_ACP_STATE_DIR` coordinate via `ax-ui.lock` priority queue (`AXProcessLock.swift:30-674`) and per-session `session-leases/` (`SessionTurnLease.swift:6-297`), streaming DB replies and awaiting permissions in parallel; inside a single process, `AcpSessionServer.turnQueue` (`AcpServer.swift:38`) serializes entire turns (including 600s permission waits).
6. **Consent (`TurnPermissionFlow.swift:66-293`, `AcpCodec.swift:145-190`, `TurnExecutor.swift:479-502`)**:
   - Host-level consent (`actionField ∈ {4, 8, 10}`) is blocked across 4 layers. In-task consent (`actionCardF24`/`toolConsentF13`) sends `session/request_permission` (`allow-once`/`reject-once`, timeout `min(600s, turnDeadline)`). JSON-RPC error / `-32601` / invalid payload / `{ outcome: "cancelled" }` stops Gemini and returns `stopReason: "cancelled"`; a silent no-reply stalls up to 600s. **How Orca's ACP client handles `session/request_permission` is unverified live (Gate G2).**

---

## Decision

Adopt **Option 1 — Native Orca ACP Integration over Unmodified `GenericClientAdapter`**, strictly gated by pre-flight **Gate G0** (`target Orca build exposes a native Custom ACP Agent entry`):

- **Target Primary Path (requires G0 PASS — unavailable today on Orca `1.4.324`)**:
  - Once an Orca build containing PR `#49643`/`#51062` (or equivalent native Custom ACP Agent UI) lands and passes **G0**, register `gemini-task-acp` once in `Settings → Agents` with **0 args** (or exact `["--acp"]`), running one `gemini-task-acp` process per Orca session over shared `GEMINI_TASK_ACP_STATE_DIR` (`~/.config/gemini-task-acp`).
  - Keep `Core/`, `Driver/`, `Storage/`, `ACP/`, and `Adapters/` unmodified unless live Gates **G1/G2/G3** prove a concrete incompatibility (only bounded, ADR-4-compliant additions are allowed — see Linked Spec §2.3).
- **Compatibility Path (the ONLY immediately implementable Option 1 path while G0 fails on Orca `1.4.324`)**:
  - **Classification**: **Undocumented override usage** — NOT an official Orca feature or documented fallback (Research verified 0 custom-ACP or slot-borrowing pages across 75 pages of `orca.dev/docs` and changelog `1.4.326`; it repurposes the documented `Command` full-path override in `/docs/agents/supported` + custom launch-arg override in `/docs/settings`).
  - **Mechanism**: Point an existing built-in ACP agent row's `Command` field (e.g., the Hermes row in `Settings → Agents`) to a 2-line zero-arg wrapper (`#!/bin/sh\nexec /abs/path/to/gemini-task-acp`) that strips any slot-injected arguments (preventing `CLI.swift:38-44` exit `2`) and pins `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` until G1 captures Orca's live `initialize.params.clientInfo`.
  - **Mandatory Exit Condition**: **Undocumented override usage must not coexist long-term.** As soon as an Orca build passing **G0** lands and the Primary Path passes the identical live acceptance run (**G1–G3**), delete the borrowed-slot `Command` override and wrapper immediately.
  - **Risk if the borrowed slot rewrites `initialize.params.clientInfo`**:
    1. *Empty or placeholder name* (`""`, `"acp"`, `"client"`, `"agent"`, `"host"`, `ClientAdapter.swift:221-235`): inherited `T3CODE_*` env vars hijack the session into `T3CodeClientAdapter`.
    2. *Slot name (e.g. `"hermes"`)*: `Adapters/` has no `HermesAdapter` today, so `ClientAdapterRegistry.select` still routes to `GenericClientAdapter` (`ClientAdapter.swift:102-104`), **but** any future upstream `HermesAdapter` or fork `OrcaAdapter` keyed on `"orca"` would silently misroute without `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic`.
    3. *Orca's own explicit name (e.g. `"orca"`)*: pure launch-config override with zero protocol/adapter coupling (only CLI arg stripping via wrapper).
- **Consent truth rule**: Visible Orca approval UI if G2-live passes; documented **cancel-by-default** (`stopReason: "cancelled"`, never silent Allow) if Orca returns `-32601`/cancel; hard-block ADR `accepted` status if Orca silently ignores reverse requests (`> 30s` toward 600s stall).

### Decision Matrix (Session Ownership, Consent Landing & Cost)

*(Day figures below are itemized engineering estimates, not measured runtimes.)*

| Option | Session Ownership | Consent Landing (`session/request_permission`) | Estimated Cost Today | Concrete Future Change Anticipated & Deferred Cost | Verdict |
|---|---|---|---|---|---|
| **1. Native Orca ACP + `GenericClientAdapter`** *(G0-gated: Compatibility Path via Hermes `Command` override + zero-arg wrapper today on `1.4.324`; Primary Path when a G0-passing build lands)* | Orca native ACP runtime owns 1 `gemini-task-acp` process per session/tab/bot (shared `stateDir` for `ax-ui.lock` + parallel DB streaming) | Native ACP `session/request_permission` → Orca ACP client UI (or documented cancel-by-default on `-32601`); host-level consent 4-layer blocked | **~0.5–1 day** (2-line wrapper + run G0–G3 live probes + add offline Orca mock tests & setup doc) | Protects against Orca native Custom ACP Agent release (PR `#49643`/`#51062`) & upstream `gemini-task-acp` updates; **~0 days** fork rebase cost while `Core/`/`Driver/`/`Storage/`/`ACP/` stay untouched | **Recommended** *(subject to owner choice on G0-failed `1.4.324`: run Compatibility Path now vs wait for G0 build)* |
| **2. Out-of-Process MCP Server Facade (`gemini_task_ask` / `follow_up`)** | Moved out of Orca ACP into a new stateful MCP wrapper owning internal ACP `sessionId` mapping, idle eviction, and crash recovery | Must invent a custom consent bridge (MCP elicitation / async approval) or hard-cancel every in-task consent card | **~3–5 days** (MCP server + session registry + consent bridge + tests) | **~10–15 days** maintaining dual ACP + MCP session/consent stacks as Orca ACP & upstream evolve; justified **only** if non-Gemini bots (`pi`/`claude`/`codex`) need Gemini as a mid-turn sub-tool or G3-live proves `orca bot create --agent` rejects the ACP target | Deferred (companion-only) |
| **3. `pi` Provider Extension (`stream`/`streamSimple`)** | Stateless LLM completion contract; requires fragile message-history diffing to fake stateful `Gemini.app` chats | **Broken by construction** — unidirectional stream has no reverse-request consent channel (600s stall or silent force-cancel) | **~4–6 days** (lossy event mapper + tool-call suppression) | Pressures `Core/`/`Driver/` to violate upstream ADR 4 (`check_design_guards.py:193-211`); silent loss of autonomous tools, base64 images & post-answer thoughts | **Rejected** |

### Rejected Short-Term Hacks (Today vs Future Cost)

| Rejected Hack | Estimated Cost Today | Estimated Future Cost When Assumptions Change | Why Rejected |
|---|---|---|---|
| **Hack A: Direct terminal shell-out** (bot runs `.build/gemini-task-acp` ad-hoc over stdio in shell) | **0 days now** | **~8–12 days** when multi-turn consent, concurrent bots, session cleanup, or automated pass/fail checks are required (retrofitting session lifecycle, lock/stateDir governance, consent visibility, harness tests) | Orphaned sessions pile up in `Gemini.app`, consent has zero visible Orca path (600s stall or Keychain modal hang), and turn outcomes cannot be cleanly scripted. |
| **Hack B: Premature MCP-first wrapper ("works for all agents")** | **~3–5 days now** | **~10–15 days** once a G0-passing Orca build ships (maintaining two diverging session registries and two consent mechanisms across upstream updates) | Moves session ownership out of Orca ACP and builds bespoke consent machinery to bypass waiting on/using native ACP. |

---

## Consequences

### Positive
- **Zero fork divergence in `Core/`/`Driver/`/`Storage/`/`ACP/`**: All 6 static design guards (`check_design_guards.py`: 0 violations across 134 Swift files) and the 8-layer DAG (`check_architecture_dag.py`: 0 violations across 133 Swift files) remain untouched.
- **Honest gating against reality**: Pre-flight **G0** prevents building or documenting against an unshipped UI feature while giving the owner an explicit, time-bounded Compatibility Path on `1.4.324`.
- **Parallel streaming preserved**: Process-per-session sharing `GEMINI_TASK_ACP_STATE_DIR` avoids single-process `AcpSessionServer.turnQueue` full-turn serialization while `ax-ui.lock` guards short AX clicks.

### What Becomes Harder (Explicit Tradeoffs)
- **Installed Orca `1.4.324` cannot run the Primary Path today**: Adopting Option 1 immediately requires either accepting the undocumented Hermes-row `Command` override + zero-arg wrapper until a G0-passing build lands, or pausing implementation until Orca upgrades.
- **Shared `GEMINI_TASK_ACP_STATE_DIR` is a hard invariant**: Isolating `HOME` or `GEMINI_TASK_ACP_STATE_DIR` per bot/worktree breaks `ax-ui.lock` and causes concurrent AX/clipboard collisions.
- **Headless Keychain & TCC friction**: Accessibility TCC attaches to `Orca.app`; ad-hoc rebuilds invalidate Keychain ACL, and default `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=true` (`RuntimeConfig.swift:115-126`) hangs headless runs unless pre-authorized (`authorize-keychain --json`) or overridden to `0`.
- **Chat accumulation**: `.generic` sessions are ignored by `delete-on-close=delegated` (`SessionStore.swift:41-43`), requiring `GEMINI_TASK_ACP_DELETE_ON_CLOSE=all` or periodic `gc-chats --all --apply` for ephemeral bots.
- **No automatic cross-agent sub-tool delegation**: Non-Gemini bots (`pi`/`claude`/`codex`) cannot call Gemini Task mode mid-turn under Option 1 alone.

### Unverified Claims (Gated — Not Yet Measured)

Every claim below has **NOT** been measured live and remains **`unverified`** until its named gate in [docs/specs/orca-integration.md](../specs/orca-integration.md) is executed:

1. **Native Custom ACP Agent availability on target Orca build** — **`unverified` (FALSIFIED on installed `1.4.324`; PR `#49643`/`#51062` newer than `1.4.326` changelog)** → **Gate G0** (`pre-accept`, owner/install checker).
2. **Exact `initialize.params.clientInfo` sent by Orca** (whether explicit non-placeholder like `"orca"`, slot name `"hermes"`, or hijackable placeholder `"acp"`/`"client"`/`"agent"`/`"host"`, plus exact CLI argv injected by the Hermes row) — **`unverified`** → **Gate G1** (`pre-accept`, owner or `Dev` spike).
3. **Orca ACP client handling of `session/request_permission`** (visible Allow/Reject UI vs immediate `-32601`/cancel vs silent 600s stall) — **`unverified`** → **Gate G2-live** (`pre-accept`, owner or `Dev` spike).
4. **Orca model-list ingestion from `session/new` (`models`/`configOptions`) and `orca bot create --agent <id>` end-to-end 1-turn execution** — **`unverified`** → **Gate G3-live** (`pre-accept`, owner or `Dev` spike).
5. **Cross-process concurrency under real Orca multi-session spawning (shared `GEMINI_TASK_ACP_STATE_DIR` verification)** — **`unverified`** → **Gate G4** (`pre-implementation` offline mock + `post-implementation` live check, `Dev` / `Review`).
6. **End-to-end regression suite (`run_unit_shards.py` 37 suites + `test_acp_mock.py` + `KEYCHAIN_INTERACTION=0` fail-fast)** after adding Orca mock tests — **`unverified`** until test commit runs → **Gate G5** (`post-implementation`, CI / `Review`).

---

## Alternatives Considered

- **Option 2 (Out-of-Process MCP Server Facade)**: Rejected as primary integration because wrapping ACP behind MCP duplicates session ownership and invents custom consent machinery; retained solely as a separate companion ADR if non-Gemini bots require Gemini as a mid-turn tool or G3-live shows `orca bot create --agent` cannot target the ACP path.
- **Option 3 (`pi` Provider Extension)**: Permanently rejected — structurally incompatible with `session/request_permission` and `Gemini.app`'s autonomous `tool_call`/`tool_call_update` lifecycle, lossy on images/post-answer thoughts, and pressures `Core/`/`Driver/` to violate upstream ADR 4.
- **Direct Terminal Shell-Out (Hack A) & Premature MCP-First Wrapper (Hack B)**: Rejected for the itemized deferred costs above.
