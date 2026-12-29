# Design Spec: `gemini-task-acp` Orca Integration

- **Linked ADR**: [docs/adr/0001-orca-integration.md](../adr/0001-orca-integration.md) (`Status: proposed`; owns options comparison, rejected hacks, unverified claims inventory, and why)
- **Target Repo**: `cksac/gemini-task-acp` fork (macOS, Swift 5 `swiftc`-only, zero external dependencies)
- **Decision Room**: `MacTeam` (`PM`, `Research`, `Architect` — no Dev/Review ADR rounds per owner `#84`)

---

## 1. Problem & Hard Constraints

- **Problem**: Connect `gemini-task-acp` (`Gemini.app` Task mode over ACP v1 NDJSON stdio) to Orca so an Orca agent/bot completes a turn in one round-trip with a visible, scriptable approval or deterministic cancel path for in-task consent.
- **Hard constraints (verified directly in repo)**:
  1. Zero external dependencies & no root manifests (`Makefile` `swiftc -swift-version 5` only; `scripts/check_design_guards.py:48-56` forbids `Package.swift`, `package.json`, etc.).
  2. Zero outbound network in Swift `Sources/` (`check_design_guards.py:20-26`).
  3. Read-only Gemini DB exclusively via `ReadOnlySQLite` (`SQLiteSupport.swift:18-45`, `mode=ro` + `PRAGMA query_only = ON`).
  4. Upstream ADR 4 & 9 + 8-layer DAG (`scripts/check_architecture_dag.py:16-36`): client-specific logic belongs strictly in `Adapters/` (allowed imports `{Support, Core, Media}`); `Adapters/` contains only `T3CodeClientAdapter` and `GenericClientAdapter`.
  5. Host-level consent (`actionField ∈ {4, 8, 10}`) stays structurally blocked at all 4 layers (`host-level-allow-blocked`), never emitted over `session/request_permission`.
- **Installed Orca constraint (verified 2026-12-29)**: Installed Orca `1.4.324` lacks a native Custom ACP Agent UI entry, and `orca.dev/docs` (75 pages scanned, changelog `1.4.326`) documents neither custom ACP agents nor slot borrowing (only `/docs/agents/supported` `Command` full-path override and `/docs/settings` custom launch-arg override). Therefore **Gate G0** governs which launch path is active.

---

## 2. Interfaces, Runtime Contract & Data Flow

```
If G0 PASSES (Orca build >= PR #49643/#51062):
  Primary Path: Settings -> Agents -> Custom ACP Agent -> "/abs/path/gemini-task-acp" (0 args or "--acp")

While G0 FAILS (current installed Orca 1.4.324):
  Compatibility Path (undocumented override): Settings -> Agents -> Hermes row Command -> 2-line zero-arg wrapper
   │  1 process per Orca session/tab/bot · NDJSON JSON-RPC 2.0 on stdin/stdout
   │  shared GEMINI_TASK_ACP_STATE_DIR (~/.config/gemini-task-acp)
   ▼
CLI.swift:3-45 (accepts ONLY 0 args, "--mock", or exact ["--acp"]; any other arg exits 2)
   ▼
AcpServer.swift (initialize -> ClientAdapterRegistry.select(clientInfo) -> GenericClientAdapter)
   ├── session/new ──► sessionId + models.{currentModelId, availableModels} + configOptions[id="model"] (no modes)
   ├── session/prompt ──► per-session SessionTurnLease + short AX critical sections under ax-ui.lock
   ├── DB/WAL polling ──► lock-free parallel streaming (agent_thought_chunk, agent_message_chunk, tool_call*)
   └── in-task consent ──► reverse request session/request_permission ([allow-once, reject-once], timeout <= 600s)
                             ├── allow-once / reject-once ─► GeminiAXDriver.resolveToolCard
                             └── error / invalid / cancel ─► stopConversation + stopReason: "cancelled"
```

