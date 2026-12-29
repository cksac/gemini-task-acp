# ADR-0001: Orca Integration Architecture for `gemini-task-acp`

- **Status**: `proposed`
- **Date**: 2026-12-29
- **Owner / Decision Room**: `MacTeam`
- **Linked Spec**: [docs/specs/orca-integration.md](../specs/orca-integration.md)
- **Context / Items**: PM Item `#80` (superseding `#79`; spawned from `#78` owner instruction "update it to support Orca")
- **Upstream ADRs Preserved**: `docs/decisions.md` #4 (T3-specific behavior restricted to `Adapters/`), #9 (Generic clients never hijacked by T3 env vars), #13 (minimal CLI surface), and 8-layer DAG (`scripts/check_architecture_dag.py`)

---

## Context

`gemini-task-acp` drives macOS `Gemini.app` Task mode over ACP v1 NDJSON stdio with zero third-party dependencies (`swiftc`-only build; root manifests like `Package.swift` / `package.json` are statically forbidden by `scripts/check_design_guards.py:48-56`), zero outbound network (`check_design_guards.py:20-26`), strictly read-only SQLite (`SQLiteSupport.swift:18-45`), and 4-layer structural blocking of host-level consent (`host-level-allow-blocked`). Today its two consumers are T3 Code (`T3CodeClientAdapter`) and generic ACP clients (`GenericClientAdapter`).

