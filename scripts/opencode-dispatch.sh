#!/usr/bin/env bash
#
# opencode-dispatch.sh — a thin, provider-agnostic wrapper around `opencode`.
# Routes work to whatever model opencode is configured to use (default set in
# ~/.config/opencode/opencode.json), so you can offload from Claude to a cheaper
# model (DeepSeek, or anything opencode supports) to save tokens — and read back
# persistent-session output on demand.
#
# Usage:
#   opencode-dispatch.sh <mode> [flags] [message...]
#
# Run modes default to SERVER-BACKED + ASYNC: they submit to the persistent
# server and return a session id immediately (watch with status/history, kill
# with abort). Pass --direct to instead run a one-shot, non-server,
# blocking `opencode run` that prints output inline (for quick/small asks).
#
# Modes:
#   review    Review local changes or run Git/gh diff reads on the remote server.
#   plan      Read-only analysis / planning, no edits (built-in `plan` agent).
#   ask       Question answering, no edits (built-in `plan` agent).
#   task      Agentic build task — the model may edit files and run commands.
#   bulk      Same as task (async server run is inherently background-friendly).
#   serve     Start (or confirm) a persistent local `opencode serve` on --port.
#             Remote endpoints can only be confirmed; remote lifecycle management
#             is not available from this machine.
#             --stop stops the running server (identified by the recorded
#             launch args, or --port/--host if none are recorded). --restart
#             stops and starts it again with the SAME arguments it was last
#             invoked with, overridden by any flags passed now (e.g.
#             `serve --restart --port 5000`).
#   sessions  List sessions from a running server (id, updated, title).
#   history   Print a session's transcript. <sessionID> positional required.
#             Limit with any of: --tail N (default 100 lines), --since <range>
#             (e.g. 1d 6h 10m 30s), --turns N (last N prompts + their responses).
#   status    Liveness of sessions. With a <sessionID>: detailed view of that
#             session (activity, cost, state). Without one: one-line summary of
#             all sessions, sorted newest first. Cheap — no transcript pulled.
#             --follow re-polls (every 3s, printing only on change) until the
#             session is idle; --timeout <N> bounds it (default 300s, 0 =
#             unbounded). Without a <sessionID> it refreshes until the timeout.
#   send      Message an existing session. <sessionID> then the message text.
#             Default delivery: async submit + follow the turn (300s bounded,
#             --timeout tunable) then print the reply — no more hard 300s curl
#             cap that died on long turns. --wait/--background select the same
#             24h-backstop completion loop as the run modes (stall guard,
#             parked-permission heartbeat, distilled reply, exit codes 3/7/8).
#             --steer injects into the running turn; --queue appends after the
#             current turn (both v2-only, synchronous, no reply loop).
#   abort     Interrupt the in-progress turn of a session. <sessionID> required.
#   permissions  List pending permission requests on the server (request id,
#                permission, patterns, session, tool). A WORKING-but-frozen
#                session is usually parked on one of these.
#   allow      Approve a pending permission request. <requestID> required;
#              --always also remembers the pattern for the session.
#   setup     Show install / auth / model status and exit.
#
# Flags (all optional):
#   --model <provider/model>   Explicit model (e.g. deepseek/deepseek-v4-pro).
#                              Falls back to $OPENCODE_DISPATCH_MODEL, then to
#                              opencode's configured default (no -m passed).
#   --agent <name>            Override the opencode agent (build|plan|review|…).
#   --effort <low|medium|high|xhigh|max>  Codex-style reasoning effort, mapped
#                             to the provider's --variant. Use --variant for
#                             provider-specific names.
#   --variant <name>          Raw provider variant passthrough (unvalidated).
#   --base <ref>              (review) what base branch to use for the job's
#                             base, e.g. main; default = working tree.
#   --scope <auto|working-tree|branch>  (review) what to diff: auto = --base
#                             <ref>...HEAD when --base is given, else the working
#                             tree; working-tree = uncommitted changes only
#                             (git diff HEAD); branch = --base <ref>...HEAD
#                             (requires --base).
#   --pr <n>                  (review) review GitHub PR #n. Local mode fetches the
#                             diff here; remote mode runs `gh pr diff` on the server.
#                             Needs gh+auth wherever the diff runs (remote server
#                             for remote mode).
#   --repo <owner/repo>       (review with --pr) explicit repo for gh pr diff,
#                             when gh cannot infer the remote repository.
#   --dir <path>              Directory to root the SESSION in (default: current
#                             dir). For remote endpoints this must be an absolute
#                             path on the server; it is not resolved against a
#                             projects root.
#   --project <id|name|path>  (remote review/task/bulk) select a project known
#                             to the server and resolve its canonical path.
#                             For review, the session is rooted at that path;
#                             task/bulk create a v2 worktree from it.
#   --remote                  Treat this endpoint as remote even if addressed via
#                             localhost (for example, an SSH tunnel).
#   --prompt-file <path>      (run modes + send) preferred source of the
#                             message/task. --brief is an alias for this flag.
#                             Plain positional prompt text is ALSO
#                             accepted: it is written to a temp file immediately
#                             and the script re-executes itself with
#                             --prompt-file, so the prompt never stays in this
#                             process's argv for the run (it survives only in the
#                             invoking shell's one-line command string, which no
#                             CLI can avoid, and in the file). A pruned session
#                             context can always re-read the file. Positional
#                             arguments are space-joined into one line (no line
#                             breaks unless an argument itself contains one).
#                             task/bulk preserve the prompt in the worker worktree
#                             as ./.opencode-task-brief.md and tell the worker to
#                             re-read it (local mode excludes it from git).
#                             Historical rationale (superseded text follows): for large prompts and to avoid
#                             shell quoting/arg-length issues. Positionals and --prompt-file are mutually exclusive.
#   --direct                  (run modes) invoke the opencode CLI DIRECTLY — a
#                             one-shot, non-server, blocking `opencode run` that
#                             prints output inline (NOT --sync). No session is
#                             created on the persistent server, so the run is
#                             unobservable and not killable. For quick/small asks;
#                             read-only modes only. Default is server+async.
#                             --auto posture (opencode 1.18.9): passed ONLY for
#                             review — its edit/webfetch are explicitly denied,
#                             so --auto cannot unlock them, and bash is
#                             explicitly allowed (git reads). plan/ask run
#                             WITHOUT --auto: the plan agent's bash is already
#                             allow-by-default (opencode's `*` default), so
#                             --auto adds nothing there and would only
#                             auto-approve plan's remaining read-only guards
#                             (external_directory/doom_loop asks).
#   --follow                  (run modes + send + status) after the async submit, wait
#                             (bounded) for the turn to finish and print the
#                             reply inline. Run-mode default timeout 300s then
#                             leaves it running; send's DEFAULT delivery is this
#                             loop (300s, --timeout tunable). For status it
#                             re-polls until the session is idle (see status).
#                             Ignored (with a warning) by every other mode.
#   --background              (run modes + send) the job runs in the BACKGROUND
#                             on the persistent opencode server (detached, no
#                             terminal; it survives this process). The wrapper
#                             then WAITS for the turn to complete, prints only
#                             the distilled result, and EXITs 0 — launch the
#                             wrapper itself as a background task and the caller
#                             (e.g. Claude Code) is woken on that exit
#                             ("wake-on-complete"): only the waiting wrapper
#                             blocks, never the session. No short deadline:
#                             ~24h default; --timeout 0 = truly unbounded.
#                             Exits non-zero on turn error or if the server
#                             becomes unreachable. DEFAULT for all run modes
#                             (unless --wait/--follow/--direct); for send it
#                             must be requested (--background or --wait).
#   --wait                    (run modes + send) FOREGROUND blocking wait: block
#                             the session until the turn completes, then print
#                             the result — call the wrapper in the FOREGROUND
#                             (not as a background task), so the caller waits
#                             inline for the answer. Same completion loop as
#                             --background (24h backstop, stall guard, distilled
#                             result, exit 0); the difference is the launch:
#                             --wait blocks the session, --background does not
#                             (wake-on-complete). Last one given wins.
#   --timeout <N>             (with --follow/--background) max seconds to wait.
#                             --follow default 300 then leaves it running;
#                             --background default ~24h then exits non-zero.
#                             0 = unbounded (--background).
#   --stall <N>               (with --background) give up if the session makes NO
#                             progress for N seconds — its newest message
#                             timestamp stops advancing (default 900; 0 = off;
#                             env OPENCODE_DISPATCH_STALL_SECS). Catches hung
#                             turns that read as "working" forever. Exit 8.
#   --require-dir             (task/bulk with --follow/--background) hard-fail if the
#                             server's cwd differs from --dir: abort the session
#                             and exit 9 instead of just warning. Use to stop a
#                             subagent editing the wrong (shared) tree.
#   --orchestration-root <p>  Directory containing spawn-agent.mjs and the
#                             worktree lifecycle helpers (task/bulk). Default:
#                             this script's own dir (install.sh puts them
#                             there), else <--dir>/scripts.
#   --bootstrap-cmd <cmd>     (task/bulk) override the repo bootstrap hook for
#                             this task (default: "bootstrap" in
#                             <repo>/.opencode-dispatch.json).
#   --task <id>               Resolve a worker task record for lifecycle commands.
#   --teardown                (task/bulk with --background/--wait) when the turn completes
#                             successfully, automatically run the teardown described under
#                             the `teardown` mode. Left-behind files are listed first. On a
#                             failed/timed-out/stalled turn nothing is removed. The result is
#                             only the final message — commit or copy anything you need FIRST
#                             (the worker should commit/push its own work).
#                             Requires --background/--wait (not --follow/--direct) and a
#                             clean exit 0; also needs the worker process exited and the
#                             server reachable (see `teardown`). Uncommitted files are lost.
#   --json                    (run modes, --direct only) raw JSON events
#   --tail <N>                (history) keep only the last N lines (default 100)
#   --turns <N>               (history) keep only the last N prompts + their responses
#                             (alias --prompts). Output stays bounded by the
#                             line cap (--tail or 100 lines).
#   --since <range>           (history) only messages newer than now-range (1d/6h/10m/30s/2w)
#   --wait                    (send) block for the reply — selects the completion
#                             loop (24h backstop, stall guard, exit codes 3/7/8)
#   --background              (send) same completion loop as --wait (equivalent
#                             code path; caller-side launch convention only)
#   --steer                   (send, v2) inject into the in-progress turn
#   --queue                   (send, v2) append after the current turn
#   --port <N>                Server port (profile field, or $OPENCODE_DISPATCH_PORT, or 4096)
#   --host <addr>             Server ADDRESSABLE host — how the dispatcher reaches the
#                             server (profile field, or $OPENCODE_DISPATCH_HOST, or the
#                             listen address). NEVER 0.0.0.0/:: (unreachable).
#   --listen <addr>           (serve) bind interface passed to `opencode serve
#                             --hostname` (profile 'listen' field; 127.0.0.1 |
#                             0.0.0.0 | an interface IP). Distinct from --host: you
#                             bind one interface but reach the server at another.
#   --server <name>           Server definition name (default: default, or
#                             $OPENCODE_DISPATCH_SERVER). Definitions live in
#                             $OPENCODE_DISPATCH_SERVERS (default
#                             ~/.config/opencode-dispatch/servers.json; sample in
#                             config/servers.json.example). Keys starting with _ are
#                             ignored. Per-field precedence:
#                             CLI flag > env (OPENCODE_DISPATCH_*) > definition.
#                             Definitions may also carry 'api' (auto|v1|v2) and
#                             'bin' (the opencode binary paired with that
#                             server's generation; per-profile, no global
#                             default).
#   --api <auto|v1|v2>        Server API dialect. auto probes /api/info (v2) and
#                             the legacy /session list (v1). v1 = original API,
#                             opencode 1.18.29+; v2 = revised API, opencode 2.x.
#                             Modes not yet v2-ready refuse a v2 server with a
#                             clear error; see COMPATIBILITY.md.
#   --stop                    (serve) stop the running opencode server (needs
#                             lsof; uses the recorded launch args unless
#                             --port/--host are given).
#   --restart                 (serve) stop and restart the server, reusing the
#                             recorded launch args (dir/port/host/listen) overridden by
#                             any flags passed on this command line.
#   --                        Everything after this is the literal message
#
# Server auth: credentials are keyed by the address actually used — the
# profile's username/password, the servers.json "credentials" map, or
# OPENCODE_SERVER_CREDENTIALS (JSON keyed by host/host:port); the single
# $OPENCODE_SERVER_PASSWORD / $OPENCODE_PASSWORD (or a .env.local in the skill
# dir) is only the fallback. The resolved pair authenticates every request to
# that server and is exported to the clients launched for it, so server and
# clients always share one credential. Binding a non-loopback interface
# REQUIRES a credential — the dispatcher refuses an unauthenticated server.

set -euo pipefail

# This script's directory and the dialect-aware API helper that lives next to
# it. Rewired modes call `oc_api` (below) instead of raw curl so v1/v2 shape
# differences stay in one place (scripts/oc-api.mjs + scripts/api-dialect.mjs).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OC_API="$SCRIPT_DIR/oc-api.mjs"

# ---- .env.local credential loading ------------------------------------------
# A .env.local in the skill directory can carry OPENCODE_SERVER_USERNAME,
# OPENCODE_SERVER_PASSWORD, the v2 alias OPENCODE_PASSWORD, or a keyed
# OPENCODE_SERVER_CREDENTIALS JSON map (nothing else is read from it). Looked
# up in order:
# $OPENCODE_DISPATCH_ENV_FILE, then walking up from this script's directory
# (stopping at $HOME). Values apply ONLY when the variable is not already set
# in the real environment (dotenv semantics), so an exported shell var always
# wins. Only KEY=VALUE lines are parsed — never sourced, so the file cannot
# execute code.
load_env_local() {
  local f="${OPENCODE_DISPATCH_ENV_FILE:-}" d key val line
  if [ -z "$f" ]; then
    d="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    while :; do
      if [ -f "$d/.env.local" ]; then f="$d/.env.local"; break; fi
      [ "$d" = "$HOME" ] || [ "$d" = "/" ] && break
      d="$(dirname "$d")"
    done
  fi
  [ -f "$f" ] || return 0
  while IFS= read -r line; do
    case "$line" in
      ''|\#*) continue ;;
    esac
    key="${line%%=*}"
    val="${line#*=}"
    case "$val" in
      \"*\") val="${val#\"}"; val="${val%\"}" ;;
      \'*\') val="${val#\'}"; val="${val%\'}" ;;
    esac
    case "$key" in
      OPENCODE_SERVER_USERNAME)
        if [ -z "${OPENCODE_SERVER_USERNAME:-}" ]; then export OPENCODE_SERVER_USERNAME="$val"; fi ;;
      OPENCODE_SERVER_CREDENTIALS)
        if [ -z "${OPENCODE_SERVER_CREDENTIALS:-}" ]; then export OPENCODE_SERVER_CREDENTIALS="$val"; fi ;;
      OPENCODE_SERVER_PASSWORD|OPENCODE_PASSWORD)
        # The two names are one credential slot: neither file value may
        # override an exported variable under the other name.
        if [ -z "${OPENCODE_SERVER_PASSWORD:-}" ] && [ -z "${OPENCODE_PASSWORD:-}" ]; then
          export OPENCODE_PASSWORD="$val" OPENCODE_SERVER_PASSWORD="$val"
        fi ;;
    esac
  done < "$f"
}
load_env_local