### 2.1 Launch & Environment Contract (Both Paths)
- **CLI args**: Invoke `gemini-task-acp` with **0 arguments** (or exact `["--acp"]`). Any other arg (`acp`, `serve`, `--stdio`, `--acp --mock`) exits `2` (`CLI.swift:7, 38-44`).
- **Shared state directory**: All Orca-spawned processes MUST share one `GEMINI_TASK_ACP_STATE_DIR` (default `~/.config/gemini-task-acp`) so `ax-ui.lock` (`AXProcessLock.swift:30`) and `session-leases/` (`SessionTurnLease.swift:6`) serialize only short AX clicks while DB streaming and permission waits run in parallel.
- **Scratch directory suppression**: Set `GEMINI_TASK_ACP_SCRATCH_DIRS=<colon-separated-dirs>` (`ClientAdapter.swift:69-80`) for Orca scratch/bot-home `cwd`s that must not mount into `Gemini.app`.
- **Headless / operational env**:
  - Run `gemini-task-acp authorize-keychain --json` interactively once after each ad-hoc build; set `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` (`RuntimeConfig.swift:115-126`) in headless bots for fail-fast errors instead of an unseen Keychain modal hang.
  - Ephemeral bots should set `GEMINI_TASK_ACP_DELETE_ON_CLOSE=all` or run `gc-chats --all --apply` (`delete-on-close=delegated` skips `.generic` sessions, `SessionStore.swift:41-43`).
  - `Gemini.app` UI language must be `en` or `zh-Hans` (`GeminiUILanguage.swift:26-53`); on `zh_HK`/`zh-Hant`, run `defaults write com.google.GeminiMacOS AppleLanguages -array en`.
  - Readiness probe: always use `gemini-task-acp doctor --json` (never `--version`; local `make` binaries report `0.1.0` from `Product.swift:6` vs `VERSION` `0.5.1`).

### 2.2 Compatibility Path (Undocumented Override on Orca `1.4.324`) & Exit Condition
- **Why it exists today**: Pre-flight Gate **G0** fails on installed Orca `1.4.324` (no native Custom ACP Agent entry).
- **Status**: **Undocumented override usage** of `/docs/agents/supported` (`Command` full path) + `/docs/settings` (launch-arg override), NOT an official Orca recommendation.
- **Wrapper**: Point the Hermes row `Command` in `Settings → Agents` to a 2-line zero-arg wrapper:
  ```sh
  #!/bin/sh
  export GEMINI_TASK_ACP_CLIENT_ADAPTER=generic
  exec /Volumes/Data/Workspaces/gemini-task-acp/.build/gemini-task-acp
  ```
  This strips any slot-injected CLI arguments (`CLI.swift:38-44`) and prevents placeholder/`T3CODE_*` hijacking (`ClientAdapter.swift:105-107, 221-235`) or future Hermes/Orca adapter misrouting.
- **Mandatory Exit Condition**: **Undocumented override usage must not coexist long-term.** Delete the Hermes-row `Command` override and wrapper as soon as an Orca build passing **G0** lands and the Primary Path passes **G1–G3**.

### 2.3 Exact Code-Change Branches Driven by Live Gates (Zero Speculative Edits)
- **G1 branch (`initialize.params.clientInfo`)**:
  - *If live capture shows an explicit non-placeholder name (e.g., `"orca"`)* → **zero code changes** in `Adapters/`.
  - *If live capture shows empty or a placeholder (`"acp"`, `"client"`, `"agent"`, `"host"`, `ClientAdapter.swift:221-235`)* → tighten placeholder/override handling in the fork (or enforce `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` in the wrapper) so inherited `T3CODE_*` env vars cannot hijack to `T3CodeClientAdapter`.
- **G2 branch (`session/request_permission`)**:
  - *Visible Allow/Reject UI* → zero code changes.
  - *Immediate `-32601`/cancel (`< 5s`)* → zero code changes; document **cancel-by-default** (`stopReason: "cancelled"`).
  - *Silent no-reply (`> 30s` toward 600s stall)* → blocks `accepted`; requires Orca fix or opt-in `GEMINI_TASK_ACP_PERMISSION_MODE=ask|deny-all` (default `ask`, zero change to T3/Generic).
- **G3 branch (`orca bot create --agent <id>` / models)**:
  - *If `orca bot create --agent` rejects the configured slot/custom ID* → record measured CLI error and open a separate companion ADR for out-of-process MCP (`Option 2`), without modifying `Core/`/`Driver/`/`Storage/`/`ACP/`.

---

## 3. Failure Modes & Non-Silent Behavior

