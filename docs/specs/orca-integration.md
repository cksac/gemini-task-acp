# Design Spec: `gemini-task-acp` Orca Integration

- **Linked ADR**: [docs/adr/0001-orca-integration.md](../adr/0001-orca-integration.md) (`Status: proposed`)
- **Target Repo**: `cksac/gemini-task-acp` fork (macOS, Swift 5 `swiftc`-only, zero external dependencies)
- **Success Criterion**: An Orca agent/bot registered via Orca's native Custom ACP Agent (`Settings → Agents`) completes a turn against `Gemini.app` Task mode end-to-end, discovers models cleanly, and handles in-task consent (`session/request_permission`) through a visible, scriptable approval or deterministic cancel path — with zero regression to T3 Code and generic ACP clients.

---

## 1. Hard Constraints & Preserved Invariants

1. **Zero new dependencies & no root manifests**: `Makefile` (`swiftc -swift-version 5`) only; no `Package.swift` / `package.json` at repo root (`scripts/check_design_guards.py:48-56`).
2. **Zero outbound network in Swift `Sources/`**: no `URLSession`, `NWConnection`, `Network`, `CFSocket`, `CFStream` (`check_design_guards.py:20-26`).
3. **Read-only Gemini DB**: all SQLite opens go solely through `ReadOnlySQLite` (`SQLiteSupport.swift:18-45`, `mode=ro` + `PRAGMA query_only = ON`).
4. **Upstream ADR 4 & 9 + 8-layer DAG**: client-specific behavior (if any is ever needed) lives strictly in `Adapters/`; `Adapters/` imports only `{Support, Core, Media}` (`scripts/check_architecture_dag.py:16-36`); explicit non-T3 `clientInfo` never falls back to `T3CodeClientAdapter`.
5. **Host-level consent structurally denied**: `actionField ∈ {4, 8, 10}` (`showConsentDialog`, `connectExternalApp`, `updateSettings`) stays blocked at all 4 layers (`host-level-allow-blocked`), never forwarded over `session/request_permission`.

---

## 2. Chosen Architecture & Runtime Contract

```
Orca (Settings -> Agents: Custom ACP Agent, customAgentCommand = "/path/to/gemini-task-acp")
   │  1 process per Orca session/tab/bot, NDJSON JSON-RPC 2.0 over stdin/stdout
   │  shared GEMINI_TASK_ACP_STATE_DIR (~/.config/gemini-task-acp)
   ▼
CLI.swift:3-45 (0 args or exact "--acp"; NO extra args)
   ▼
AcpServer.swift (initialize -> ClientAdapterRegistry.select(clientInfo: "orca") -> GenericClientAdapter)
   ├── session/new ──► returns sessionId + models.{currentModelId, availableModels} + configOptions[id="model"]
   ├── session/prompt ──► per-session SessionTurnLease + short AX critical sections under ax-ui.lock
   ├── DB/WAL polling ──► lock-free parallel streaming (agent_thought_chunk, agent_message_chunk, tool_call*)
   └── in-task consent ──► reverse request session/request_permission ([allow-once, reject-once])
                             ├── allow-once / reject-once ─► GeminiAXDriver.resolveToolCard
                             └── error / invalid / cancel ─► stopConversation + stopReason: "cancelled"
```

### 2.1 Process Launch & Environment Contract
- **Command**: `<abs-path-to>/gemini-task-acp` with **zero arguments** (or exact `["--acp"]`). **Never** pass `acp`, `serve`, `--stdio`, or `--acp --mock` (`CLI.swift:7,38-44` exits `2`).
  - *Legacy Orca fallback (pre-Custom-ACP builds borrowing a built-in slot like Hermes)*: if a borrowed slot appends positional args (e.g., `acp`), invoke a 2-line wrapper (`#!/bin/sh\nexec /path/to/gemini-task-acp`) that strips injected slot arguments.
