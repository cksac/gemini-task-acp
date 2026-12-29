# Design Spec: `gemini-task-acp` Orca Integration

- **Linked ADR**: [docs/adr/0001-orca-integration.md](../adr/0001-orca-integration.md) (`Status: accepted` — owner `e755`; owns options comparison, slot-selection matrix, rejected hacks, unverified claims inventory, and why)
- **Target Repo**: `cksac/gemini-task-acp` fork (macOS, Swift 5 `swiftc`-only, zero external dependencies)
- **External Reference**: [stablyai/orca#38083](https://github.com/stablyai/orca/issues/38083)
- **Decision Room**: `MacTeam` (`PM`, `Research`, `Architect` — per owner `#84`)

---

## 1. Problem & Hard Constraints

- **Problem**: Connect `gemini-task-acp` (`Gemini.app` Task mode over ACP v1 NDJSON stdio) to Orca `1.4.324` today — and seamlessly cut over when native Custom ACP Agents ship — so an Orca agent/bot completes a turn in one round-trip with a visible, scriptable approval or deterministic cancel path for in-task consent.
- **Hard constraints (verified directly in repo)**:
  1. Zero external dependencies & no root manifests (`Makefile` `swiftc -swift-version 5` only; `scripts/check_design_guards.py:48-56` forbids `Package.swift`, `package.json`, etc.).
  2. Zero outbound network in Swift `Sources/` (`check_design_guards.py:20-26`).
  3. Read-only Gemini DB exclusively via `ReadOnlySQLite` (`SQLiteSupport.swift:18-45`, `mode=ro` + `PRAGMA query_only = ON`).
  4. Upstream ADR 4 & 9 + 8-layer DAG (`scripts/check_architecture_dag.py:16-36`): client-specific code belongs strictly in `Adapters/` (allowed imports `{Support, Core, Media}`); `Adapters/` contains only `T3CodeClientAdapter` and `GenericClientAdapter`.
  5. Host-level consent (`actionField ∈ {4, 8, 10}`) stays structurally blocked at all 4 layers (`host-level-allow-blocked`), never emitted over `session/request_permission`.
- **Installed Orca `1.4.324` constraint (`stablyai/orca#38083` + PM/Research verification)**:
  - **Gate G0 is FALSIFIED on `1.4.324`**: no native Custom ACP Agent UI exists; `ACP_LAUNCH_SPECS` (`src/main/acp/acp-launch-specs.ts:300`) is a hardcoded 5-slot array (**Grok, OpenCode, OpenCode 2, OMP, Antigravity**). **Hermes is NOT in `ACP_LAUNCH_SPECS`** (Orca launches Hermes via `hermes acp`, not a `Command`-swappable ACP slot).
  - `orca.dev/docs` (75 pages scanned, changelog `1.4.326`) has no custom-ACP or slot-borrowing page; slot hijacking is an **undocumented override usage** of `/docs/agents/supported` (`Command` full-path override) and `/docs/settings` (launch-arg override).

---

## 2. Interfaces, Runtime Contract & Data Flow

```
Decided Path Today (G0 FALSIFIED on Orca 1.4.324 — Compatibility Path):
  Settings -> Agents -> <Selected ACP_LAUNCH_SPECS Slot> -> Command = "/usr/local/bin/gemini-task-acp-orca-wrapper"
  (resolveStructuredAgentCommand() appends spec.args(...) at acp-structured-launch-resolution.ts:236; wrapper strips them)

Target Primary Path (once an Orca build passes G0):
  Settings -> Agents -> Custom ACP Agent -> "/abs/path/gemini-task-acp" (0 args or "--acp")
   │  1 process per Orca session/tab/bot · NDJSON JSON-RPC 2.0 on stdin/stdout
   │  wrapper sets: GEMINI_TASK_ACP_CLIENT_ADAPTER=generic, GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0,
   │                shared GEMINI_TASK_ACP_STATE_DIR (~/.config/gemini-task-acp),
   │                GEMINI_TASK_ACP_DELETE_ON_CLOSE=all (for bots)
   ▼
CLI.swift:3-45 (accepts ONLY 0 args, "--mock", or exact ["--acp"]; any other arg exits 2)
   ▼
AcpServer.swift (initialize -> ClientAdapterRegistry.select short-circuits on env override -> GenericClientAdapter)
   ├── session/new ──► sessionId + models.{currentModelId, availableModels} + configOptions[id="model"] (no _meta.modelState, no modes)
   ├── session/prompt ──► per-session SessionTurnLease + short AX critical sections under ax-ui.lock
   ├── DB/WAL polling ──► lock-free parallel streaming (agent_thought_chunk, agent_message_chunk, tool_call*)
   └── in-task consent ──► reverse request session/request_permission ([allow-once, reject-once], timeout <= 600s)
                             ├── allow-once / reject-once ─► GeminiAXDriver.resolveToolCard
                             └── error / invalid / cancel ─► stopConversation + stopReason: "cancelled"
```

### 2.1 Canonical Compatibility-Path Wrapper & Environment Contract
Point `Settings → Agents → <Selected Slot from ACP_LAUNCH_SPECS> → Command` (working pattern from `stablyai/orca#38083`, e.g., Grok or whichever slot passes the `dispatch:ctx_499b5f2a833f` model-discovery probe) to an executable wrapper script:

```sh
#!/bin/sh
# Strips all spec.args(...) appended by Orca's acp-structured-launch-resolution.ts:236
# (CLI.swift:3-45 exits 2 on any arg other than empty, --mock, or exact --acp).
export GEMINI_TASK_ACP_CLIENT_ADAPTER=generic
export GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0
# Keep default shared stateDir (~/.config/gemini-task-acp); NEVER isolate per-worktree/per-bot.
export GEMINI_TASK_ACP_STATE_DIR="${GEMINI_TASK_ACP_STATE_DIR:-$HOME/.config/gemini-task-acp}"
# Uncomment or set in Orca bot env so ephemeral .generic sessions do not accumulate in Gemini.app:
# export GEMINI_TASK_ACP_DELETE_ON_CLOSE=all
exec /Volumes/Data/Workspaces/gemini-task-acp/.build/gemini-task-acp
```

- **Why G1 is closed deterministically**: `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` short-circuits `ClientAdapterRegistry.select` before every `clientTitle`/`clientName` check and every `T3CODE_*` env variable (`ClientAdapter.swift:85-97, 142-146`, tested at `ClientAdapterTests.swift:331-338`), locking `adapterOverrideLocked = true` (`AcpServer.swift:1359`).
- **Additional operational prerequisites**:
  - Pre-authorize Keychain interactively (`gemini-task-acp authorize-keychain --json`) after each ad-hoc build so `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` succeeds rather than hanging on an unseen macOS modal (`RuntimeConfig.swift:115-126`).
  - Set `GEMINI_TASK_ACP_SCRATCH_DIRS=<colon-separated-dirs>` (`ClientAdapter.swift:69-80`) for Orca scratch/bot-home `cwd`s that should not mount into `Gemini.app`.
  - Ensure `Gemini.app` UI language is `en` or `zh-Hans` (`GeminiUILanguage.swift:26-53`; on `zh_HK`/`zh-Hant`, run `defaults write com.google.GeminiMacOS AppleLanguages -array en`).
  - Gate readiness on `gemini-task-acp doctor --json`, never `--version` (local `make` builds report `0.1.0` from `Product.swift:6` vs `VERSION` `0.5.1`).
- **Mandatory Exit Condition**: **Undocumented override usage must not coexist long-term.** Delete the hijacked-slot `Command` override and wrapper as soon as an Orca build passing **G0** lands and the Primary Path passes **G1–G3**.

### 2.2 Bounded Code-Change Branches (Only If Live Gates Fail)
Zero Swift production edits are made unless a live gate forces one of these bounded changes:
1. **G3 model-discovery mismatch (if no `ACP_LAUNCH_SPECS` slot reads standard ACP `models.availableModels`)**: e.g., Grok expects `session/new` `_meta.modelState.availableModels` and falls back to `x.ai/models/list` (`"grok did not list its models"`). If `dispatch:ctx_499b5f2a833f` shows all 5 slots fail standard `models.availableModels`, evaluate a minimal additive `_meta.modelState` mirror in `session/new` (non-breaking for T3/Generic) OR an explicit companion ADR for Option 2 MCP.
2. **G2-live silent stall (`> 30s` toward 600s timeout)**: if Orca ignores `session/request_permission` without replying, add opt-in `GEMINI_TASK_ACP_PERMISSION_MODE=ask|deny-all` (default `ask`, zero change to T3/Generic) while tracking an Orca ACP permission-UI fix.
3. **G2-live immediate `-32601`/cancel (`< 5s`)**: zero code changes; document **cancel-by-default** (`stopReason: "cancelled"`).

---

## 3. Failure Modes & Non-Silent Behavior

| Failure Mode | Trigger | Observed / Contracted Behavior | Mitigation |
|---|---|---|---|
| Native Custom ACP entry absent | Installed Orca `< PR #49643/#51062` (`1.4.324`) | G0 FALSIFIED; Primary Path unavailable | Decided Compatibility Path (hijack an `ACP_LAUNCH_SPECS` slot) with mandatory exit condition. |
| Wrong slot chosen (Hermes) | Attempting `Command` hijack on Hermes row | Hermes is launched via `hermes acp` and is not in `ACP_LAUNCH_SPECS` | Hijack only from the 5-slot `ACP_LAUNCH_SPECS` table (Grok / OpenCode / OpenCode 2 / OMP / Antigravity). |
| Launch exit `2` | `acp-structured-launch-resolution.ts:236` appends `spec.args(...)` directly to binary | Immediate exit `2` (`CLI.swift:38-44`) | Mandatory zero-arg wrapper drops `"$@"`. |
| Slot vendor model-probe failure | Hijacking Grok slot whose probe reads `_meta.modelState.availableModels` → `x.ai/models/list` | Fails G3 (`"grok did not list its models"`); bridge returns `models.availableModels` only | Pick a standard-ACP slot via `dispatch:ctx_499b5f2a833f` probe, or apply §2.2(1). |
| Borrowed-slot UI / history leaks | Any hijacked `ACP_LAUNCH_SPECS` slot (`stablyai/orca#38083`) | Wrong UI display name/icon; Orca scans slot's own history dir (e.g., `~/.grok`) | Accepted temporary cost on `1.4.324`; eliminated when G0 passes and override is deleted. |
| T3 adapter hijack | Empty/placeholder `clientInfo.name` (`"acp"`/`"client"`/`"agent"`/`"host"`) + `T3CODE_*` env | Would route to `T3CodeClientAdapter` (`ClientAdapter.swift:105-107, 221-235`) | Closed deterministically by `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` in wrapper (`ClientAdapter.swift:85-97, 142-146`). |
| 600s consent stall | Orca ACP client ignores `session/request_permission` without replying | Blocks up to `min(600s, turnDeadline)` (`TurnPermissionFlow.swift:106-113`), then cancels | G2-live detects stall (`> 30s`); apply §2.2(2) before rollout. |
| Headless Keychain hang | Ad-hoc rebuild invalidates Keychain ACL while `KEYCHAIN_INTERACTION=true` | Blocks on macOS Keychain modal (`ArgoKeystore.swift:81-100`) | Wrapper sets `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0`; run `authorize-keychain --json` post-build. |
| Cross-process AX/clipboard race | Per-bot/per-worktree `HOME` or `GEMINI_TASK_ACP_STATE_DIR` override | Splits `ax-ui.lock` across dirs → concurrent AX/clipboard corruption | Wrapper enforces single shared `GEMINI_TASK_ACP_STATE_DIR` (verified by G4). |
| Ephemeral chat buildup | `delete-on-close=off` or `delegated` (`SessionStore.swift:41-43`) | `.generic` sessions accumulate in `Gemini.app` | Set `GEMINI_TASK_ACP_DELETE_ON_CLOSE=all` for bots or run `gc-chats --all --apply`. |

---

## 4. Evidence Gates & Exact Live Verification Commands

Every gate carries **Gate ID**, **What Would Falsify It**, **Who Runs It**, and **When** (`pre-cutover` / `pre-implementation` / `post-implementation`).

| Gate ID | Claim Under Test | What Would Falsify It | Who Runs It | When |
|---|---|---|---|---|
| **G0** *(FIRST — currently FALSIFIED on `1.4.324`)* | Target Orca build exposes a native Custom ACP Agent entry in `Settings → Agents` | `Settings → Agents` lacks a Custom ACP Agent row/field, or renderer assets lack custom-ACP strings *(FALSIFIED on `1.4.324`; explains why Compatibility Path is decided today)* | Owner or install checker (`Dev` spike) | `pre-cutover` (re-check on every candidate Orca upgrade) |
| **G1-record** *(diagnostic record; adapter pin closed deterministically by env)* | Wrapper's `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` pins `GenericClientAdapter`, and captured `initialize` + `argv` record exact `clientInfo` & `spec.args(...)` sent by Orca on the hijacked slot | Wrapper fails to pin `generic` when `T3CODE_*` is set (already covered offline at `ClientAdapterTests.swift:331-338`), OR captured `initialize` log is missing/corrupt | Owner or `Dev` spike | `pre-implementation` |
| **G2-live** | Orca ACP client on the hijacked slot renders `session/request_permission` visibly (or returns `-32601`/cancel in `< 5s` for documented cancel-by-default) | In-task consent card yields no client reply within `30s` (silent stall toward 600s) OR permits host-level consent | Owner or `Dev` spike | `pre-implementation` |
| **G3-live** *(MUST name exact slot used)* | Named hijacked slot (`<slot>` from `ACP_LAUNCH_SPECS`) discovers non-empty models from `session/new` (without failing vendor probe like `"grok did not list its models"`), is selectable for target chat/bot, and completes 1 full turn | Named slot errors on vendor model probe, shows empty/`"default"`-only models, fails turn, or rejects `orca bot create --agent <slot>` | Owner or `Dev` spike (slot chosen by `dispatch:ctx_499b5f2a833f`) | `pre-implementation` |
| **G1/G2/G3-offline** | Offline mock suite verifies `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` short-circuit (`ClientAdapterTests.swift:331-338`), 5-case permission matrix (`allow-once`, `reject-once`, `-32601`, `cancelled`, host-consent 4-layer block in `< 5s`), `session/new` model payload, and CLI exit `2` on injected args (`acp`/`serve`) | Any assertion fails in `Tests/` or `scripts/test_acp_mock.py` | `Dev` / CI | `pre-implementation` & `post-implementation` |
| **G4** | Two concurrent `gemini-task-acp` processes sharing `GEMINI_TASK_ACP_STATE_DIR` reject same-session (`-32603 turn_already_in_progress`) and complete distinct sessions in parallel without stale `ax-ui.lock` | Same-session fails to return `-32603`, or distinct sessions deadlock/corrupt `sessions.json`/leave stale lock | `Dev` / CI (`--mock`); `Review` (live) | `pre-implementation` (`--mock`) & `post-implementation` (live) |
| **G5** | Zero DAG/design-guard/network/T3 regressions and fail-fast headless Keychain (`KEYCHAIN_INTERACTION=0`) | Any failure in `check_architecture_dag.py`, `check_design_guards.py`, `run_unit_shards.py` (37 suites), `test_acp_mock.py`, `doctor --json`, or blocking Keychain modal under `KEYCHAIN_INTERACTION=0` | `Dev` / CI / `Review` | `post-implementation` |

### Exact Live Commands (G0, G1-record, G2-live, G3-live)

**1. G0 (check installed Orca version & native Custom ACP Agent entry):**
```sh
/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' /Applications/Orca.app/Contents/Info.plist
grep -rnE -i 'add custom agent|custom acp agent' /Applications/Orca.app/Contents/Resources/ 2>/dev/null | head -n 20
# Plus visual check: Orca -> Settings -> Agents for any native Custom ACP Agent entry.
```

**2. Diagnostic capture wrapper for G1-record, G2-live, and G3-live** (save as `/tmp/gemini-task-acp-orca-capture.sh`, `chmod +x`, set `Settings → Agents → <Selected ACP_LAUNCH_SPECS Slot> → Command` to it, run 1 turn):
```sh
#!/bin/sh
printf 'slot_argv: %s\n' "$*" >> /tmp/orca-acp-capture.argv.log
export GEMINI_TASK_ACP_CLIENT_ADAPTER=generic
export GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0
export GEMINI_TASK_ACP_STATE_DIR="${GEMINI_TASK_ACP_STATE_DIR:-$HOME/.config/gemini-task-acp}"
tee -a /tmp/orca-acp-capture.in.jsonl \
  | /Volumes/Data/Workspaces/gemini-task-acp/.build/gemini-task-acp \
  | tee -a /tmp/orca-acp-capture.out.jsonl
```

**3. Inspect G1-record (`argv` appended by `spec.args(...)` + exact `initialize.params.clientInfo`):**
```sh
cat /tmp/orca-acp-capture.argv.log
grep -m1 '"initialize"' /tmp/orca-acp-capture.in.jsonl
```

**4. Inspect G2-live (reverse `session/request_permission` & Orca response; `> 30s` silence = stall failure):**
```sh
grep '"session/request_permission"' /tmp/orca-acp-capture.out.jsonl
grep -E '"allow-once"|"reject-once"|"cancelled"|"error"' /tmp/orca-acp-capture.in.jsonl
```

**5. Inspect G3-live (record the exact hijacked `<slot>` name alongside outputs):**
```sh
/Volumes/Data/Workspaces/gemini-task-acp/.build/gemini-task-acp doctor --json
grep -m1 '"availableModels"' /tmp/orca-acp-capture.out.jsonl
# Check for vendor-probe RPCs (e.g. x.ai/models/list on Grok) in inbound stream:
grep -E 'models/list|list_available_models' /tmp/orca-acp-capture.in.jsonl
orca agent models
```

---

## 5. Rollout & Rollback

1. **Phase 1 (Slot selection + pre-implementation live checks)**: Drop `dispatch:ctx_499b5f2a833f`'s slot-probe result into ADR-0001's 5-slot table; execute **G1-record**, **G2-live**, and **G3-live** (naming exact slot) on Orca `1.4.324`.
2. **Phase 2 (Wrapper + Offline Tests + Docs PR)**: Land **G1/G2/G3-offline** + **G4** in `Tests/` and `scripts/test_acp_mock.py`, and document the accepted Compatibility Path (`ACP_LAUNCH_SPECS` slot `Command` override + zero-arg wrapper + headless env vars + mandatory exit condition) in `docs/setup.md`, citing `stablyai/orca#38083`.
3. **Phase 3 (Primary Path cutover when a G0-passing Orca build lands)**: Re-run **G0–G3** against the native Custom ACP Agent entry, then immediately delete the hijacked-slot `Command` override and wrapper per the exit condition.
4. **Rollback**: Phases 1–2 touch zero Swift production layers (`Core/`/`Driver/`/`Storage/`/`ACP/`/`Adapters/`); rollback is clearing the hijacked slot's `Command` field in `Settings → Agents` and removing the wrapper script. T3 Code and generic ACP clients see zero runtime change.