| Failure Mode | Trigger | Observed / Contracted Behavior | Mitigation |
|---|---|---|---|
| Native Custom ACP entry absent | Installed Orca `< PR #49643/#51062` (e.g. `1.4.324`) | Primary Path unavailable (G0 FALSIFIED) | Owner decides: run Compatibility Path (Hermes `Command` override + zero-arg wrapper) until G0 build lands, or wait for upgrade. |
| Launch exit `2` | Borrowed slot or template passes `acp`, `serve`, `--stdio`, or `--acp --mock` | Immediate exit `2` (`CLI.swift:38-44`) | Zero-arg wrapper strips injected args; Primary Path uses 0 args or exact `--acp`. |
| T3 adapter hijack | `clientInfo.name` empty or placeholder (`"acp"`/`"client"`/`"agent"`/`"host"`) + `T3CODE_*` env | Routes to `T3CodeClientAdapter` (`ClientAdapter.swift:105-107, 221-235`) | Capture live `initialize` in G1; pin `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` or tighten fork placeholder check if needed. |
| Empty model list | `Gemini.app` closed or `Orca.app` lacks Accessibility TCC on `session/new` | `availableModels: []`, `currentModelId: "default"` (`ModelCatalog.swift:114-142`) | Verify `doctor --json` PASS and `Orca.app` Accessibility TCC before registration (or set `GEMINI_TASK_ACP_MODELS`). |
| 600s consent stall | Orca ACP client ignores `session/request_permission` without replying | Blocks up to `min(600s, turnDeadline)` (`TurnPermissionFlow.swift:106-113`), then cancels | G2-live catches stall (`> 30s`); blocks `accepted` until Orca replies or opt-in `deny-all` lands. |
| Headless Keychain hang | Ad-hoc rebuild invalidates Keychain ACL while `KEYCHAIN_INTERACTION=true` | Blocks on macOS Keychain modal (`ArgoKeystore.swift:81-100`) | Run `authorize-keychain --json` post-build; set `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` in headless runs. |
| Cross-process AX/clipboard race | Isolated `HOME` / `GEMINI_TASK_ACP_STATE_DIR` per bot/worktree | Separate `ax-ui.lock` files allow simultaneous AX/clipboard mutations | Enforce shared `GEMINI_TASK_ACP_STATE_DIR` across all Orca sessions (G4). |
| Local `0.1.0` `--version` / `zh_HK` | Local `make` binary (`Product.swift:6`) or Traditional Chinese `Gemini.app` (`GeminiUILanguage.swift:26-53`) | `--version` returns `0.1.0`; `zh_HK` returns `.unsupported` | Gate on `doctor --json`, never `--version`; apply `AppleLanguages -array en` on `zh_HK`. |

---

## 4. Evidence Gates & Exact Live Verification Commands

Every unmeasured claim has an explicit gate with **Gate ID**, **What Would Falsify It**, **Who Runs It**, and **When** (`pre-accept` / `pre-implementation` / `post-implementation`).

| Gate ID | Claim Under Test | What Would Falsify It | Who Runs It | When |
|---|---|---|---|---|
| **G0** *(FIRST — pre-flight)* | Target Orca build exposes a native Custom ACP Agent entry in `Settings → Agents` | `Settings → Agents` on the installed build has no Custom ACP Agent / "Add custom agent" row or field, OR the installed app version/assets lack any custom-ACP-agent string *(currently **FALSIFIED** on installed Orca `1.4.324`; PR `#49643`/`#51062` newer than `1.4.326` changelog)* | Owner or install checker (`Dev` spike) | `pre-accept` (before any implementation) |
| **G1** *(live measurement — NOT code-verified PASS)* | Real Orca `initialize` sends an explicit non-placeholder `clientInfo.name` so `ClientAdapterRegistry.select` pins `GenericClientAdapter` without `T3CODE_*` hijacking | Captured `initialize` transcript from a real Orca launch shows empty `clientInfo`, a placeholder in `ClientAdapter.swift:221-235` (`"acp"`, `"client"`, `"agent"`, `"host"`, ...), or inherited `T3CODE_*` selects `T3CodeClientAdapter` | Owner or `Dev` spike | `pre-accept` |
| **G2-live** | Orca ACP client renders `session/request_permission` as a visible Allow/Reject approval (or responds immediately with `-32601`/cancel for documented cancel-by-default) | Triggering an in-task consent card in a real Orca session yields no client reply within `30s` (silent stall toward 600s timeout) OR allows host-level consent | Owner or `Dev` spike | `pre-accept` |
| **G3-live** | Configured Orca entry discovers non-empty models from `session/new`, is selectable via `orca bot create --agent <id>` (or target agent slot), and completes 1 full turn | `session/new` returns empty `availableModels` / `"default"`-only, turn fails, or `orca bot create --agent <id>` rejects the entry | Owner or `Dev` spike | `pre-accept` |
| **G1/G2/G3-offline** | Offline ACP mock harness reproduces `"orca"` pinning, `"acp"` placeholder hijack guard, 5-case permission matrix (`allow-once`, `reject-once`, `-32601`, `cancelled`, host-consent 4-layer block in `< 5s`), `session/new` model parity with T3, and CLI exit `2` on `acp`/`serve` | Any assertion fails in `Tests/` or `scripts/test_acp_mock.py` | `Dev` / CI | `pre-implementation` & `post-implementation` |
| **G4** | Two concurrent `gemini-task-acp` processes sharing `GEMINI_TASK_ACP_STATE_DIR` reject concurrent same-session (`-32603 turn_already_in_progress`) and finish distinct sessions cleanly without stale `ax-ui.lock` | Same-session fails to return `-32603`, or distinct sessions deadlock/corrupt `sessions.json`/leave stale lock (offline `--mock` + live multi-session check) | `Dev` / CI (`--mock`); `Review` (live) | `pre-implementation` (`--mock`) & `post-implementation` (live) |
| **G5** | Zero architectural/network/T3 regressions and fail-fast headless Keychain behavior (`KEYCHAIN_INTERACTION=0`) | Any violation in `check_architecture_dag.py`, `check_design_guards.py`, `run_unit_shards.py` (37 suites), `test_acp_mock.py`, `doctor --json`, or blocking Keychain prompt when `KEYCHAIN_INTERACTION=0` | `Dev` / CI / `Review` | `post-implementation` |