- **Required `initialize.params.clientInfo`**: Orca MUST send an explicit, non-placeholder `clientInfo.name` (e.g., `"orca"`). Never omit `clientInfo` or pass placeholders (`"client"`, `"acp"`, `"agent"`, `"host"`, `"app"`, `ClientAdapter.swift:221-235`), which would allow inherited `T3CODE_*` env vars to hijack the session into `T3CodeClientAdapter`.
- **Shared state directory (concurrency invariant)**: All Orca-launched processes MUST inherit the same `GEMINI_TASK_ACP_STATE_DIR` (default `~/.config/gemini-task-acp`) so `ax-ui.lock` (`AXProcessLock.swift:30`) and `session-leases/` (`SessionTurnLease.swift:6`) coordinate across processes. Never set per-worktree or per-bot isolated `GEMINI_TASK_ACP_STATE_DIR`.
- **Scratch directory suppression**: If Orca passes an internal scratch/bot home `cwd` that should not be mounted into `Gemini.app`, configure `GEMINI_TASK_ACP_SCRATCH_DIRS=<colon-separated-dirs>` (`ClientAdapter.swift:69-80`) — zero code change required.
- **Headless / bot env settings**:
  - Pre-authorize Keychain interactively once via `gemini-task-acp authorize-keychain --json` after every new ad-hoc build; for headless bot runs, set `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` (`RuntimeConfig.swift:115-126`) so an invalidated signature fails fast instead of hanging on an unseen macOS modal.
  - To prevent unbounded ephemeral chat accumulation in `Gemini.app` (since `.generic` sessions are untouched by `delete-on-close=delegated`, `SessionStore.swift:41-43`), bots that want cleanup set `GEMINI_TASK_ACP_DELETE_ON_CLOSE=all` or schedule `gemini-task-acp gc-chats --all --apply`.
  - macOS UI language prerequisite: `Gemini.app` must use `en` or `zh-Hans` (`GeminiUILanguage.swift:26-53`); on `zh_HK`/`zh-Hant`, run `defaults write com.google.GeminiMacOS AppleLanguages -array en`.

### 2.2 Conditional Thin-Adapter Boundary (Only If Gates 1–3 Fail)
No Swift code changes are required if Gates 1–3 pass live. Only the following bounded, ADR-4-compliant additions are permitted if a live gate fails:
1. **If Orca's `commandInputTemplate` forces an arg (e.g., `acp`)**: allow an explicit `--acp` flag alongside `--mock` or document a thin wrapper; never relax unknown-flag rejection globally.
2. **If Orca cannot render base64 `acp_image_block` or requires Orca-specific prompt framing**: add `Sources/GeminiTaskACPKit/Adapters/OrcaAdapter.swift` + match in `ClientAdapterRegistry.select` (`ClientAdapter.swift:88-109`), importing only `{Support, Core, Media}`. Zero changes to `Core/`, `Driver/`, `Storage/`, or `ACP/`.
3. **If Orca silently ignores `session/request_permission` (600s stall, Gate 2 Fail Branch B)**: add an explicit opt-in policy env var (e.g., `GEMINI_TASK_ACP_PERMISSION_MODE=ask|deny-all`, default `ask` so T3/Generic behavior is 100% unchanged) that immediately denies/cancels in-task consent without hanging 600s, while tracking a proper Orca ACP permission-UI fix upstream.

---

## 3. Failure Modes & Non-Silent Behavior

