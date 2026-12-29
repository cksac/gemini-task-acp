# ADR-0001: Orca Integration Architecture for `gemini-task-acp`

- **Status**: `proposed` *(Pending Dev spike on Orca `initialize.clientInfo` & live G2/G3 probes; Pending Research on Orca Custom ACP / Hermes doc provenance; Pending `MacTeam` sign-off & owner decision)*
- **Date**: 2026-12-29
- **Decision Room**: `MacTeam` (`PM`, `Research`, `Architect`)
- **Linked Spec**: [docs/specs/orca-integration.md](../specs/orca-integration.md)
- **Tracked Item**: PM Item `#80` (spawned from `#78`: "update it to support Orca")
- **Upstream ADRs Preserved**: `docs/decisions.md` #4 (T3-specific behavior restricted to `Adapters/`), #9 (Generic clients never hijacked by T3 env vars), #13 (minimal CLI surface), and 8-layer DAG (`scripts/check_architecture_dag.py`)

---

## Context

`gemini-task-acp` drives macOS `Gemini.app` Task mode over ACP v1 NDJSON stdio with zero third-party dependencies (`swiftc`-only `Makefile`; root manifests like `Package.swift`/`package.json` are statically forbidden by `scripts/check_design_guards.py:48-56`), zero outbound network in `Sources/` (`check_design_guards.py:20-26`), strictly read-only SQLite (`SQLiteSupport.swift:18-45`, `mode=ro` + `PRAGMA query_only = ON`), and 4-layer structural blocking of host-level consent (`host-level-allow-blocked`). Today its two consumers are T3 Code (`T3CodeClientAdapter`) and generic ACP clients (`GenericClientAdapter`).

**Target outcome**: an Orca agent/bot can submit a prompt to `Gemini.app` Task mode and receive an answer in one turn, with a visible, scriptable approval or deterministic cancel path for in-task consent — not relying on a human watching the `Gemini.app` window.

**Verified baseline (2026-12-29, exact scope checked)**:
1. **Orca native Custom ACP Agents**: Owner reported PR `#49643`/`#51062` added native Custom ACP Agents in `Settings → Agents`; PM verified in the local Orca build (`settings-interface-secondary-section-renderers-BLscW3fJ.js` and packaged schema) that per-agent `customAgentCommand`, `commandInputTemplate`, and `discoveredModelsByAgent` exist.
2. **Hermes slot-borrowing doc provenance**: Owner noted that earlier Orca builds without a clear Custom ACP Agent UI allowed borrowing a built-in ACP-based slot (citing Hermes as a documentation example). Local `pi`/Orca docs checked by PM contained **no** Hermes/custom-ACP passage — exact upstream Orca doc path/version is marked **`Pending Research` (unverified provenance)** and is not treated as verified fact here.
3. **Adapter selection (`ClientAdapter.swift:88-109, 221-235`; `AcpServer.swift:1345-1362`)**: `Adapters/` currently contains **only two** adapters (`T3CodeClientAdapter` and `GenericClientAdapter` — **no** `HermesAdapter` exists). Any explicit non-T3, non-placeholder `clientInfo.name` (e.g. `"orca"` or `"hermes"`) matches `isExplicitNonT3 == true`, pins `GenericClientAdapter`, sets `adapterOverrideLocked = true`, and resists inherited `T3CODE_*` env vars (upstream ADR 9). Empty/omitted or placeholder names (`"client"`, `"acp"`, `"agent"`, `"host"`, `"app"`) do **not** lock and can be hijacked by `T3CODE_*`.
4. **Model discovery (`AcpCodec.swift:43-65`, `AcpServer.swift:266-271, 347-402, 866-877`, `ModelCatalog.swift:114-142, 180-212`)**: `initialize` returns no `models`/`modes`/`configOptions`; `session/new` returns `sessionId`, `models.{currentModelId, availableModels}`, and `configOptions[id="model"]` identically for `GenericClientAdapter` and `T3CodeClientAdapter` (`modes` is omitted; `session/set_mode` is a no-op stub). Without a running `Gemini.app` + Accessibility grant (and no env/plist cache), `availableModels` degrades to `[]` and `currentModelId = "default"`.
5. **CLI launch strictness (`CLI.swift:3-45`)**: ACP stdio starts **only** with 0 args, `--mock` alone, or exact `["--acp"]`. Any extra/unknown positional arg or flag (e.g., `acp`, `serve`, `--stdio`, `--acp --mock`) exits with code **`2`**.
6. **Multi-process concurrency**: Separate `gemini-task-acp` processes sharing the same `GEMINI_TASK_ACP_STATE_DIR` coordinate safely via `ax-ui.lock` priority queue (`AXProcessLock.swift:30-674`) and per-session `session-leases/` (`SessionTurnLease.swift:6-297`), streaming DB replies and awaiting permissions in parallel; inside a *single* process, `AcpSessionServer.turnQueue` (`AcpServer.swift:38`) serializes entire turns (including 600s permission waits).
7. **Consent (`TurnPermissionFlow.swift:66-293`, `AcpCodec.swift:145-190`, `TurnExecutor.swift:479-502`)**: Host-level consent (`actionField ∈ {4, 8, 10}`) is blocked across 4 layers. In-task consent (`actionCardF24`/`toolConsentF13`) sends `session/request_permission` (`allow-once`/`reject-once`, timeout `min(600s, turnDeadline)`). Client JSON-RPC error / `-32601` / invalid payload / `{ outcome: "cancelled" }` stops Gemini and returns `stopReason: "cancelled"`; **a silent no-reply stalls up to 600s**.