print_usage() {
  cat <<'EOF'
Usage: opencode-dispatch.sh <mode> [flags] [message...]

Delegate work to a persistent opencode server (or run one-shot with --direct).

Modes:
  review      Review local changes or run Git/gh diff reads on the remote server.
  plan        Read-only analysis/planning (agent 'plan').
  ask         Read-only question answering (agent 'plan').
  task        Agentic build task in a freshly allocated worktree (agent 'auto');
              remote workers require a v2 project/worktree API.
  bulk        Same as task, for background/batch work.
  serve       Start/confirm the local server (v1 or v2); remote process management
              is unsupported (remote endpoints can only be checked).
  sessions    List sessions from the server (id, updated, title); --json emits
              the raw normalized list.
  status      Liveness of a session (or a one-line summary of all sessions);
              --follow keeps polling until the session is idle.
  history     Print a session transcript (bound with --tail/--turns/--since).
  send        Message an existing session (completion-loop reply, or --steer/--queue).
  abort       Interrupt a session's in-progress turn.
  teardown    Remove a finished task: preview local leftovers or remove the remote
              worktree through the server API, and delete the session through the
              OpenCode API.
              Usage: teardown --task <taskID> [--force]
                     teardown --session <sessionID> [--dir <path>]
              --session deletes one session through the native server API without
              requiring a worker record (used for sessions that have no worktree).
              Requires (--task): a task/bulk worker record; worker process exited; no
              active turn; server reachable with a session directory matching the
              worktree (unreachable = unknown = refused); sqlite3 + the DB file for the
              DB step (else the worktree is still removed and the DB is reported not
              cleaned).
              --force aborts the session and kills the matching process first.
  permissions List pending permission requests on the server.
  allow       Approve a pending permission request (--always remembers it).
  follow      Watch an existing session read-only; prints new output until the
              turn completes (sends nothing; --timeout <N> to bound the wait).
  setup       Show executable, server, auth, and model diagnostics.
  identify    Print this agent session's identity (session id, slug, agent).
              Explicit session-ID lookup uses the local OpenCode database.
  claim       Atomically claim a unit of work (claim <unit>); claims are local
              unless CLAIM_ROOT is a shared directory.
  release     Release a claim owned by this session (release <unit>); claims are
              local unless CLAIM_ROOT is a shared directory.

Run-mode flags (review|plan|ask|task|bulk):
  --background        DEFAULT: the job runs in the background on the server;
                      the wrapper waits until the turn completes, prints the
                      distilled result, and exits 0 (wake-on-complete).
  --wait              Foreground blocking wait: the session blocks until the
                      turn completes (call the wrapper inline, not backgrounded).
  --follow            Bounded foreground wait (300s); leaves the session running.
  --direct            Local one-shot 'opencode run' bypassing the server
                      (read-only modes only; unobservable, not killable). --auto is passed
                      only for review (its edit/webfetch are explicitly denied);
                      plan/ask run without it (bash is already allow-by-default
                      there, and --auto would only lift plan's read-only asks).
  --timeout <N>       Max seconds to wait (--follow: 300; --background: ~24h;
                      0 = unbounded).
  --stall <N>         With --background: give up after N seconds without
                      progress (default 900; 0 = off).
  --model <provider/model>  Explicit model, e.g. deepseek/deepseek-v4-flash.
  --effort <low|medium|high|xhigh|max>  Reasoning effort (maps to --variant).
  --variant <name>    Raw provider variant passthrough.
  --agent <name>      Override the agent (plan|ask -> plan; task|bulk -> auto).
  --dir <path>        Directory to root the session in (default: current dir).
                      For remote servers, use an absolute path on that server.
  --project <id|name|path>  (remote review/task/bulk) resolve an OpenCode
                      project on the server. Review roots its session at that
                      path; task/bulk create a worker worktree from it.
                      Different on each invocation; not combinable with --dir.
  --remote            Treat this endpoint as remote (also useful with SSH tunnels).
  --prompt-file <path>  Preferred prompt source (alias: --brief). Plain
                      positional prompt text
                      is also accepted (space-joined); the two are mutually
                      exclusive.
  --json              With --direct: raw JSON events. With sessions: a JSON array.

Send flags (send):
  --background/--wait Select the completion loop (24h backstop, stall guard,
                      parked-permission heartbeat, distilled reply; exit codes
                      3 = timeout, 7 = server unreachable, 8 = stall). --wait
                      and --background are equivalent code paths (caller-side
                      launch convention only).
  --follow            Bounded completion wait (DEFAULT for send: 300s,
                      --timeout tunable); prints the reply and exits 0 on
                      timeout, leaving the turn running.
  --timeout/--stall   As in run-mode flags above.

Status flags (status):
  --follow            Re-poll every 3s, printing only on change; exits 0 when
                      the <sessionID> (or --task) goes idle. Without a session
                      it refreshes the summary until the timeout / Ctrl-C.
  --timeout <N>       Max seconds to follow (default 300; 0 = unbounded).

Review-only flags:
  --base <ref>        Diff base ref (the job's base branch), e.g. main.
  --pr <n>            Review GitHub PR #n (needs gh + auth on the server for
                      remote review; local review uses local gh).
  --repo <owner/repo> Explicit repo for --pr when --dir has no git remote.
  --scope <auto|working-tree|branch>  What to diff; branch requires --base.

Task/bulk-only flags:
  --orchestration-root <p>  Directory with spawn-agent.mjs + worktree helpers
                      (default: next to this script, where install.sh puts them).
  --worktree-root <p>  Override the worktree allocation root.
  --bootstrap-cmd <cmd>  Override the repo bootstrap hook for this task
                      (default: "bootstrap" from <repo>/.opencode-dispatch.json).
  --teardown          With --background/--wait: after a clean completion, list
                      leftover files (80 bytes of the first 5), remove the
                      worktree, and delete the session's DB rows. Or run it
                      yourself later: teardown --task <id> [--force].
                      Needs a clean turn exit (0), worker process exited, server
                      reachable; skipped for --follow/--direct or failed turns.
  --require-dir       With --follow/--background: abort if the server cwd
                      differs from --dir.

Serve flags:
  --stop              Stop the running server (recorded launch args, or an
                      explicit --port/--host; never guesses a port).
  --restart           Restart using the recorded launch args, overridden by
                      any flags passed now (e.g. --restart --port 5000).

Server selection (all server-backed modes):
  --server <name>     Named server definition (default: 'default').
                      Definitions file: $OPENCODE_DISPATCH_SERVERS (default
                      ~/.config/opencode-dispatch/servers.json).
  --api <auto|v1|v2>  Server API dialect (default: the profile's 'api' field,
                      else auto — probe the server). v1 is the legacy/LTS API
                      (opencode 1.18.29+); v2 is the revised 2.x API. See
                      COMPATIBILITY.md for the per-mode support matrix.
  --listen <addr>     (serve) bind interface for `opencode serve --hostname`
                      (127.0.0.1 | 0.0.0.0 | an interface IP). The server is
                      still REACHED at --host — never 0.0.0.0.

Session/control flags:
  --task <id>         Resolve a worker task record for status/history/send/abort.
  --tail <N>          (history/sessions) keep only the last N lines/entries.
  --turns <N>         (history) keep only the last N prompts + their responses.
  --since <range>     (history) only messages newer than now-range (1d/6h/10m/30s).
  --steer             (send, v2) inject into the in-progress turn.
  --queue             (send, v2) append after the current turn.
  --always            (allow) also remember the pattern for the session.
  --port <N>          Server port (profile field, or $OPENCODE_DISPATCH_PORT, or 4096).
  --host <addr>       Server ADDRESSABLE host — how the dispatcher reaches the
                      server (never 0.0.0.0/::).
  --                  Everything after is literal message text.

Notes:
  - Run modes are server-backed; the server auto-starts if none is reachable.
  - Server definitions: per-server bind interface ('listen') vs addressable
    host ('host'); binding a non-loopback interface requires a password.
  - --await was removed (use --background); --no-await was removed (use --wait).
  - Server auth: credentials are keyed by address — the profile's
    username/password, the servers.json "credentials" map, or
    OPENCODE_SERVER_CREDENTIALS. The single OPENCODE_SERVER_PASSWORD (or the
    v2 name OPENCODE_PASSWORD) is only the fallback. A .env.local in the skill
    dir can supply any of them.
  - Never pipe this script's output through tail (a PreToolUse hook blocks it).
EOF
}

MODE="${1:-}"
ORIG_ARGS=("$@")
if [ -z "$MODE" ]; then
  echo "error: mode required (review|plan|ask|task|bulk|serve|sessions|status|history|send|abort|teardown|permissions|allow|follow|setup|identify|claim|release)" >&2
  echo "  Run: $(basename "$0") --help" >&2
  exit 2
fi
shift || true

# --help / --usage / -? anywhere on the command line prints the reference.
if [ "$MODE" = "--help" ] || [ "$MODE" = "--usage" ] || [ "$MODE" = "-?" ]; then
  print_usage
  exit 0
fi
for _a in "$@"; do
  case "$_a" in
    --help|--usage|-\?) print_usage; exit 0 ;;
  esac
done

MODEL="${OPENCODE_DISPATCH_MODEL:-}"
# An explicit model (CLI/env) always wins. The profile's "model" is only a
# default: a per-agent model from opencode.json is more specific and is
# resolved below when no explicit model was given.
MODEL_EXPLICIT=""
[ -n "$MODEL" ] && MODEL_EXPLICIT=1
AGENT=""
VARIANT=""
EFFORT=""
BOOTSTRAP_CMD=""
BASE=""
REPO=""
PR=""
SCOPE=""
DIR="$PWD"
PROJECT_SELECTOR=""
FORMAT=""
TAIL="100"
TAIL_SET=""
TURNS=""
SINCE=""
STEER=""
QUEUE=""
WAIT=""
DIRECT=""
REMOTE_FORCE=""
FOLLOW=""
AWAIT=""
NO_AWAIT=""
ALWAYS=""
FOLLOW_TIMEOUT="300"
TIMEOUT_SET=""
# --background stall guard: give up if the session makes NO progress (its newest
# message timestamp stops advancing) for this many seconds. Catches hung turns
# that read as "working" forever — the 20h-zombie failure mode. 0 = disable.
STALL_SECS="${OPENCODE_DISPATCH_STALL_SECS:-900}"
# --require-dir: hard-fail (abort the session) if the server's cwd differs from
# --dir. Default is a loud warning only. Guards against multiple subagents all
# editing one shared server tree when they meant to target separate worktrees.
REQUIRE_DIR=""
ORCHESTRATION_ROOT="${OPENCODE_ORCHESTRATION_ROOT:-}"
# Default: the launcher install.sh puts next to this script. Falls back to
# <--dir>/scripts only when neither this nor the env/flag supplies one.
if [ -z "$ORCHESTRATION_ROOT" ]; then
  _self_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  [ -f "$_self_dir/spawn-agent.mjs" ] && ORCHESTRATION_ROOT="$_self_dir"
  unset _self_dir
fi
WORKTREE_ROOT="${AGENT_WORKTREE_ROOT:-}"
WORKTREE_ROOT_SET=""
REMOTE_WORKTREE_ROOT="${OPENCODE_DISPATCH_REMOTE_WORKTREE_ROOT:-}"
TASK_ID=""
PROMPT_FILE=""
API_SETTING="${OPENCODE_DISPATCH_API:-}"
API_SET=""
API_ENV_SET=""
[ -n "$API_SETTING" ] && API_ENV_SET=1
SERVE_BIN=""
PORT="${OPENCODE_DISPATCH_PORT:-}"
HOST="${OPENCODE_DISPATCH_HOST:-}"
PORT_SET=""
HOST_SET=""
LISTEN=""
LISTEN_SET=""
SERVER_NAME="${OPENCODE_DISPATCH_SERVER:-}"
SERVER_SET=""
SERVERS_FILE="${OPENCODE_DISPATCH_SERVERS:-$HOME/.config/opencode-dispatch/servers.json}"
DIR_SET=""
STOP=""
RESTART=""
TEARDOWN=""
TEARDOWN_FORCE=""
TEARDOWN_SESSION=""
MSG_PARTS=()

while [ $# -gt 0 ]; do
  case "$1" in
    --model)             MODEL="${2:-}"; MODEL_EXPLICIT=1; shift 2 ;;
    --agent)             AGENT="${2:-}"; shift 2 ;;
    --effort)            EFFORT="${2:-}"; shift 2 ;;
    --variant)           VARIANT="${2:-}"; shift 2 ;;
    --base)              BASE="${2:-}"; shift 2 ;;
    --pr)                PR="${2:-}"; shift 2 ;;
    --repo)              REPO="${2:-}"; shift 2 ;;
    --scope)             SCOPE="${2:-}"; shift 2 ;;
    --dir)               DIR="${2:-}"; DIR_SET=1; shift 2 ;;
    --project)           PROJECT_SELECTOR="${2:-}"; shift 2 ;;
    --prompt-file|--brief) PROMPT_FILE="${2:-}"; shift 2 ;;
    --json)              FORMAT="json"; shift ;;
    --tail)              TAIL="${2:-}"; TAIL_SET=1; shift 2 ;;
    --turns|--prompts)   TURNS="${2:-}"; shift 2 ;;
    --since)             SINCE="${2:-}"; shift 2 ;;
    --steer)             STEER=1; shift ;;
    --queue)             QUEUE=1; shift ;;
    --wait)              WAIT=1; AWAIT=1; NO_AWAIT=""; shift ;;
    --background)        AWAIT=1; NO_AWAIT=""; shift ;;
    --await)             echo "error: --await was removed — use --background instead (the default: job runs in the background, wrapper waits, caller woken on completion) or --wait (blocks the session until the turn completes)." >&2; exit 2 ;;
    --direct)            DIRECT=1; shift ;;
    --remote)            REMOTE_FORCE=1; shift ;;
    --follow)            FOLLOW=1; shift ;;
    --always)            ALWAYS=1; shift ;;
    --summarize)         echo "error: --summarize was removed — run modes now always return the session transcript's final message (no remote summary step)" >&2; exit 2 ;;
    --timeout)           FOLLOW_TIMEOUT="${2:-}"; TIMEOUT_SET=1; shift 2 ;;
    --stall)             STALL_SECS="${2:-}"; shift 2 ;;
    --require-dir)       REQUIRE_DIR=1; shift ;;
    --orchestration-root) ORCHESTRATION_ROOT="${2:-}"; shift 2 ;;
    --worktree-root)     WORKTREE_ROOT="${2:-}"; WORKTREE_ROOT_SET=1; shift 2 ;;
    --bootstrap-cmd)     BOOTSTRAP_CMD="${2:-}"; shift 2 ;;
    --task)              TASK_ID="${2:-}"; shift 2 ;;
    --teardown)          TEARDOWN=1; shift ;;
    --session)           TEARDOWN_SESSION="${2:-}"; shift 2 ;;
    --force)             TEARDOWN_FORCE=1; shift ;;
    --port)              PORT="${2:-}"; PORT_SET=1; shift 2 ;;
    --host)              HOST="${2:-}"; HOST_SET=1; shift 2 ;;
    --listen)            LISTEN="${2:-}"; LISTEN_SET=1; shift 2 ;;
    --server)            SERVER_NAME="${2:-}"; SERVER_SET=1; shift 2 ;;
    --api)               API_SETTING="${2:-}"; API_SET=1; shift 2 ;;
    --stop)              STOP=1; shift ;;
    --restart)           RESTART=1; shift ;;
    --)                  shift; MSG_PARTS+=("$@"); break ;;
    *)                   MSG_PARTS+=("$1"); shift ;;
  esac
done

# ---- server definition resolution --------------------------------------------
# Named profiles in $SERVERS_FILE (sample: config/servers.json.example). Each profile
# separates the BIND interface ('listen', passed to `opencode serve
# --hostname`) from the ADDRESSABLE host the dispatcher reaches it at
# ('host') — the address can never be 0.0.0.0/::, and binding a non-loopback
# interface requires a password. Per-field precedence:
#   CLI flag > env (OPENCODE_DISPATCH_*) > definition field > default.
# Definition keys starting with `_` are ignored (documentation examples).
# (serve) `serve <name>` is shorthand for `serve --server <name>`.
[ "$MODE" = "serve" ] && [ -n "${MSG_PARTS[0]:-}" ] && SERVER_NAME="${MSG_PARTS[0]}"
SERVER_NAME="${SERVER_NAME:-default}"
case "$SERVER_NAME" in
  ""|*[!A-Za-z0-9._-]*)
    echo "error: invalid server name: '$SERVER_NAME' (use letters, digits, . _ -)" >&2; exit 2 ;;
esac
# API dialect selection: CLI --api > $OPENCODE_DISPATCH_API > profile 'api'
# field > auto (probe the server). v1 is the legacy/LTS API surface; v2 is the
# revised API on opencode 2.x. The adapter (oc-api/opencode-server) owns the
# wire differences; all server-backed modes speak both.
case "${API_SETTING:-auto}" in
  ""|auto|v1|v2) API_SETTING="${API_SETTING:-auto}" ;;
  *) echo "error: --api / OPENCODE_DISPATCH_API must be auto|v1|v2 (got: '$API_SETTING')" >&2; exit 2 ;;
esac
# Fields are joined with \x1f (unit separator) — NOT tab: tab is IFS whitespace,
# so bash `read` collapses empty middle fields (e.g. an unset 'dir' would push
# the password into the wrong variable). \x1f is literal, so every field slot
# survives, including empty ones.
IFS=$'\x1f' read -r SERVER_NAME LISTEN HOST PORT SERVE_DIR SERVE_PASSWORD DEF_MODEL DEF_API SERVE_BIN SERVE_USERNAME < <(
  SRV_NAME="$SERVER_NAME" SERVER_EXPLICIT="${SERVER_SET:-}" SERVERS_FILE="$SERVERS_FILE" \
  CLI_LISTEN="$LISTEN" CLI_HOST="$HOST" CLI_PORT="$PORT" \
  ENV_LISTEN="${OPENCODE_DISPATCH_LISTEN:-}" \
  ENV_HOST="${OPENCODE_DISPATCH_HOST:-}" \
  ENV_PORT="${OPENCODE_DISPATCH_PORT:-}" \
  ENV_PASSWORD="${OPENCODE_SERVER_PASSWORD:-${OPENCODE_PASSWORD:-}}" \
  ENV_CREDENTIALS="${OPENCODE_SERVER_CREDENTIALS:-}" \
  node "$SCRIPT_DIR/server-profiles.mjs"
) || exit 2
# Profile 'api' feeds the dialect selection only when neither the CLI flag nor
# the environment set one (CLI > env > profile > auto).
[ -z "$API_SET" ] && [ -z "$API_ENV_SET" ] && [ -n "$DEF_API" ] && API_SETTING="$DEF_API"
API_SETTING="${API_SETTING:-auto}"
# Profile 'bin' is the opencode client binary paired with this server's
# generation (per-profile only; no global default — PATH `opencode` otherwise).
# It is validated where it is actually launched (require_client_bin), so
# read-only HTTP modes are not blocked by a missing binary.
# Profile fields feed the session defaults: directory root + dispatch model.
[ -z "$DIR_SET" ] && [ -n "$SERVE_DIR" ] && DIR="$SERVE_DIR"
[ -z "$MODEL" ] && [ -n "$DEF_MODEL" ] && MODEL="$DEF_MODEL"
# Per-name launch record so stop/restart target the named server only.
SERVE_ARGS_FILE="${TMPDIR:-/tmp}/opencode-serve/serve-${SERVER_NAME}.args"

BASE_URL="http://${HOST}:${PORT}"
SERVER_IS_LOCAL="$(MODULE="$SCRIPT_DIR/opencode-server.mjs" URL="$BASE_URL" node --input-type=module -e 'import { pathToFileURL } from "node:url"; const { isLocalServerUrl } = await import(pathToFileURL(process.env.MODULE)); process.stdout.write(isLocalServerUrl(process.env.URL) ? "1" : "0")' 2>/dev/null || printf '0')"
SERVER_IS_REMOTE=1
[ "$SERVER_IS_LOCAL" = "1" ] && SERVER_IS_REMOTE=0
[ -n "$REMOTE_FORCE" ] && SERVER_IS_REMOTE=1
if [ "$SERVER_IS_REMOTE" = "1" ] && [[ "$DIR" != /* ]]; then
  if [ -z "$PROJECT_SELECTOR" ]; then
    echo "error: remote --dir must be an absolute path on the server (the dispatcher does not resolve it relative to a projects root): $DIR" >&2
    exit 2
  fi
fi
if [ -n "$PROJECT_SELECTOR" ]; then
  case "$MODE" in
    review|task|bulk) ;;
    *) echo "error: --project is only supported for remote review/task/bulk" >&2; exit 2 ;;
  esac
  if [ "$SERVER_IS_REMOTE" != "1" ]; then
    echo "error: --project requires a remote server endpoint" >&2
    exit 2
  fi
  if [ -n "$DIR_SET" ]; then
    echo "error: use either --project or --dir, not both" >&2
    exit 2
  fi
  # One owner for selector interpretation: the shared project-select module.
  # The resolved canonical path is used to root review's session and is passed
  # on to the launcher for task/bulk (which still fetch the project record to
  # create a worktree, but no longer reinterpret the user's selector).
  # Credentials live in shell vars (profile/env), not in the child's env —
  # pass them exactly like oc_api and the launcher do. Helpers are resolved
  # from ORCHESTRATION_ROOT when the user supplied one.
  _resolved="$(OPENCODE_PASSWORD="${SERVE_PASSWORD:-}" OPENCODE_SERVER_PASSWORD="${SERVE_PASSWORD:-}" \
    OPENCODE_SERVER_USERNAME="${SERVE_USERNAME:-${OPENCODE_SERVER_USERNAME:-opencode}}" \
    node "${ORCHESTRATION_ROOT:-$SCRIPT_DIR}/project-select.mjs" --server "$BASE_URL" --selector "$PROJECT_SELECTOR" 2>&1)" || {
    echo "error: $_resolved" >&2
    exit 2
  }
  DIR="$_resolved"
fi
# Binding a non-loopback interface without a password would expose a locally
# started server on the network. Remote profiles are only API targets here.
if [ "$SERVER_IS_LOCAL" = "1" ]; then
  case "$LISTEN" in
    127.*|localhost|::1) ;;
    *)
      if [ -z "$SERVE_PASSWORD" ]; then
        echo "error: server '$SERVER_NAME' binds non-loopback interface '$LISTEN' — set a credential for ${HOST}:${PORT} in servers.json (\"credentials\" or the profile) or OPENCODE_SERVER_CREDENTIALS, or it would be reachable without auth" >&2
        exit 2
      fi ;;
  esac
fi
# opencode serve's basic auth pairs a username (OPENCODE_SERVER_USERNAME,
# default 'opencode' — the server validates it, verified on 1.18.9) with the
# password. Both the launched server and every client use the SAME resolved
# pair, so a .env.local / env change never desyncs them. Profiles (or the
# address-keyed credentials map) may override the username.
SERVER_USERNAME="${SERVE_USERNAME:-${OPENCODE_SERVER_USERNAME:-opencode}}"
CURL_AUTH=()
[ -n "${SERVE_PASSWORD:-}" ] && CURL_AUTH=( --user "${SERVER_USERNAME}:${SERVE_PASSWORD}" )

# Per-session working directory. Every /session endpoint takes ?directory=<path>,
# so ONE server can root each session in its own dir — no server-per-worktree.
# We pass --dir on create + prompt so `task --dir <worktree>` truly runs there,
# even when reusing a server started elsewhere. URL-encode it once here.
DIR_Q="directory=$(printf '%s' "$DIR" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>process.stdout.write(encodeURIComponent(d)))')"

refresh_dir_query() {
  DIR_Q="directory=$(printf '%s' "$DIR" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>process.stdout.write(encodeURIComponent(d)))')"
}

resolve_task_context() {
  [ -n "$TASK_ID" ] || return 0
  local orch="${ORCHESTRATION_ROOT:-$SCRIPT_DIR}" status_json
  if [ -z "$ORCHESTRATION_ROOT" ] && [ ! -f "$orch/agent-status.mjs" ] && [ "$SERVER_IS_REMOTE" != "1" ]; then orch="$DIR/scripts"; fi
  [ -f "$orch/agent-status.mjs" ] || { echo "error: task lifecycle helper not found: $orch/agent-status.mjs" >&2; exit 5; }
  status_json="$(node "$orch/agent-status.mjs" --from "$DIR" --worktree-root "${WORKTREE_ROOT:-}" --server "$BASE_URL" --task "$TASK_ID" --json)" || exit 5
  IFS=$'\t' read -r SID DIR < <(printf '%s' "$status_json" | node -e '
    const rows=JSON.parse(require("fs").readFileSync(0,"utf8"));
    const r=rows[0]; if(!r?.sessionId||!r?.worktreePath) process.exit(1);
    process.stdout.write(`${r.sessionId}\t${r.worktreePath}\n`);') || {
      echo "error: task $TASK_ID has no active session/worktree" >&2; exit 5;
    }
  refresh_dir_query
}

# --model must be provider/model (e.g. deepseek/deepseek-v4-pro), not a bare id.
if [ -n "$MODEL" ] && [ "${MODEL#*/}" = "$MODEL" ]; then
  echo "error: --model must be provider/model, e.g. deepseek/${MODEL}" >&2
  exit 2
fi

# --effort accepts the codex-style effort levels and maps to the provider's
# variant; --variant remains the raw, unvalidated passthrough.
if [ -n "$EFFORT" ]; then
  case "$EFFORT" in
    low|medium|high|xhigh|max) VARIANT="$EFFORT" ;;
    *) echo "error: --effort must be one of low|medium|high|xhigh|max (got: $EFFORT); use --variant for provider-specific names" >&2; exit 2 ;;
  esac
