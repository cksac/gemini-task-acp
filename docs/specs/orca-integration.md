# Design Spec: `gemini-task-acp` Orca Integration

- **Linked ADR**: [docs/adr/0001-orca-integration.md](../adr/0001-orca-integration.md) (`Status: proposed`; owns options comparison, rejected hacks, and why)
- **Target Repo**: `cksac/gemini-task-acp` fork (macOS, Swift 5 `swiftc`-only, zero external dependencies)
- **Open Inputs**: `Pending Dev spike` (Orca `initialize.clientInfo` invariance on borrowed slot; live G2/G3 probes) · `Pending Research` (upstream Orca doc version/text for Custom ACP Agent & Hermes slot borrowing) · `Pending sign-off` (`MacTeam` review + owner decision)

---

## 1. Problem & Hard Constraints

- **Problem**: Expose `gemini-task-acp` (`Gemini.app` Task mode over ACP v1 stdio) to Orca so an Orca agent/bot can complete a turn in one round-trip with a visible, scriptable approval or deterministic cancel path for in-task consent.
- **Hard constraints (verified against repo)**:
  1. Zero external dependencies & no root manifests (`Makefile` `swiftc -swift-version 5` only; `scripts/check_design_guards.py:48-56` forbids `Package.swift`, `package.json`, etc.).
  2. Zero outbound network in Swift `Sources/` (`check_design_guards.py:20-26`).
  3. Read-only Gemini DB exclusively via `ReadOnlySQLite` (`SQLiteSupport.swift:18-45`, `mode=ro` + `PRAGMA query_only = ON`).
  4. Upstream ADR 4 & 9 + 8-layer DAG (`scripts/check_architecture_dag.py:16-36`): client-specific code lives strictly in `Adapters/` (allowed imports: `{Support, Core, Media}`); explicit non-T3 `clientInfo` pins `GenericClientAdapter`.
  5. Host-level consent (`actionField ∈ {4, 8, 10}`) stays structurally blocked at all 4 layers (`host-level-allow-blocked`), never forwarded over `session/request_permission`.

---

## 2. Interfaces, Runtime Contract & Data Flow

```
Primary Path: Orca Settings -> Agents (Custom ACP Agent: customAgentCommand = "/abs/path/gemini-task-acp")
Compatibility Path (temporary): Borrowed built-in ACP slot -> 2-line zero-arg wrapper -> "/abs/path/gemini-task-acp"
   │  1 process per Orca session/tab/bot · NDJSON JSON-RPC 2.0 on stdin/stdout
   │  shared GEMINI_TASK_ACP_STATE_DIR (~/.config/gemini-task-acp)
   ▼
CLI.swift:3-45 (accepts ONLY 0 args, "--mock", or exact ["--acp"]; any other arg exits 2)
   ▼
AcpServer.swift (initialize -> ClientAdapterRegistry.select(clientInfo) -> GenericClientAdapter)
   ├── session/new ──► returns sessionId + models.{currentModelId, availableModels} + configOptions[id="model"] (no modes)
   ├── session/prompt ──► per-session SessionTurnLease + short AX critical sections under ax-ui.lock
   ├── DB/WAL polling ──► lock-free parallel streaming (agent_thought_chunk, agent_message_chunk, tool_call*)
   └── in-task consent ──► reverse request session/request_permission ([allow-once, reject-once], timeout <= 600s)
                             ├── allow-once / reject-once ─► GeminiAXDriver.resolveToolCard
                             └── error / invalid / cancel ─► stopConversation + stopReason: "cancelled"
```