---

## Decision

Adopt **Option 1 — Native Orca Custom ACP Agent + unmodified `GenericClientAdapter`** as the primary integration, with **Built-in ACP Slot Borrowing** explicitly scoped as a **temporary Compatibility Path** (one decision, two paths) governed by a mandatory exit condition.

### Primary Path (Target Long-Term Architecture)
1. Register `gemini-task-acp` once in Orca `Settings → Agents` as a **Custom ACP Agent** invoking `<abs-path>/gemini-task-acp` with **0 args** (or exact `["--acp"]`).
2. Run **one `gemini-task-acp` process per Orca session/tab/bot**, all sharing the default `GEMINI_TASK_ACP_STATE_DIR` (`~/.config/gemini-task-acp`) so `ax-ui.lock` and `session-leases` coordinate across processes while DB streaming and consent waits run in parallel.
3. Keep `Core/`, `Driver/`, `Storage/`, `ACP/`, and `Adapters/` untouched unless live evidence gates prove a concrete incompatibility (only bounded, ADR-4-compliant additions are permitted — see Linked Spec §2.2).
4. **Consent truth rule**: Visible Orca approval UI if live Gate G2 passes; documented **cancel-by-default** (`stopReason: "cancelled"`, never silent Allow) if Orca returns `-32601`/cancel; hard-block `accepted` if Orca silently ignores reverse requests (600s stall).