fi

# --scope: auto (default) | working-tree | branch. Review-only; enforced with
# the --pr gate below.
case "$SCOPE" in
  ""|auto|working-tree|branch) ;;
  *) echo "error: --scope must be one of auto|working-tree|branch (got: $SCOPE)" >&2; exit 2 ;;
esac

# --follow only means something for run modes, send, status and follow itself;
# warn rather than silently ignoring it elsewhere.
if [ -n "$FOLLOW" ]; then
  case "$MODE" in
    review|plan|ask|task|bulk|send|status|follow) ;;
    *) echo "warning: --follow has no effect on '$MODE' (supported: review|plan|ask|task|bulk|send|status|follow); ignoring." >&2 ;;
  esac
fi

# Tasks default to --background: every run mode sends the job to the background
# and blocks until the turn completes (wake-on-complete — the caller's session
# is never blocked because the wrapper is launched as a background task and its
# exit wakes the caller). --wait is the foreground blocking form (it BLOCKS the
# session until the turn completes); --follow is the bounded wait; --direct is
# the one-shot.
case "$MODE" in
  review|plan|ask|task|bulk)
    if [ -z "$DIRECT" ] && [ -z "$FOLLOW" ] && [ -z "$AWAIT" ] && [ -z "$NO_AWAIT" ]; then
      AWAIT=1
    fi
    ;;
esac

# ---- plain positional prompt support -----------------------------------------
# Inline prompt text IS accepted for run modes and send — but never kept in
# this process's argv for the run. It is written to a temp file immediately and
# the script re-executes itself with --prompt-file, so `ps` shows the prompt
# only in the invoking shell's one-line command string (unavoidable for any
# CLI that takes a positional prompt) and in the file, never in the long-lived
# process. --prompt-file remains the preferred, fully-clean path.
prompt_rebuild() {  # $1 = leading positional arg to keep ("" = none); rest = prompt words
  local lead="$1"; shift
  local tmp
  tmp="$(mktemp "${TMPDIR:-/tmp}/opencode-msg.XXXXXX")"
  # Space-join the positional arguments into one line, matching the codex
  # plugin's `positionals.join(" ")`: no line breaks appear unless an argument
  # itself contains one.
  printf '%s\n' "$*" > "$tmp"
  local args=("$MODE")
  [ -n "$lead" ] && args+=("$lead")
  [ -n "$MODEL" ] && args+=( --model "$MODEL" )
  [ -n "$AGENT" ] && args+=( --agent "$AGENT" )
  [ -n "$VARIANT" ] && args+=( --variant "$VARIANT" )
  [ -n "$BASE" ] && args+=( --base "$BASE" )
  [ -n "$REPO" ] && args+=( --repo "$REPO" )
  [ -n "$PR" ] && args+=( --pr "$PR" )
  [ -n "$SCOPE" ] && args+=( --scope "$SCOPE" )
  if [ -n "$PROJECT_SELECTOR" ]; then args+=( --project "$DIR" ); else args+=( --dir "$DIR" ); fi
  [ -n "$FORMAT" ] && args+=( --json )
  [ -n "$TAIL_SET" ] && args+=( --tail "$TAIL" )
  [ -n "$TURNS" ] && args+=( --turns "$TURNS" )
  [ -n "$SINCE" ] && args+=( --since "$SINCE" )
  [ -n "$STEER" ] && args+=( --steer )
  [ -n "$QUEUE" ] && args+=( --queue )
  [ -n "$DIRECT" ] && args+=( --direct )
  [ -n "$REMOTE_FORCE" ] && args+=( --remote )
  [ -n "$BOOTSTRAP_CMD" ] && args+=( --bootstrap-cmd "$BOOTSTRAP_CMD" )
  [ -n "$FOLLOW" ] && args+=( --follow )
  [ -n "$AWAIT" ] && args+=( --background )
  [ -n "$NO_AWAIT" ] && args+=( --wait )
  [ -n "$ALWAYS" ] && args+=( --always )
  [ -n "$TIMEOUT_SET" ] && args+=( --timeout "$FOLLOW_TIMEOUT" )
  args+=( --stall "$STALL_SECS" )
  [ -n "$REQUIRE_DIR" ] && args+=( --require-dir )
  [ -n "$ORCHESTRATION_ROOT" ] && args+=( --orchestration-root "$ORCHESTRATION_ROOT" )
  [ -n "$WORKTREE_ROOT" ] && args+=( --worktree-root "$WORKTREE_ROOT" )
  [ -n "$TASK_ID" ] && args+=( --task "$TASK_ID" )
  [ -n "$TEARDOWN" ] && args+=( --teardown )
  # Only re-pass --server when the user EXPLICITLY set it: SERVER_NAME is
  # defaulted to "default" before rebuild runs, so an unconditional re-pass
  # would clobber a $OPENCODE_DISPATCH_SERVER env selection on the re-exec.
  [ -n "$SERVER_SET" ] && args+=( --server "$SERVER_NAME" )
  [ -n "$API_SET" ] && args+=( --api "$API_SETTING" )
  args+=( --port "$PORT" )
  args+=( --host "$HOST" )
  args+=( --prompt-file "$tmp" )
  exec bash "$0" "${args[@]}"
}

case "$MODE" in
  review|plan|ask|task|bulk)
    if [ "${#MSG_PARTS[@]}" -gt 0 ]; then
      if [ -n "$PROMPT_FILE" ]; then
        echo "error: positional prompt text and --prompt-file are mutually exclusive" >&2; exit 2
      fi
      prompt_rebuild "" "${MSG_PARTS[@]}"
    fi
    ;;
  send)
    if [ "${#MSG_PARTS[@]}" -gt 0 ]; then
      if [ -n "$PROMPT_FILE" ]; then
        # Re-exec state: the message already lives in the file and the only
        # positional is the <sessionID> (the rebuild passes it as the lead
        # arg) — nothing to rebuild. A genuine conflict carries the message
        # as an EXTRA positional (or any positional at all under --task,
        # where the SID comes from the task record instead).
        if [ -n "$TASK_ID" ] || [ "${#MSG_PARTS[@]}" -gt 1 ]; then
          echo "error: positional message and --prompt-file are mutually exclusive" >&2; exit 2
        fi
      elif [ -n "$TASK_ID" ]; then
        prompt_rebuild "" "${MSG_PARTS[@]}"
      else
        prompt_rebuild "${MSG_PARTS[0]}" "${MSG_PARTS[@]:1}"
      fi
    fi
    ;;
esac

# --background blocks to completion: no short deadline. Default backstop ~24h unless
# the caller set --timeout (0 = unbounded). --follow keeps its 300s default.
if [ -n "$AWAIT" ] && [ -z "$TIMEOUT_SET" ]; then FOLLOW_TIMEOUT="86400"; fi

# Dialect-aware reachability: v1 answers /session, v2 answers /api/info (its
# /session URL is the web UI). Any authenticated response counts as up.
server_up() {
  local out
  out="$(oc_api detect --server "$BASE_URL" --json 2>/dev/null)" || true
  [ "$(json_field "$out" serverUp)" = "true" ]
}

# all_asks </permission|/question> [timeout-s] [sessionID] — print the merged JSON array of
# open asks across EVERY directory the server has a session in. The ask queues
# are scoped per directory (instance): a bare GET returns only the asks of the
# server's own/default directory, so a session working in another repo (or
# worktree) looked like "WORKING, tool running, no ask in queue" while it sat
# parked on an external_directory prompt. Verified on 1.18.9. With a sessionID
# only that session directory is queried (one small GET, not the full list).
all_asks() {
  local tmo="${2:-5}" ab=""
  [ -n "${SERVE_PASSWORD:-}" ] && ab="$(printf '%s' "${SERVER_USERNAME}:${SERVE_PASSWORD}" | base64)"
  curl -sf -m "$tmo" ${CURL_AUTH[@]:+"${CURL_AUTH[@]}"} "$BASE_URL/session${3:+/$3}" 2>/dev/null \
    | BASE_URL="$BASE_URL" AUTH_B64="$ab" QPATH="$1" TMO="$tmo" DIR="$DIR" SESSION="${3:-}" node -e '
      let d="";process.stdin.on("data",c=>d+=c).on("end",async()=>{
        let s=[];try{s=JSON.parse(d)}catch(e){}
        const sessions=Array.isArray(s)?s:[s];
        const dirs=new Set();
        if(process.env.SESSION){
          const session=sessions[0];
          dirs.add(session&&session.directory!==undefined?session.directory:(process.env.DIR||""));
        }else{
          dirs.add("");if(process.env.DIR)dirs.add(process.env.DIR);
          for(const x of sessions)if(x&&x.directory)dirs.add(x.directory);
        }
        const h=process.env.AUTH_B64?{authorization:"Basic "+process.env.AUTH_B64}:{};
        const out=new Map();
        const list=[...dirs];
        for(let i=0;i<list.length;i+=6)await Promise.all(list.slice(i,i+6).map(async dir=>{
          try{
            const u=process.env.BASE_URL+process.env.QPATH+(dir?"?directory="+encodeURIComponent(dir):"");
            const r=await fetch(u,{headers:h,signal:AbortSignal.timeout(+process.env.TMO*1000)});
            if(!r.ok)return;
            for(const q of await r.json())if(q&&q.id)out.set(q.id,q);
          }catch(e){}
        }));
        process.stdout.write(JSON.stringify([...out.values()]));
      });' 2>/dev/null || true
}

# parked_permission <sessionID> [timeout-s] — echoes a descriptor when the
# session is parked on an open ask: a permission request ("per_xxx bash ls
# /tmp") OR a question ask ("que_xxx [question] header"). Both queues are
# IN-MEMORY on the server — a restart loses them while the session stays
# stuck, and /question has been observed empty while a question ask was
# pending — so the wait loops fall back to the durable message-stream signal
# (see pending_ask); the status paths also detect parking durably (tool part
# stuck in state.status "running" with no time.end).
parked_permission() {
  local tmo="${2:-5}"
  all_asks /permission "$tmo" "$1" \
    | PERMSID="$1" node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{try{const a=JSON.parse(d);const p=(a||[]).find(x=>x.sessionID===process.env.PERMSID);if(!p)process.exit(0);process.stdout.write(p.id+" "+p.permission+" "+((p.patterns||[]).join(" ")))}catch(e){process.exit(0)}})' 2>/dev/null || true
  all_asks /question "$tmo" "$1" \
    | PERMSID="$1" node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{try{const a=JSON.parse(d);const p=(a||[]).find(x=>x.sessionID===process.env.PERMSID);if(!p)process.exit(0);const q=(p.questions||[])[0]||{};process.stdout.write(p.id+" [question] "+((q.header||q.question||"").slice(0,80)))}catch(e){process.exit(0)}})' 2>/dev/null || true
}

# pending_ask <sessionID> <stuckTool> <toolStartMs> <questionHeader> — echoes a
# descriptor when the session is parked on an ask. Sources, in order:
#   1. the server's in-memory /permission + /question queues (short timeout —
#      this is polled every loop wake while a turn is working; queue
#      descriptors carry a request id the `allow` mode can reply to);
#   2. the durable message-stream signal, passed in by the caller from the
#      transcript it already fetched: the newest assistant turn holds a tool
#      part stuck in state.status "running" with no time.end. A stuck
#      `question` tool IS a parked ask (it waits on a human); other stuck
#      tools are long-running work, not asks (the caller renders them as
#      activity, not parking). A stream-only question ask has no reply path —
#      abort is the only way out (matches `status`).
pending_ask() {
  local sid="$1" tp="$2" qh="${4:-}" desc
  desc="$(parked_permission "$sid" 3)"
  if [ -n "$desc" ]; then printf '%s' "$desc"; return 0; fi
  if [ "$tp" = "question" ]; then
    printf '%s' "que_stream [question] ${qh:-?} (queue lost — no reply path; abort if it never finishes)"
  fi
  return 0
}

# ---- dialect helpers (v1/v2) -------------------------------------------------
# The client binary paired with this profile's server generation. Per-profile
# `bin` (servers.json); PATH `opencode` otherwise.
client_bin() { printf '%s' "${SERVE_BIN:-opencode}"; }

