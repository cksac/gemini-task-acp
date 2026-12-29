# Orca ACP Integration (Borrowed Slot)

Status: local workaround, verified against the installed **Orca 1.4.324** on macOS. Nothing here changes Orca and nothing is published upstream; when an Orca build ships a native custom ACP agent entry, delete the override (see [Exit condition](#7-exit-condition)).

Related: [`configuration.md`](configuration.md) for every `GEMINI_TASK_ACP_*` variable, [`setup.md`](setup.md) for the client-agnostic first run.

## 1. Why a borrowed slot

Orca 1.4.324 hardcodes its ACP agents. `ACP_LAUNCH_SPECS` (`src/main/acp/acp-launch-specs.ts` in the Orca repo, tracked in [stablyai/orca#38083](https://github.com/stablyai/orca/issues/38083)) fixes per agent the command, launch arguments, client dialect, auth flow **and the model-discovery source**. Only the `Command` field is user editable (`Settings → Agents → <agent> → Command`), so the only way to launch a foreign ACP bridge is to point an existing slot at a wrapper and hand it a bridge that matches what that slot expects.

Reference (registry path inside the shipped app, for evidence):
`/Applications/Orca.app/Contents/Resources/app.asar → out/main/chunks/packed-backend-B6Fyrzvm.js` (the launch-spec array), `out/main/chunks/packed-backend-lazy-agents-BFCGM5P8.js` (session parsing).

## 2. Slot verdict: how each slot resolves models

All five slots read the model catalog in exactly one of three ways: an **initialize-time read** (plus a vendor extension fallback), a **CLI command**, or the **`models` field of the `session/new` result**. The ACP model object is the same everywhere:

```ts
// packed-backend-B6Fyrzvm.js
hre = { availableModels: [{ modelId, name, description?, _meta? }], currentModelId }
```

| Slot | Where the model list comes from (code evidence) | Plain ACP bridge works unmodified? |
| --- | --- | --- |
| Grok | `modelDiscovery:{kind:"initialize",read(){ let n=hre.safeParse(e._meta?.modelState); ... await t.requestSessionFreeExtension("x.ai/models/list",{}) ... throw Error("grok did not list its models") }}` | **No.** Reads `initialize.result._meta.modelState`; the bridge returns no `_meta` in `initialize` (`AcpCodec.initializeResult`), then the `x.ai/models/list` extension answers `-32601`, so Orca reports "grok did not list its models". |
| OpenCode | `Pet({agent:"opencode",modelDiscovery:{kind:"command",args:["models","--verbose"],parse:dVe,supportsVersion:e=>_.Wt(e,"2.0.0")<0,otherReleasesListInSession:!0}})` | **No.** Runs `<command> models --verbose` and parses `provider/model` lines. With a neutralized `--version` the version is unknown, so the session path is never chosen and the probe reads ACP JSON-RPC instead of a list. |
| **OpenCode 2** | `Pet({agent:"opencode2",command:"opencode2",modelDiscovery:{kind:"session",listingNamesConfiguredModel:!1}})`; the session schema is `Ke=F.mLt.extend({models:F.yLt.optional()})` and consumers read `e.models.currentModelId` / `availableModels` | **Yes.** Only launch argument is a positional `acp`, and the catalog is the `models` object the bridge already returns from `session/new` (`AcpServer.sessionResult`). |
| OMP | `{agent:"omp",args:['acp',...pluginDirs,...model?['--model',model]:[]],launchesWithModel:!0,env:{PI_NO_PTY:"1"},minimumVersions:["17.0.5"],modelDiscovery:{kind:"session",listingNamesConfiguredModel:!0,argsInSessionFolder:(e,t)=>[...t,"--session-dir",e]}}` | **Yes**, with caveats: the launch line carries `--plugin-dir`/`--session-dir`/`--model` (all stripped by the wrapper, so a launch-time model pick is not applied at launch), and the slot enforces a minimum version, so the wrapper must neutralize `--version`. |
| Antigravity | `Dd={agent:"antigravity",command:"agy",args:({fullAccess})=>["acp",...],modelDiscovery:Aqe()}` with `function Aqe(e){return{kind:"session",...}}`, registered as `iXe={...Dd,hostBackend:{...specFor ... modelDiscovery:Aqe(o.Rr(e).path)}}` | **No.** Session-based listing is fine, but the slot also injects `--gemini-dir`/`--app-data-dir`, runs `prepareSessionStore`/`prepareCopyStore` (it moves Antigravity conversation DBs), requires `authMethodBeforeSession`, `resolveSessionMeta`, `launchGate`, `privateTempDirectory`, and claims `ownMcpServers`. Not a neutral host for an unrelated bridge. |

Notes:

- Cursor (PM reference, not a slot to borrow here) uses `kind:"initialize"` with `cZe()` → extension `cursor/list_available_models`, throwing `cursor did not list its models`.
- `session/load` and `session/resume` results carry the same optional `models` field (`qe`/`Je` in `packed-backend-lazy-agents-BFCGM5P8.js`), so the bridge's model list also works for resumed chats.
- Bonus finding outside the five requested slots: the `gemini` slot (`cQe={agent:"gemini",command:"gemini",args:["--acp","--approval-mode","default"]}`) declares `modelDiscovery:{kind:"unavailable",reason:"Gemini lists its models only inside a signed-in session"}`, i.e. it demands no model discovery at all. If a future Orca build exposes it, it is an even less invasive host than OpenCode 2, at the cost of an empty Orca model picker.

### Smallest fork-side change per incompatible slot

Only needed if OpenCode 2/OMP ever disappear. Nothing below is implemented today.

| Slot | Smallest change |
| --- | --- |
| Grok | One field: include `_meta.modelState` (same `{currentModelId, availableModels}` shape) in `AcpCodec.initializeResult`. Alternative: answer `x.ai/models/list` with `{result: {currentModelId, availableModels}}` in `AcpServer.dispatch`. |
| OpenCode | One CLI verb: implement `models --verbose` printing one `provider/model` line per catalog model (Orca's `dVe` parser). No ACP change. |
| Antigravity | Not worth patching: it needs Antigravity's own store preparation and auth handshake, which contradicts the "DB is the only source of body text" and "AX is control plane only" red lines. Use OpenCode 2 instead. |

## 3. Install (human steps)

1. Build and sign the bridge in the repository:
   ```sh
   make            # or ./scripts/codesign-local.sh with GEMINI_TASK_ACP_CODESIGN_IDENTITY
   ```
2. Install the wrapper (it is a plain POSIX `sh` script, version 1):
   ```sh
   install -m 0755 scripts/orca-slot-wrapper.sh /usr/local/bin/gemini-task-acp-orca
   ```
   The wrapper finds the binary next to itself, in `../.build/gemini-task-acp`, in `~/.local/bin`, or on `PATH`. If your binary lives elsewhere, uncomment and edit the `GEMINI_TASK_ACP_ORCA_BIN` line in the wrapper's "Optional overrides" block — that is the only reliable place, because Orca started from Finder/Spotlight never sees shell rc files.
3. Authorize Keychain access once **before** using the slot, because the wrapper exports `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` and the bridge must not raise prompts inside Orca:
   ```sh
   gemini-task-acp authorize-keychain     # or: gemini-task-acp-orca doctor --json
   ```
4. In Orca: `Settings` (`⌘,`) → `Agents` → **OpenCode 2** → `Command` = `/usr/local/bin/gemini-task-acp-orca`.
5. Make sure `gemini-task-acp` shows up as enabled for that agent, then open a chat with that agent and send a prompt. The first turn focuses Gemini.app in Task mode.
6. If the first turn reports a missing Accessibility permission, grant it in `System Settings → Privacy & Security → Accessibility`. Orca is the responsible process when it spawns the bridge, so macOS may attribute the grant to Orca rather than to the binary; `gemini-task-acp-orca doctor --json` shows whether `accessibilityTrusted` and the Gemini controls are visible.

Sanity check of the wrapper itself:

```sh
gemini-task-acp-orca --orca-slot-wrapper-version   # orca-slot-wrapper 1
gemini-task-acp-orca doctor --json                 # read-only readiness report
```

## 4. What the UI shows wrongly because of the borrowed slot

The slot is OpenCode 2, so Orca renders OpenCode 2 metadata around a Gemini-backed bridge:

- **Name, icon, provider badge** say "OpenCode 2"; the agent list, chat header, and session rows are all tagged `opencode2`.
- **Version is "unknown".** The wrapper answers Orca's `command --version` probe with a non-semver line on purpose (see §6). Real OpenCode 2 enforces a minimum version; a parsed `0.1.0` would be rejected as too old and the slot would refuse to start.
- **Update prompts**: Orca's agent-CLI updater maps OpenCode 2 to the npm package `@opencode/cli`. Turn agent CLI auto-update off for this agent (or set `agentCliUpdateMode` to manual) so Orca never tries to install or upgrade OpenCode on your machine.
- **Modes**: Orca sends `session/set_mode` with OpenCode's `build`/`plan` ids; the bridge acknowledges and ignores them, so Orca's mode toggle does nothing. Plan mode is not available.
- **Effort/fast/thinking knobs**: OpenCode's dialect treats effort changes as model changes and probes extra config ids (`fast`, thinking). The bridge only exposes `model`, so those controls either disappear or produce a harmless "unsupported config" warning.
- **Model names**: Orca shows the labels from the bridge catalog (Gemini names). Anything Orca derives from `provider/model` syntax (grouping, `#` variants) applies to those labels instead.
- **History**: Orca's OpenCode transcript import reads OpenCode's own storage, so it finds nothing; chats are listed from Orca's own records, and resuming uses `session/resume` against the bridge.
- **Account/sign-in UI**: `Settings → Agents → OpenCode 2` may offer account or sign-in affordances that the bridge does not implement (`authenticate` answers `-32601`).
- **Launch flags are dropped**, by design: `--plugin-dir`, `--session-dir`, `--model`, and the positional `acp` never reach the bridge, so nothing from the OpenCode command line can perturb Gemini.

## 5. Bot deployment

Bots need a predictable state directory and deletion policy, and they cannot answer prompts:

```sh
# uncomment/insert in the wrapper's "Optional overrides" block
: "${GEMINI_TASK_ACP_STATE_DIR:=$HOME/.config/gemini-task-acp-orca}"
: "${GEMINI_TASK_ACP_DELETE_ON_CLOSE:=all}"
export GEMINI_TASK_ACP_STATE_DIR GEMINI_TASK_ACP_DELETE_ON_CLOSE
```

- `GEMINI_TASK_ACP_STATE_DIR` keeps `sessions.json`, logs, and traces apart from the T3/Zed runs that share the default `~/.config/gemini-task-acp`.
- `GEMINI_TASK_ACP_DELETE_ON_CLOSE=all` deletes the matching Gemini chat when Orca closes the session. The default stays `.off`; unknown values fall back to `.off`.
- Because the wrapper sets `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0`, an un-authorized Keychain turns into a "denied" chat message instead of a macOS prompt. Run `authorize-keychain` once per machine, and use `GEMINI_TASK_ACP_AUTO_WAKE=0` if a bot must never wake a sleeping display.
- Turns stay serialized: one bridge process per Orca chat, all AX work funneled through the advisory lock `<stateDir>/ax-ui.lock`, so several Orca chats can coexist without fighting over Gemini's foreground window.

## 6. Version reporting: trust `doctor --json`, not `--version`

Yes, the install instructions must say this explicitly:

- `gemini-task-acp --version` prints `Product.version`, a compile-time constant that is still `0.1.0` in the repository while `VERSION` is `0.5.1`. Only `scripts/build-release.sh` rewrites it; a plain `make` build therefore under-reports.
- The wrapper neutralizes `--version` for Orca on purpose, so Orca shows the agent version as unknown.
- `gemini-task-acp-orca doctor --json` is the readiness authority (`ok`, `accessibilityTrusted`, `hostAccessibility`, `storeReadable`, `keystoreState`, `binarySignature`, `axLockStatus`, …). It does **not** report a build version, so identify the build with `cat VERSION` or `git describe --tags` in the repository.

This is deliberately not "fixed" in code: one line cannot embed `VERSION` at compile time without also touching the build scripts, and no correctness depends on the number.

## 7. Exit condition

Delete the override as soon as an Orca build ships a native custom ACP agent entry (watch the release notes and [orca#38083](https://github.com/stablyai/orca/issues/38083)):

1. `Settings → Agents → OpenCode 2 → Command`: clear the field (back to OpenCode 2's own command).
2. `rm /usr/local/bin/gemini-task-acp-orca` and remove the `scripts/orca-slot-wrapper.sh` copy you installed.
3. Re-point the new native entry at `gemini-task-acp` with zero arguments and the same environment (the adapter override and `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` are only needed because the slot cannot be told what it launches).

## 8. Regression coverage

`make test` runs the mock harness scenario `orca_slot_wrapper` (`scripts/test_acp_mock.py`), which:

- runs the wrapper with a fake Orca-style argument soup (`acp`, `--plugin-dir`, `--session-dir`, `--model`, `stdio`) and asserts a clean `initialize` + `session/new` + one turn (the binary would exit 2 on a single stray positional),
- asserts `--version` yields no semver triple and `--orca-slot-wrapper-version` yields `orca-slot-wrapper 1`,
- asserts `session/new` still publishes `models.currentModelId` / `models.availableModels[].modelId|name` (the exact fields the OpenCode 2 / OMP slots parse),
- asserts the generic adapter wins even against `GEMINI_TASK_ACP_CLIENT_ADAPTER=t3` and an inherited `T3CODE_THREAD_ID` (no per-step T3 thought ids, no AX rename, `clientKind: "generic"` in `sessions.json`).