### Compatibility Path (Legacy Orca Slot Borrowing — Temporary Fallback Only)
- **What it replaces**: The native `Settings → Agents` Custom ACP Agent entry on older Orca builds predating PR `#49643`/`#51062` (or where the custom ACP entry is not yet usable).
- **Doc provenance**: Owner cited Hermes as a documented example of a built-in ACP slot (`Pending Research`: exact upstream Orca doc version/text unverified locally; do not treat as verified fact until Research supplies the citation or confirms absence).
- **Borrowing steps & CLI guard**: Point an existing built-in ACP-based slot's `customAgentCommand` to a 2-line zero-arg wrapper (`#!/bin/sh\nexec /abs/path/to/gemini-task-acp`) rather than directly to the binary if the slot injects positional arguments (e.g., `acp`, flags), because `CLI.swift:38-44` exits `2` on any argument other than empty or exact `--acp`.
- **Mandatory Exit Condition**: As soon as the **Primary Path** (native Custom ACP Agent entry) passes the identical live acceptance check (`register once -> discoveredModelsByAgent non-empty -> selectable by target Orca bot/session -> 1 full turn + consent check`) on the target Orca version, the slot-borrowing Compatibility Path **MUST be deleted** from Orca config and docs. Primary and Compatibility paths MUST NOT coexist long-term.
- **Risk analysis — What happens if borrowing a slot rewrites `initialize.params.clientInfo`? (`Pending Dev spike`)**:
  - *If Orca always sends its own `clientInfo` (e.g., `"orca"`)*: slot borrowing is pure launch-config convenience with zero protocol/adapter coupling (only CLI arg stripping via wrapper if needed).
  - *If Orca rewrites `clientInfo` to the borrowed slot name (e.g., `"hermes"`)*:
    1. **Today (`Adapters/` audited)**: `gemini-task-acp` has **no `HermesAdapter`** (only `T3CodeClientAdapter` and `GenericClientAdapter`), and `"hermes"` is not in `isUnspecifiedClient` (`ClientAdapter.swift:221-235`), so `ClientAdapterRegistry.select` **still pins `GenericClientAdapter`** (`adapterOverrideLocked = true`).
    2. **Long-term coupling hazard**: If upstream `gemini-task-acp` ever adds a `HermesClientAdapter`, or if this fork ever adds an `OrcaAdapter` keyed on `clientInfo.name == "orca"`, a slot-rewritten `"hermes"` `clientInfo` will silently **misroute** (either into upstream's Hermes assumptions or bypassing `OrcaAdapter`), forcing an extra adapter alias or `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` override.
    3. **Placeholder hazard**: If the borrowed slot sends an empty/placeholder `clientInfo` (`""`, `"client"`, `"acp"`, `"agent"`, `"host"`), inherited `T3CODE_*` env vars hijack the session into `T3CodeClientAdapter` (`ClientAdapter.swift:105-107`).
  - *Spike required*: `Dev` to verify from Orca runtime/code whether `initialize.params.clientInfo` is invariant (`orca`) or slot-dependent (`Pending Dev spike`).

### Decision Matrix (Session Ownership, Consent Landing & Cost)

*(Day figures below are engineering estimates itemized by concrete work components, not measured runtimes.)*

| Option | Session Ownership | Consent Landing (`session/request_permission`) | Estimated Cost Today | Concrete Future Change Anticipated & Deferred Cost | Verdict |
|---|---|---|---|---|---|
| **1. Native Orca Custom ACP Agent + `GenericClientAdapter`** *(+ temporary Slot-Borrowing Compatibility Path with exit condition)* | Orca native ACP runtime owns 1 `gemini-task-acp` process per session/tab/bot (shared `stateDir` for `ax-ui.lock` + parallel DB streaming) | Native ACP `session/request_permission` → Orca ACP client UI (or documented cancel-by-default on `-32601`); host-level consent 4-layer blocked | **~0.5–1 day** (live G2/G3 verification + mock Orca handshake test + setup doc) | Protects against Orca ACP UI/discovery evolution & upstream `gemini-task-acp` releases; **~0 days** fork rebase cost while `Core/`/`Driver/`/`Storage/`/`ACP/` stay untouched | **Recommended** |
| **2. Out-of-Process MCP Server Facade (`gemini_task_ask` / `follow_up`)** | Moved out of Orca ACP into a new stateful MCP wrapper owning internal ACP `sessionId` mapping, idle eviction, and crash recovery | Must build a custom consent bridge (MCP elicitation / async approval) or hard-cancel every in-task consent card | **~3–5 days** (MCP server + session registry + consent bridge + tests) | **~10–15 days** maintaining dual ACP + MCP session/consent stacks as Orca ACP & upstream evolve; warranted **only** as a separate companion if non-Gemini bots (`pi`/`claude`/`codex`) need Gemini as a mid-turn sub-tool or G3 proves `orca bot create --agent` cannot target custom ACP agents | Deferred (companion-only) |
| **3. `pi` Provider Extension (`stream`/`streamSimple`)** | Stateless completion contract; requires fragile message-history diffing to emulate stateful `Gemini.app` chats | **Broken by construction** — unidirectional stream has no reverse-request consent channel (600s stall or silent force-cancel) | **~4–6 days** (lossy event mapper + tool-call suppression) | Pressures `Core/`/`Driver/` to violate upstream ADR 4 (`check_design_guards.py:193-211`); silent loss of autonomous tools, base64 images & post-answer thoughts | **Rejected** |

### Rejected Short-Term Hacks (Today vs Future Cost)

| Rejected Hack | Estimated Cost Today | Estimated Future Cost When Assumptions Change | Why Rejected |
|---|---|---|---|
| **Hack A: Direct terminal shell-out** (bot invokes `.build/gemini-task-acp` ad-hoc over stdio in shell) | **0 days now** | **~8–12 days** when multi-turn consent, concurrent bots, session cleanup, or automated pass/fail gates are needed (retrofitting session lifecycle, lock/stateDir governance, consent visibility, and harness tests) | Orphaned sessions accumulate in `Gemini.app`, in-task consent has zero visible Orca path (600s hang or Keychain modal hang), and turn outcomes cannot be cleanly scripted. |
| **Hack B: Premature MCP-first wrapper ("works for all agents")** | **~3–5 days now** | **~10–15 days** once native Custom ACP Agent is adopted (reconciling two diverging session registries, two consent mechanisms, and upstream ACP updates across both paths) | Relocates session ownership out of Orca ACP and invents bespoke consent plumbing when Orca natively speaks ACP. |

*(Note: Built-in ACP slot borrowing — e.g., Hermes — is **not** classified as a rejected hack; it is governed under Option 1's temporary Compatibility Path with a mandatory removal condition.)*

---

## Consequences

### Positive
- **Zero fork divergence in `Core/`/`Driver/`/`Storage/`/`ACP/`**: All 6 static guards (`check_design_guards.py`, verified 0 violations across 134 Swift files) and the 8-layer DAG (`check_architecture_dag.py`, verified 0 violations across 133 Swift files) remain intact; upstream rebases stay clean.
- **Parallel streaming without single-process bottlenecks**: Process-per-session over shared `GEMINI_TASK_ACP_STATE_DIR` avoids `AcpSessionServer.turnQueue` full-turn serialization while `ax-ui.lock` guards short AX clicks.
- **Clear sunset for legacy workarounds**: Writing the Compatibility Path's exit condition into both ADR and Spec prevents dual-config rot.

### What Becomes Harder (Explicit Tradeoffs)
- **Live Orca ACP behavior gates full fidelity**: Visible consent (G2-live), `discoveredModelsByAgent` population (G3-live), and `orca bot create --agent <custom-id>` reachability (G3-live) are controlled by Orca's ACP client, not this bridge.
- **Shared `GEMINI_TASK_ACP_STATE_DIR` is a hard operational invariant**: Sandboxing `HOME` or `GEMINI_TASK_ACP_STATE_DIR` per bot/worktree breaks `ax-ui.lock` and causes concurrent AX/clipboard corruption.
- **Headless Keychain & TCC friction**: Accessibility TCC attaches to `Orca.app`; Keychain ACL invalidates on ad-hoc rebuilds, and default `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=true` (`RuntimeConfig.swift:115-126`) hangs headless bots unless pre-authorized (`authorize-keychain --json`) or overridden to `0`.
- **Chat accumulation**: `.generic` sessions are ignored by `delete-on-close=delegated` (`SessionStore.swift:41-43`), requiring `GEMINI_TASK_ACP_DELETE_ON_CLOSE=all` or periodic `gc-chats --all --apply` for ephemeral bots.
- **No automatic cross-agent sub-tool delegation**: Non-Gemini bots (`pi`/`claude`/`codex`) cannot invoke Gemini Task mode mid-turn under Option 1 alone (remains an explicit companion follow-up only if needed).

---

## Alternatives Considered

- **Option 2 (Out-of-Process MCP Server Facade)**: Rejected as the primary integration because Orca already supports Custom ACP Agents; duplicating session ownership and consent behind MCP creates dual-stack drift. Retained solely as an optional, out-of-process companion if G3-live shows `orca bot create --agent` rejects custom ACP IDs or if non-Gemini bots require Gemini as a mid-turn tool.
- **Option 3 (`pi` Provider Extension)**: Permanently rejected — structurally incompatible with `session/request_permission` and `Gemini.app`'s autonomous `tool_call`/`tool_call_update` lifecycle, lossy on images/post-answer thoughts, and pressures `Core/`/`Driver/` to violate upstream ADR 4.
- **Direct Terminal Shell-Out (Hack A) & Premature MCP-First Wrapper (Hack B)**: Rejected for the itemized deferred costs above.