# Fail (exit 4) only where the client actually launches. Read-only HTTP modes
# must work with a profile that has no binary (or no `opencode` on PATH).
require_client_bin() {
  local bin
  bin="$(client_bin)"
  case "$bin" in
    */*) [ -x "$bin" ] || { echo "error: opencode client binary is not executable: $bin" >&2; exit 4; } ;;
    *) command -v "$bin" >/dev/null 2>&1 || {
         echo "error: opencode client binary not found on PATH: $bin" >&2
         echo "  Install: brew install sst/tap/opencode (or: npm i -g opencode-ai), or set this profile's \"bin\"." >&2
         exit 4
       } ;;
  esac
}

# The paired binary's generation from --version: "1", "2", or "" (unknown).
# Version parsing lives in oc-api (it handles "opencode v2.0.32", plain
# "2.0.32", prereleases, ...); the shell never guesses from the output shape.
client_generation() {
  oc_api version --bin "$(client_bin)" --json 2>/dev/null \
    | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{try{const j=JSON.parse(d);process.stdout.write(j.generation?String(j.generation):"")}catch(e){}});' 2>/dev/null || true
}

# Run the dialect-aware API helper with the resolved credentials. The password
# travels in the environment, not argv.
oc_api() {
  [ -f "$OC_API" ] || { echo "error: oc-api helper not found: $OC_API (reinstall opencode-dispatch)" >&2; exit 5; }
  OPENCODE_PASSWORD="${SERVE_PASSWORD:-}" OPENCODE_SERVER_PASSWORD="${SERVE_PASSWORD:-}" \
  OPENCODE_SERVER_USERNAME="${SERVER_USERNAME:-opencode}" \
    node "$OC_API" "$@" --api "$API_SETTING"
}

# json_field <json> <dotted-path> — print one value from a detect JSON blob.
json_field() {
  printf '%s' "$1" | FIELD="$2" node -e '
    let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{
      try{const j=JSON.parse(d);const v=process.env.FIELD.split(".").reduce((o,k)=>o?.[k],j);
        process.stdout.write(v===undefined||v===null?"":String(v))}catch(e){}});'
}

RESOLVED_REPORT=""
RESOLVED_API=""
# resolve_report — classify the server once per invocation. Sets
# RESOLVED_API ('v1'|'v2') and RESOLVED_REPORT (detect JSON). Returns 1 when
# the server is down, unrecognized, or authentication hides the dialect.
# Detection never launches the client binary; pairing is checked separately
# only in modes that actually launch it.
resolve_report() {
  [ -n "$RESOLVED_REPORT" ] && [ -n "$RESOLVED_API" ] && return 0
  RESOLVED_REPORT=""
  local out
  # Capture stdout before testing the status: detect exits nonzero both when
  # the server is down and when auth hides an otherwise reachable dialect, and
  # the JSON detail is needed in both cases.
  if ! out="$(oc_api detect --server "$BASE_URL" --json 2>/dev/null)"; then
    RESOLVED_REPORT="$out"
    return 1
  fi
  [ -n "$out" ] || return 1
  local api
  api="$(json_field "$out" api)"
  # Keep the JSON for error detail, but only cache a SUCCESS: a later call (for
  # example after `serve` starts the server) must be able to re-probe.
  RESOLVED_REPORT="$out"
  [ -n "$api" ] || return 1
  RESOLVED_API="$api"
  return 0
}
resolve_api() { resolve_report >/dev/null 2>&1 || true; printf '%s' "$RESOLVED_API"; }
report_field() {  # $1 = dotted path into the detect JSON (e.g. authOk)
  json_field "$RESOLVED_REPORT" "$1"
}

require_server() {
  if ! resolve_report; then
    echo "error: no opencode server reachable at $BASE_URL (or the credentials were rejected)" >&2
    if [ -n "$RESOLVED_REPORT" ] && [ "$(report_field serverUp)" = "true" ]; then
      echo "  $(report_field detail)" >&2
    fi
    echo "  Start one: $(basename "$0") serve --port $PORT" >&2
    exit 5
  fi
  if [ "$(report_field authOk)" != "true" ]; then
    echo "error: server $BASE_URL requires authentication and the request was rejected" >&2
    echo "  $(report_field detail)" >&2
    exit 5
  fi
}

# Pairing line for setup (never fails the invocation).
pairing_report() {
  local out severity reason api
  out="$(oc_api detect --server "$BASE_URL" --bin "$(client_bin)" --json 2>/dev/null || true)"
  [ -n "$out" ] || return 0
  # A skip/no-dialect result (down, auth-required) has no meaningful pairing.
  api="$(json_field "$out" api)"
  [ -n "$api" ] || return 0
  severity="$(json_field "$out" pairing.severity)"
  reason="$(json_field "$out" pairing.reason)"
  [ -n "$severity" ] && printf '%s — %s\n' "$severity" "$reason"
  return 0
}

# Server dialect ↔ client binary pairing (mismatch = hard error, unknown =
# warning). Only modes that launch the client binary need this.
check_pairing() {
  resolve_report >/dev/null 2>&1 || return 0
  local out severity reason
  out="$(oc_api detect --server "$BASE_URL" --bin "$(client_bin)" --json 2>/dev/null)" || return 0
  severity="$(json_field "$out" pairing.severity)"
  reason="$(json_field "$out" pairing.reason)"
  case "$severity" in
    ""|ok) return 0 ;;
    unknown) echo "warning: pairing unverified — ${reason:-client version could not be determined}" >&2; return 0 ;;
    *) echo "error: ${reason:-server/client generation mismatch}" >&2; exit 2 ;;
  esac
}

# v2's `opencode serve` ALWAYS enables basic auth and invents a random password
# when none is supplied. That password is printed to the log, not shared with
# the dispatcher's HTTP clients, so starting without one produces a server every
# later call gets 401 from. Refuse before launching instead.
v2_serve_password_error() {
  echo "error: profile '$SERVER_NAME' is v2 (or its binary is), and 'opencode serve' v2 always requires basic auth." >&2
  echo "  With no password, v2 generates a random one that this dispatcher cannot know." >&2
  echo "  Set a password for the profile: servers.json \"password\", OPENCODE_SERVER_CREDENTIALS, or OPENCODE_SERVER_PASSWORD." >&2
}

SERVE_LOG=""
start_server() {  # $1=dir (default $DIR) $2=port (default $PORT) $3=listen (default $LISTEN) $4=password
  local dir="${1:-$DIR}" port="${2:-$PORT}" listen="${3:-$LISTEN}" pass="${4:-$SERVE_PASSWORD}"
  require_client_bin
  SERVE_LOG=""
  # The profile's pin is checked first so a v2 profile with no binary (or one
  # whose version cannot be parsed) still fails closed. Otherwise ask the
  # binary; only v2 needs this preflight (v1 can serve loopback without auth).
  if [ -z "$pass" ]; then
    if [ "$API_SETTING" = "v2" ]; then
      v2_serve_password_error
      return 2
    fi
    if [ "$(client_generation)" = "2" ]; then
      v2_serve_password_error
      return 2
    fi
  fi
  local logdir="${TMPDIR:-/tmp}/opencode-serve"; mkdir -p "$logdir"
  SERVE_LOG="$logdir/serve-${port}.log"
  # The server must read the SAME resolved pair the clients receive. Set both
  # dialect names explicitly (and drop an ambient keyed map) so a stale
  # OPENCODE_PASSWORD in the caller's environment cannot win over the profile.
  if [ -n "$pass" ]; then
    ( cd "$dir" 2>/dev/null && exec env -u OPENCODE_SERVER_CREDENTIALS \
        OPENCODE_SERVER_USERNAME="${SERVER_USERNAME:-opencode}" \
        OPENCODE_SERVER_PASSWORD="$pass" \
        OPENCODE_PASSWORD="$pass" \
        nohup "$(client_bin)" serve --port "$port" --hostname "$listen" </dev/null >"$SERVE_LOG" 2>&1 ) &
  else
    ( cd "$dir" 2>/dev/null && exec env -u OPENCODE_PASSWORD -u OPENCODE_SERVER_PASSWORD -u OPENCODE_SERVER_CREDENTIALS \
        OPENCODE_SERVER_USERNAME="${SERVER_USERNAME:-opencode}" \
        nohup "$(client_bin)" serve --port "$port" --hostname "$listen" </dev/null >"$SERVE_LOG" 2>&1 ) &
  fi
  disown 2>/dev/null || true
  local i
  for i in $(seq 1 50); do server_up && return 0; sleep 0.3; done
  return 1
}

# Re-resolve the credential after --restart changes the endpoint: credentials
# are keyed by host:port, so the recorded server address may need a different
# pair than the profile/CLI address used before read_serve_args.
refresh_credentials() {
  local out name listen host port dir pass model api bin user
  out="$(SRV_NAME="$SERVER_NAME" SERVERS_FILE="$SERVERS_FILE" \
    CLI_LISTEN="$LISTEN" CLI_HOST="$HOST" CLI_PORT="$PORT" \
    ENV_PASSWORD="${OPENCODE_SERVER_PASSWORD:-${OPENCODE_PASSWORD:-}}" \
    ENV_CREDENTIALS="${OPENCODE_SERVER_CREDENTIALS:-}" \
    node "$SCRIPT_DIR/server-profiles.mjs")" || return 1
  IFS=$'\x1f' read -r name listen host port dir pass model api bin user <<< "$out"
  SERVE_PASSWORD="$pass"
  SERVE_USERNAME="$user"
  SERVER_USERNAME="${SERVE_USERNAME:-${OPENCODE_SERVER_USERNAME:-opencode}}"
  CURL_AUTH=()
  [ -n "$SERVE_PASSWORD" ] && CURL_AUTH=( --user "${SERVER_USERNAME}:${SERVE_PASSWORD}" )
  # The old endpoint's classification is no longer valid after a restart.
  RESOLVED_REPORT=""
  RESOLVED_API=""
  return 0
}

# After start_server: require a reachable, classified server. Both dialects are
# supported now, so this only catches an auth-rejected or unclassifiable start
# (a v2 binary is accepted rather than rejected as it was during the rollout).
require_started_server() {
  if ! resolve_report; then
    echo "error: $(client_bin) started a server at $BASE_URL, but it could not be classified." >&2
    if [ -n "$RESOLVED_REPORT" ] && [ -n "$(report_field detail)" ]; then
      echo "  $(report_field detail)" >&2
    fi
    [ -n "$SERVE_LOG" ] && echo "  See $SERVE_LOG" >&2
    return 1
  fi
  # A classified server is not necessarily a usable one: v2 serves its web UI
  # publicly, so the API can be identified while /api/info is still 401. Without
  # this check `serve` reported success on a server no client could use.
  if [ "$(report_field authOk)" != "true" ]; then
    echo "error: $(client_bin) started a server at $BASE_URL, but authentication was not accepted." >&2
    [ -n "$(report_field detail)" ] && echo "  $(report_field detail)" >&2
    echo "  Set the profile's password to the server's credential (or OPENCODE_SERVER_CREDENTIALS)." >&2
    [ -n "$SERVE_LOG" ] && echo "  See $SERVE_LOG" >&2
    return 1
  fi
  return 0
}

# The last server THIS script started for the resolved server name is recorded
# (dir/port/host, one per line) in $SERVE_ARGS_FILE, so --restart can reuse the
# exact invocation and --stop can find it even when it is not on the default
# port. Each named server keeps its own record; a server started by a pre-names
# install has no per-name record, so 'default' also falls back to the legacy
# serve.args path.
write_serve_args() {  # $1=dir $2=port $3=host
  mkdir -p "$(dirname "$SERVE_ARGS_FILE")"
  printf '%s\n%s\n%s\n' "$1" "$2" "$3" > "$SERVE_ARGS_FILE"
}

read_serve_args() {  # sets RDIR/RPORT/RHOST (empty when no record exists)
  RDIR=""; RPORT=""; RHOST=""
  local f="$SERVE_ARGS_FILE"
  if [ ! -f "$f" ] && [ "$SERVER_NAME" = "default" ]; then
    f="${TMPDIR:-/tmp}/opencode-serve/serve.args"
  fi
  if [ -f "$f" ]; then
    { IFS= read -r RDIR; IFS= read -r RPORT; IFS= read -r RHOST; } < "$f" || true
  fi
}

server_pids() {  # $1=host $2=port — echo PIDs of opencode processes listening there
  # lsof @host:port does NOT match a socket bound to the wildcard (0.0.0.0/::)
  # but reached at a concrete --host (verified empirically on macOS lsof), so
  # fall back to a port-only match when the host-qualified form finds nothing.
  # The opencode command check below keeps the port-only match safe (a
  # non-opencode process on the port is filtered out).
  local pids
  pids="$(lsof -nP -tiTCP@"$1":"$2" -sTCP:LISTEN 2>/dev/null || true)"
  [ -z "$pids" ] && pids="$(lsof -nP -tiTCP:"$2" -sTCP:LISTEN 2>/dev/null || true)"
  printf '%s\n' "$pids" | while IFS= read -r pid; do
    [ -n "$pid" ] && ps -o command= -p "$pid" 2>/dev/null | grep -q opencode && echo "$pid"
  done
}

stop_server() {  # stop the recorded server (or an explicitly-named --port/--host)
  if ! command -v lsof >/dev/null 2>&1; then
    echo "error: --stop/--restart need lsof (brew install lsof)" >&2
    return 1
  fi
  read_serve_args
  # Safety: never guess a port. Use the recorded invocation; without one, only
  # stop a server the caller explicitly named with --port/--host.
  local sport="${RPORT:-}" shost="${RHOST:-}" pids
  if [ -z "$sport" ]; then
    if [ -z "$PORT_SET" ] && [ -z "$HOST_SET" ]; then
      echo "error: no recorded server to stop — pass --port <N> [--host <addr>] explicitly" >&2
      return 1
    fi
    sport="$PORT"; shost="$HOST"
  fi
  pids="$(server_pids "$shost" "$sport")"
  if [ -z "$pids" ]; then
    echo "no opencode server running on $shost:$sport"
    return 0
  fi
  for pid in $pids; do
    echo "stopping opencode server (pid $pid) on $shost:$sport"
    kill "$pid" 2>/dev/null || true
  done
  local i
  for i in $(seq 1 40); do [ -z "$(server_pids "$shost" "$sport")" ] && break; sleep 0.25; done
  if [ -n "$(server_pids "$shost" "$sport")" ]; then
    echo "graceful stop timed out; forcing SIGKILL" >&2
    for pid in $(server_pids "$shost" "$sport"); do kill -9 "$pid" 2>/dev/null || true; done
    sleep 1
  fi
  if [ -n "$(server_pids "$shost" "$sport")" ]; then
    echo "error: could not stop server on $shost:$sport" >&2
    return 1
  fi
  echo "stopped: opencode server on $shost:$sport"
  rm -f "$SERVE_ARGS_FILE"
  [ "$SERVER_NAME" = "default" ] && rm -f "${TMPDIR:-/tmp}/opencode-serve/serve.args"
  return 0
}

ensure_server() {  # auto-start in $DIR if none is reachable
  if server_up; then
    # Reachable is not necessarily usable: a v2 server whose password is wrong
    # (or a service whose generated password we do not know) answers here but
    # 401s every real call. Fail with the auth detail now.
    require_server
    return 0
  fi
  if [ "$SERVER_IS_REMOTE" = "1" ]; then
    echo "error: remote server $BASE_URL is unreachable; refusing to start a local server for remote directory $DIR" >&2
    echo "  Start or reconnect the OpenCode server on the remote host, then retry." >&2
    exit 5
  fi
  echo "no opencode server ($SERVER_NAME) at $BASE_URL — starting one in ${DIR}…" >&2
  local rc=0
  start_server "$DIR" || rc=$?
  # 2 = a preflight refusal (already explained); do not bury it under "did not
  # start" or point at a log that was never created.
  [ "$rc" -eq 2 ] && exit 2
  if [ "$rc" -ne 0 ]; then
    echo "error: server did not start." >&2
    [ -n "$SERVE_LOG" ] && echo "  See $SERVE_LOG" >&2
    exit 6
  fi
  # The profile's binary decides the dialect; run modes speak both.
  require_started_server || exit 2
}

# --- server API helpers (used by the default server-backed run path) ---
oc_create_session() {  # $1=agent $2=model $3=variant $4=title $5=permJson(optional) -> echoes id
  # Dialect differences (v1 POST /session vs v2 POST /api/session with
  # location + permissions, model shape) live in oc-api.
  local args=( create --server "$BASE_URL" --dir "$DIR" )
  [ -n "${1:-}" ] && args+=( --agent "$1" )
  [ -n "${2:-}" ] && args+=( --model "$2" )
  [ -n "${3:-}" ] && args+=( --variant "$3" )
  [ -n "${4:-}" ] && args+=( --title "$4" )
  [ -n "${5:-}" ] && args+=( --permission "$5" )
  oc_api "${args[@]}"
}

# The agent MUST be repeated on the prompt. The agent passed to POST /session is
# not inherited by the turn: without it here every server-backed turn runs as the
# server default (`build`), whatever the session was created as. That silently
# defeated the `review` agent's read-only denies (bash/edit/webfetch) AND its
# permission block, so review turns both had write access they should not have
# and parked forever on an external_directory prompt no one could answer.
# Verified via `select json_extract(data,'$.agent') from message` — every review
# session pre-fix reads `build`.
# Same bug, other half: the model/effort passed to POST /session is likewise
# not inherited by the turn — the turn runs on the agent's configured model
# from opencode.json unless prompt_async's own `model`/`variant` fields are
# set. Confirmed against the running server's OpenAPI doc (GET /doc) for
# POST /session/{id}/prompt_async: model is {providerID, modelID} (note:
# modelID here, NOT `id` as on session create), and variant is a top-level
# sibling field, not nested under model.
oc_submit_async() {  # $1=sessionId $2=path-to-message-text-file $3=agent(optional) $4=model(optional provider/model) $5=variant(optional) $6=baseline-id(optional)
  # v1 POSTs prompt_async with agent/model/variant on the request. v2 sets the
  # session's agent/model first and then POSTs /api/session/{id}/prompt — the
  # adapter keeps that split out of the orchestrator.
  local args=( submit --server "$BASE_URL" --dir "$DIR" --session "$1" --prompt-file "$2" )
  [ -n "${3:-}" ] && args+=( --agent "$3" )
  [ -n "${4:-}" ] && args+=( --model "$4" )
  [ -n "${5:-}" ] && args+=( --variant "$5" )
  [ -n "${6:-}" ] && args+=( --after "$6" )
  oc_api "${args[@]}"
}

# ---- setup -------------------------------------------------------------------
if [ "$MODE" = "setup" ]; then
  echo "opencode:  $(command -v "$(client_bin)" 2>/dev/null || echo "$(client_bin) (not on PATH)")"
  "$(client_bin)" --version 2>/dev/null | sed 's/^/version:   /' || true
  echo "v1 floor:  1.18.29 (v1 servers need this release or newer; v2 needs 2.x)"
  echo "config:    $HOME/.config/opencode/opencode.json"
  echo "servers:   $SERVERS_FILE"
  # Every defined server, with its bind vs addressable split and live dialect.
  # '*' marks the one this invocation resolves (--server / OPENCODE_DISPATCH_SERVER).
  # State column: v1|v2 = reachable API dialect, auth = rejected credentials,
  # down = unreachable. Definitions may carry 'api' (auto|v1|v2) and 'bin'
  # (the opencode binary paired with that server's generation).
  while IFS=$'\x1f' read -r n l h p d pw m a b u; do
    [ -n "$n" ] || continue
    mark=" "; [ "$n" = "$SERVER_NAME" ] && mark="*"
    # The marked row shows the RESOLVED values (CLI/env overrides applied).
    if [ "$n" = "$SERVER_NAME" ]; then
      l="$LISTEN"; h="$HOST"; p="$PORT"; d="$SERVE_DIR"; pw="$SERVE_PASSWORD"; m="$DEF_MODEL"; a="$DEF_API"; b="$SERVE_BIN"; u="$SERVE_USERNAME"
    fi
    url="http://${h}:${p}"
    st="down"
    if [ -f "$OC_API" ]; then
      st="$(OPENCODE_SERVER_USERNAME="${u:-opencode}" OPENCODE_PASSWORD="$pw" OPENCODE_SERVER_PASSWORD="$pw" node "$OC_API" detect --server "$url" --json 2>/dev/null | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{try{const j=JSON.parse(d);process.stdout.write(!j.serverUp?"down":(j.authRequired&&!j.authOk?"auth":(j.api?(j.authOk?j.api:"auth"):"?")))}catch(e){process.stdout.write("down")}})')" || true
      [ -n "$st" ] || st="down"
    else
      auth=(); [ -n "$pw" ] && auth=( --user "${u:-${SERVER_USERNAME:-opencode}}:$pw" )
      if curl -sf -m 2 ${auth[@]:+"${auth[@]}"} "$url/session" -o /dev/null 2>/dev/null; then st="UP"; else st="down"; fi
    fi
    printf '%s %-16s %-14s -> %-22s %-4s %s%s%s%s\n' "$mark" "$n" "listen:$l" "$h:$p" "$st" "${a:+api:$a }" "${b:+bin:$(basename "$b") }" "${m:+model: $m }" "${d:+dir: $d}"
  done < <(
    SERVERS_FILE="$SERVERS_FILE" ENV_PASSWORD="${OPENCODE_SERVER_PASSWORD:-${OPENCODE_PASSWORD:-}}" \
    ENV_CREDENTIALS="${OPENCODE_SERVER_CREDENTIALS:-}" \
    node "$SCRIPT_DIR/server-profiles.mjs" --list
  )
  # Dialect + pairing for the resolved server. Detection is honest about the
  # server; the declared 'api' only feeds client launching.
  if resolve_report 2>/dev/null; then
    echo "dialect:   ${RESOLVED_API} at $BASE_URL (declared: ${API_SETTING}; bin: $(client_bin))"
  elif [ "$(report_field serverUp)" = "true" ] && [ "$(report_field authRequired)" = "true" ]; then
    echo "dialect:   auth required (dialect unknown) at $BASE_URL (declared: ${API_SETTING}; bin: $(client_bin))"
  else
    echo "dialect:   unreachable at $BASE_URL (declared: ${API_SETTING}; bin: $(client_bin))"
  fi
  _pairing="$(pairing_report 2>/dev/null || true)"
  [ -n "$_pairing" ] && echo "pairing:   ${_pairing}"
  echo "default model (dispatch): ${MODEL:-<opencode config default>}"
  echo "authenticated providers:"
  "$(client_bin)" auth list 2>/dev/null | sed 's/^/  /' || echo "  (none — run: opencode auth login)"
  echo "models available:"
  "$(client_bin)" models 2>/dev/null | sed 's/^/  - /' | head -40 || echo "  (run after auth to list)"
  # Install drift: is this installed copy still what the checkout has?
  if [ -f "$SCRIPT_DIR/opencode-install-check.mjs" ]; then
    echo "install:"
    inst_out="$(node "$SCRIPT_DIR/opencode-install-check.mjs" "$SCRIPT_DIR" 2>&1)" && inst_rc=0 || inst_rc=$?
    printf '%s\n' "$inst_out" | sed 's/^/  /'
    [ "$inst_rc" = 0 ] || echo "  WARNING: installed opencode-dispatch has drifted from its checkout; re-run ./install.sh" >&2
  fi
  exit 0
fi

# ---- follow ------------------------------------------------------------------
# READ-ONLY watch on an existing session: poll the transcript, print new text
# parts as they land, exit 0 when the last assistant turn completes. Sends
# nothing — never resumes, steers, or prompts the session.
if [ "$MODE" = "follow" ]; then
  require_server
  SID="${MSG_PARTS[0]:-}"
  [ -n "$TASK_ID" ] && { resolve_task_context; }
  if [ -z "$SID" ]; then
    echo "error: follow needs a <sessionID> (or --task <taskID>)" >&2; exit 2
  fi
  # v2: the event-driven follower in oc-api (same output lines and exit codes;
  # falls back to polling if the event stream drops). The loop below is the
  # v1 polling path.
  if [ "$(resolve_api)" = "v2" ]; then
    _ftimeout=0; [ -n "$TIMEOUT_SET" ] && _ftimeout="$FOLLOW_TIMEOUT"
    oc_api follow --server "$BASE_URL" --session "$SID" --dir "$DIR" --timeout "$_ftimeout"
    exit $?
  fi
  if ! curl -sf -m 5 ${CURL_AUTH[@]:+"${CURL_AUTH[@]}"} "$BASE_URL/session/$SID" -o /dev/null 2>/dev/null; then
    echo "error: session not found: $SID" >&2; exit 5
  fi
  AUTH_B64=""
  [ -n "${SERVE_PASSWORD:-}" ] && AUTH_B64="$(printf '%s' "${SERVER_USERNAME}:${SERVE_PASSWORD}" | base64)"
  # Bounded only when the caller explicitly passed --timeout (FOLLOW_TIMEOUT
  # defaults to 300 for run modes; a passive follow waits indefinitely).
  [ -n "$TIMEOUT_SET" ] || FOLLOW_TIMEOUT="0"
  BASE_URL="$BASE_URL" AUTH_B64="$AUTH_B64" SID="$SID" FOLLOW_TIMEOUT="${FOLLOW_TIMEOUT:-0}" node -e '
    const base = process.env.BASE_URL, sid = process.env.SID;
    const auth = process.env.AUTH_B64;
    const hdr = auth ? { authorization: "Basic " + auth } : {};
    const timeout = parseInt(process.env.FOLLOW_TIMEOUT, 10);
    const deadline = timeout > 0 ? Date.now() + timeout * 1000 : 0;
    const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
    const jget = async (u) => { const r = await fetch(base + u, { headers: hdr, signal: AbortSignal.timeout(10000) }); if (!r.ok) throw new Error("http " + r.status); return r.json(); };
    // Ask queues are per-directory: also query the directory the session lives in.
    let sessDir;
    const jask = async (u) => {
      if (sessDir === undefined) { try { sessDir = (await jget("/session/" + sid)).directory || ""; } catch (e) {} }
      const out = new Map();
      for (const q of await jget(u)) out.set(q.id, q);
      if (sessDir) for (const q of await jget(u + "?directory=" + encodeURIComponent(sessDir))) out.set(q.id, q);
      return [...out.values()];
    };
    console.log("following " + sid + " (read-only; Ctrl-C to detach)");
    (async () => {
      let dir = "";
      try { const s = await jget("/session/" + sid); dir = (s.directory || ""); } catch (e) {}
      const dirQ = dir ? "?directory=" + encodeURIComponent(dir) : "";
      let lastSeen = 0, done = false, first = true;
      const noticed = new Set();
      while (!done) {
        try {
          const msgs = await jget("/session/" + sid + "/message" + dirQ);
          for (let i = lastSeen; i < msgs.length; i++) {
            const m = msgs[i] || {}, li = m.info || {};
            for (const p of (m.parts || [])) {
              if (p.type === "text" && p.text) process.stdout.write(p.text.replace(/\n+$/, "") + "\n");
              else if (p.type === "reasoning" && p.text && !first) console.log("· " + p.text.split("\n")[0].slice(0, 120));
              else if (p.type === "tool" && p.state && p.state.status === "running") console.log("(tool: " + p.tool + " running)");
            }
          }
          lastSeen = Math.max(lastSeen, msgs.length);
          const li = ((msgs[msgs.length - 1] || {}).info) || {};
          done = li.role === "assistant" && !!(li.time && li.time.completed);
          // parked-ask notice: the session is waiting on a human, not working.
          // Print once per request id, not every poll.
          if (!done) {
            try {
              for (const q of await jask("/permission")) {
                if (q.sessionID === sid && !noticed.has(q.id)) {
                  noticed.add(q.id);
                  console.log("(parked: permission ask " + q.id + " — " + q.permission + " " + (q.patterns || []).join(" ") + ")");
                }
              }
              for (const q of await jask("/question")) {
                if (q.sessionID === sid && !noticed.has(q.id)) {
                  noticed.add(q.id);
                  console.log("(parked: question ask " + q.id + " — waiting on a human)");
                }
              }
            } catch (e) {}
          }
          first = false;
        } catch (e) { /* transient poll failure — keep waiting */ }
        if (deadline && Date.now() >= deadline) {
          console.log("(timeout after " + timeout + "s — session still running; follow again or watch: " + base + ")");
          process.exit(3);
        }
        if (!done) await sleep(2000);
      }
      console.log("(done — " + sid + " completed)");
    })();
  '
  exit 0
