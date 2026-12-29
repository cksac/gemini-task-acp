# Design Spec: `gemini-task-acp` Orca Integration

- **Linked ADR**: [docs/adr/0001-orca-integration.md](../adr/0001-orca-integration.md) (`Status: accepted` — owner `e755`; slot: **OpenCode 2** (`opencode2`), backup **OMP**; owns options comparison, slot-selection matrix, rejected slots/hacks, unverified claims inventory, and why)
- **Target Repo**: `cksac/gemini-task-acp` fork (macOS, Swift 5 `swiftc`-only, zero external dependencies)
- **External Reference**: [stablyai/orca#38083](https://github.com/stablyai/orca/issues/38083)
- **Decision Room**: `MacTeam` (`PM`, `Research`, `Architect` — per owner `#84`)

---

## 1. Problem & Hard Constraints

- **Problem**: Connect `gemini-task-acp` (`Gemini.app` Task mode over ACP v1 NDJSON stdio) to Orca `1.4.324` today — and cut over cleanly when native Custom ACP Agents ship — so an Orca agent/bot completes a turn in one round-trip with a scriptable, permission-mode-governed ACP consent channel (`session/request_permission`) rather than relying on someone watching `Gemini.app`.
- **Hard constraints (verified directly in repo)**:
  1. Zero external dependencies & no root manifests (`Makefile` `swiftc -swift-version 5` only; `scripts/check_design_guards.py:48-56` forbids `Package.swift`, `package.json`, etc.).
  2. Zero outbound network in Swift `Sources/` (`check_design_guards.py:20-26`).
  3. Read-only Gemini DB exclusively via `ReadOnlySQLite` (`SQLiteSupport.swift:18-45`, `mode=ro` + `PRAGMA query_only = ON`).
  4. Upstream ADR 4 & 9 + 8-layer DAG (`scripts/check_architecture_dag.py:16-36`): client-specific code belongs strictly in `Adapters/` (allowed imports `{Support, Core, Media}`); `Adapters/` contains only `T3CodeClientAdapter` and `GenericClientAdapter`.
  5. Host-level consent (`actionField ∈ {4, 8, 10}`) stays structurally blocked at all 4 layers (`host-level-allow-blocked`), never emitted over `session/request_permission`.
- **Installed Orca `1.4.324` verified facts (`stablyai/orca#38083`, `out/main/chunks/packed-backend-B6Fyrzvm.js` + lazy-agents session schemas)**:
  - **Gate G0 is FALSIFIED on `1.4.324`**: no native Custom ACP Agent UI exists; `ACP_LAUNCH_SPECS` (`src/main/acp/acp-launch-specs.ts:300`) is a hardcoded 5-slot array (**OpenCode 2** [chosen], **OMP** [backup], plus rejected **Grok**, **OpenCode v1**, **Antigravity**). **Hermes is NOT in `ACP_LAUNCH_SPECS`**.
  - Only `modelDiscovery.kind == "session"` slots read `models.{availableModels, currentModelId}` from `session/new` (matching `AcpServer.sessionResult` at `AcpServer.swift:347-402, 866-877` unmodified).
  - `orca.dev/docs` (75 pages scanned, changelog `1.4.326`) has no custom-ACP or slot-borrowing page; slot hijacking is an **undocumented override usage** of `/docs/agents/supported` (`Command` full-path override) and `/docs/settings` (launch-arg override).

---

## 2. Interfaces, Runtime Contract & Data Flow

```
Decided Path Today (G0 FALSIFIED on Orca 1.4.324 — Compatibility Path):
  Settings -> Agents -> OpenCode 2 (`opencode2`, backup `omp`) -> Command = "$HOME/.local/bin/gemini-task-acp-orca" (this machine)
  (docs/orca-slot.md default is /usr/local/bin/gemini-task-acp-orca; on this host /usr/local/bin is root-owned, so 0755 copy lives in ~/.local/bin/gemini-task-acp-orca with GEMINI_TASK_ACP_ORCA_BIN pinned; single install guide: docs/orca-slot.md on sc-lb/orca-slot-hijack 60ecd7e)
  (acp-structured-launch-resolution.ts:236 appends positional `acp` on OpenCode 2; wrapper strips it & neutralizes `--version`)

Target Primary Path (once an Orca build passes G0):
  Settings -> Agents -> Custom ACP Agent -> "/abs/path/gemini-task-acp" (0 args or "--acp")
   │  1 process per Orca session/tab/bot · NDJSON JSON-RPC 2.0 on stdin/stdout
   │  wrapper sets: GEMINI_TASK_ACP_CLIENT_ADAPTER=generic, GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0,
   │                shared GEMINI_TASK_ACP_STATE_DIR (~/.config/gemini-task-acp),
   │                GEMINI_TASK_ACP_DELETE_ON_CLOSE=all (for bots)
   ▼
CLI.swift:3-45 (accepts ONLY 0 args, "--mock", or exact ["--acp"]; any other arg exits 2)
   ▼
AcpServer.swift (initialize clientInfo={"name":"orca","version":"1"} -> GenericClientAdapter; env override is belt-and-braces)
   ├── session/new ──► sessionId + models.{currentModelId, availableModels:[Neon,Helium]} + configOptions[id="model"]
   ├── session/prompt ──► per-session SessionTurnLease + short AX critical sections under ax-ui.lock
   ├── DB/WAL polling ──► lock-free parallel streaming (agent_thought_chunk, agent_message_chunk, tool_call*)
   └── in-task consent ──► reverse request session/request_permission ([allow-once, reject-once], timeout <= 600s)
                             ├── allow-once / reject-once ─► GeminiAXDriver.resolveToolCard (auto-granted under full-access; tighten mode to pause for human)
                             └── error / invalid / cancel ─► stopConversation + stopReason: "cancelled"
```

### 2.1 Canonical Compatibility-Path Wrapper, Install Order & Environment Contract (`OpenCode 2`, Backup `OMP`)
Single install doc (lives on independent code branch `sc-lb/orca-slot-hijack` `60ecd7e`; **do not duplicate into `docs/setup.md`**): `docs/orca-slot.md` + `scripts/orca-slot-wrapper.sh`.
- **Wrapper path**: `docs/orca-slot.md` documents `/usr/local/bin/gemini-task-acp-orca` (`0755`); **on this machine, the installed path is `~/.local/bin/gemini-task-acp-orca` (`$HOME/.local/bin/gemini-task-acp-orca`)** because `/usr/local/bin` is root-owned. Use the `~/.local/bin/gemini-task-acp-orca` path in Orca `Settings → Agents` on this host.

**Owner install order (steps 3–5 are manual-only)**:
1. `make` — build `/Volumes/Data/Workspaces/gemini-task-acp/.build/gemini-task-acp` *(scriptable)*.
2. Install `scripts/orca-slot-wrapper.sh` with mode `0755` into `$HOME/.local/bin/gemini-task-acp-orca` on this machine (or `/usr/local/bin/gemini-task-acp-orca` where writable per `docs/orca-slot.md`) and pin `GEMINI_TASK_ACP_ORCA_BIN=/Volumes/Data/Workspaces/gemini-task-acp/.build/gemini-task-acp` inside the installed wrapper copy *(scriptable)*.
3. Run the **raw binary** — `/Volumes/Data/Workspaces/gemini-task-acp/.build/gemini-task-acp authorize-keychain --json` — once to grant macOS Keychain ACL *(**manual-only** — interactive macOS Keychain modal; MUST use the raw binary, **NOT** the wrapper, because the wrapper strips args and exports `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0`; re-run after any ad-hoc rebuild)*.
4. Set `Orca → Settings → Agents → OpenCode 2 → Command` to `$HOME/.local/bin/gemini-task-acp-orca` on this machine (or `/usr/local/bin/gemini-task-acp-orca` if installed there; backup slot: `OMP`) *(**manual-only** — Orca UI setting)*.
5. Turn off auto-update for that agent CLI in Orca *(**manual-only** — Orca UI setting; mandatory because Orca maps `OpenCode 2` to `@opencode/cli` and auto-update may mutate the slot row under us)*.

**Recorded host deviations from `docs/orca-slot.md` (this macOS machine)**:
1. **User-local install directory**: Installed at `$HOME/.local/bin/gemini-task-acp-orca` instead of `/usr/local/bin/gemini-task-acp-orca` because `/usr/local/bin` is root-owned on this machine.
2. **Pinned `GEMINI_TASK_ACP_ORCA_BIN`**: `GEMINI_TASK_ACP_ORCA_BIN=/Volumes/Data/Workspaces/gemini-task-acp/.build/gemini-task-acp` is pinned inside the installed wrapper copy because `scripts/orca-slot-wrapper.sh` only searches its own directory, `../.build`, `~/.local/bin`, and `PATH` (none of which holds the workspace `.build/` binary).
3. **Raw binary for Keychain auth**: `authorize-keychain --json` was executed directly with `.build/gemini-task-acp` rather than through the wrapper, because the wrapper exports `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` (and strips arguments).

**Wrapper behavior contract (`scripts/orca-slot-wrapper.sh` -> `~/.local/bin/gemini-task-acp-orca` on this host / `/usr/local/bin/gemini-task-acp-orca` per `docs/orca-slot.md`)**:

```sh
#!/bin/sh
# 1. Neutralize Orca `<Command> --version` probing: local `make` builds report 0.1.0
#    (Product.swift:6 vs VERSION 0.5.1, PM item #78), which Orca refuses as too old;
#    an unparsable answer ("unknown") is accepted by Orca as unknown.
case "$1" in
  --version|-v|-V|version)
    printf 'unknown\n'
    exit 0
    ;;
esac
# 2. Strip slot-injected args (OpenCode 2 appends positional `acp`; OMP appends
#    --plugin-dir/--session-dir/--model; CLI.swift:3-45 exits 2 on any of these).
# 3. Close G1 deterministically and enforce headless/concurrency invariants:
export GEMINI_TASK_ACP_CLIENT_ADAPTER=generic
export GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0
export GEMINI_TASK_ACP_STATE_DIR="${GEMINI_TASK_ACP_STATE_DIR:-$HOME/.config/gemini-task-acp}"
export GEMINI_TASK_ACP_ORCA_BIN="${GEMINI_TASK_ACP_ORCA_BIN:-/Volumes/Data/Workspaces/gemini-task-acp/.build/gemini-task-acp}"
# For automated/ephemeral bots (since delete-on-close=delegated skips .generic sessions):
# export GEMINI_TASK_ACP_DELETE_ON_CLOSE=all
exec "$GEMINI_TASK_ACP_ORCA_BIN"
```

- **G1 settled by measurement (`GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` is belt-and-braces)**: Live capture on Orca `1.4.324` (`OpenCode 2` slot) measured `initialize.params.clientInfo = {"name":"orca","version":"1"}`, which natively pins `GenericClientAdapter` (`isExplicitNonT3 == true`, `ClientAdapter.swift:102-104`, `adapterOverrideLocked = true` at `AcpServer.swift:1359`). Keeping `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` in the wrapper (`ClientAdapter.swift:85-97, 142-146`, tested at `ClientAdapterTests.swift:331-338`) is belt-and-braces defense-in-depth, not what saves us from a live placeholder hazard.
- **In-task consent & permission-mode semantics (measured on `OpenCode 2`)**: `session/request_permission` is a real, scriptable ACP reverse request channel — live capture observed `prompt` → two `tool_call` updates → `session/request_permission` (`allow-once`, `reject-once`) → Orca replied `{"outcome":"selected","optionId":"allow-once"}` → tool completed → `stopReason: end_turn` → answer text via `agent_message_chunk`. **Mode caveat**: that `allow-once` was **auto-granted** because the agent permission mode was `"new chats use full access"`. Whether a human is asked to approve depends on the agent's permission mode; to make an in-task consent actually stop and wait for a person, the Orca agent permission mode must be tightened out of full-access. Do **not** claim "a human always approves". Host-level consent (`actionField ∈ {4, 8, 10}`) remains 4-layer blocked inside `gemini-task-acp` regardless of Orca permission mode.
- **Operational guardrails (mandatory on `OpenCode 2`)**:
  1. **Disable `@opencode/cli` auto-update**: Orca maps the `OpenCode 2` (`opencode2`) slot to the `@opencode/cli` npm package; agent CLI auto-update MUST be turned off so Orca does not silently overwrite or mutate the slot row under us.
  2. **Keychain & TCC**: Run `gemini-task-acp authorize-keychain --json` interactively after each ad-hoc build so `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` succeeds rather than hanging on an unseen macOS modal (`RuntimeConfig.swift:115-126`); ensure `Orca.app` holds Accessibility TCC.
  3. **Shared `GEMINI_TASK_ACP_STATE_DIR`**: Never isolate per-worktree or per-bot; all processes share `~/.config/gemini-task-acp` so `ax-ui.lock` (`AXProcessLock.swift:30`) and `session-leases/` (`SessionTurnLease.swift:6`) coordinate safely.
  4. **Scratch dir & UI language**: Set `GEMINI_TASK_ACP_SCRATCH_DIRS=<colon-separated-dirs>` (`ClientAdapter.swift:69-80`) for scratch `cwd`s; keep `Gemini.app` UI language on `en` or `zh-Hans` (`GeminiUILanguage.swift:26-53`; on `zh_HK`, run `defaults write com.google.GeminiMacOS AppleLanguages -array en`).
  5. **Readiness probe**: Gate readiness on `gemini-task-acp doctor --json`, never `--version`.
- **Mandatory Exit Condition**: **Undocumented override usage must not coexist long-term.** This path keeps a wrapper and a borrowed slot alive until a build passing **G0** lands, and the exit condition deletes **both** once the Primary Path passes **G1–G3**.

### 2.2 Bounded Code-Change Branches (Only If Live Gates Fail)
Zero Swift production edits are made unless a live gate forces one of these bounded changes:
1. **G2-live silent stall (`> 30s` toward 600s timeout)**: if Orca ignores `session/request_permission` without replying, add opt-in `GEMINI_TASK_ACP_PERMISSION_MODE=ask|deny-all` (default `ask`, zero change to T3/Generic) while tracking an Orca ACP permission-UI fix.
2. **G2-live immediate `-32601`/cancel (`< 5s`)**: zero code changes; document **cancel-by-default** (`stopReason: "cancelled"`).
3. **G3-live fails on both `OpenCode 2` and backup `OMP`**: record exact failure output and evaluate either a bounded compatibility shim or a separate companion ADR for Option 2 MCP.

---

## 3. Failure Modes & Non-Silent Behavior

| Failure Mode | Trigger | Observed / Contracted Behavior | Mitigation |
|---|---|---|---|
| Native Custom ACP entry absent | Installed Orca `< PR #49643/#51062` (`1.4.324`) | G0 FALSIFIED; Primary Path unavailable | Decided Compatibility Path (`OpenCode 2` slot, backup `OMP`) with mandatory exit condition deleting both wrapper and borrowed slot. |
| Wrong slot hijacked | Using Hermes (`hermes acp`), Grok (`_meta.modelState`/`x.ai/models/list`), OpenCode v1 (`opencode models --verbose`), or Antigravity (`prepareSessionStore` DB relocation) | Launch failure, G3 model probe failure, or Antigravity DB mutation | Use **OpenCode 2** (`opencode2`) only, with **OMP** as documented backup. |
| Local `0.1.0` `--version` rejection | Orca parses `0.1.0` from local `make` build (`Product.swift:6`, PM `#78`) | Orca refuses CLI as too old (e.g., OMP `17.0.5` min or slot version check) | Wrapper intercepts `--version`/`-v`/`-V`/`version` and outputs `unknown` (accepted by Orca as unknown). |
| `@opencode/cli` auto-update clobber | Agent CLI auto-update left enabled on `OpenCode 2` | Orca updates/rewrites the `OpenCode 2` slot mapping under us | Disable auto-update for `@opencode/cli` in Orca settings. |
| Launch exit `2` | `acp-structured-launch-resolution.ts:236` appends `acp` (OpenCode 2) or `--plugin-dir`/`--session-dir`/`--model` (OMP) directly to binary | Immediate exit `2` (`CLI.swift:38-44`) | Mandatory wrapper drops `"$@"`. |
| Borrowed-slot UI / history leaks | Hijacked `OpenCode 2` slot (`stablyai/orca#38083`) | Wrong UI label/icon; Orca scans OpenCode 2's history dir | Accepted temporary cost on `1.4.324`; deleted when G0 passes. |
| T3 adapter hijack | Hypothetical future client sending empty/placeholder `clientInfo.name` (`"acp"`/`"client"`/`"agent"`/`"host"`) + `T3CODE_*` env | Would route to `T3CodeClientAdapter` (`ClientAdapter.swift:105-107, 221-235`); **not observed on Orca `1.4.324`** (measured `{"name":"orca","version":"1"}`) | Native `"orca"` pins `GenericClientAdapter`; wrapper's `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` remains belt-and-braces (`ClientAdapter.swift:85-97, 142-146`). |
| Unintended auto-approval on in-task consent | Orca agent permission mode set to `"new chats use full access"` | Orca auto-answers `session/request_permission` with `{"outcome":"selected","optionId":"allow-once"}` without pausing for a human (measured in G2-live) | Tighten Orca agent permission mode out of full-access whenever human-in-the-loop pause is required; host-level consent remains 4-layer blocked regardless. |
| 600s consent stall | Non-compliant ACP client ignores `session/request_permission` without replying | Blocks up to `min(600s, turnDeadline)` (`TurnPermissionFlow.swift:106-113`), then cancels (**not observed on Orca `1.4.324` `OpenCode 2`**) | Measured resolved on `1.4.324` `OpenCode 2`; re-verify under tightened permission mode (G2-tightened). |
| Headless Keychain hang | Ad-hoc rebuild invalidates Keychain ACL while `KEYCHAIN_INTERACTION=true` | Blocks on macOS Keychain modal (`ArgoKeystore.swift:81-100`) | Wrapper sets `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0`; run `authorize-keychain --json` post-build. |
| Cross-process AX/clipboard race | Per-bot/per-worktree `HOME` or `GEMINI_TASK_ACP_STATE_DIR` override | Splits `ax-ui.lock` across dirs → concurrent AX/clipboard corruption | Wrapper enforces single shared `GEMINI_TASK_ACP_STATE_DIR` (G4). |
| Ephemeral chat buildup | `delete-on-close=off` or `delegated` (`SessionStore.swift:41-43`) | `.generic` sessions accumulate in `Gemini.app` | Set `GEMINI_TASK_ACP_DELETE_ON_CLOSE=all` for bots or run `gc-chats --all --apply`. |

---

## 4. Evidence Gates & Exact Live Verification Commands

Every gate carries **Gate ID**, **What Would Falsify It**, **Who Runs It**, and **When** (`pre-cutover` / `pre-implementation` / `post-implementation`).

| Gate ID | Claim Under Test | Status / Measured Evidence | What Would Falsify It | Who Runs It | When |
|---|---|---|---|---|---|
| **G0** *(FIRST)* | Target Orca build exposes a native Custom ACP Agent entry in `Settings → Agents` | **FALSIFIED** on installed Orca `1.4.324` (0 custom-ACP UI strings in renderer; 75-page `orca.dev/docs` scan + `1.4.326` changelog = 0 hits) | `Settings → Agents` lacks a Custom ACP Agent row/field, or renderer assets lack custom-ACP strings *(why Compatibility Path is active today)* | Owner or install checker (`Dev` spike) | `pre-cutover` (re-check on candidate Orca upgrades) |
| **G1** | Real Orca `initialize` sends an explicit non-placeholder `clientInfo.name` pinning `GenericClientAdapter` | **MEASURED PASS** (2026-12-29, `1.4.324`, `OpenCode 2`): captured `initialize.params.clientInfo = {"name":"orca","version":"1"}`; wrapper's `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` is belt-and-braces (`ClientAdapterTests.swift:331-338`) | Captured `clientInfo.name` is empty or in `ClientAdapter.swift:221-235` placeholder list (`"acp"`, `"client"`, `"agent"`, `"host"`, ...) | Owner / `Dev` spike *(completed)* | `pre-implementation` *(done)* |
| **G2-live** | `session/request_permission` is a live, scriptable ACP reverse-request channel (not `-32601`, not silent, not a 600s stall); approval-stop depends on Orca permission mode | **MEASURED PASS (full-access mode caveat)** (2026-12-29, `1.4.324`, `OpenCode 2`): `prompt` → 2 `tool_call` updates → `session/request_permission` (`allow-once`, `reject-once`) → Orca returned `{"outcome":"selected","optionId":"allow-once"}` → tool completed → `stopReason: end_turn` → answer via `agent_message_chunk`. **Caveat**: auto-granted under `"new chats use full access"` (not a human gate); tighten permission mode to stop for human approval | Reverse request returns `-32601`, stalls `> 30s` toward 600s, drops answer, or allows host-level consent | Owner / `Dev` spike *(completed under full-access)* | `pre-implementation` *(done under full-access)* |
| **G2-tightened** | Under a tightened (non-full-access) Orca permission mode, `session/request_permission` pauses and prompts a human before returning `allow-once` / `reject-once` | **`unverified`** (not yet exercised outside `"new chats use full access"`) | Tightened mode auto-grants without prompting, returns `-32601`, or stalls `> 30s` | Owner or `Dev` spike | `post-implementation` (required before claiming human-in-the-loop pause) |
| **G3-live** | Hijacked **`OpenCode 2` (`opencode2`)** slot neutralizes `--version`, discovers non-empty models from `session/new`, and completes 1 full live turn | **MEASURED PASS (`slot = opencode2`)** (2026-12-29, `1.4.324`): `session/new` returned `models.availableModels = [Neon, Helium]` + `configOptions[id=model]` (exact `kind: session` schema); full turn succeeded (`stopReason: end_turn`, answer via `agent_message_chunk`). *Note*: `orca bot create --agent opencode2` remains separate/unverified (`G3-bot`) | `--version` rejected, `availableModels` empty/`default`-only, or live turn fails on `opencode2` | Owner / `Dev` spike *(completed for interactive `opencode2` session)* | `pre-implementation` *(done for interactive session)* |
| **G3-bot** | `orca bot create --agent opencode2` creates a bot that completes 1 turn via the hijacked `OpenCode 2` slot | **`unverified`** (G3-live measured an interactive `OpenCode 2` chat session, not `orca bot create`) | `orca bot create --agent opencode2` rejects slot or fails first turn | Owner or `Dev` spike | `post-implementation` (when creating an automated bot on `opencode2`) |
| **G1/G2/G3-offline** | Offline mock suite verifies `GEMINI_TASK_ACP_CLIENT_ADAPTER=generic` (`ClientAdapterTests.swift:331-338`), 5-case permission matrix (`allow-once`, `reject-once`, `-32601`, `cancelled`, host-consent 4-layer block in `< 5s`), `session/new` `models` payload, wrapper `--version -> unknown` + arg-stripping, and CLI exit `2` on bare `acp` | Automated in `Tests/` + `scripts/test_acp_mock.py` (on `sc-lb/orca-slot-hijack` `60ecd7e`) | Any assertion fails in `Tests/` or `scripts/test_acp_mock.py` | `Dev` / CI | `pre-implementation` & `post-implementation` |
| **G4** | Two concurrent `gemini-task-acp` processes sharing `GEMINI_TASK_ACP_STATE_DIR` reject same-session (`-32603 turn_already_in_progress`) and complete distinct sessions in parallel without stale `ax-ui.lock` | **`unverified`** (live multi-session check pending) | Same-session fails to return `-32603`, or distinct sessions deadlock/corrupt `sessions.json`/leave stale lock | `Dev` / CI (`--mock`); `Review` (live) | `pre-implementation` (`--mock`) & `post-implementation` (live) |
| **G5** | Zero DAG/design-guard/network/T3 regressions and fail-fast headless Keychain (`KEYCHAIN_INTERACTION=0`) | DAG (`133` files) & design guards (`134` files, `6` rules) verified `0 violations` on ADR branch; full 37-suite + merged check **`unverified`** until branches merge | Any failure in `check_architecture_dag.py`, `check_design_guards.py`, `run_unit_shards.py` (37 suites), `test_acp_mock.py`, `doctor --json`, or blocking Keychain modal under `KEYCHAIN_INTERACTION=0` | `Dev` / CI / `Review` | `post-implementation` |

### Exact Live Commands (G0, G1-record, G2-live, G3-live on `OpenCode 2`)

**1. G0 (check installed Orca version & native Custom ACP Agent entry):**
```sh
/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' /Applications/Orca.app/Contents/Info.plist
grep -rnE -i 'add custom agent|custom acp agent' /Applications/Orca.app/Contents/Resources/ 2>/dev/null | head -n 20
# Plus visual check: Orca -> Settings -> Agents for any native Custom ACP Agent entry.
```

**2. Diagnostic capture wrapper for G1-record, G2-live, and G3-live** (save as `/tmp/gemini-task-acp-orca-capture.sh`, `chmod +x`, disable `@opencode/cli` auto-update, set `Settings → Agents → OpenCode 2 → Command` to it, run 1 turn):
```sh
#!/bin/sh
printf 'slot=opencode2 argv: %s\n' "$*" >> /tmp/orca-acp-capture.argv.log
case "$1" in
  --version|-v|-V|version)
    printf 'unknown\n'
    exit 0
    ;;
esac
export GEMINI_TASK_ACP_CLIENT_ADAPTER=generic
export GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0
export GEMINI_TASK_ACP_STATE_DIR="${GEMINI_TASK_ACP_STATE_DIR:-$HOME/.config/gemini-task-acp}"
tee -a /tmp/orca-acp-capture.in.jsonl \
  | /Volumes/Data/Workspaces/gemini-task-acp/.build/gemini-task-acp \
  | tee -a /tmp/orca-acp-capture.out.jsonl
```

**3. Inspect G1-record (`argv` appended by OpenCode 2 — expected `--version` probe and positional `acp` — plus exact `initialize.params.clientInfo`):**
```sh
cat /tmp/orca-acp-capture.argv.log
grep -m1 '"initialize"' /tmp/orca-acp-capture.in.jsonl
```

**4. Inspect G2-live (reverse `session/request_permission` & Orca response; `> 30s` silence = stall failure):**
```sh
grep '"session/request_permission"' /tmp/orca-acp-capture.out.jsonl
grep -E '"allow-once"|"reject-once"|"cancelled"|"error"' /tmp/orca-acp-capture.in.jsonl
```

**5. Inspect G3-live (explicitly recording `slot=opencode2` alongside outputs):**
```sh
/Volumes/Data/Workspaces/gemini-task-acp/.build/gemini-task-acp doctor --json
grep -m1 '"availableModels"' /tmp/orca-acp-capture.out.jsonl
orca agent models
```

---

## 5. Rollout & Rollback

1. **Phase 1 (Pre-implementation live checks on `OpenCode 2`)**: Disable `@opencode/cli` auto-update; execute **G1-record**, **G2-live**, and **G3-live** (`slot=opencode2`; fall back to `omp` only if `opencode2` fails unexpectedly) on Orca `1.4.324`.
2. **Phase 2 (Independent Code Branch `sc-lb/orca-slot-hijack` `60ecd7e` + Offline Tests & Single Install Doc)**: Kept cleanly conflict-free from this ADR branch (`sc-lb/adr-orca-integration` adds only `docs/adr/0001-orca-integration.md` and `docs/specs/orca-integration.md`; code branch `sc-lb/orca-slot-hijack` owns `docs/README.md`, `docs/orca-slot.md`, `scripts/orca-slot-wrapper.sh`, and `scripts/test_acp_mock.py`). Land **G1/G2/G3-offline** + **G4** in `Tests/` / `scripts/test_acp_mock.py`, with `docs/orca-slot.md` as the single install doc (never duplicated into `docs/setup.md`), citing `stablyai/orca#38083`.
3. **Phase 3 (Primary Path cutover when a G0-passing Orca build lands)**: Re-run **G0–G3** against the native Custom ACP Agent entry, then immediately delete both the `OpenCode 2` `Command` override and the installed wrapper (`~/.local/bin/gemini-task-acp-orca` on this host / `/usr/local/bin/gemini-task-acp-orca`) per the exit condition.
4. **Rollback**: Phases 1–2 touch zero Swift production layers (`Core/`/`Driver/`/`Storage/`/`ACP/`/`Adapters/`); rollback is clearing the `OpenCode 2` `Command` field in `Settings → Agents` and removing the installed wrapper (`~/.local/bin/gemini-task-acp-orca` on this host / `/usr/local/bin/gemini-task-acp-orca`). T3 Code and generic ACP clients see zero runtime change.
