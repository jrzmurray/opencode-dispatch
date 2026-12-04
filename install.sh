#!/usr/bin/env bash
#
# install.sh — deploy opencode-dispatch into Claude Code and/or Codex, as
# user-profile skills (default) or repository-scoped skills.
# - claude: the dispatch/hang-diag/set-model/guard scripts, the /opencode:*
#   commands, a PreToolUse hook merged into settings.json that THROWS if
#   opencode-dispatch.sh is piped through `tail`, and a sample opencode config
#   copied only when none exists.
# - codex: installs a local plugin (~/.codex/plugins/opencode-dispatch/) with
#   generated skills and the tail-guard hook, registers it in the personal
#   marketplace (~/.agents/plugins/marketplace.json), adds the marketplace via
#   `codex plugin marketplace add`, and enables the plugin in
#   ~/.codex/config.toml. With --no-marketplace, bypasses all of that and drops
#   the skills + guard hook directly into Codex's auto-discovered paths
#   (~/.codex/skills/, ~/.codex/hooks.json).
# - scope: `profile` installs into the user profile dirs (~/.claude, ~/.codex);
#   `repo` installs into a repository's own dirs (<repo>/.claude,
#   <repo>/.codex) so the skills travel with the project instead of the user.
# - never reads or writes provider credentials; authenticate with `opencode auth login`
set -euo pipefail