fi

# ---- identify / claim / release ----------------------------------------------
# Agent identity for delegation. Authoritative source: $OPENCODE_SESSION_ID,
# injected into every tool shell by the opencode-identity plugin's shell.env
# hook — each agent (parent OR subagent) sees its OWN session id, with no env
# inheritance or directory guessing. The DB fallback (newest session in $PWD)
# covers interactive shells without the plugin.
identity_record() {  # echoes JSON; exits 2 when unresolved
  if [ -n "${OPENCODE_SESSION_ID:-}" ]; then
    node - <<'EOF'
      process.stdout.write(JSON.stringify({
        sessionId: process.env.OPENCODE_SESSION_ID,
        slug: process.env.OPENCODE_SESSION_SLUG || "",
        title: process.env.OPENCODE_SESSION_TITLE || "",
        agent: process.env.OPENCODE_SESSION_AGENT || "",
        model: process.env.OPENCODE_SESSION_MODEL || "",
        directory: process.env.OPENCODE_SESSION_DIRECTORY || process.cwd(),
        taskId: process.env.AGENT_TASK_ID || "",
      }) + "\n")
EOF
    return 0
  fi
  # DB fallback: newest session rooted in $PWD (opencode.db is shared by every
  # instance — TUI, run, serve — so this resolves self-started sessions too).
  local out
  out="$(DB="${OPENCODE_DB:-$HOME/.local/share/opencode/opencode.db}" PWD_DIR="$PWD" node - <<'EOF'
    const { DatabaseSync } = require("node:sqlite");
    const db = new DatabaseSync(process.env.DB, { readOnly: true });
    const r = db.prepare("SELECT id,slug,directory,title,agent,model FROM session WHERE directory=? ORDER BY time_created DESC LIMIT 1").get(process.env.PWD_DIR);
    if (!r) process.exit(1);
    let m = {}; try { m = JSON.parse(r.model || "{}"); } catch (e) {}
    process.stdout.write(JSON.stringify({
      sessionId: r.id, slug: r.slug, title: r.title,
      agent: r.agent, model: (m.providerID || "") + "/" + (m.id || ""),
      directory: r.directory, taskId: process.env.AGENT_TASK_ID || "",
      dbResolved: true,
    }) + "\n");
EOF
)" || { echo "error: no identity resolvable — run inside an opencode session (plugin env) or from a directory opencode has a session in" >&2; exit 2; }
  printf '%s\n' "$out"
  return 0
}

if [ "$MODE" = "identify" ]; then
  JSON_OUT=""
  [ "$FORMAT" = "json" ] && JSON_OUT=1
  SID_EXPLICIT="${MSG_PARTS[0]:-}"
  if [ -n "$SID_EXPLICIT" ]; then
    # Explicit session id: emit a record from the DB for that id (verifies existence).
    srec="$(DB="${OPENCODE_DB:-$HOME/.local/share/opencode/opencode.db}" SID="$SID_EXPLICIT" node - <<'EOF'
      const { DatabaseSync } = require("node:sqlite");
      const db = new DatabaseSync(process.env.DB, { readOnly: true });
      const r = db.prepare("SELECT id,slug,directory,title,agent,model FROM session WHERE id=?").get(process.env.SID);
      if (!r) process.exit(1);
      let m = {}; try { m = JSON.parse(r.model || "{}"); } catch (e) {}
      process.stdout.write(JSON.stringify({ sessionId: r.id, slug: r.slug, title: r.title, agent: r.agent, model: (m.providerID||"")+"/"+(m.id||""), directory: r.directory }) + "\n");
EOF
)" || { echo "error: session not found in DB: $SID_EXPLICIT" >&2; exit 1; }
    printf '%s\n' "$srec"
    exit 0
  fi
  rec="$(identity_record)" || exit $?
  if [ -n "$JSON_OUT" ]; then
    printf '%s\n' "$rec"
  else
    printf '%s\n' "$rec" | node -e '
      let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{
        const r=JSON.parse(d);
        console.log("sessionId:   "+r.sessionId);
        console.log("slug:        "+r.slug);
        console.log("title:       "+r.title);
        console.log("agent:       "+r.agent);
        console.log("model:       "+r.model);
        console.log("directory:   "+r.directory);
        if(r.taskId) console.log("taskId:      "+r.taskId);
        if(r.dbResolved) console.log("note:        db-resolved (newest session in this directory) — set OPENCODE_SESSION_ID explicitly if ambiguous");
      });'
  fi
  exit 0
fi

if [ "$MODE" = "claim" ] || [ "$MODE" = "release" ]; then
  UNIT="${MSG_PARTS[0]:-}"
  if [ -z "$UNIT" ]; then
    echo "error: $MODE needs a <unit> (e.g. claim gate-42)" >&2; exit 2
  fi
  case "$UNIT" in
    *[!A-Za-z0-9._-]*) echo "error: unit must be letters/digits/._- (got: $UNIT)" >&2; exit 2 ;;
  esac
  rec="$(identity_record)" || exit $?
  IDENT_DIR="$(printf '%s' "$rec" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>process.stdout.write(JSON.parse(d).directory||""))')"
  IDENT_SESSION="$(printf '%s' "$rec" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>process.stdout.write(JSON.parse(d).sessionId||""))')"
  [ -n "$IDENT_DIR" ] || { echo "error: identity has no directory to anchor claims in" >&2; exit 2; }
  CLAIM_DIR="${CLAIM_ROOT:-$IDENT_DIR/.opencode-claims}"
  mkdir -p "$CLAIM_DIR"
  CLAIM_FILE="$CLAIM_DIR/$UNIT.json"
  if [ "$MODE" = "claim" ]; then
    CLAIM_FILE="$CLAIM_FILE" REC="$rec" BASE_URL="$BASE_URL" UNIT="$UNIT" node - <<'EOF'
      const fs = require("fs");
      const file = process.env.CLAIM_FILE;
      const unit = process.env.UNIT;
      const r = JSON.parse(process.env.REC);
      let fd;
      try { fd = fs.openSync(file, "wx", 0o644); }
      catch (e) {
        if (e.code === "EEXIST") {
          let prev = {}; try { prev = JSON.parse(fs.readFileSync(file, "utf8")); } catch (_) {}
          console.error("ALREADY CLAIMED: " + file);
          console.error("  by session: " + (prev.sessionId || "?") + " (" + (prev.slug || "?") + ") since " + (prev.claimedAt || "?"));
          if (prev.agent) console.error("  agent: " + prev.agent + (prev.taskId ? "   taskId: " + prev.taskId : ""));
          console.error("  release: opencode-dispatch.sh release " + unit + " (owner only)");
          process.exit(3);
        }
        console.error("error: " + e.message); process.exit(1);
      }
      const claim = {
        unit,
        sessionId: r.sessionId,
        slug: r.slug,
        agent: r.agent,
        model: r.model,
        taskId: r.taskId || "",
        worktree: r.directory,
        serverUrl: process.env.BASE_URL,
        claimedAt: new Date().toISOString(),
      };
      fs.writeSync(fd, JSON.stringify(claim, null, 2) + "\n");
      fs.closeSync(fd);
      console.log("claimed " + file);
      console.log("  session: " + claim.sessionId + " (" + claim.slug + ")");
EOF
    exit 0
  else
    # release <unit> — owner-only removal
    if [ ! -f "$CLAIM_FILE" ]; then
      echo "no claim at $CLAIM_FILE" >&2; exit 3
    fi
    OWNER="$(node -e 'const fs=require("fs");try{const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));process.stdout.write(c.sessionId||"")}catch(e){}' "$CLAIM_FILE")"
    if [ -z "$OWNER" ] || [ "$OWNER" != "$IDENT_SESSION" ]; then
      echo "error: claim on $UNIT is owned by $OWNER, not $IDENT_SESSION — only the owner may release" >&2; exit 3
    fi
    rm -f "$CLAIM_FILE"
    echo "released $CLAIM_FILE"
    exit 0
  fi
fi

# ---- serve -------------------------------------------------------------------
# Temp prompt/diff files (opencode-msg.* / opencode-diff.*) are left behind by
# design (prune-recovery: a re-exec'd run re-reads its prompt file), and a
# kill -9 leaks the diff file past the EXIT trap — so they accumulate in TMPDIR.
# Every `serve` invocation prunes files older than the TTL (default 7 days;
# OPENCODE_DISPATCH_PROMPT_TTL_DAYS). Only these exact prefixes in TMPDIR are
# ever touched — never user-supplied --prompt-file paths.
prune_prompt_files() {
  local ttl="${OPENCODE_DISPATCH_PROMPT_TTL_DAYS:-7}"
  case "$ttl" in
    ''|*[!0-9]*) ttl=7 ;;
  esac
  [ -d "${TMPDIR:-/tmp}" ] || return 0
  find "${TMPDIR:-/tmp}" -maxdepth 1 \( -name 'opencode-msg.*' -o -name 'opencode-diff.*' \) -mtime "+${ttl}" -delete 2>/dev/null || true
}
if [ "$MODE" = "serve" ]; then
  # The serve lifecycle below manages a private `opencode serve` on either
  # dialect: both v1 and v2 accept --port/--hostname and the same credential
  # env names (v2's shared `opencode service` remains a separate, unmanaged
  # option). The started server's dialect is detected, not assumed.
  [ "$SERVER_IS_REMOTE" = "1" ] || check_pairing
  prune_prompt_files
  if [ -n "$STOP" ] && [ -n "$RESTART" ]; then
    echo "error: --stop and --restart are mutually exclusive" >&2; exit 2
  fi
  if [ "$SERVER_IS_REMOTE" = "1" ]; then
    if [ -n "$STOP" ] || [ -n "$RESTART" ]; then
      echo "error: serve --stop/--restart only manages servers on this machine; manage $BASE_URL on its host" >&2
      exit 2
    fi
    if ! server_up; then
      echo "error: remote server $BASE_URL is not reachable; serve cannot start a process on that host" >&2
      exit 5
    fi
    require_server
    echo "opencode server '$SERVER_NAME' already running at $BASE_URL (dialect: $RESOLVED_API)"
    exit 0
  fi
  if [ -n "$STOP" ]; then
    stop_server || exit 6
    exit 0
  fi
  if [ -n "$RESTART" ]; then
    # Stop the RECORDED server first (it may be on a different port than any
    # --port passed now), then reuse its args overridden by this command line.
    # Without a record, only restart when the target is explicitly named.
    read_serve_args
    if [ -n "$RPORT" ]; then
      stop_server || exit 6
    elif { [ -n "$PORT_SET" ] || [ -n "$HOST_SET" ]; } && server_up; then
      stop_server || exit 6
    elif [ -z "$PORT_SET" ] && [ -z "$HOST_SET" ]; then
      echo "error: no recorded server to restart — pass --port <N> [--host <addr>] explicitly" >&2
      exit 2
    fi
    [ -z "$DIR_SET" ]  && [ -n "$RDIR" ]  && DIR="$RDIR"
    [ -z "$PORT_SET" ] && [ -n "$RPORT" ] && PORT="$RPORT"
    [ -z "$HOST_SET" ] && [ -n "$RHOST" ] && HOST="$RHOST"
    # Credentials are address-keyed: re-resolve for the recorded endpoint.
    refresh_credentials || { echo "error: could not resolve credentials for $HOST:$PORT" >&2; exit 2; }
    BASE_URL="http://${HOST}:${PORT}"
    _src=0
    start_server "$DIR" "$PORT" "$LISTEN" "$SERVE_PASSWORD" || _src=$?
    if [ "$_src" -eq 0 ]; then
      require_started_server || exit 2
      write_serve_args "$DIR" "$PORT" "$HOST"
      echo "opencode server restarted at $BASE_URL (dir: $DIR, dialect: $RESOLVED_API)"
      [ -n "$SERVE_PASSWORD" ] && echo "auth:     ${SERVER_USERNAME} (address-keyed credential)"
      echo "log: $SERVE_LOG"
      exit 0
    fi
    [ "$_src" -eq 2 ] && exit 2
    echo "error: server did not come up within ~15s." >&2
    [ -n "$SERVE_LOG" ] && tail -5 "$SERVE_LOG" >&2 2>/dev/null || true
    exit 6
  fi
  if server_up; then
    # Reachable is not the same as usable. In particular v2 serves its web UI
    # publicly while the API requires basic auth; reporting "already running"
    # on a 401 sent the caller into a wall. Verify the dialect AND the auth.
    if ! resolve_report; then
      echo "error: server '$SERVER_NAME' is reachable at $BASE_URL, but its dialect could not be classified." >&2
      [ -n "$(report_field detail)" ] && echo "  $(report_field detail)" >&2
      exit 5
    fi
    if [ "$(report_field authOk)" != "true" ]; then
      echo "error: server '$SERVER_NAME' is running at $BASE_URL, but authentication was rejected." >&2
      [ -n "$(report_field detail)" ] && echo "  $(report_field detail)" >&2
      echo "  Fix the profile credential, or stop it: $(basename "$0") serve --stop --server $SERVER_NAME" >&2
      exit 5
    fi
    echo "opencode server '$SERVER_NAME' already running at $BASE_URL (dialect: $RESOLVED_API)"
    exit 0
  fi
  _src=0
  start_server "$DIR" "$PORT" "$LISTEN" "$SERVE_PASSWORD" || _src=$?
  if [ "$_src" -eq 0 ]; then
    require_started_server || exit 2
    write_serve_args "$DIR" "$PORT" "$HOST"
    echo "opencode server started at $BASE_URL (dir: $DIR, dialect: $RESOLVED_API)"
    [ -n "$SERVE_PASSWORD" ] && echo "auth:     ${SERVER_USERNAME} (address-keyed credential)"
    echo "log: $SERVE_LOG"
    exit 0
  fi
  [ "$_src" -eq 2 ] && exit 2
  echo "error: server did not come up within ~15s." >&2
  [ -n "$SERVE_LOG" ] && tail -5 "$SERVE_LOG" >&2 2>/dev/null || true
  exit 6
fi

# --stop/--restart are serve-only.
if { [ -n "$STOP" ] || [ -n "$RESTART" ]; } && [ "$MODE" != "serve" ]; then
  echo "error: --stop and --restart are only valid for 'serve'" >&2; exit 2
fi

# ---- sessions ----------------------------------------------------------------
if [ "$MODE" = "sessions" ]; then
  require_server
  # Rendering (and dialect differences) live in oc-api; see COMPATIBILITY.md.
  _sessargs=( sessions --server "$BASE_URL" --limit "$TAIL" )
  [ -n "$FORMAT" ] && _sessargs+=( --json )
  oc_api "${_sessargs[@]}" || exit $?
  exit 0
fi

# ---- history -----------------------------------------------------------------
if [ "$MODE" = "history" ]; then
  require_server
  SID="${MSG_PARTS[0]:-}"
  [ -n "$TASK_ID" ] && { resolve_task_context; }
  if [ -z "$SID" ]; then
    echo "error: history needs a <sessionID> (see: $(basename "$0") sessions)" >&2
    exit 2
  fi
  # Rendering/filtering (and dialect differences) live in oc-api.
  _hargs=( history --server "$BASE_URL" --session "$SID" --dir "$DIR" )
  [ -n "$TAIL_SET" ] && _hargs+=( --tail "$TAIL" )
  [ -n "$TURNS" ] && _hargs+=( --turns "$TURNS" )
  [ -n "$SINCE" ] && _hargs+=( --since "$SINCE" )
  oc_api "${_hargs[@]}" || exit $?
  exit 0
fi

