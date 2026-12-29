#!/bin/sh
# orca-slot-wrapper — version 1
#
# Borrow one of Orca 1.4.324's hardcoded ACP slots (Settings -> Agents ->
# OpenCode 2) to launch gemini-task-acp. Orca has no native "custom ACP agent"
# entry yet, so a slot command override is the only supported launch path.
#
# Every Orca ACP slot appends its own launch arguments and runs a
# vendor-specific model-discovery probe, so this wrapper:
#   * drops every injected argument — the binary exits 2 on anything but zero
#     args, `--mock`, or exactly `--acp`, and starts plain ACP on stdio;
#   * pins the deterministic `generic` client adapter (Orca is not T3 Code, but
#     an inherited T3CODE_* environment must not flip the presenter);
#   * disables interactive Keychain prompts (bots cannot answer them);
#   * neutralizes Orca's `command --version` probe: the bundled version constant
#     lags VERSION, and a parsed "too old" version makes Orca refuse the slot,
#     while an unparsable answer is accepted as "unknown".
#
# Exit condition: delete the Command override and this file as soon as an Orca
# build ships a native custom-ACP-agent entry. See docs/orca-slot.md.

WRAPPER_VERSION=1

# --- Optional overrides ----------------------------------------------------
# Uncomment and edit before installing. Orca is usually started from Finder or
# Spotlight, so shell rc files and `export` in a terminal do NOT reach it; the
# wrapper is the right place for bridge environment.
#
# Point at the built binary if it is not next to the wrapper, in ../.build, in
# ~/.local/bin, or on PATH:
# : "${GEMINI_TASK_ACP_ORCA_BIN:=/Users/you/src/gemini-task-acp/.build/gemini-task-acp}"
# export GEMINI_TASK_ACP_ORCA_BIN
#
# Bots should keep a dedicated state dir and delete the Gemini chat on close:
# : "${GEMINI_TASK_ACP_STATE_DIR:=$HOME/.config/gemini-task-acp-orca}"
# : "${GEMINI_TASK_ACP_DELETE_ON_CLOSE:=all}"
# export GEMINI_TASK_ACP_STATE_DIR GEMINI_TASK_ACP_DELETE_ON_CLOSE

GEMINI_TASK_ACP_CLIENT_ADAPTER=generic
GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0
export GEMINI_TASK_ACP_CLIENT_ADAPTER GEMINI_TASK_ACP_KEYCHAIN_INTERACTION

resolve_binary() {
    if [ -n "${GEMINI_TASK_ACP_ORCA_BIN:-}" ]; then
        printf '%s\n' "$GEMINI_TASK_ACP_ORCA_BIN"
        return 0
    fi
    script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || return 1
    for candidate in \
        "$script_dir/gemini-task-acp" \
        "$script_dir/../.build/gemini-task-acp" \
        "$HOME/.local/bin/gemini-task-acp"
    do
        if [ -x "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    command -v gemini-task-acp 2>/dev/null && return 0
    return 1
}

binary=$(resolve_binary) || {
    printf '%s\n' \
        "orca-slot-wrapper: cannot find a gemini-task-acp binary; set GEMINI_TASK_ACP_ORCA_BIN to its absolute path" >&2
    exit 127
}

mock=0
for argument in "$@"; do
    case "$argument" in
    --version | -v | -V)
        printf '%s\n' \
            "gemini-task-acp orca-slot-wrapper $WRAPPER_VERSION (version probe neutralized; run 'gemini-task-acp doctor --json')"
        exit 0
        ;;
    --orca-slot-wrapper-version)
        printf '%s\n' "orca-slot-wrapper $WRAPPER_VERSION"
        exit 0
        ;;
    --mock)
        mock=1
        ;;
    esac
done

if [ "$mock" = "1" ]; then
    exec "$binary" --mock
fi

# Read-only CLI verbs keep working through the wrapper, so
# `gemini-task-acp-orca doctor --json` is the same command Orca runs.
case "${1:-}" in
--help | -h | help | doctor | config | probe-db | gc-chats | bugreport | authorize-keychain)
    exec "$binary" "$@"
    ;;
esac

exec "$binary"