print_help() {
  cat <<'EOF'
Usage: ./install.sh [--claude] [--codex] [-s profile|repo] [-r <path>] [--no-marketplace]

Deploy opencode-dispatch into Claude Code, Codex, or both. Running with no
arguments prints this help and does nothing.

Options:
  --claude                Install into Claude Code (~/.claude by default).
  --codex                 Install into Codex (local plugin + personal
                          marketplace by default).
  -s, --scope <profile|repo>
                          Where the skills go:
                            profile — user profile dirs (default):
                                       ~/.claude, ~/.codex
                            repo    — a repository: <repo>/.claude,
                                       <repo>/.codex (skills travel with the
                                       project; --repo is required)
  -r, --repo <path>       Repository to install into when --scope repo
                          (implies --scope repo).
                          Without --repo: if the current working directory is a
                          git repo that is not this skill repo, the skills are
                          installed IN PLACE into that repo (repo scope). An
                          explicit `-s profile` always stays profile.
  --no-marketplace        Codex, profile scope: bypass the plugin + marketplace
                          registration and drop the skills and guard hook
                          directly into Codex's auto-discovered paths
                          (~/.codex/skills/, ~/.codex/hooks.json).
  --check                 Report whether the PROFILE-scope install
                          ($CLAUDE/scripts and the Codex script dirs) matches
                          this checkout (source SHA in
                          .opencode-dispatch-install.json plus a byte compare
                          of every installed script); exit 1 on drift.
                          Re-run ./install.sh to update. /opencode:setup runs
                          the same check and warns on drift.
  --help, --usage, -?              Show this help and exit.

Environment:
  CLAUDE_HOME           Claude Code directory to install into
                        (default: ~/.claude).

Claude install (--claude):
  scripts/opencode-dispatch.sh      -> $CLAUDE/scripts/        (profile scope)
                                       <repo>/.claude/scripts/ (repo scope)
  scripts/opencode-hang-diag.sh     -> same dirs
  scripts/opencode-set-model.sh     -> same dirs
  scripts/opencode-guard.sh         -> same dirs
  scripts/opencode-install-check.mjs -> same dirs (drift check)
  scripts/{spawn-agent,agent-status,agent-cleanup,agent-worker-guard,
          worktree-utils,remote-task-utils,opencode-server,project-select,api-dialect,oc-api,
          agent-config,server-profiles,prune-named-sessions}.mjs
  scripts/server-credentials.cjs    -> same dirs (task/bulk worker launcher,
                                       profile resolver, shared credential
                                       parser; the dispatcher finds them next
                                       to itself)
  commands/opencode/*.md            -> $CLAUDE/commands/opencode/ (profile)
                                       <repo>/.claude/commands/opencode/ (repo)
  PreToolUse/Bash hook              -> merged into $CLAUDE/settings.json
                                       (profile) or <repo>/.claude/settings.json
                                       (repo); existing settings preserved;
                                       blocks '| tail' on opencode-dispatch.sh
  config/opencode.json              -> ~/.config/opencode/opencode.json
                                       (profile scope ONLY; machine-level)
  config/servers.json.example       -> ~/.config/opencode-dispatch/servers.json
                                       (profile scope ONLY; machine-level; a
                                       local config/servers.json, gitignored,
                                       is used instead when present)
  .env.local (if present)           -> $CLAUDE/scripts/.env.local
                                       (server credentials; gitignored in the
                                       repo; re-installs refresh the copy)
  plugins/*.js                    -> ~/.config/opencode/plugins/
                                       (opencode-identity.js: injects
                                       OPENCODE_SESSION_* into every tool shell
                                       + appends the slug to session titles;
                                       opencode-branch-staleness.js: reports
                                       branch drift from origin/main every turn;
                                       load at opencode startup)
                                       repo scope: <repo>/.opencode/plugins/

Codex install (--codex):
  Profile scope (default): ~/.codex/plugins/opencode-dispatch/
    .codex-plugin/plugin.json       manifest (name/version/skills/hooks)
    skills/                         generated from commands/opencode by
                                    scripts/sync-claude-commands-to-skills.ts
                                    --codex (needs Node >= 22.6)
    scripts/opencode-guard.sh       tail-guard (PreToolUse, block exit 2)
    hooks/hooks.json                hook registration
  ~/.agents/plugins/marketplace.json  personal marketplace entry (merged)
  ~/.codex/config.toml                plugin enabled = true (appended)
  Runs: codex plugin marketplace add ~/.agents/plugins (if it fails, run it
  manually). Codex requires reviewing and trusting the bundled hook once via
  /hooks before it runs.

  With --no-marketplace (profile scope), instead of the plugin + marketplace,
  the skills and guard hook are dropped directly into Codex's auto-discovered
  paths: ~/.codex/skills/<opencode-*>/SKILL.md and ~/.codex/hooks.json
  (merged). Same /hooks trust step applies.

  Repo scope (--scope repo): the skills + guard hook are dropped directly into
  <repo>/.codex/skills/ and <repo>/.codex/hooks.json. No marketplace or plugin
  registration (those are user-profile concepts). See README "Known issues".

  Profile Codex installs are self-contained (no ~/.claude dependency): the
  dispatch wrapper + agent launcher + guard go to the plugin's scripts/
  (~/.codex/plugins/opencode-dispatch/scripts/) or, with --no-marketplace, to
  ~/.codex/scripts/, and the generated skills call them there. `--codex` alone
  never touches ~/.claude. Re-installs remove stale scripts the previous
  install put there (listed in the install stamp).

The installer never reads or writes provider credentials.

Next:
  1) opencode auth login   (credentials are stored by opencode itself)
  2) /opencode:setup       (claude) or /hooks + /plugins (codex)
EOF
}

DO_CLAUDE=""
CODEX=""
CHECK=""
SCOPE="profile"
SCOPE_SET=""
TARGET_REPO=""
NO_MARKETPLACE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --help|--usage|-\?) print_help; exit 0 ;;  # NOTE: \-? escaped — bare ? would glob-match -s/-r
    --claude) DO_CLAUDE=1; shift ;;
    --codex) CODEX=1; shift ;;
    -s|--scope) [ $# -ge 2 ] || { echo "error: $1 needs a value (profile|repo)" >&2; exit 2; }; SCOPE="$2"; SCOPE_SET=1; shift 2 ;;
    -r|--repo) [ $# -ge 2 ] || { echo "error: $1 needs a path" >&2; exit 2; }; TARGET_REPO="$2"; shift 2 ;;
    --no-marketplace) NO_MARKETPLACE=1; shift ;;
    --check) CHECK=1; shift ;;
    *) echo "error: unknown argument: $1 (see: ./install.sh --help)" >&2; exit 2 ;;
  esac
done

# --check: drift detection for the PROFILE-scope installs, then exit. Without
# --claude/--codex, checks every profile install that has a stamp.
if [ -n "$CHECK" ]; then
  check_repo="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  ch_claude="${CLAUDE_HOME:-$HOME/.claude}/scripts"
  checked=0; drift=0
  chk() {  # $1 label, $2 dir, $3 requested(1/"")
    if [ ! -f "$2/.opencode-dispatch-install.json" ] && [ -n "$3" ]; then
      echo "== $1: $2"; checked=1; echo "no install stamp (not installed, or installed by an older install.sh)"; drift=1
    elif [ -f "$2/.opencode-dispatch-install.json" ]; then
      echo "== $1: $2"; checked=1
      node "$check_repo/scripts/opencode-install-check.mjs" "$2" "$check_repo" || drift=1
    fi
  }
  chk "claude" "$ch_claude" "$DO_CLAUDE"
  chk "codex (plugin)" "$HOME/.codex/plugins/opencode-dispatch/scripts" ""
  chk "codex (direct)" "$HOME/.codex/scripts" ""
  if [ -n "$CODEX" ] && [ ! -f "$HOME/.codex/plugins/opencode-dispatch/scripts/.opencode-dispatch-install.json" ] \
     && [ ! -f "$HOME/.codex/scripts/.opencode-dispatch-install.json" ]; then
    echo "== codex: no install stamp found (not installed, or installed by an older install.sh)"; drift=1
  fi
  [ "$checked" = 1 ] || { echo "no opencode-dispatch profile install found"; drift=1; }
  exit "$drift"
fi

# No target = same as --help: print, do nothing.
if [ -z "$DO_CLAUDE" ] && [ -z "$CODEX" ] && [ -z "$CHECK" ]; then
  print_help
  exit 0
fi
case "$SCOPE" in
  profile|repo) ;;
  *) echo "error: --scope must be profile or repo (got: $SCOPE)" >&2; exit 2 ;;
esac

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- target resolution --------------------------------------------------------
# No --repo given: install in place when the CWD is a git repo that is NOT this
# skill repo. `-s repo` requires it; with no -s at all, a foreign-repo CWD
# auto-selects repo scope (explicit `-s profile` stays profile).
if [ -n "$TARGET_REPO" ]; then
  SCOPE="repo"
elif [ "$SCOPE" = "repo" ] || [ -z "$SCOPE_SET" ]; then
  local_top=""
  if git -C "$PWD" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    local_top="$(git -C "$PWD" rev-parse --show-toplevel 2>/dev/null || true)"
  fi
  if [ -n "$local_top" ] && [ "$local_top" != "$REPO" ]; then
    SCOPE="repo"
    TARGET_REPO="$local_top"
    echo "repo scope: CWD is a git repo — installing in place at $TARGET_REPO"
  elif [ "$SCOPE" = "repo" ]; then
    echo "error: --scope repo needs --repo <path>, or run from inside a git repo (not this skill repo) to install in place" >&2
    exit 2
  fi
fi
if [ "$SCOPE" = "repo" ]; then
  if [ -z "$TARGET_REPO" ]; then
    echo "error: --scope repo needs --repo <path>, or run from inside a git repo (not this skill repo) to install in place" >&2
    exit 2
  fi
  if [ ! -d "$TARGET_REPO" ]; then
    echo "error: --repo is not a directory: $TARGET_REPO" >&2
    exit 2
  fi
fi

CLAUDE="${CLAUDE_HOME:-$HOME/.claude}"
CONFIG="$HOME/.config/opencode/opencode.json"
echo "repo:   $REPO"
echo "claude: $CLAUDE"

# Scripts every install carries. The agent launcher (task/bulk edit workers) is
# installed beside opencode-dispatch.sh, which locates it relative to itself.
DISPATCH_SCRIPTS="opencode-dispatch.sh opencode-hang-diag.sh opencode-set-model.sh opencode-guard.sh opencode-install-check.mjs"
LAUNCHER_SCRIPTS="spawn-agent.mjs agent-status.mjs agent-cleanup.mjs agent-worker-guard.mjs worktree-utils.mjs remote-task-utils.mjs opencode-server.mjs project-select.mjs api-dialect.mjs oc-api.mjs agent-config.mjs server-credentials.cjs server-profiles.mjs prune-named-sessions.mjs"
STAMP_NAME=".opencode-dispatch-install.json"

# Install the script set into $1. Profile scope also (a) removes files a previous
# install put there that are no longer part of the set (listed in the old
# stamp) and (b) writes the install stamp (source SHA + checkout + file list)
# that `install.sh --check` and /opencode:setup compare against.
install_script_set() {  # $1 = scripts dir
  local dest="$1" f
  mkdir -p "$dest"
  if [ "$SCOPE" != "repo" ] && [ -f "$dest/$STAMP_NAME" ]; then
    node - "$dest" "$DISPATCH_SCRIPTS $LAUNCHER_SCRIPTS" <<'EOF'
      const fs = require("fs"), path = require("path");
      const [dest, keep] = process.argv.slice(2);
      const keepSet = new Set(keep.split(/\s+/));
      let old = [];
      try { old = JSON.parse(fs.readFileSync(path.join(dest, ".opencode-dispatch-install.json"), "utf8")).files || []; } catch {}
      for (const f of old) {
        if (!keepSet.has(f) && !f.includes("/") && !f.includes("..")) {
          try { fs.rmSync(path.join(dest, f)); console.log("removed stale: " + path.join(dest, f)); } catch {}
        }
      }
EOF
  fi
  for f in $DISPATCH_SCRIPTS $LAUNCHER_SCRIPTS; do
    install -m 0755 "$REPO/scripts/$f" "$dest/$f"
    echo "installed: $dest/$f"
  done
  if [ "$SCOPE" != "repo" ]; then
    node - "$dest/$STAMP_NAME" "$REPO" "$DISPATCH_SCRIPTS $LAUNCHER_SCRIPTS" "$(git -C "$REPO" rev-parse HEAD 2>/dev/null || echo unknown)" "${STAMP_COMMANDS_DIR:-}" <<'EOF'
      const fs = require("fs");
      const [out, repo, files, sha, commandsDir] = process.argv.slice(2);
      const stamp = { sourceSha: sha, sourceRepo: repo, installedAt: new Date().toISOString(), files: files.split(/\s+/) };
      if (commandsDir) stamp.commandsDir = commandsDir;
      fs.writeFileSync(out, JSON.stringify(stamp, null, 2) + "\n");
EOF
    echo "stamped:   $dest/$STAMP_NAME"
  fi
}

# Copy commands/opencode to $1, replacing the Claude profile script path with
# $2 (a path beginning with $HOME, kept literal). Used so the Codex skills call
# the Codex-located wrapper rather than anything under ~/.claude.
stage_codex_commands() {  # $1 = out dir, $2 = replacement scripts dir
  mkdir -p "$1"
  node - "$REPO/commands/opencode" "$1" "$2" <<'EOF'
    const fs = require("fs"), path = require("path");
    const [src, out, scripts] = process.argv.slice(2);
    const from = '"$HOME/.claude/scripts/';
    const to = '"' + scripts + '/';
    for (const f of fs.readdirSync(src).filter(n => n.endsWith(".md"))) {
      fs.writeFileSync(path.join(out, f), fs.readFileSync(path.join(src, f), "utf8").split(from).join(to));
    }
EOF
}

# ---------------------------------------------------------------- claude ----
install_claude() {  # $1 = install root (profile: $CLAUDE, repo: $REPO/.claude)
  local ROOT="$1"

  # 1) scripts (dispatch + agent launcher, side by side); the stamp also records
  # the commands dir so --check / setup compare the installed commands too.
  STAMP_COMMANDS_DIR="$ROOT/commands/opencode" install_script_set "$ROOT/scripts"

  # 2) slash commands
  mkdir -p "$ROOT/commands/opencode"
  cp "$REPO"/commands/opencode/*.md "$ROOT/commands/opencode/"
  echo "installed: $ROOT/commands/opencode/*.md ($(ls "$REPO"/commands/opencode/*.md | wc -l | tr -d ' ') files)"

  # 3) PreToolUse hook: throw if opencode-dispatch.sh output is piped through tail.
  # Merge into ~/.claude/settings.json — never clobber existing settings. If the
  # existing file is not valid JSON, skip registration rather than destroy it.
  SETTINGS="$ROOT/settings.json"
  GUARD_CMD="$ROOT/scripts/opencode-guard.sh"
  HOOK_CMD="$GUARD_CMD"
  if [ "$SCOPE" = "repo" ]; then
    # Keep committed repo-scoped settings portable across checkout locations.
    HOOK_CMD='bash "${CLAUDE_PROJECT_DIR}/.claude/scripts/opencode-guard.sh"'
  fi
  if node - "$SETTINGS" "$HOOK_CMD" <<'EOF'
    const fs = require("fs");
    const [settingsPath, hookCommand] = process.argv.slice(2);
    let s = {};
    if (fs.existsSync(settingsPath)) {
      try { s = JSON.parse(fs.readFileSync(settingsPath, "utf8")); }
      catch (e) { console.error("error: " + settingsPath + " is not valid JSON; hook NOT registered (fix or remove the file, then re-run install.sh)"); process.exit(1); }
    }
    s.hooks = s.hooks || {};
    const arr = (s.hooks.PreToolUse = s.hooks.PreToolUse || []);
    let bashEntry = arr.find(e => String(e.matcher || "").toLowerCase() === "bash");
    if (!bashEntry) { bashEntry = { matcher: "Bash", hooks: [] }; arr.push(bashEntry); }
    bashEntry.hooks = bashEntry.hooks || [];
    if (hookCommand.includes("${CLAUDE_PROJECT_DIR}")) {
      // Replace a prior repo-scoped absolute path so moved/cloned checkouts do
      // not keep trying to invoke the guard from the old location.
      bashEntry.hooks = bashEntry.hooks.filter(h =>
        h.type !== "command" || h.command === hookCommand || !String(h.command).includes(".claude/scripts/opencode-guard.sh"));
    }
    if (!bashEntry.hooks.some(h => h.type === "command" && h.command === hookCommand)) {
      bashEntry.hooks.push({ type: "command", command: hookCommand });
    }
    fs.writeFileSync(settingsPath, JSON.stringify(s, null, 2) + "\n");
EOF
  then
    echo "hook registered: $SETTINGS (PreToolUse/Bash: blocks '| tail' on opencode-dispatch.sh)"
  else
    exit 1
  fi

  # 4) sample opencode config — profile scope ONLY (machine-level). Copy only
  # when NO config exists yet; an existing config (opencode.json OR
  # opencode.jsonc) is left untouched, never overwritten. Agent definitions
  # live here under the `agent` key; see config/opencode.json.
  if [ "$SCOPE" = "repo" ]; then
    echo "repo scope: machine-level config samples skipped (opencode.json, servers.json stay profile-scoped)"
  else
    mkdir -p "$(dirname "$CONFIG")"
    if [ -f "$CONFIG" ] || [ -f "$HOME/.config/opencode/opencode.jsonc" ]; then
      echo "existing opencode config left untouched: $CONFIG (agent configs live here under the 'agent' key)"
    elif [ -f "$REPO/config/opencode.json" ]; then
      cp "$REPO/config/opencode.json" "$CONFIG"
      echo "created:  $CONFIG (from config/opencode.json sample; re-installs never overwrite it)"
    else
      echo "no sample config found; skipped creating $CONFIG"
    fi

    # 5) sample server definitions — copy only when none exists. Named profiles
    # (listen interface vs addressable host) live here; see
    # config/servers.json.example. A local config/servers.json (gitignored,
    # possibly carrying real hosts/credentials) wins over the shipped sample.
    SRVDIR="$HOME/.config/opencode-dispatch"
    SRVFILE="$SRVDIR/servers.json"
    SRCSRV="$REPO/config/servers.json"
    [ -f "$SRCSRV" ] || SRCSRV="$REPO/config/servers.json.example"
    mkdir -p "$SRVDIR"
    if [ -f "$SRVFILE" ]; then
      echo "existing server definitions left untouched: $SRVFILE (profiles live here; see config/servers.json.example)"
    elif [ -f "$SRCSRV" ]; then
      cp "$SRCSRV" "$SRVFILE"
      echo "created:  $SRVFILE (from ${SRCSRV#$REPO/}; re-installs never overwrite it)"
    else
      echo "no sample server definitions found; skipped creating $SRVFILE"
    fi
  fi

  # 6) local credentials — copy the skill dir's .env.local (if any) next to the
  # installed scripts, so /opencode:* uses the same server credentials. It is
  # gitignored; absent = defaults (username 'opencode', profile/env password).
  if [ -f "$REPO/.env.local" ]; then
    cp "$REPO/.env.local" "$ROOT/scripts/.env.local"
    echo "created:  $ROOT/scripts/.env.local (credentials from the skill dir; re-installs refresh it)"
  else
    echo "no .env.local in the skill dir; server auth falls back to defaults (see .env.local.example)"
  fi

  # 7) plugins — opencode-identity.js injects the EXECUTING session's own
  # id/slug into every tool shell (OPENCODE_SESSION_*) and appends the slug to
  # session titles; opencode-branch-staleness.js reports how far the working
  # branch is behind origin/main every turn. Profile scope: the global plugin
  # dir (loads in every opencode instance — TUI, run, serve). Repo scope: the
  # project's .opencode/plugins/ dir.
  if [ "$SCOPE" = "repo" ]; then
    PLUGIN_DIR="$TARGET_REPO/.opencode/plugins"
  else
    PLUGIN_DIR="$HOME/.config/opencode/plugins"
  fi
  mkdir -p "$PLUGIN_DIR"
  for pf in "$REPO"/plugins/*.js; do
    cp "$pf" "$PLUGIN_DIR/$(basename "$pf")"
    echo "installed: $PLUGIN_DIR/$(basename "$pf") (opencode plugin; loads at opencode startup — restart the server to activate)"
  done
}

# ----------------------------------------------------------------- codex ----
# Two install styles:
#   install_codex        (default) — a local plugin + personal marketplace
#                        registration (UI-managed; `codex plugin marketplace add`).
#   install_codex_direct — bypass: drop the skills and guard hook directly into
#                        Codex's auto-discovered paths (~/.codex/skills/,
#                        ~/.codex/hooks.json); no marketplace, no plugin.
install_codex() {
  PLUGIN_DIR="$HOME/.codex/plugins/opencode-dispatch"
  MARKETPLACE_DIR="$HOME/.agents/plugins"
  MARKETPLACE_FILE="$MARKETPLACE_DIR/marketplace.json"
  CODEX_CONFIG="$HOME/.codex/config.toml"

  # 1) plugin folder: manifest
  mkdir -p "$PLUGIN_DIR/.codex-plugin" "$PLUGIN_DIR/skills" "$PLUGIN_DIR/scripts" "$PLUGIN_DIR/hooks"
  cat > "$PLUGIN_DIR/.codex-plugin/plugin.json" <<'JSON'
{
  "name": "opencode-dispatch",
  "version": "0.1.0",
  "description": "Delegate read-only analysis and isolated editing work to opencode from Codex.",
  "skills": "./skills/",
  "hooks": "./hooks/hooks.json"
}
JSON
  echo "wrote:   $PLUGIN_DIR/.codex-plugin/plugin.json"

  # 2) skills: generate from commands/opencode via the sync script, with the
  # script path pointed at this plugin's own scripts/ (self-contained: no
  # ~/.claude dependency).
  STAGE="$(mktemp -d)"
  stage_codex_commands "$STAGE" '$HOME/.codex/plugins/opencode-dispatch/scripts'
  if node "$REPO/scripts/sync-claude-commands-to-skills.ts" \
      --codex --out="$PLUGIN_DIR/skills" --name-prefix=opencode --source="$STAGE" >/dev/null 2>&1; then
    echo "skills:  $PLUGIN_DIR/skills/ ($(ls "$PLUGIN_DIR/skills" | wc -l | tr -d ' ') opencode-* skills)"
  else
    echo "warning: skill generation failed (needs Node >= 22.6); the plugin will install without skills" >&2
  fi

  rm -rf "$STAGE"

  # 3) dispatch wrapper + launcher + tail-guard hook (Codex block convention, exit 2)
  install_script_set "$PLUGIN_DIR/scripts"
  cat > "$PLUGIN_DIR/hooks/hooks.json" <<'JSON'
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "Bash",
        "hooks": [
          {
            "type": "command",
            "command": "bash ${PLUGIN_ROOT}/scripts/opencode-guard.sh 2",
            "statusMessage": "Checking opencode-dispatch pipe"
          }
        ]
      }
    ]
  }
}
JSON
  echo "wrote:   $PLUGIN_DIR/hooks/hooks.json (tail-guard, block exit 2)"

  # 4) personal marketplace entry (merged; never clobber other entries)
  mkdir -p "$MARKETPLACE_DIR"
  if node - "$MARKETPLACE_FILE" "$PLUGIN_DIR" <<'EOF'
    const fs = require("fs");
    const [marketplacePath, pluginDir] = process.argv.slice(2);
    const pluginName = "opencode-dispatch";
    let m = {};
    if (fs.existsSync(marketplacePath)) {
      try { m = JSON.parse(fs.readFileSync(marketplacePath, "utf8")); }
      catch (e) { console.error("error: " + marketplacePath + " is not valid JSON; marketplace entry NOT written (fix or remove the file, then re-run install.sh)"); process.exit(1); }
    }
    m.name = m.name || "personal";
    m.plugins = m.plugins || [];
    const existing = m.plugins.findIndex(p => p.name === pluginName);
    const home = process.env.HOME + "/";
    const rel = pluginDir.startsWith(home)
      ? "./" + pluginDir.slice(home.length)
      : pluginDir;
    const entry = {
      name: pluginName,
      source: { source: "local", path: rel },
      policy: { installation: "AVAILABLE", authentication: "ON_INSTALL" },
      category: "Developer Tools"
    };
    if (existing >= 0) m.plugins[existing] = entry; else m.plugins.push(entry);
    fs.writeFileSync(marketplacePath, JSON.stringify(m, null, 2) + "\n");
EOF
  then
    echo "wrote:   $MARKETPLACE_FILE (opencode-dispatch entry)"
  else
    exit 1
  fi

  # 5) register the marketplace with the codex CLI (informational on failure)
  if command -v codex >/dev/null 2>&1; then
    if codex plugin marketplace add "$MARKETPLACE_DIR" >/dev/null 2>&1; then
      echo "added:   codex plugin marketplace add $MARKETPLACE_DIR"
    else
      echo "note:    'codex plugin marketplace add $MARKETPLACE_DIR' failed — run it manually (or use the Plugins Directory in the ChatGPT desktop app)" >&2
    fi
  else
    echo "note:    codex CLI not found; install codex and run 'codex plugin marketplace add $MARKETPLACE_DIR' manually" >&2
  fi

  # 6) enable the plugin in config.toml (append once; never duplicate)
  mkdir -p "$(dirname "$CODEX_CONFIG")"
  if [ -f "$CODEX_CONFIG" ] && grep -q '^\[plugins\."opencode-dispatch"\]' "$CODEX_CONFIG"; then
    echo "enabled: $CODEX_CONFIG (already present)"
  else
    printf '\n[plugins."opencode-dispatch"]\nenabled = true\n' >> "$CODEX_CONFIG"
    echo "enabled: $CODEX_CONFIG"
  fi

  echo
  echo "Codex next steps:"
  echo "  1) /hooks      — review and trust the bundled opencode-guard hook"
  echo "  2) /plugins    — verify opencode-dispatch is listed and enabled"
}

install_codex_direct() {  # $1 = install root (profile: $HOME/.codex, repo: $REPO/.codex)
  local ROOT="$1"
  SKILLS_DIR="$ROOT/skills"
  SCRIPTS_DIR="$ROOT/scripts"
  HOOKS_FILE="$ROOT/hooks.json"

  # 1) skills — flat under ~/.codex/skills/<opencode-*>/SKILL.md (auto-discovered).
  # Profile scope is self-contained: the dispatch wrapper + launcher go to
  # $SCRIPTS_DIR and the skills call them there (no ~/.claude dependency).
  # Repo scope is unchanged: skills generated from the unmodified commands.
  SOURCE_ARG=""; STAGE=""
  if [ "$SCOPE" != "repo" ]; then
    STAGE="$(mktemp -d)"
    stage_codex_commands "$STAGE" '$HOME/.codex/scripts'
    SOURCE_ARG="--source=$STAGE"
  fi
  if node "$REPO/scripts/sync-claude-commands-to-skills.ts" \
      --codex --out="$SKILLS_DIR" --name-prefix=opencode ${SOURCE_ARG:+"$SOURCE_ARG"} >/dev/null 2>&1; then
    echo "skills:  $SKILLS_DIR/ ($(ls "$SKILLS_DIR" | wc -l | tr -d ' ') opencode-* skills, auto-discovered)"
  else
    echo "warning: skill generation failed (needs Node >= 22.6); installing the guard hook only" >&2
  fi
  [ -n "$STAGE" ] && rm -rf "$STAGE"

  # 2) scripts (profile: dispatch + launcher + guard; repo: guard only, as before)
  if [ "$SCOPE" = "repo" ]; then
    mkdir -p "$SCRIPTS_DIR"
    install -m 0755 "$REPO/scripts/opencode-guard.sh" "$SCRIPTS_DIR/opencode-guard.sh"
    echo "installed: $SCRIPTS_DIR/opencode-guard.sh"
  else
    install_script_set "$SCRIPTS_DIR"
  fi

  # 3) hooks.json — merge the PreToolUse entry (never clobber existing hooks).
  # If the existing file is not valid JSON, skip registration rather than
  # destroy it.
  GUARD_CMD="$SCRIPTS_DIR/opencode-guard.sh"
  if node - "$HOOKS_FILE" "$GUARD_CMD" <<'EOF'
    const fs = require("fs");
    const [hooksPath, guardCmd] = process.argv.slice(2);
    let h = {};
    if (fs.existsSync(hooksPath)) {
      try { h = JSON.parse(fs.readFileSync(hooksPath, "utf8")); }
      catch (e) { console.error("error: " + hooksPath + " is not valid JSON; hook NOT registered (fix or remove the file, then re-run install.sh)"); process.exit(1); }
    }
    h.hooks = h.hooks || {};
    const arr = (h.hooks.PreToolUse = h.hooks.PreToolUse || []);
    let bashEntry = arr.find(e => String(e.matcher || "").toLowerCase() === "bash");
    if (!bashEntry) { bashEntry = { matcher: "Bash", hooks: [] }; arr.push(bashEntry); }
    bashEntry.hooks = bashEntry.hooks || [];
    const cmd = "bash " + guardCmd + " 2";
    if (!bashEntry.hooks.some(x => x.type === "command" && x.command === cmd)) {
      bashEntry.hooks.push({ type: "command", command: cmd, statusMessage: "Checking opencode-dispatch pipe" });
    }
    fs.writeFileSync(hooksPath, JSON.stringify(h, null, 2) + "\n");
EOF
  then
    echo "hook registered: $HOOKS_FILE (PreToolUse/Bash: blocks '| tail' on opencode-dispatch.sh)"
  else
    exit 1
  fi

  echo
  echo "Codex next steps:"
  echo "  1) /hooks   — review and trust the bundled opencode-guard hook (required once)"
  echo "  2) /skills  — verify the opencode-* skills are listed"
}

# ------------------------------------------------------------------ main ----
if [ -n "$DO_CLAUDE" ]; then
  if [ "$SCOPE" = "repo" ]; then
    install_claude "$TARGET_REPO/.claude"
  else
    install_claude "$CLAUDE"
  fi
fi
if [ -n "$CODEX" ]; then
  if [ "$SCOPE" = "repo" ]; then
    install_codex_direct "$TARGET_REPO/.codex"
  elif [ -n "$NO_MARKETPLACE" ]; then
    install_codex_direct "$HOME/.codex"
  else
    install_codex
  fi
fi

echo
echo "Done."
if [ -n "$DO_CLAUDE" ]; then
  echo "  1) opencode auth login       (authenticate a provider — credentials are stored by opencode itself, never in env vars or config files)"
  echo "  2) /opencode:setup           (verify install/auth/models)"
fi
if [ -n "$CODEX" ]; then
  echo "  3) /hooks + /skills in Codex (trust the hook, verify the skills)"
fi