### 2.1 Primary Path Launch & Environment Contract
- **Command**: `<abs-path>/gemini-task-acp` with **0 arguments** (or exact `["--acp"]`). Never pass `acp`, `serve`, `--stdio`, or `--acp --mock` (`CLI.swift:7, 38-44` exits `2`).
- **`initialize.params.clientInfo`**: Must be an explicit non-placeholder string (e.g., `"orca"`). Never omit or pass placeholders (`"client"`, `"acp"`, `"agent"`, `"host"`, `"app"`, `ClientAdapter.swift:221-235`), which allow inherited `T3CODE_*` env vars to hijack the session into `T3CodeClientAdapter`.
- **Shared state directory**: All Orca-spawned processes MUST share the same `GEMINI_TASK_ACP_STATE_DIR` (default `~/.config/gemini-task-acp`) so `ax-ui.lock` (`AXProcessLock.swift:30`) and `session-leases/` (`SessionTurnLease.swift:6`) coordinate safely across processes.
- **Scratch directory suppression**: Set `GEMINI_TASK_ACP_SCRATCH_DIRS=<colon-separated-dirs>` (`ClientAdapter.swift:69-80`) for any Orca scratch/bot-home `cwd` that must not be mounted into `Gemini.app`.
- **Headless / operational settings**:
  - Pre-authorize Keychain interactively (`gemini-task-acp authorize-keychain --json`) after each ad-hoc build; set `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` (`RuntimeConfig.swift:115-126`) in headless bot runs for fail-fast errors instead of an unseen modal hang.
  - Ephemeral bots should set `GEMINI_TASK_ACP_DELETE_ON_CLOSE=all` or schedule `gc-chats --all --apply` (because `delete-on-close=delegated` skips `.generic` sessions, `SessionStore.swift:41-43`).
  - `Gemini.app` UI language must be `en` or `zh-Hans` (`GeminiUILanguage.swift:26-53`); on `zh_HK`/`zh-Hant`, run `defaults write com.google.GeminiMacOS AppleLanguages -array en`.
  - Readiness probe: always use `gemini-task-acp doctor --json` (never `--version`, because local `make` builds report `0.1.0` from `Product.swift:6` vs `VERSION` `0.5.1`).

### 2.2 Compatibility Path Contract & Mandatory Exit Condition (Legacy Orca Slot Borrowing)
- **Applicability**: Older Orca builds where the native Custom ACP Agent entry is unavailable or not yet passing Gate G3-live. Doc provenance for Hermes as the documented example is **`Pending Research`** (not asserted as verified until cited with doc path + version).
- **Wrapper requirement**: If the borrowed built-in ACP slot appends positional arguments or flags (e.g., `acp`), configure `customAgentCommand` to a zero-arg shim (`#!/bin/sh\nexec /abs/path/to/gemini-task-acp`) so `CLI.swift:38-44` does not exit `2`.
- **`clientInfo` guard (`Pending Dev spike`)**: If Dev confirms the borrowed slot rewrites `initialize.params.clientInfo` to the slot name (e.g., `"hermes"`) rather than `"orca"`, `ClientAdapterRegistry.select` still routes to `GenericClientAdapter` today (no `HermesAdapter` exists), **but** config MUST pin `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` to insulate against future upstream Hermes adapters or empty/placeholder slot names.
- **Exit condition (hard removal rule)**: Once the Primary Path (native `Settings → Agents` Custom ACP Agent) passes live Gates **G2-live** and **G3-live** on the target Orca version, delete the borrowed-slot entry and wrapper immediately. Primary and Compatibility paths must never remain active side-by-side.

### 2.3 Bounded Code Extension Rules (Only If Live Gates Fail)
Zero Swift production edits are made if live Gates G1–G3 pass. Only these bounded changes are permitted if a live gate fails:
1. **Image/prompt rendering mismatch in Orca**: add `Sources/GeminiTaskACPKit/Adapters/OrcaAdapter.swift` + match in `ClientAdapterRegistry.select` (`ClientAdapter.swift:88-109`), importing only `{Support, Core, Media}`. Zero edits to `Core/`, `Driver/`, `Storage/`, `ACP/`.
2. **Orca silently drops `session/request_permission` (G2-live stall > 30s)**: add opt-in `GEMINI_TASK_ACP_PERMISSION_MODE=ask|deny-all` (default `ask`, zero behavior change for T3/Generic) so headless Orca runs fail fast instead of stalling 600s, while tracking a proper Orca ACP permission-UI fix.
3. **`orca bot create --agent <custom-id>` rejects custom ACP IDs (G3-live)**: record measured CLI error and open a separate ADR for an out-of-process MCP companion (`Option 2`) outside `gemini-task-acp`'s Swift core.

---

## 3. Failure Modes & Non-Silent Behavior