| Failure Mode | Trigger | Observed/Contracted Behavior | Mitigation |
|---|---|---|---|
| **Exit `2` on launch** | Borrowed slot or template passes `acp`, `serve`, `--stdio`, or `--acp --mock` | Immediate exit code `2` (`CLI.swift:38-44`) | Launch with 0 args or exact `--acp`; wrapper strips slot args on legacy Orca. |
| **T3 adapter hijack** | `clientInfo.name` empty or placeholder (`"client"`/`"acp"`/`"agent"`) with `T3CODE_*` in env | `ClientAdapterRegistry.select` routes to `T3CodeClientAdapter` (`ClientAdapter.swift:105-107`) | Require explicit `clientInfo.name` (e.g., `"orca"`) or set `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic`. |
| **Empty `discoveredModelsByAgent`** | `Gemini.app` closed or Accessibility not granted to `Orca.app` when Orca probes `session/new` | `session/new` returns `availableModels: []`, `currentModelId: "default"` (`ModelCatalog.swift:114-142`) | Run `gemini-task-acp doctor --json` before registering; ensure `Orca.app` has Accessibility TCC and `Gemini.app` is open (or configure `GEMINI_TASK_ACP_MODELS`). |
| **600s consent stall** | Orca ACP client neither renders `session/request_permission` nor returns JSON-RPC error/cancel | `TurnPermissionFlow.requestPermission` blocks up to `min(600s, turnDeadline)` (`TurnPermissionFlow.swift:106-113`), then cancels | Gate 2 live test detects stall (>30s no response); block `accepted` until Orca replies or opt-in `deny-all` fallback lands. |
| **Headless Keychain hang** | Ad-hoc rebuild invalidates Keychain ACL while `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=true` | `SecItemCopyMatching` blocks on macOS Keychain prompt (`ArgoKeystore.swift:81-100`) | Run `authorize-keychain --json` after rebuild; set `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` in headless bot env. |
| **Cross-process AX/clipboard race** | Orca overrides `HOME` or `GEMINI_TASK_ACP_STATE_DIR` per bot/worktree | Separate `ax-ui.lock` files allow simultaneous AX focus/clipboard mutations | Enforce shared default `GEMINI_TASK_ACP_STATE_DIR` across all Orca sessions; verified by Gate 4. |
| **`--version` check rejects local build** | Local `make` binary reports `0.1.0` (`Product.swift:6`) vs `VERSION` `0.5.1` | Version-gated onboarding fails on local builds | Never gate onboarding on `--version`; use `doctor --json` readiness (fix version drift separately under item `#78`). |
| **`zh_HK` / `zh-Hant` AX miss** | macOS Gemini UI language is Traditional Chinese | `GeminiUILanguage.classify` returns `.unsupported` (`GeminiUILanguage.swift:26-53`) | `doctor --json` surfaces exact `defaults write com.google.GeminiMacOS AppleLanguages -array en` fix. |
| **Unbounded chat buildup** | Ephemeral Orca bots close sessions with `delete-on-close=off` (or `delegated`) | `.generic` sessions are not deleted (`SessionStore.swift:41-43`) | Set `GEMINI_TASK_ACP_DELETE_ON_CLOSE=all` for ephemeral bots or run `gc-chats --all --apply`. |

---

## 4. Evidence Gates & Testability Hooks (Every Claim Can Fail)

| Gate | Claim | Proving Test / Measurement | Explicit Failure Condition | Offline CI? |
|---|---|---|---|---|
| **G1: Adapter Selection & ADR 9 Pinning** | Unknown explicit `clientInfo` (`"orca"`) pins `GenericClientAdapter` even with `T3CODE_*` env & T3 prompt text | Swift unit test + `scripts/test_acp_mock.py` case: `initialize(clientInfo: {name:"orca"})` with `T3CODE_HOME`/`T3CODE_THREAD_ID` set + `<t3_code_instructions>` prompt | Fails if adapter `id != "generic"`, `adapterOverrideLocked != true`, prompt is compacted, or `tool_call.kind` is forced to `"other"` | Yes |
| **G1-neg: Placeholder Hijack Guard** | Missing/placeholder `clientInfo` (`"client"`) is documented unsafe under `T3CODE_*` env | Unit test verifying `clientInfo: {name:"client"}` + `T3CODE_HOME` selects `t3`, while `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` overrides it back to `generic` | Fails if behavior diverges from documented contract | Yes |
| **G2-offline: Permission Matrix & Host-Consent Block** | `session/request_permission` handles allow, reject, error/cancel cleanly in `< 5s` and never forwards host-level consent | Mock ACP harness (`PermissionAllowTransport` + `scripts/test_acp_mock.py` reverse-request tests) exercising: (1) `allow-once`, (2) `reject-once`, (3) `-32601 MethodNotFound`, (4) `{outcome:"cancelled"}`, (5) host consent `actionField=4/8/10` | Fails if (3)/(4) clicks Allow or takes `>= 5s` instead of returning `stopReason: "cancelled"`, or if (5) emits `session/request_permission` instead of `host-level-allow-blocked` | Yes |
| **G2-live: Orca ACP Client Consent Visibility** | Orca's ACP client renders `session/request_permission` visibly (or returns `-32601`/cancel without stalling) | Live 1-turn test inside Orca Custom ACP Agent triggering a controlled in-task consent card; inspect Orca UI + bridge log | **Pass**: visible Allow/Reject card returns `allow-once`/`reject-once`. **Acceptable degraded**: immediate `-32601`/cancel (`< 5s`, documented cancel-by-default). **Hard fail**: silent no-reply `> 30s` (600s stall) | Live (required before `accepted`) |
| **G3-offline: Model Discovery & CLI Contract** | `session/new` returns `models` + `configOptions[id="model"]` identically for `"orca"` & T3; CLI accepts 0-arg/`--acp` and rejects `acp`/`serve` | `scripts/test_acp_mock.py`: assert `initialize` has `protocolVersion==1` & no `models`, `session/new` has non-empty `models.availableModels` + `configOptions[0].id=="model"`, 0-arg & `--acp` succeed, `acp` & `serve` exit `2` | Fails if `models`/`configOptions` absent or differ from T3, or exit codes mismatch | Yes |
| **G3-live: Orca Registration, `discoveredModelsByAgent` & Bot Turn** | Registering once in Orca `Settings → Agents` populates selectable models and runs 1 full turn (and verifies `orca bot create --agent <id>` reachability) | Configure Custom ACP Agent in Orca → inspect discovered models → run 1 live prompt turn + check `orca bot create --agent <id>` acceptance | Fails if discovered models are empty/`default`-only, turn fails, or `orca bot create --agent` rejects custom ID (if rejected, record exact error to decide whether companion MCP Option 2 is needed for bots) | Live (required before `accepted`) |
| **G4: Multi-Process Concurrency & Shared `stateDir`** | Two concurrent processes sharing `GEMINI_TASK_ACP_STATE_DIR` serialize same-session (`-32603`) and succeed in parallel on distinct sessions | Spawn 2 `gemini-task-acp --mock` processes with shared temp `GEMINI_TASK_ACP_STATE_DIR`: (a) prompt same `sessionId` simultaneously; (b) prompt 2 distinct `sessionId`s simultaneously | Fails if (a) does not fail-fast with `-32603 turn_already_in_progress`, or (b) deadlocks/corrupts `sessions.json`/leaves stale `ax-ui.lock` | Yes |
| **G5: Headless Readiness & Zero Regression** | `doctor --json` ready, `KEYCHAIN_INTERACTION=0` fails fast, zero outbound network, zero T3/Generic regression | Run `scripts/check_architecture_dag.py`, `scripts/check_design_guards.py`, `scripts/run_unit_shards.py` (37 suites), `scripts/test_acp_mock.py`, `doctor --json` | Fails on any guard violation, any unit/mock test regression, or blocking Keychain prompt when `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` | Yes |