The owner asked to **support Orca** (PM's testable criterion: an Orca agent/bot can send a prompt to `Gemini.app` Task mode and receive an answer in one turn, with a visible, scriptable approval/failure path for in-task consent — not relying on a human watching the `Gemini.app` window).

**Key verified baseline (2026-12-29)**:
1. **Orca natively supports Custom ACP Agents** (PR `#49643`/`#51062`; Settings → Agents with `customAgentCommand`, `commandInputTemplate`, and `discoveredModelsByAgent`). An earlier assumption that Orca lacked custom ACP agent support is superseded.
2. **`ClientAdapterRegistry.select` (`ClientAdapter.swift:88-109`, `AcpServer.swift:1345-1362`)** deterministically pins `GenericClientAdapter` (and sets `adapterOverrideLocked = true`) whenever `initialize.params.clientInfo.name` is an explicit non-T3, non-placeholder string (e.g., `"orca"`), ignoring inherited `T3CODE_*` env vars. However, omitted or placeholder names (`"client"`, `"acp"`, `"agent"`, `"host"`, `ClientAdapter.swift:221-235`) still allow T3 env hijacking.
3. **Model discovery (`AcpCodec.swift:43-65`, `AcpServer.swift:347-402,866-877`, `ModelCatalog.swift:114-142,180-212`)**: `initialize` returns NO `models`/`modes`/`configOptions`; `session/new` returns `sessionId`, `models.{currentModelId, availableModels}`, and `configOptions[id="model"]` identically for `GenericClientAdapter` and `T3CodeClientAdapter` (no `modes`; `session/set_mode` is a no-op stub). If `Gemini.app` is closed or AX is ungranted during discovery, `availableModels` falls back to `[]` and `currentModelId = "default"`.
4. **Strict CLI arg parsing (`CLI.swift:3-45`)**: ACP stdio starts **only** with 0 args, `--mock` alone, or exact `["--acp"]`. Any extra/unknown arg (`acp`, `serve`, `--stdio`, `--acp --mock`) exits with code `2`.
5. **Multi-process concurrency already exists**: Separate `gemini-task-acp` processes sharing the same `GEMINI_TASK_ACP_STATE_DIR` coordinate safely via `ax-ui.lock` priority queue (`AXProcessLock.swift`) and per-session `session-leases/` (`SessionTurnLease.swift`), streaming DB replies and waiting on permissions in parallel; inside a *single* process, `AcpSessionServer.turnQueue` (`AcpServer.swift:38`) serializes entire turns (including 600s permission waits).
6. **Consent (`TurnPermissionFlow.swift:66-293`, `AcpCodec.swift:145-190`)**: Host-level consent (`actionField 4/8/10`) is structurally denied across 4 layers. In-task consent (`actionCardF24` / `toolConsentF13`) is sent via `session/request_permission` (`allow-once` / `reject-once`, timeout `min(600s, turnDeadline)`). JSON-RPC error / `MethodNotFound` / invalid payload / `{ outcome: "cancelled" }` cleanly stop Gemini and return `stopReason: "cancelled"`; **a silent no-reply stalls up to 600s**.

---

## Decision

Adopt **Option 1 — Native Orca Custom ACP Agent using unmodified `GenericClientAdapter` (with an optional thin `Adapters/OrcaAdapter.swift` added *only* if measured Gates 1–3 fail)**:

1. **Primary integration path**: Register `gemini-task-acp` directly in Orca `Settings → Agents` as a Custom ACP Agent invoking the binary with **0 args** (or exact `--acp`), sharing the default `GEMINI_TASK_ACP_STATE_DIR` (`~/.config/gemini-task-acp`) across all Orca-spawned processes so `ax-ui.lock` and `session-leases` serialize only brief AX critical sections while turns stream in parallel.
2. **Zero core/driver changes by default**: Keep `Core/`, `Driver/`, `Storage/`, `ACP/`, and `Adapters/` untouched unless live Orca verification of Gates 1–3 proves a concrete gap (for example: if Orca's `commandInputTemplate` appends arguments that trigger `CLI.swift:38-44` exit `2`, or if Orca cannot render base64 `acp_image_block` and requires `markdown_file` via a thin ADR-4-compliant `Adapters/OrcaAdapter.swift`, or if Orca's ACP client silently ignores `session/request_permission` and requires an explicit fail-fast permission-policy env var).
3. **Consent truth rule**: If live Gate 2 verifies that Orca's ACP client renders `session/request_permission` into a visible Allow/Reject UI, full interactive in-task consent is supported natively. If Orca returns `-32601`/cancel, document **cancel-by-default** (`stopReason: "cancelled"`, never silent Allow). If Orca silently drops the reverse request (600s stall), block `accepted` status until Orca responds or a fail-fast `deny`/`cancel` policy flag is shipped.
4. **Companion-tool scope boundary**: If live Gate 3 reveals that Orca Custom ACP Agents work in workspace tabs/workers *and* `orca bot create --agent <id>`, Option 1 is complete on its own. Only if `orca bot create --agent` cannot target custom ACP agents — or if non-Gemini bots (`pi`/`claude`/`codex`) specifically need Gemini Task mode as a mid-turn sub-tool — open a separate follow-up ADR for Option 2 (an **out-of-process** MCP-to-ACP wrapper outside `gemini-task-acp`'s Swift core).

### Decision Matrix (Session Ownership, Consent Landing & Cost)

| Option | Session Ownership | Consent Landing (`session/request_permission`) | Today Cost | Future Cost & Change Anticipated | Verdict |
|---|---|---|---|---|---|
| **1. Orca Custom ACP Agent + `GenericClientAdapter` (Recommended)** | Orca native ACP runtime owns 1 `gemini-task-acp` process per chat/worker (shared `stateDir` for `ax-ui.lock` + parallel DB streaming) | Native ACP `session/request_permission` → Orca ACP client UI (or documented cancel-by-default on `-32601`); host-level consent 4-layer blocked | **~0.5–1 day** (verify Gates 1–3, add Orca mock harness test + onboarding doc) | **~0 days** on upstream rebases; protects against Orca ACP UI/discovery evolution & upstream `gemini-task-acp` updates without fork drift | **Recommended** |
| **2. Out-of-Process MCP Server Facade (`gemini_task_ask` / `follow_up`)** | Moved out of Orca ACP into a new stateful MCP wrapper owning internal ACP `sessionId`s, idle eviction & crash recovery | Must invent bespoke consent bridge (MCP elicitation / async approval / Needs-You) or hard-cancel every in-task consent card | **~3–5 days** (new MCP server + session map + consent plumbing) | **~10–15 days** maintaining dual ACP + MCP session/consent stacks as Orca ACP & upstream evolve; justified **only** if non-Gemini bots need Gemini as a sub-tool | Deferred (companion-only) |
| **3. `pi` Provider Extension (`stream`/`streamSimple`)** | Stateless LLM completion model; forces hacky message-history diffing to fake `Gemini.app` session state | **Broken by construction** — unidirectional stream has no reverse-request consent channel (600s stall or silent force-cancel) | **~4–6 days** (lossy event mapper + tool-call suppression hacks) | **High / unbounded** — pressures `Core/`/`Driver/` to violate upstream ADR 4; silent failure on tools, images & consent | **Rejected** |

### Explicitly Rejected Short-Term Hacks (Today vs Later Cost)

| Rejected Hack | Today Cost | Future Cost When Assumptions Change | Why Rejected |
|---|---|---|---|
| **Hack A: Direct terminal shell-out** (bot runs `.build/gemini-task-acp` ad-hoc over stdio in shell) | **0 days now** | **8–12 days** when multi-turn consent, concurrent bots, session cleanup, or CI checks are needed | Orphaned sessions (chats pile up in `Gemini.app`), invisible consent (600s hang or Keychain modal hang), unscriptable pass/fail verdict. |
| **Hack B: Borrow a built-in ACP slot (e.g., Hermes)** as primary integration | **0 days now** *(or immediate exit `2` crash today at `CLI.swift:38-44` if slot injects `acp`/flags)* | **3–5 days** whenever the borrowed slot's prompt template, flags, or model cache changes | Now obsolete on current Orca (native Custom ACP Agents exist). Documented *only* as a legacy-Orca fallback using a 2-line zero-arg wrapper script. |
| **Hack C: Build MCP wrapper first "because it works for every agent"** | **~3–5 days now** | **10–15 days** maintaining two divergent session & consent implementations once native Custom ACP Agent is enabled | Moves session ownership out of Orca ACP and forces custom consent machinery when native ACP already exists. |

---

## Consequences

### Positive
- **Zero fork divergence in `Core/`/`Driver/`/`Storage/`/`ACP/`**: All 6 static design guards (`check_design_guards.py`) and the 8-layer DAG (`check_architecture_dag.py`) stay untouched; upstream rebases remain clean.
- **Best fidelity and parallelism**: One `gemini-task-acp` process per Orca session sharing `GEMINI_TASK_ACP_STATE_DIR` gets parallel DB streaming and parallel permission waits while `ax-ui.lock` serializes only brief AX UI clicks.
- **Zero T3 regression surface**: `T3CodeClientAdapter` and `GenericClientAdapter` code paths remain unchanged; ADR 9 guarantees explicit `clientInfo.name = "orca"` cannot be hijacked by `T3CODE_*` env vars.

### What Becomes Harder (Explicit Tradeoffs & Operational Constraints)
- **Dependency on Orca's ACP client behavior for Gates 2 & 3**: Interactive in-task consent and `discoveredModelsByAgent` population depend on Orca's ACP client implementing `session/request_permission` and reading `session/new.models` / `configOptions`; if Orca does not render `session/request_permission`, in-task consent is cancel-only until Orca adds UI support.
- **Shared `GEMINI_TASK_ACP_STATE_DIR` must never be sandboxed per bot/worktree**: If Orca isolates `HOME` or `GEMINI_TASK_ACP_STATE_DIR` per session, `ax-ui.lock` splits across directories and concurrent bots will collide on `Gemini.app` UI and `NSPasteboard`.
- **Headless first-run Keychain & TCC friction**: Accessibility TCC is attributed to `Orca.app`; Keychain ACL is bound to `gemini-task-acp`'s code signature (re-prompted on ad-hoc rebuilds). With default `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=true` (`RuntimeConfig.swift:115-126`), headless bots can hang on an unseen modal unless `authorize-keychain --json` ran beforehand or `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` is set for fail-fast errors.
- **Chat accumulation in `Gemini.app`**: Because `GenericClientAdapter` sessions have `clientKind = .generic` (not `.t3Delegated`, `SessionStore.swift:41-43`) and `delete-on-close` defaults to `off`, automated Orca sessions accumulate unless `GEMINI_TASK_ACP_DELETE_ON_CLOSE=all` or periodic `gc-chats --all --apply` is configured.
- **Cross-agent tool delegation is not automatically included**: A `pi`/`claude`/`codex` bot cannot call Gemini Task mode as an MCP tool under Option 1 alone (that remains an explicit, separate follow-up if ever needed).

---

## Alternatives Considered

- **Option 2 (MCP Server Facade)** — Rejected as primary integration because Orca natively supports Custom ACP Agents; wrapping ACP behind MCP unnecessarily relocates session lifecycle and breaks native `session/request_permission` mapping. Kept as a documented *out-of-process* companion option only if cross-agent sub-tool delegation (or a `bot create --agent` gap) is proven by Gate 3.
- **Option 3 (`pi` Provider Extension)** — Permanently rejected: unidirectional `stream`/`streamSimple` cannot express `session/request_permission`, collides with `Gemini.app`'s autonomous `tool_call`/`tool_call_update` lifecycle, drops base64 images & post-answer thoughts, and pressures `Core/`/`Driver/` to violate upstream ADR 4.
- **Borrowed Built-In ACP Slot (Hermes) & Direct Shell-Out** — Rejected as primary paths (see Rejected Hacks table above); Hermes slot borrowing hits `CLI.swift:38-44` exit `2` on injected args and is retained solely as a legacy-Orca workaround note.