| Failure Mode | Trigger | Observed / Contracted Behavior | Mitigation |
|---|---|---|---|
| Launch exit `2` | Slot or template injects `acp`, `serve`, `--stdio`, or `--acp --mock` | Exits `2` (`CLI.swift:38-44`) | Launch with 0 args or exact `--acp`; strip injected args via wrapper on Compatibility Path. |
| T3 adapter hijack | Empty/placeholder `clientInfo.name` (`"client"`/`"acp"`/`"agent"`/`"host"`) with `T3CODE_*` in env | Routes to `T3CodeClientAdapter` (`ClientAdapter.swift:105-107`) | Require explicit `"orca"` `clientInfo.name`, or pin `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic`. |
| Future misrouting on borrowed slot | Borrowed slot sends `clientInfo = "hermes"` and future adapter adds Hermes/Orca matching | Today hits `GenericClientAdapter`, later silently diverges | Pin `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` on Compatibility Path; remove Compatibility Path at exit condition. |
| Empty `discoveredModelsByAgent` | `Gemini.app` closed or `Orca.app` lacks Accessibility TCC during `session/new` | Returns `availableModels: []`, `currentModelId: "default"` (`ModelCatalog.swift:114-142`) | Verify `doctor --json` PASS and `Orca.app` Accessibility TCC before registration (or set `GEMINI_TASK_ACP_MODELS`). |
| 600s consent stall | Orca ACP client ignores `session/request_permission` without replying | Blocks up to `min(600s, turnDeadline)` (`TurnPermissionFlow.swift:106-113`), then cancels | G2-live detects stall (`> 30s`); blocks `accepted` until Orca replies or opt-in `deny-all` lands. |
| Headless Keychain hang | Ad-hoc rebuild invalidates Keychain ACL while `KEYCHAIN_INTERACTION=true` | Blocks on macOS Keychain modal (`ArgoKeystore.swift:81-100`) | Run `authorize-keychain --json` post-build; set `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` in headless runs. |
| Cross-process AX/clipboard race | Isolated `HOME` / `GEMINI_TASK_ACP_STATE_DIR` per bot/worktree | Separate `ax-ui.lock` files allow concurrent AX/clipboard collisions | Enforce single shared `GEMINI_TASK_ACP_STATE_DIR` across all Orca sessions (verified by G4). |
| Local `0.1.0` `--version` / `zh_HK` | Local `make` binary (`Product.swift:6`) or Traditional Chinese `Gemini.app` (`GeminiUILanguage.swift:26-53`) | `--version` returns `0.1.0`; `zh_HK` returns `.unsupported` | Gate on `doctor --json`, never `--version`; apply `AppleLanguages -array en` on `zh_HK`. |

---

## 4. Evidence Gates & Testability Hooks (Every Claim Can Fail)