### Testability Hooks (Why Native ACP Beats a Provider Shim for Verification)
A black-box ACP client harness (`scripts/test_acp_mock.py` against `gemini-task-acp --mock`) can directly assert invariants that are **unobservable or impossible** on a `pi` provider shim:
1. Exact JSON-RPC `initialize` capability negotiation & `ClientAdapterRegistry` pinning (`clientInfo` -> `GenericClientAdapter`, `tool_call.kind != "other"`).
2. Deterministic `session/new` `models` + `configOptions` schema and `config_option_update` notifications.
3. Reverse-request `session/request_permission` interception, option IDs (`allow-once`/`reject-once`), latency to `stopReason: "cancelled"` on `-32601`/timeout, and non-emission on host-level consent.
4. Multi-process `SessionTurnLease` (`-32603 turn_already_in_progress`) and `ax-ui.lock` release verification under a shared `GEMINI_TASK_ACP_STATE_DIR`.

---

## 5. Rollout & Rollback

1. **Step 1 (Verification before code)**: Execute live Gates **G2-live** and **G3-live** on this Mac using the existing built `.build/gemini-task-acp` binary and record measured outputs in `MacTeam`.
2. **Step 2 (Tests + Docs PR)**: Add offline Orca handshake, permission-error/cancel, and dual-process `stateDir` tests to `scripts/test_acp_mock.py` + `Tests/`, and add Orca setup/troubleshooting section to `docs/setup.md` (covering `doctor --json`, `zh_HK -> en`, `authorize-keychain --json`, shared `stateDir`, `DELETE_ON_CLOSE`).
3. **Step 3 (Conditional — only if live G2/G3 fails)**: Implement the minimal scoped fix from §2.2 (thin `Adapters/OrcaAdapter.swift` or opt-in `GEMINI_TASK_ACP_PERMISSION_MODE`) or open a separate ADR for out-of-process MCP companion if `orca bot create` cannot target custom ACP agents.
4. **Rollback**: Option 1 touches zero production Swift layers in Step 1–2; rollback is simply removing the Orca `Settings → Agents` entry (and reverting docs/test commit if needed). Zero impact on T3 Code or generic ACP users.