# ---- status ------------------------------------------------------------------
if [ "$MODE" = "status" ]; then
  require_server
  # --follow: re-poll (this same status, minus --follow) every few seconds,
  # printing only when the output changes. With a <sessionID> it stops when the
  # session goes idle; otherwise (or on a still-working session) it runs until
  # --timeout (default 300s; 0 = unbounded) or Ctrl-C.
  if [ -n "$FOLLOW" ] && [ -z "${OPENCODE_STATUS_ONCE:-}" ]; then
    _once=(); for _a in "${ORIG_ARGS[@]}"; do [ "$_a" = "--follow" ] || _once+=("$_a"); done
    _deadline=$(( $(date +%s) + FOLLOW_TIMEOUT )); _prev=""; _api="$(resolve_api)"
    # For the v2 event gate: the session this follow watches (positional id, or
    # resolved from --task). Missing targets simply widen the gate to "any
    # change", which still converges via the timeout.
    _wtsid="${MSG_PARTS[0]:-}"
    if [ -z "$_wtsid" ] && [ -n "${TASK_ID:-}" ]; then
      _orch="${ORCHESTRATION_ROOT:-$SCRIPT_DIR}"
      if [ -z "$ORCHESTRATION_ROOT" ] && [ ! -f "$_orch/agent-status.mjs" ] && [ "$SERVER_IS_REMOTE" != "1" ]; then _orch="$DIR/scripts"; fi
      if [ -f "$_orch/agent-status.mjs" ]; then
        _wtsid="$(node "$_orch/agent-status.mjs" --from "$DIR" --worktree-root "${WORKTREE_ROOT:-}" --server "$BASE_URL" --task "$TASK_ID" --json 2>/dev/null \
          | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{try{const r=JSON.parse(d)[0];process.stdout.write(r?.sessionId||"")}catch(e){}})')" || _wtsid=""
      fi
    fi
    while :; do
      _rc=0
      _out="$(OPENCODE_STATUS_ONCE=1 bash "$0" "${_once[@]}" 2>&1)" || _rc=$?
      # Ages tick every poll ("updated:" line; "N ago" column in the all-sessions
      # list); strip them so only real changes trigger a reprint.
      _cmp="$(printf '%s\n' "$_out" | grep -v '^updated: ' | sed -E 's/ +([0-9]+[hms] ?)+ ago//; s/· *([0-9]+[hms] ?)+//')"
      if [ "$_cmp" != "$_prev" ]; then printf '%s\n' "$_out"; _prev="$_cmp"; fi
      [ "$_rc" -ne 0 ] && exit "$_rc"
      # Terminal states stop the watch: idle (clean finish) plus failed,
      # interrupted, and stopped (no active turn, but not success). initializing and
      # pending keep polling — a fresh worker must not be mistaken for done.
      if [ -n "${MSG_PARTS[0]:-}${TASK_ID:-}" ] && printf '%s\n' "$_out" | grep -Eq '^state: *(idle|failed|interrupted|stopped)'; then exit 0; fi
      if [ "$FOLLOW_TIMEOUT" != "0" ] && [ "$(date +%s)" -ge "$_deadline" ]; then
        echo "(timeout after ${FOLLOW_TIMEOUT}s — still following stopped; re-run to continue)" >&2; exit 0
      fi
      if [ "$_api" = "v2" ]; then
        # Event-driven gate (see oc-api watch): exit 0 = idle, 10 = changed,
        # 3 = timeout, 7 = stream/server lost (fall back to polling).
        _wtimeout=0
        if [ "$FOLLOW_TIMEOUT" != "0" ]; then
          _wtimeout=$(( _deadline - $(date +%s) ))
          if [ "$_wtimeout" -le 0 ]; then
            echo "(timeout after ${FOLLOW_TIMEOUT}s — still following stopped; re-run to continue)" >&2; exit 0
          fi
        fi
        _wargs=( watch --server "$BASE_URL" --timeout "$_wtimeout" )
        [ -n "$_wtsid" ] && _wargs+=( --session "$_wtsid" )
        _wrc=0
        oc_api "${_wargs[@]}" >/dev/null 2>&1 || _wrc=$?
        case "$_wrc" in
          0|10) continue ;;
          3) echo "(timeout after ${FOLLOW_TIMEOUT}s — still following stopped; re-run to continue)" >&2; exit 0 ;;
          7) sleep 3 ;;
          *) sleep 3 ;;
        esac
      else
        sleep 3
      fi
    done
  fi
  # Rendering (and every dialect difference) lives in oc-api; see
  # COMPATIBILITY.md. Single sessions and the all-sessions summary share one
  # normalized state computation there.
  SID="${MSG_PARTS[0]:-}"
  [ -n "$TASK_ID" ] && { resolve_task_context; }
  _sargs=( status --server "$BASE_URL" --limit "$TAIL" --tool-name "$(basename "$0")" --dir "$DIR" )
  [ -n "$SID" ] && _sargs+=( --session "$SID" )
  oc_api "${_sargs[@]}" || exit $?
  exit 0
fi

# ---- completion loops (shared by run modes and send) --------------------------
# Two wait loops over a session's message stream. Run modes use them for
# --follow / --background; send uses the SAME loops for its delivery modes
# (--wait/--background select await_turn, the default is follow_turn) instead of
# a hard-capped synchronous POST. ONE copy of each loop. $2 is the message count
# that proves the turn finished: a fresh run-mode session reaches 2 (user prompt
# + assistant reply); an EXISTING send session must count past its pre-submit
# total (precount + 2), or the loop could break on the session's OLD idle state
# the instant after submit and print a stale reply.
# emit_heartbeat <state> <msgs> <idle-secs> [detail] — the recurring ~30s status
# line. The one-time banner already names $MODE and $SID, so this line omits
# them: a tailed background log stays short, and the fields that change (state,
# message count, idle seconds, running tool or parked ask) keep a stable order.
emit_heartbeat() {
  local state="$1" n="$2" idle="$3" detail="${4:-}"
  local msg="$state · ${n} msgs · ${idle}s idle"
  [ -n "$detail" ] && msg="$msg · $detail"
  printf '%s\n' "$msg" >&2
}
# nudge_hint — the recover-a-stuck-turn command appended to PARKED/STALLED
# diagnostics. `send --steer` injects into the running turn, and the server
# accepts it for ANY session id — including subagent sessions, which are
# otherwise not meant to be messaged. It recovers the turn in place instead of
# aborting and redoing it. Reads $SID from the calling loop (bash dynamic scope).
nudge_hint() {
  # steer is a v2 delivery mode; v1 has no equivalent, so do not point at a
  # command that will refuse to run.
  if [ "$(resolve_api)" = "v2" ]; then
    printf '%s' "nudge: $(basename "$0") send $SID \"<message>\" --steer"
  else
    printf '%s' "recover: v1 has no steer; abort if it never finishes"
  fi
}
follow_turn() {  # $1=SID $2=min-msgs-for-done (default 2) $3=after-message-id(optional); always exits (0)
  local SID="$1" minmsgs="${2:-2}"
  # v2 follows the event stream in oc-api (WebSocket/SSE wakeups, live text);
  # the polling loop below is the v1 path. A bounded follow that times out
  # leaves the turn running, so exit 0 like v1. $3 is the `send` baseline: the
  # newest message that existed BEFORE the submit, which must not count as the
  # turn we are waiting for.
  if [ "$(resolve_api)" = "v2" ]; then
    local _rc=0
    local _fargs=( follow --server "$BASE_URL" --session "$SID" --dir "$DIR"
      --timeout "$FOLLOW_TIMEOUT" --mode "$MODE" )
    [ -n "${3:-}" ] && _fargs+=( --after "$3" )
    # A bounded follow that times out (3) exits 0: the turn is left running,
    # matching v1. Capture the status with `||` so `set -e` does not abort on
    # the (expected) non-zero code before the mapping below.
    oc_api "${_fargs[@]}" || _rc=$?
    [ "$_rc" -eq 3 ] && exit 0
    exit "$_rc"
  fi
  local deadline last_beat now n st fails line tp ts qh ask prev_ask=""
  local mx prev_mx last_change askid askrest
  echo "[$MODE] session $SID started; following (timeout ${FOLLOW_TIMEOUT}s)…" >&2
  deadline=$(( $(date +%s) + FOLLOW_TIMEOUT ))
  last_beat=0; fails=0; prev_mx=""; last_change=$(date +%s)
  while :; do
    line="$(curl -sf -m 10 ${CURL_AUTH[@]:+"${CURL_AUTH[@]}"} "$BASE_URL/session/$SID/message" \
      | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const a=JSON.parse(d);const l=a[a.length-1]?.info;const w=l&&l.role==="assistant"&&!(l.time&&l.time.completed);let mx=0;for(const m of a){const t=m.info&&m.info.time;if(t)for(const k in t){const v=t[k];if(typeof v==="number"&&v>mx)mx=v;}}let tp="-",ts=0,qh="-";if(w){const parts=(a[a.length-1]?.parts)||[];for(let i=parts.length-1;i>=0;i--){const p=parts[i];if(p.type==="tool"&&p.state?.status==="running"&&!p.state?.time?.end){tp=p.tool||"-";ts=p.state?.time?.start||0;const q=(p.state?.input||{}).questions;if(q&&q[0])qh=(q[0].header||q[0].question||"").replace(/ /g,"_").slice(0,40)||"-";break;}}}process.stdout.write(a.length+" "+(w?"working":"idle")+" "+mx+" "+tp+" "+ts+" "+qh+"\n")});' 2>/dev/null)" || line=""
    if [ -z "$line" ]; then
      # dead server: fail fast like await_turn (exit 7) instead of spinning
      # silently to the deadline looking hung.
      fails=$((fails+1))
      if [ "$fails" -ge 20 ]; then
        echo "[$MODE] server unreachable for ~40s; giving up on $SID (may still be running server-side)." >&2
        exit 7
      fi
      sleep 2; continue
    fi
    fails=0
    read -r n st mx tp ts qh <<<"$line" || true
    tp="${tp:--}"; qh="${qh:--}"
    [ "${n:-0}" -ge "$minmsgs" ] && [ "$st" = "idle" ] && break
    now=$(date +%s)
    # reset the stall/idle clock whenever the newest timestamp moves
    if [ "${mx:-0}" != "${prev_mx:-}" ]; then prev_mx="${mx:-0}"; last_change=$now; fi
    # Per-iteration ask polling while the turn works: announce a parked
    # permission/question the MOMENT it appears (transition detection), not at
    # the next 30s heartbeat. pending_ask falls back to the durable
    # message-stream signal when the in-memory queues are empty/lost.
    ask=""
    if [ "$st" = "working" ]; then ask="$(pending_ask "$SID" "$tp" "$ts" "$qh")"; fi
    if [ -n "$ask" ] && [ "$ask" != "$prev_ask" ]; then
      echo "[$MODE] $SID PARKED on an ask (request $ask)" >&2
      echo "        approve: $(basename "$0") allow <requestID> [--always]   |   abort: $(basename "$0") abort $SID   |   $(nudge_hint)" >&2
      prev_ask="$ask"; last_beat=$now
    elif [ -z "$ask" ] && [ -n "$prev_ask" ]; then
      echo "[$MODE] $SID ask resolved — resuming." >&2
      prev_ask=""; last_beat=$now
    fi
    # Heartbeat every ~30s REGARDLESS of state — an idle-but-not-done wait
    # (submit still landing, or a slow server) used to be silent and read as
    # hung. emit_heartbeat drops the mode/SID the banner already printed; while
    # parked it repeats the ask, while working it names the tool that has been
    # running longest. Follow has no stall guard.
    if [ $(( now - last_beat )) -ge 30 ]; then
      if [ -n "$ask" ]; then
        askid="${ask%% *}"; askrest="${ask#* }"; [ "$askrest" = "$askid" ] && askrest=""
        emit_heartbeat "parked on ask [$askid]" "${n:-0}" "$(( now - last_change ))" "$askrest"
      elif [ "$st" = "working" ]; then
        if [ "$tp" != "-" ]; then
          emit_heartbeat working "${n:-0}" "$(( now - last_change ))" "tool $tp $(( now - ${ts:-0}/1000 ))s"
        else
          emit_heartbeat working "${n:-0}" "$(( now - last_change ))"
        fi
      else
        emit_heartbeat waiting "${n:-0}" "$(( now - last_change ))"
      fi
      last_beat=$now
    fi
    if [ "$now" -ge "$deadline" ]; then
      if [ -n "$ask" ]; then
        echo "[$MODE] session $SID still running after ${FOLLOW_TIMEOUT}s (parked on an ask: $ask)." >&2
        echo "approve: $(basename "$0") allow <requestID> [--always]   |   abort: $(basename "$0") abort $SID   |   $(nudge_hint)" >&2
      else
        echo "[$MODE] session $SID still running after ${FOLLOW_TIMEOUT}s." >&2
        echo "watch: $(basename "$0") status $SID | $(basename "$0") history $SID --turns 1 | $(basename "$0") abort $SID" >&2
      fi
      exit 0
    fi
    sleep 1.5
  done
  curl -sf -m 15 ${CURL_AUTH[@]:+"${CURL_AUTH[@]}"} "$BASE_URL/session/$SID/message" \
    | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{let a;try{a=JSON.parse(d)}catch(ex){console.error("error: invalid response from server ("+ex.message+")");process.exit(1);}const asst=a.filter(m=>m.info?.role==="assistant");const last=asst[asst.length-1];const e=last?.info?.error;if(e){console.error("ERROR "+(e.data?.statusCode||"")+" "+(e.data?.message||e.name||""));process.exit(1);}const t=(last?.parts||[]).filter(p=>p.type==="text"&&p.text).map(p=>p.text).join("\n").trim();console.log(t);});'
  echo "(session: $SID)" >&2
  exit 0
}

# ---- --background/--wait: block to COMPLETION, print distilled result, then EXIT ----
# Unlike follow_turn (bounded, then leaves it running), await_turn lives exactly
# as long as the turn: it exits 0 the moment the turn completes. Launch it as a
# background task and the caller is re-invoked on that exit — wake-on-complete.
# Exit codes: 3 = backstop timeout (still running server-side), 7 = server
# unreachable, 8 = stall (hung turn / parked ask).
await_turn() {  # $1=SID $2=min-msgs-for-done (default 2) $3=after-message-id(optional); always exits
  local SID="$1" minmsgs="${2:-2}"
  # v2 delegates the whole blocking wait to oc-api: same banner, heartbeats,
  # ask announcements, stall guard, distilled reply, and exit codes (0 done,
  # 3 timeout, 7 unreachable, 8 stall). The loop below is the v1 path. $3 is
  # the `send` baseline (see follow_turn).
  if [ "$(resolve_api)" = "v2" ]; then
    echo "[$MODE] session $SID started in the background; waiting for completion (stall guard ${STALL_SECS}s)…" >&2
    local _wargs=( wait --server "$BASE_URL" --session "$SID" --dir "$DIR"
      --timeout "$FOLLOW_TIMEOUT" --stall "$STALL_SECS" --min-messages "$minmsgs"
      --tool-name "$(basename "$0")" --mode "$MODE" )
    [ -n "${3:-}" ] && _wargs+=( --after "$3" )
    local _wrc=0
    oc_api "${_wargs[@]}" || _wrc=$?
    exit "$_wrc"
  fi
  local unbounded deadline fails prev_mx last_change last_beat now line n st he mx
  local tp ts qh ask prev_ask=""
  local askid askrest
  local sinfo qdir sbody got=""
  echo "[$MODE] session $SID started in the background; waiting for completion (stall guard ${STALL_SECS}s)…" >&2
  unbounded=0; [ "$FOLLOW_TIMEOUT" = "0" ] && unbounded=1
  deadline=$(( $(date +%s) + FOLLOW_TIMEOUT ))
  fails=0
  # Progress/stall tracking: `mx` is the newest message timestamp the server
  # reports; while it advances the turn is doing work. If it freezes for
  # STALL_SECS we bail (hung turn). A throttled heartbeat to stderr every ~30s
  # makes a backgrounded run tailable instead of silent.
  prev_mx=""; last_change=$(date +%s); last_beat=0
  while :; do
    line="$(curl -sf -m 10 ${CURL_AUTH[@]:+"${CURL_AUTH[@]}"} "$BASE_URL/session/$SID/message" \
      | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{try{const a=JSON.parse(d);const l=a[a.length-1]&&a[a.length-1].info;const w=l&&l.role==="assistant"&&!(l.time&&l.time.completed);const e=(l&&l.role==="assistant"&&l.error)?1:0;let mx=0;for(const m of a){const t=m.info&&m.info.time;if(t)for(const k in t){const v=t[k];if(typeof v==="number"&&v>mx)mx=v;}}let tp="-",ts=0,qh="-";if(w){const parts=(a[a.length-1]?.parts)||[];for(let i=parts.length-1;i>=0;i--){const p=parts[i];if(p.type==="tool"&&p.state?.status==="running"&&!p.state?.time?.end){tp=p.tool||"-";ts=p.state?.time?.start||0;const q=(p.state?.input||{}).questions;if(q&&q[0])qh=(q[0].header||q[0].question||"").replace(/ /g,"_").slice(0,40)||"-";break;}}}process.stdout.write(a.length+" "+(w?"working":"idle")+" "+e+" "+mx+" "+tp+" "+ts+" "+qh+"\n")}catch(x){process.exit(1)}})' 2>/dev/null)" || line=""
    if [ -z "$line" ]; then
      fails=$((fails+1))
      if [ "$fails" -ge 20 ]; then
        echo "[$MODE] server unreachable for ~40s; giving up on $SID (may still be running server-side)." >&2
        exit 7
      fi
      sleep 2; continue
    fi
    fails=0
    read -r n st he mx tp ts qh <<<"$line" || true
    tp="${tp:--}"; qh="${qh:--}"
    [ "${he:-0}" = "1" ] && break
    { [ "${n:-0}" -ge "$minmsgs" ] && [ "$st" = "idle" ]; } && break
    now=$(date +%s)
    # reset the stall clock whenever the newest timestamp moves
    if [ "${mx:-0}" != "${prev_mx:-}" ]; then prev_mx="${mx:-0}"; last_change=$now; fi
    # Per-iteration ask polling while the turn works: announce a parked
    # permission/question the MOMENT it appears (transition detection), not at
    # the next 30s heartbeat. pending_ask falls back to the durable
    # message-stream signal when the in-memory queues are empty/lost.
    ask=""
    if [ "$st" = "working" ]; then ask="$(pending_ask "$SID" "$tp" "$ts" "$qh")"; fi
    if [ -n "$ask" ] && [ "$ask" != "$prev_ask" ]; then
      echo "[$MODE] $SID PARKED on an ask (request $ask)" >&2
      echo "        approve: $(basename "$0") allow <requestID> [--always]   |   abort: $(basename "$0") abort $SID   |   $(nudge_hint)" >&2
      prev_ask="$ask"; last_beat=$now
    elif [ -z "$ask" ] && [ -n "$prev_ask" ]; then
      echo "[$MODE] $SID ask resolved — resuming." >&2
      prev_ask=""; last_beat=$now
    fi
    # Heartbeat every ~30s REGARDLESS of state — an idle-but-not-done wait
    # (submit still landing, or a slow server) used to be silent and read as
    # hung. emit_heartbeat drops the mode/SID the banner already printed; while
    # parked it repeats the ask, while working it names the tool that has been
    # running longest. The stall guard still governs hung turns.
    if [ $(( now - last_beat )) -ge 30 ]; then
      if [ -n "$ask" ]; then
        askid="${ask%% *}"; askrest="${ask#* }"; [ "$askrest" = "$askid" ] && askrest=""
        emit_heartbeat "parked on ask [$askid]" "${n:-0}" "$(( now - last_change ))" "$askrest"
      elif [ "$st" = "working" ]; then
        if [ "$tp" != "-" ]; then
          emit_heartbeat working "${n:-0}" "$(( now - last_change ))" "tool $tp $(( now - ${ts:-0}/1000 ))s"
        else
          emit_heartbeat working "${n:-0}" "$(( now - last_change ))"
        fi
      else
        emit_heartbeat waiting "${n:-0}" "$(( now - last_change ))"
      fi
      last_beat=$now
    fi
    # stall bail: newest timestamp frozen for STALL_SECS → hung turn. Name the
    # parked-ask case explicitly — it is NOT hung, just waiting on a human.
    if [ "${STALL_SECS:-0}" -gt 0 ] && [ $(( now - last_change )) -ge "$STALL_SECS" ]; then
      if [ -n "$ask" ]; then
        echo "[$MODE] session $SID STALLED: parked on an ask for ${STALL_SECS}s (request $ask)." >&2
        echo "approve: $(basename "$0") allow <requestID> [--always]   |   abort: $(basename "$0") abort $SID   |   $(nudge_hint)" >&2
      else
        echo "[$MODE] session $SID STALLED: no activity for ${STALL_SECS}s (likely a hung turn); giving up." >&2
        echo "watch: $(basename "$0") status $SID   |   abort: $(basename "$0") abort $SID   |   $(nudge_hint)" >&2
      fi
      exit 8
    fi
    if [ "$unbounded" -eq 0 ] && [ "$now" -ge "$deadline" ]; then
      if [ -n "$ask" ]; then
        echo "[$MODE] session $SID still running after ${FOLLOW_TIMEOUT}s (parked on an ask: $ask)." >&2
        echo "approve: $(basename "$0") allow <requestID> [--always]   |   abort: $(basename "$0") abort $SID   |   $(nudge_hint)" >&2
      else
        echo "[$MODE] session $SID still running after ${FOLLOW_TIMEOUT}s; exiting non-zero (still running server-side)." >&2
        echo "watch: $(basename "$0") status $SID" >&2
      fi
      exit 3
    fi
    sleep 2
  done

  # default distilled output: the final assistant message (reviews/plans are already tight)
  curl -sf -m 15 ${CURL_AUTH[@]:+"${CURL_AUTH[@]}"} "$BASE_URL/session/$SID/message" \
    | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{let a;try{a=JSON.parse(d)}catch(ex){console.error("error: invalid response from server ("+ex.message+")");process.exit(1);}const asst=a.filter(m=>m.info?.role==="assistant");const last=asst[asst.length-1];const e=last?.info?.error;if(e){console.error("ERROR "+(e.data?.statusCode||"")+" "+(e.data?.message||e.name||""));process.exit(1);}const t=(last?.parts||[]).filter(p=>p.type==="text"&&p.text).map(p=>p.text).join("\n").trim();console.log(t);});'
  echo "(session: $SID)" >&2
  exit 0
}