| Gate | Claim | Proving Test / Measurement | Explicit Failure Condition | Scope / Status |
|---|---|---|---|---|
| **G1-offline: Adapter Pinning** | Explicit `"orca"` (or `"hermes"`) `clientInfo` pins `GenericClientAdapter` despite `T3CODE_*` env + T3 prompt; placeholder `"client"` hijacks unless env-pinned | Swift unit test + `scripts/test_acp_mock.py` with `T3CODE_HOME`/`T3CODE_THREAD_ID` set and `<t3_code_instructions>` prompt | Fails if `"orca"` yields `id != "generic"`, `adapterOverrideLocked != true`, compacted prompt, or `tool_call.kind == "other"`; fails if `"client"` + `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` fails to pin `generic` | Offline CI (exact unit + mock harness) |
| **G1-dev: Orca `clientInfo` Invariance** | Whether Orca sends its own `clientInfo` or slot name (`"hermes"`) on borrowed slot | `Dev` inspection/probe of Orca's ACP `initialize` sender | Unverified until Dev cites file/command or observed `initialize` frame | **`Pending Dev spike`** |
| **G2-offline: Consent Matrix & Host Block** | `session/request_permission` handles `allow-once`, `reject-once`, `-32601`, `{outcome:"cancelled"}` cleanly in `< 5s`; host consent (`actionField 4/8/10`) never emitted | Mock ACP harness (`PermissionAllowTransport` + `scripts/test_acp_mock.py`) testing all 5 cases | Fails if `-32601`/`cancelled` clicks Allow or exceeds `5s` before `stopReason: "cancelled"`, or if host consent emits `session/request_permission` instead of `host-level-allow-blocked` | Offline CI |
| **G2-live: Orca Consent Visibility** | Orca ACP client renders `session/request_permission` visibly, or returns `-32601`/cancel immediately without stalling | Live 1-turn test inside Orca Custom ACP Agent triggering an in-task consent card | **Pass**: visible UI returns `allow-once`/`reject-once`. **Degraded-OK**: `-32601`/cancel in `< 5s` (documented cancel-by-default). **Hard fail**: no reply `> 30s` (600s stall) | **`Pending Dev spike`** (live; blocks `accepted`) |
| **G3-offline: Model Discovery & CLI Args** | `initialize` omits `models`/`modes`; `session/new` returns `models` + `configOptions[id="model"]` identically for `"orca"` & T3; 0-arg/`--acp` succeed, `acp`/`serve` exit `2` | `scripts/test_acp_mock.py` assertions on `initialize`, `session/new`, and CLI exit codes | Fails on missing `models`/`configOptions`, T3 vs `"orca"` divergence, or wrong exit code | Offline CI |
| **G3-live: Registration, Models & Bot Turn** | Register once in `Settings → Agents` → `discoveredModelsByAgent` non-empty → `orca bot create --agent <id>` selectable → 1 full turn succeeds | Live registration + model inspection + `orca bot create --agent <id>` + 1 live turn | Fails if discovered models empty/`default`-only, turn fails, or `bot create --agent` rejects custom ID (records exact CLI output) | **`Pending Dev spike`** (live; blocks `accepted`) |
| **G4: Multi-Process Concurrency** | Two `gemini-task-acp --mock` processes sharing one `GEMINI_TASK_ACP_STATE_DIR` reject concurrent same-session (`-32603`) and complete distinct sessions in parallel | Dual-process test in `scripts/test_acp_mock.py` against shared temp `GEMINI_TASK_ACP_STATE_DIR` | Fails if same-session does not return `-32603 turn_already_in_progress`, or distinct sessions deadlock/corrupt `sessions.json`/leave stale `ax-ui.lock` | Offline CI |
| **G5: Headless Safety & Zero Regression** | Zero DAG/design-guard/network violations, zero T3/Generic regression, `KEYCHAIN_INTERACTION=0` fails fast, `doctor --json` PASS | `check_architecture_dag.py` (133 files), `check_design_guards.py` (134 files, 6 rules), `run_unit_shards.py` (37 suites), `test_acp_mock.py`, `doctor --json` | Fails on any guard/suite failure or blocking Keychain prompt under `KEYCHAIN_INTERACTION=0` | Offline CI + local macOS (`doctor`) |
| **G6: Doc Provenance (Hermes / Custom ACP)** | Exact Orca doc version & wording recommending Custom ACP Agent vs Hermes slot borrowing | `Research` citation of official Orca doc path/version (or explicit "not found") | Unverified prose copied into `docs/setup.md` without provenance | **`Pending Research`** |

### Testability Hooks (Why Native ACP Is Directly Assertable)
Black-box stdio ACP harnesses (`scripts/test_acp_mock.py` driving `gemini-task-acp --mock`) assert four invariants that a `pi` provider shim cannot observe or verify:
1. Exact `initialize` capability negotiation & `ClientAdapterRegistry` pinning (`clientInfo` → `GenericClientAdapter`, `tool_call.kind != "other"`).
2. Deterministic `session/new` `models` + `configOptions` schema and `config_option_update` notifications.
3. Reverse-request `session/request_permission` interception, option IDs (`allow-once`/`reject-once`), `< 5s` cancellation latency on `-32601`, and zero emission on host-level consent.
4. Cross-process `SessionTurnLease` (`-32603`) and `ax-ui.lock` cleanup under a shared `GEMINI_TASK_ACP_STATE_DIR`.

---

## 5. Rollout & Rollback

1. **Phase 1 (Spikes & Provenance — zero code change)**: Complete `Pending Dev spike` (**G1-dev**, **G2-live**, **G3-live**) and `Pending Research` (**G6**); fold measured outcomes into this Spec and ADR-0001; take owner decision on `Needs you` card before setting ADR `accepted`.
2. **Phase 2 (Offline Tests + Docs PR)**: Land **G1-offline**, **G2-offline**, **G3-offline**, **G4** in `Tests/` + `scripts/test_acp_mock.py`, and document Orca setup (Primary Path + temporary Compatibility Path with exit condition + operational env vars) in `docs/setup.md`.
3. **Phase 3 (Conditional — only if live G2/G3 fails)**: Apply the minimal bounded change from §2.3 (or open a separate companion ADR for Option 2 MCP).
4. **Rollback**: Zero production Swift layers are modified in Phases 1–2; rollback is removing the Orca `Settings → Agents` entry (and reverting the test/docs commit). T3 Code and generic ACP clients see zero runtime change.