### Exact Live Commands to Close G0, G1, G2-live, G3-live

**1. G0 (check installed Orca version & native Custom ACP Agent entry):**
```sh
/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' /Applications/Orca.app/Contents/Info.plist
grep -rnE -i 'add custom agent|custom acp agent' /Applications/Orca.app/Contents/Resources/ 2>/dev/null | head -n 20
# Plus visual check: open Orca -> Settings -> Agents and verify whether an "Add custom agent" / Custom ACP Agent entry exists.
```

**2. Capture wrapper for G1, G2-live, and G3-live** (save as `/tmp/gemini-task-acp-orca-capture.sh` and `chmod +x /tmp/gemini-task-acp-orca-capture.sh`, then point `Settings → Agents` Hermes row `Command` — or native Custom ACP Agent when G0 passes — to it and run 1 turn):
```sh
#!/bin/sh
printf 'argv: %s\n' "$*" >> /tmp/orca-acp-capture.argv.log
export GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0
tee -a /tmp/orca-acp-capture.in.jsonl \
  | /Volumes/Data/Workspaces/gemini-task-acp/.build/gemini-task-acp \
  | tee -a /tmp/orca-acp-capture.out.jsonl
```

**3. Inspect captured G1 (`initialize.params.clientInfo` + injected argv):**
```sh
cat /tmp/orca-acp-capture.argv.log
grep -m1 '"initialize"' /tmp/orca-acp-capture.in.jsonl
```

**4. Inspect captured G2-live (`session/request_permission` reverse request & Orca response):**
```sh
grep '"session/request_permission"' /tmp/orca-acp-capture.out.jsonl
grep -E '"allow-once"|"reject-once"|"cancelled"|"error"' /tmp/orca-acp-capture.in.jsonl
```

**5. Inspect G3-live (bridge readiness, `session/new` models & Orca agent/model visibility):**
```sh
/Volumes/Data/Workspaces/gemini-task-acp/.build/gemini-task-acp doctor --json
grep -m1 '"availableModels"' /tmp/orca-acp-capture.out.jsonl
orca agent models
```

### Testability Hooks
Black-box stdio ACP harnesses (`scripts/test_acp_mock.py` driving `gemini-task-acp --mock`) assert four invariants that a `pi` provider shim cannot observe:
1. Exact `initialize` capability negotiation and `ClientAdapterRegistry` pinning (`tool_call.kind != "other"`).
2. Deterministic `session/new` `models` + `configOptions` schema and `config_option_update` notifications.
3. Reverse-request `session/request_permission` option IDs (`allow-once`/`reject-once`), `< 5s` cancellation latency on `-32601`, and zero emission on host-level consent.
4. Cross-process `SessionTurnLease` (`-32603`) and `ax-ui.lock` cleanup under shared `GEMINI_TASK_ACP_STATE_DIR`.

---

## 5. Rollout & Rollback

1. **Phase 1 (`pre-accept` live probes — zero code changes)**: Owner/Dev executes **G0** (already falsified on `1.4.324`), **G1**, **G2-live**, and **G3-live**; owner settles option choice on `Needs you` card before ADR moves `proposed` → `accepted`.
2. **Phase 2 (Compatibility Path + Offline Tests + Docs PR)**: If owner chooses Compatibility Path on `1.4.324`, land **G1/G2/G3-offline** + **G4** in `Tests/` and `scripts/test_acp_mock.py`, and document the temporary Hermes `Command` override + zero-arg wrapper + mandatory exit condition in `docs/setup.md` (explicitly marked as undocumented override usage).
3. **Phase 3 (Primary Path cutover when a G0-passing Orca build lands)**: Re-run **G0–G3** against the native Custom ACP Agent entry, then immediately delete the Hermes-row override and wrapper per the exit condition.
4. **Rollback**: Phases 1–2 make zero changes to `Core/`/`Driver/`/`Storage/`/`ACP/`/`Adapters/`; rollback is clearing the Orca `Settings → Agents` `Command` field and removing the local wrapper script (plus reverting the docs/test commit if desired). T3 Code and generic ACP clients experience zero runtime change.