# ---- send --------------------------------------------------------------------
if [ "$MODE" = "send" ]; then
  require_server
  _send_api="$(resolve_api)"
  SID="${MSG_PARTS[0]:-}"
  [ -n "$TASK_ID" ] && { resolve_task_context; }
  [ -z "$SID" ] && { echo "error: send needs a <sessionID> and a message (positional or --prompt-file <path>)" >&2; exit 2; }
  # The positional message (if any) was already converted to --prompt-file by
  # the re-exec at the top of this script, so the message text never stays in
  # this process's argv for the run.
  [ -n "$PROMPT_FILE" ] || { echo "error: send needs a message after the sessionID (or --prompt-file <path>)" >&2; exit 2; }
  [ -r "$PROMPT_FILE" ] || { echo "error: --prompt-file not readable: $PROMPT_FILE" >&2; exit 2; }
  MSG="$(cat "$PROMPT_FILE")"
  [ -n "$MSG" ] && MSG="$MSG

(This message is also saved at $PROMPT_FILE — re-read that file if your context gets pruned.)"
  [ -z "$MSG" ] && { echo "error: prompt file is empty: $PROMPT_FILE" >&2; exit 2; }
  msgfile="$(mktemp "${TMPDIR:-/tmp}/opencode-msg.XXXXXX")"
  trap 'rm -f "$msgfile"' EXIT
  printf '%s' "$MSG" > "$msgfile"
  if [ -n "$STEER" ] || [ -n "$QUEUE" ]; then
    delivery="steer"; [ -n "$QUEUE" ] && delivery="queue"
    # delivery:"steer"|"queue" is a v2 capability (POST /api/session/{id}/prompt).
    # The v1 API has no equivalent, so refuse instead of posting to a route
    # that does not exist.
    if [ "$_send_api" != "v2" ]; then
      echo "error: --$delivery requires a v2 server (the v1 API has no delivery field)." >&2
      echo "  v1 supports the default submit+wait path; use that, or point at a v2 server." >&2
      exit 2
    fi
    # The delivery request schema has no model/agent field: the running turn
    # keeps its session configuration. Warn rather than silently drop them.
    if [ -n "$MODEL" ] || [ -n "$VARIANT" ] || [ -n "$AGENT" ]; then
      echo "warning: --model/--effort/--agent have no effect with --steer/--queue (the $delivery API has no model field); the turn runs on the session's configured model" >&2
    fi
    oc_api submit --server "$BASE_URL" --session "$SID" --dir "$DIR" \
      --prompt-file "$msgfile" --delivery "$delivery" \
      || { echo "error: could not admit $delivery message to $SID" >&2; exit 5; }
    echo "(poll with: $(basename "$0") status $SID   /   history $SID --turns 1)"
  else
    # Default delivery (and --wait/--background/--follow): async submit, then
    # the shared completion loop. --wait/--background select await_turn (24h
    # backstop, stall guard, parked-permission heartbeat, exit codes 3/7/8);
    # the default is follow_turn (300s bounded, exits 0 on timeout and leaves
    # the turn running, matching --follow).
    #
    # Baseline: an existing session is already idle with history, so the loop
    # must distinguish the new turn from the OLD one. v1 uses a pre-submit
    # message count (break at precount+2); v2 captures the newest message id
    # and ignores everything up to and including it (--after), which survives
    # the paged v2 transcript window.
    if [ "$_send_api" = "v2" ]; then
      baseline="$(oc_api last --server "$BASE_URL" --session "$SID" --dir "$DIR" 2>/dev/null || true)"
    else
      precount="$(curl -sf -m 10 ${CURL_AUTH[@]:+"${CURL_AUTH[@]}"} "$BASE_URL/session/$SID/message?$DIR_Q" 2>/dev/null \
        | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{try{process.stdout.write(String(JSON.parse(d).length))}catch(e){process.stdout.write("0")}});')"
      precount="${precount:-0}"
    fi
    oc_submit_async "$SID" "$msgfile" "$AGENT" "$MODEL" "$VARIANT" "${baseline:-}" || { echo "error: could not submit message to $SID" >&2; exit 5; }
    if [ "$_send_api" = "v2" ]; then
      if [ -n "$AWAIT" ]; then
        await_turn "$SID" 2 "$baseline"
      else
        follow_turn "$SID" 2 "$baseline"
      fi
    else
      if [ -n "$AWAIT" ]; then
        await_turn "$SID" "$((precount + 2))"
      else
        follow_turn "$SID" "$((precount + 2))"
      fi
    fi
    exit 0
  fi
  exit 0
fi

# ---- teardown ----------------------------------------------------------------
# Delegates to agent-cleanup.mjs --teardown: lists leftover files (with a short
# preview), removes the worktree, and deletes the session's database rows.
run_teardown() {  # $1=taskID [extra agent-cleanup args...]
  local task="$1"; shift
  local orch="${ORCHESTRATION_ROOT:-$SCRIPT_DIR}"
  if [ -z "$ORCHESTRATION_ROOT" ] && [ ! -f "$orch/agent-cleanup.mjs" ] && [ "$SERVER_IS_REMOTE" != "1" ]; then orch="$DIR/scripts"; fi
  [ -f "$orch/agent-cleanup.mjs" ] || { echo "error: cleanup helper not found: $orch/agent-cleanup.mjs" >&2; return 5; }
  local cargs=( --task "$task" --from "$DIR" --teardown )
  cargs+=( --server "$BASE_URL" )
  [ -n "$WORKTREE_ROOT" ] && cargs+=( --worktree-root "$WORKTREE_ROOT" )
  [ -n "$FORMAT" ] && cargs+=( --json )
  OPENCODE_PASSWORD="${SERVE_PASSWORD:-}" OPENCODE_SERVER_PASSWORD="${SERVE_PASSWORD:-}" \
  OPENCODE_SERVER_USERNAME="${SERVER_USERNAME:-opencode}" \
    node "$orch/agent-cleanup.mjs" "${cargs[@]}" "$@"
}

if [ "$MODE" = "teardown" ]; then
  if [ -n "$TEARDOWN_SESSION" ]; then
    [ -z "$TASK_ID" ] && [ "${#MSG_PARTS[@]}" -eq 0 ] || {
      echo "error: teardown takes --task or --session, not both" >&2; exit 2;
    }
    require_server
    # No worker record means no worktree to remove: the native server delete is
    # the whole operation. It also interrupts a running turn and cascades to
    # child sessions. Only scope the delete when the caller supplied --dir;
    # otherwise oc-api looks the session up and uses its recorded directory.
    _dargs=( delete --server "$BASE_URL" --session "$TEARDOWN_SESSION" )
    [ -n "$DIR_SET" ] && _dargs+=( --dir "$DIR" )
    oc_api "${_dargs[@]}" || exit $?
    exit 0
  fi
  TASK_ID="${TASK_ID:-${MSG_PARTS[0]:-}}"
  [ -n "$TASK_ID" ] || { echo "error: teardown needs --task <taskID> (or --session <sessionID>)" >&2; exit 2; }
  extra=()
  [ -n "$TEARDOWN_FORCE" ] && extra+=( --force )
  # ${extra[@]:+…}: an empty array trips set -u on macOS bash 3.2.
  run_teardown "$TASK_ID" ${extra[@]:+"${extra[@]}"} || exit $?
  exit 0
fi

# ---- abort -------------------------------------------------------------------
if [ "$MODE" = "abort" ]; then
  require_server
  SID="${MSG_PARTS[0]:-}"
  [ -n "$TASK_ID" ] && { resolve_task_context; }
  [ -z "$SID" ] && { echo "error: abort needs a <sessionID>" >&2; exit 2; }
  # v1 aborts through /session/{id}/abort; v2 interrupts through
  # /api/session/{id}/interrupt (the adapter owns the difference).
  if oc_api interrupt --server "$BASE_URL" --session "$SID" --dir "$DIR" >/dev/null 2>&1; then
    echo "aborted in-progress turn for $SID"
  else
    echo "error: abort failed (session not found or nothing running)" >&2; exit 5
  fi
  exit 0
fi

# ---- permissions --------------------------------------------------------------
# List pending permission requests held by the server. A turn that reads WORKING
# but frozen (see `status`) is usually parked on one of these — an
# `external_directory`/`bash` ask on a headless server no TUI ever answered.
if [ "$MODE" = "permissions" ]; then
  require_server
  if [ "$(resolve_api)" = "v2" ]; then
    oc_api permissions --server "$BASE_URL" --dir "$DIR" --tool-name "$(basename "$0")" || exit $?
    exit 0
  fi
  all_asks /permission 10 \
    | node -e '
      let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{
        let a;try{a=JSON.parse(d)}catch(e){console.error("bad JSON from server");process.exit(1)}
        if(!Array.isArray(a)){console.error("unexpected response");process.exit(1)}
        if(a.length===0){console.log("no pending permission requests");process.exit(0)}
        for(const p of a){
          console.log(p.id);
          console.log("  permission: "+(p.permission||"?"));
          console.log("  patterns:   "+((p.patterns||[]).join(" ")||"(none)"));
          console.log("  session:    "+(p.sessionID||"?"));
          if(p.tool) console.log("  tool:       "+(typeof p.tool==="string"?p.tool:(p.tool.callID||JSON.stringify(p.tool))));
          if(p.metadata&&p.metadata.command) console.log("  command:    "+String(p.metadata.command).slice(0,200));
          if(p.metadata&&p.metadata.title) console.log("  title:      "+p.metadata.title);
          console.log("");
        }
        console.log("approve with: opencode-dispatch.sh allow <requestID> [--always]");
      });'
  exit 0
fi

# ---- allow --------------------------------------------------------------------
# Approve a pending permission request (ids come from `permissions`). Default
# replies "once" (this request only); --always also remembers the pattern for
# the session, so covered asks auto-resolve without a prompt. Approvals are
# in-memory only — they do not survive a server restart (config is the durable
# fix). The blocked turn resumes if its session is still active.
if [ "$MODE" = "allow" ]; then
  require_server
  RID="${MSG_PARTS[0]:-}"
  [ -z "$RID" ] && { echo "error: allow needs a <requestID> (see: $(basename "$0") permissions)" >&2; exit 2; }
  if [ "$(resolve_api)" = "v2" ]; then
    _aargs=( allow --server "$BASE_URL" --dir "$DIR" --request "$RID" --tool-name "$(basename "$0")" )
    [ -n "$ALWAYS" ] && _aargs+=( --always )
    oc_api "${_aargs[@]}" || exit $?
    exit 0
  fi
  REPLY="once"; [ -n "$ALWAYS" ] && REPLY="always"
  RBODY="$(mktemp)"; trap 'rm -f "$RBODY"' EXIT
  # The reply is routed per directory like the queue: a bare POST 404s for an
  # ask whose session lives in another directory, so look up the ask's session
  # directory and reply there first, then fall back to the bare POST.
  ASK_DIR="$(all_asks /permission 5 | RID="$RID" BASE_URL="$BASE_URL" AUTH_B64="$([ -n "${SERVE_PASSWORD:-}" ] && printf '%s' "${SERVER_USERNAME}:${SERVE_PASSWORD}" | base64)" node -e '
    let d="";process.stdin.on("data",c=>d+=c).on("end",async()=>{try{
      const p=JSON.parse(d).find(x=>x.id===process.env.RID);if(!p)return;
      const h=process.env.AUTH_B64?{authorization:"Basic "+process.env.AUTH_B64}:{};
      const r=await fetch(process.env.BASE_URL+"/session/"+p.sessionID,{headers:h,signal:AbortSignal.timeout(5000)});
      process.stdout.write((await r.json()).directory||"");}catch(e){}});' 2>/dev/null || true)"
  CODE="000"
  for q in ${ASK_DIR:+"?directory=$(printf '%s' "$ASK_DIR" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>process.stdout.write(encodeURIComponent(d)))')"} ""; do
    CODE="$(REPLY="$REPLY" node -e 'process.stdout.write(JSON.stringify({reply:process.env.REPLY}));' \
      | curl -s -m 10 ${CURL_AUTH[@]:+"${CURL_AUTH[@]}"} -X POST "$BASE_URL/permission/$RID/reply$q" \
          -H 'content-type: application/json' --data-binary @- -o "$RBODY" -w '%{http_code}' 2>/dev/null)" || CODE="000"
    case "$CODE" in 2??) break ;; esac
  done
  case "$CODE" in 2??) ;; *)
    echo "error: reply to $RID failed (HTTP $CODE) at $BASE_URL" >&2
    [ -s "$RBODY" ] && echo "  server said: $(head -c 300 "$RBODY")" >&2
    if [ "$CODE" = "000" ]; then
      echo "  server unreachable or timed out" >&2
    else
      pending="$(all_asks /permission 5 | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{try{for(const p of JSON.parse(d))console.log("    "+p.id+"  "+p.permission+" "+(p.patterns||[]).join(" ")+"  ("+p.sessionID+")")}catch(e){}})')"
      if printf '%s\n' "$pending" | grep -q "$RID"; then
        echo "  the request is still pending, so the reply itself was rejected (see server message above)" >&2
      else
        echo "  $RID is not in the pending queue: already answered, its session was aborted/finished, or the server restarted (asks are in-memory)." >&2
        echo "  check the session with: $(basename "$0") status <sessionID>" >&2
      fi
      if [ -n "$pending" ]; then echo "  pending asks:" >&2; printf '%s\n' "$pending" >&2
      else echo "  no pending asks on this server (server: ${SERVER_NAME:-default}; try --server <name> / --port <N> if the session is on another)" >&2; fi
    fi
    exit 5 ;;
  esac
  echo "allowed $RID ($REPLY)"
  exit 0
fi

# ---- run modes (review|plan|ask|task|bulk) -----------------------------------
# DEFAULT: server-backed + async (observable via status/history, killable via
# abort). Opt into a one-shot, non-server, blocking run with --direct.
# The message comes from --prompt-file, or from positional prompt text that the
# re-exec at the top of this script already converted to a prompt file — so the
# prompt never sits in this process's argv for the run, and a pruned session
# context can always re-read the file.
MSG=""
if [ -n "$PROMPT_FILE" ]; then
  [ -r "$PROMPT_FILE" ] || { echo "error: --prompt-file not readable: $PROMPT_FILE" >&2; exit 2; }
  MSG="$(cat "$PROMPT_FILE")"
fi
# review may run with no message (default intro); every other run mode needs one.
if [ "$MODE" != "review" ] && [ -z "$MSG" ]; then
  echo "error: $MODE needs a prompt (positional text or --prompt-file <path>)" >&2; exit 2
fi

case "$MODE" in
  review)    AGENT_DEF="review" ;;
  plan|ask)  AGENT_DEF="plan" ;;
  task|bulk) AGENT_DEF="auto" ;;
  *) echo "unknown mode: $MODE" >&2; exit 2 ;;
esac
AGENT_USE="${AGENT:-$AGENT_DEF}"
if [ "$MODE" = "review" ] && [ "$SERVER_IS_REMOTE" = "1" ] && [ -z "$AGENT" ]; then
  # The bundled review agent is read-only and denies bash, while remote review
  # needs git/gh on the server. Session permissions below keep edits denied.
  AGENT_USE="auto"
fi

# v2 leaves a newly created session's model empty; the turn then falls back to
# the server default instead of the agent's configured model. Resolve the
# selected agent's effective model from opencode.json (through the client's own
# normalized `debug config`) and send it explicitly. An explicit --model /
# OPENCODE_DISPATCH_MODEL wins; a profile "model" is only the fallback when the
# agent has no configured model.
if [ -z "$MODEL_EXPLICIT" ] && [ "$SERVER_IS_REMOTE" != "1" ] && [ -f "$SCRIPT_DIR/agent-config.mjs" ]; then
  _am="$(node "$SCRIPT_DIR/agent-config.mjs" --dir "$DIR" --agent "$AGENT_USE" --bin "$(client_bin)" 2>/dev/null || true)"
  if [ -n "$_am" ]; then
    _am_model="$(json_field "$_am" model)"
    _am_variant="$(json_field "$_am" variant)"
    [ -n "$_am_model" ] && MODEL="$_am_model"
    if [ -z "$VARIANT" ] && [ -n "$_am_variant" ]; then VARIANT="$_am_variant"; fi
  fi
fi

# review pulls the diff into a file; other modes take the message text.
# NOTE: the diff is fetched HERE, inside the script, and uploaded straight to the
# opencode server — it never crosses back into the caller's (Claude's) context.
# Only the distilled review findings return. Keep it that way: never echo $diff.
if [ -n "$PR" ] && [ "$MODE" != "review" ]; then
  echo "error: --pr is only valid for 'review'" >&2; exit 2
fi
if [ -n "$SCOPE" ] && [ "$MODE" != "review" ]; then
  echo "error: --scope is only valid for 'review' (edit workers always operate on their allocated worktree)" >&2; exit 2
fi
diff=""
REMOTE_REVIEW=""
if [ "$MODE" = "review" ]; then
  diff="$(mktemp "${TMPDIR:-/tmp}/opencode-diff.XXXXXX")"
  trap 'rm -f "$diff"' EXIT
  if [ "$SERVER_IS_REMOTE" = "1" ]; then
    if [ "$SCOPE" = "working-tree" ] && [ -n "$BASE" ]; then
      echo "error: --scope working-tree conflicts with --base" >&2; exit 2
    fi
    if [ "$SCOPE" = "branch" ] && [ -z "$BASE" ]; then
      echo "error: --scope branch needs --base <ref> (the base branch for the job)" >&2; exit 2
    fi
    REMOTE_REVIEW=1
  elif [ -n "$PR" ]; then
    # Fetch the GitHub PR diff via gh, in-script. Requires gh + auth.
    if ! command -v gh >/dev/null 2>&1; then
      echo "error: --pr needs the GitHub CLI (gh). Install: brew install gh; then: gh auth login" >&2
      exit 4
    fi
    # gh resolves a bare PR number from the CURRENT repo's git remote. The
    # dispatch can run from a directory with no remotes (e.g. a skill repo),
    # where gh dies with "no git remotes found" — take an explicit --repo
    # owner/repo, or infer it from $DIR's origin remote.
    if [ -z "$REPO" ]; then
      REPO="$(git -C "$DIR" config --get remote.origin.url 2>/dev/null \
        | sed -E 's#^(https?://[^/]+/|ssh://[^/]+/|git@[^:]+:)##; s#\.git$##' || true)"
    fi
    if [ -z "$REPO" ]; then
      echo "error: could not determine the GitHub repo for PR #$PR (no git remote in $DIR)." >&2
      echo "  Pass --repo owner/repo explicitly." >&2
      exit 5
    fi
    if ! ( cd "$DIR" 2>/dev/null && gh pr diff "$PR" --repo "$REPO" ) > "$diff" 2>/dev/null; then
      echo "error: could not fetch diff for PR #$PR from $REPO (gh pr diff failed — check --repo, the PR number, and 'gh auth status')." >&2
      exit 5
    fi
  elif [ "$SCOPE" = "working-tree" ]; then
    # --scope working-tree: uncommitted changes only, whatever --base says.
    [ -n "$BASE" ] && { echo "error: --scope working-tree conflicts with --base" >&2; exit 2; }
    git -C "$DIR" diff HEAD > "$diff" 2>/dev/null || git -C "$DIR" diff > "$diff"
  elif [ "$SCOPE" = "branch" ]; then
    # --scope branch: the branch range --base<ref>...HEAD — the job's base branch.
    [ -n "$BASE" ] || { echo "error: --scope branch needs --base <ref> (the base branch for the job)" >&2; exit 2; }
    git -C "$DIR" diff "$BASE"...HEAD > "$diff" 2>/dev/null || git -C "$DIR" diff "$BASE" > "$diff"
  elif [ -n "$BASE" ]; then
    git -C "$DIR" diff "$BASE"...HEAD > "$diff" 2>/dev/null || git -C "$DIR" diff "$BASE" > "$diff"
  else
    git -C "$DIR" diff HEAD > "$diff" 2>/dev/null || git -C "$DIR" diff > "$diff"
  fi
  if [ -z "$REMOTE_REVIEW" ] && [ ! -s "$diff" ]; then echo "Nothing to review (empty diff for the selected scope)."; exit 0; fi
else
  [ -z "$MSG" ] && { echo "error: a message/task is required" >&2; exit 2; }
fi

if [ -n "$DIRECT" ]; then
  if [ "$SERVER_IS_REMOTE" = "1" ]; then
    echo "error: --direct runs the OpenCode client on this machine and cannot use remote project paths; use the server-backed mode" >&2
    exit 2
  fi
  # One-shot local runs execute the client binary directly; the run flags
  # differ between generations (v1: --dir/--variant; v2: cwd + --server and
  # provider/model#variant). v2 one-shots are not wired yet — refuse instead
  # of passing v1 flags to a v2 binary.
  require_client_bin
  if [ "$(client_generation)" = "2" ]; then
    echo "error: --direct with a v2 client is not wired yet (the run flags differ between generations)." >&2
    echo "  Use a v1 binary for --direct, or a server-backed mode (support matrix: COMPATIBILITY.md)." >&2
    exit 2
  fi
  # ---- OPT-IN: one-shot, non-server, blocking (returns output inline) ----
  COMMON=( run --dir "$DIR" )
  [ -n "$MODEL" ]   && COMMON+=( -m "$MODEL" )
  [ -n "$VARIANT" ] && COMMON+=( --variant "$VARIANT" )
  [ -n "$FORMAT" ]  && COMMON+=( --format "$FORMAT" )
  case "$MODE" in
      review)
        prompt="${MSG:-Review the attached ${PR:+GitHub PR #$PR }diff.} Report concrete issues only; cite file:line."
        # -f is a greedy array flag: prompt BEFORE it, -f terminal with one value.
        # --auto kept for review: its config EXPLICITLY denies edit/webfetch, so
        # --auto cannot unlock them (auto only approves what is not denied);
        # bash is explicitly allowed (git reads). Verified on opencode 1.18.9.
        exec "$(client_bin)" "${COMMON[@]}" --agent "$AGENT_USE" --auto "$prompt" -f "$diff"
        ;;
      plan|ask)
        # NO --auto for plan/ask: the plan agent's bash is already allowed by
        # opencode's default (`*` allow; no bash rule in the plan agent), so
        # --auto adds nothing — it would only auto-approve the external_directory
        # and doom_loop asks that are plan's remaining read-only guards. Verified
        # on opencode 1.18.9 (agent list + live bash probe). --auto IS kept for
        # review below, whose edit/webfetch are explicitly denied.
        exec "$(client_bin)" "${COMMON[@]}" --agent "$AGENT_USE" "$MSG"
        ;;
    task|bulk)
      echo "error: --direct is not supported for edit-capable task/bulk workers; use the isolated server-backed path" >&2
      exit 2
      ;;
  esac
fi

# ---- DEFAULT: server-backed, async ----
# Session creation/submission go through the dialect adapter (oc_create_session
# / oc_submit_async), so run modes speak both generations. Still check the
# client pairing before the isolated worker launcher starts one.
 [ "$SERVER_IS_REMOTE" = "1" ] || check_pairing
ensure_server

# assemble the prompt text into a file (safe for huge review diffs over HTTP)
msgfile="$(mktemp "${TMPDIR:-/tmp}/opencode-msg.XXXXXX")"
trap 'rm -f "$diff" "$msgfile"' EXIT
if [ "$MODE" = "review" ]; then
  if [ -n "$REMOTE_REVIEW" ]; then
    if [ -n "$PR" ]; then
      _quoted_pr="$(printf '%q' "$PR")"
      _repo_option=""
      [ -n "$REPO" ] && _repo_option=" --repo $(printf '%q' "$REPO")"
      review_source="Run gh pr diff ${_quoted_pr}${_repo_option} from this remote project, then review that diff."
    elif [ "$SCOPE" = "working-tree" ]; then
      review_source="Run git diff HEAD in this remote worktree and review the result."
    elif [ "$SCOPE" = "branch" ] || [ -n "$BASE" ]; then
      _quoted_base="$(printf '%q' "$BASE")"
      review_source="Run git diff ${_quoted_base}...HEAD in this remote worktree (fall back to git diff ${_quoted_base} if the three-dot range is unavailable), then review the result."
    else
      review_source="Run git diff HEAD in this remote worktree and review the result."
    fi
    { printf '%s\n\n' "${MSG:-Review the selected changes.} Report concrete issues only and cite file:line."; printf '%s\n' "$review_source"; printf '%s\n' "Do not edit files. Read the remote repository directly and return only actionable findings."; } > "$msgfile"
    title="review: ${DIR##*/}"
  else
    # Local diff upload. Only this path embeds the diff: the remote-review
    # branch above already wrote its own message (the remote worker reads the
    # repo itself) and must not be overwritten, nor reference default_intro,
    # which is unset there (set -u aborted the whole review on remote servers).
    if [ -n "$PR" ]; then
      default_intro="Review the following diff for GitHub PR #$PR."; title="review PR #$PR: ${DIR##*/}"
    else
      default_intro="Review the following git diff."; title="review: ${DIR##*/}"
    fi
    { printf '%s\n\n```diff\n' "${MSG:-$default_intro} Report concrete issues only; cite file:line."; cat "$diff"; printf '\n```\n'; } > "$msgfile"
  fi
elif [ "$MODE" = "task" ] || [ "$MODE" = "bulk" ]; then
  # Durable, re-readable brief: the full prompt is copied into the worker's
  # worktree (after spawn, below) as ./.opencode-task-brief.md, and the
  # submitted message leads with that pointer. opencode prunes older tool
  # output to ~2k chars once a session grows, so a long brief WILL vanish from
  # the model's context mid-session — the on-disk copy is the recovery path.
  if [ "$SERVER_IS_REMOTE" = "1" ]; then
    {
      printf '%s\n' "The complete task brief follows. Save it verbatim to .opencode-task-brief.md in the root of your remote worktree before implementation. Re-read it before each major step and whenever context is unclear."
      printf '%s\n' "Keep scratch files inside the remote worktree."
      printf '\n---\n\n'
      printf '%s' "$MSG"
    } > "$msgfile"
  else
    {
    printf '%s\n' "YOUR COMPLETE TASK BRIEF IS SAVED AT ./.opencode-task-brief.md (root of your working directory)."
    printf '%s\n' "Long sessions prune older tool output from your context. RE-READ that file (in chunks if large) before each major implementation step, and any time you are unsure of the spec."
    printf '%s\n\n---\n\n' "Keep all scratch files INSIDE your working directory (writing outside it, e.g. /tmp, can stall the session on a permission prompt no one can answer)."
    printf '%s' "$MSG"
    } > "$msgfile"
  fi
  title="$MODE: ${MSG:0:60}"
else
  printf '%s' "$MSG" > "$msgfile"
  title="$MODE: ${MSG:0:60}"
fi

# Edit-capable modes always go through the isolated worker launcher. The
# launcher owns allocation, bootstrap, directory verification, session
# creation, and attached-client startup; this wrapper must not duplicate any
# of those safety-sensitive steps.
ISOLATED=0
if [ "$MODE" = "task" ] || [ "$MODE" = "bulk" ]; then
  ISOLATED=1
  orch="${ORCHESTRATION_ROOT:-$SCRIPT_DIR}"
  if [ -z "$ORCHESTRATION_ROOT" ] && [ ! -f "$orch/spawn-agent.mjs" ] && [ "$SERVER_IS_REMOTE" != "1" ]; then orch="$DIR/scripts"; fi
  spawn="$orch/spawn-agent.mjs"
  if [ ! -f "$spawn" ]; then
    echo "error: isolated worker launcher not found: $spawn" >&2
    echo "  Set OPENCODE_ORCHESTRATION_ROOT or pass --orchestration-root <path>." >&2
    exit 5
  fi
  spawn_args=("$spawn" --server "$BASE_URL" --opencode "$(client_bin)" --agent "${AGENT_USE:-auto}" --prompt-file "$msgfile" --allow-edit --allow-bash)
  if [ -n "$PROJECT_SELECTOR" ]; then spawn_args+=(--project "$DIR"); else spawn_args+=(--from "$DIR"); fi
  [ "$SERVER_IS_REMOTE" = "1" ] && spawn_args+=(--remote)
  [ -n "$BASE" ] && spawn_args+=(--base "$BASE")
  [ -n "$MODEL" ] && spawn_args+=(--model "$MODEL")
  [ -n "$VARIANT" ] && spawn_args+=(--variant "$VARIANT")
  if [ "$SERVER_IS_REMOTE" = "1" ]; then
    if [ -n "$WORKTREE_ROOT_SET" ] && [ -n "$WORKTREE_ROOT" ]; then spawn_args+=(--worktree-root "$WORKTREE_ROOT")
    elif [ -n "$REMOTE_WORKTREE_ROOT" ]; then spawn_args+=(--worktree-root "$REMOTE_WORKTREE_ROOT"); fi
  elif [ -n "$WORKTREE_ROOT" ]; then
    spawn_args+=(--worktree-root "$WORKTREE_ROOT")
  fi
  [ -n "$BOOTSTRAP_CMD" ] && spawn_args+=(--bootstrap-cmd "$BOOTSTRAP_CMD")
  worker_json="$(OPENCODE_PASSWORD="${SERVE_PASSWORD:-}" OPENCODE_SERVER_PASSWORD="${SERVE_PASSWORD:-}" \
    OPENCODE_SERVER_USERNAME="${SERVER_USERNAME:-opencode}" node "${spawn_args[@]}")" || { echo "error: isolated worker launch failed" >&2; exit 5; }
  IFS=$'\t' read -r SID DIR TASK_ID WORKER_BRANCH < <(printf '%s' "$worker_json" | node -e '
    const r=JSON.parse(require("fs").readFileSync(0,"utf8"));
    process.stdout.write(`${r.sessionId || ""}\t${r.worktreePath || ""}\t${r.taskId || ""}\t${r.branch || ""}\n`);') || {
      echo "error: isolated worker returned invalid metadata" >&2; exit 5;
    }
  [ -n "$SID" ] && [ -n "$DIR" ] || { echo "error: isolated worker did not return session/worktree" >&2; exit 5; }
  WORKER_WORKTREE="$DIR"
  # Land the durable brief copy the submitted message points at. Local-only:
  # excluded from git so it can never ride into a commit. (The submit is
  # async; this cp completes long before the model's first read.)
  if [ "$SERVER_IS_REMOTE" != "1" ] && cp "$msgfile" "$DIR/.opencode-task-brief.md" 2>/dev/null; then
    excl="$(git -C "$DIR" rev-parse --git-path info/exclude 2>/dev/null || true)"
    if [ -n "$excl" ]; then
      grep -qxF ".opencode-task-brief.md" "$excl" 2>/dev/null || echo ".opencode-task-brief.md" >> "$excl"
    fi
  elif [ "$SERVER_IS_REMOTE" != "1" ]; then
    echo "warning: could not write $DIR/.opencode-task-brief.md (worker must rely on in-context brief)" >&2
  fi
  refresh_dir_query
  printf '%s\n' "$worker_json" | MODE="$MODE" node -e '
    let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{
      const r=JSON.parse(d);
      console.log(`started [${process.env.MODE}]`);
      console.log(`  task:    ${r.taskId}`);
      console.log(`  session: ${r.sessionId||"pending"}`);
      console.log(`  branch:  ${r.branch}`);
      console.log(`  dir:     ${r.worktreePath}`);
      console.log(`  bootstrap: ${r.bootstrapCommand || "(none)"}`);
      if(r.logPath) console.log(`  log:     ${r.logPath}`);
    });'
  if [ -z "$FOLLOW" ] && [ -z "$AWAIT" ]; then exit 0; fi
  # From here the wrapper waits on the worker: however it ends (success, turn
  # error, timeout, stall, unreachable server, teardown or not), say where the
  # branch and worktree are. stderr, so the distilled reply on stdout stays clean.
  print_worker_footer() {
    local state="kept"
    if [ "$SERVER_IS_REMOTE" != "1" ]; then
      [ -d "$WORKER_WORKTREE" ] || state="removed (torn down)"
    elif [ -n "${WORKER_TORN_DOWN:-}" ]; then
      state="removed (torn down)"
    fi
    {
      echo "[$MODE] task:     ${TASK_ID:-?}"
      echo "[$MODE] branch:   ${WORKER_BRANCH:-?}"
      echo "[$MODE] worktree: $WORKER_WORKTREE ($state)"
    } >&2
  }
  trap 'rm -f "$diff" "$msgfile"; print_worker_footer' EXIT
fi

# task/bulk may edit files → pre-authorize edit/bash so the turn doesn't stall on a prompt.
if [ "$ISOLATED" -eq 0 ]; then
perm=""
{ [ "$MODE" = "task" ] || [ "$MODE" = "bulk" ]; } && perm='[{"permission":"edit","pattern":"**","action":"allow"},{"permission":"bash","pattern":"**","action":"allow"}]'
if [ "$MODE" = "review" ] && [ -n "$REMOTE_REVIEW" ]; then
  perm='[{"permission":"edit","pattern":"**","action":"deny"},{"permission":"bash","pattern":"**","action":"allow"}]'
fi

SID="$(oc_create_session "$AGENT_USE" "$MODEL" "$VARIANT" "$title" "$perm")" || { echo "error: could not create session" >&2; exit 5; }
oc_submit_async "$SID" "$msgfile" "$AGENT_USE" "$MODEL" "$VARIANT" || { echo "error: could not submit prompt to $SID" >&2; exit 5; }

# Early worktree-mismatch guard. Server-backed sessions run in the SERVER's cwd,
# not --dir; --follow/--background exit before the final banner's NOTE, so warn up
# front for those. Only task/bulk edit the tree (review uploads a diff captured
# from --dir), so scope it to them. Catches the "N subagents, one shared tree"
# mistake — they all edit the SAME server cwd; they do NOT get separate worktrees.
if { [ -n "$FOLLOW" ] || [ -n "$AWAIT" ]; } && { [ "$MODE" = "task" ] || [ "$MODE" = "bulk" ]; }; then
  sdir="$(oc_api where --server "$BASE_URL" --session "$SID" --dir "$DIR" 2>/dev/null || true)"
  if [ -n "$sdir" ] && [ "$sdir" != "$DIR" ]; then
    echo "[$MODE] WARNING: server cwd ($sdir) != --dir ($DIR)." >&2
    echo "        This session EDITS $sdir, not $DIR. Every session on this server" >&2
    echo "        shares $sdir — subagents do NOT get separate worktrees here." >&2
    echo "        For isolation, run one server per worktree on its own --port." >&2
    if [ -n "$REQUIRE_DIR" ]; then
      oc_api interrupt --server "$BASE_URL" --session "$SID" --dir "$DIR" >/dev/null 2>&1 || true
      echo "[$MODE] --require-dir set: aborted $SID (refusing to edit the wrong tree)." >&2
      exit 9
    fi
  fi
fi
fi

if [ -n "$FOLLOW" ]; then
  follow_turn "$SID"   # always exits (reply print, or timeout -> exit 0)
  exit 0
fi

# ---- --background/--wait: block to COMPLETION, print distilled result, then EXIT ----
# Unlike --follow (bounded, then leaves it running), --background/--wait live
# exactly as long as the turn: they exit 0 the moment the turn completes. Launch
# the wrapper as a background task and the caller (Claude Code) is re-invoked on
# that exit — wake-on-complete.
if [ -n "$AWAIT" ]; then
  if [ -n "$TEARDOWN" ] && [ "$ISOLATED" -eq 1 ] && [ -n "$TASK_ID" ]; then
    # await_turn always exits, so run it in a subshell to regain control and tear
    # the worker down only after a clean completion (exit 0).
    # (set -e: capture the status without letting a non-zero subshell kill us.)
    ( await_turn "$SID" ) && rc=0 || rc=$?
    if [ "$rc" -eq 0 ]; then
      # The attached client may still be exiting right after the turn goes idle
      # (agent-cleanup refuses while the PID lives), so retry a few times.
      td_ok=""
      for _try in 1 2 3 4 5; do
        if run_teardown "$TASK_ID"; then
          td_ok=1
          if [ "$SERVER_IS_REMOTE" = "1" ]; then WORKER_TORN_DOWN=1; fi
          break
        fi
        sleep 3
      done
      [ -n "$td_ok" ] || echo "warning: teardown of $TASK_ID failed; clean up manually: $(basename "$0") teardown --task $TASK_ID" >&2
    else
      echo "[$MODE] turn did not complete cleanly (exit $rc); NOT tearing down. Inspect, then: $(basename "$0") teardown --task $TASK_ID" >&2
    fi
    exit "$rc"
  fi
  await_turn "$SID"   # always exits: 0 done, 3 timeout, 7 unreachable, 8 stall
  exit 0
fi

sdir="$(oc_api where --server "$BASE_URL" --session "$SID" --dir "$DIR" 2>/dev/null || true)"
echo "started [$MODE] on server $BASE_URL"
echo "  session: $SID"
echo "  agent:   $AGENT_USE    model: ${MODEL:-<opencode default>}"
echo "  dir:     ${sdir:-?}"
if { [ "$MODE" = "task" ] || [ "$MODE" = "bulk" ]; } && [ -n "$sdir" ] && [ "$sdir" != "$DIR" ]; then
  echo "  NOTE: session runs in the SERVER's dir, which differs from --dir ($DIR)."
  echo "        Edits land in the session dir. Start the server there, or use --direct."
fi
echo "  watch:   $(basename "$0") status $SID   |   $(basename "$0") history $SID --turns 1   |   $(basename "$0") abort $SID"
