#!/bin/bash
# setup.sh: sets up the sidebar (README, "Sidebar") in this user's config.
# install.sh runs it; `./install.sh --no-sidebar` skips it. Safe to run again.
#
# - Claude Code settings, ${CLAUDE_CONFIG_DIR:-~/.claude}/settings.json:
#   statusLine runs sidebar/statusline.sh, and the hooks run sidebar/activity.sh.
#   All other settings and hooks are kept. An activity.sh hook from another
#   checkout of hq is replaced. A statusLine of your own is kept, with a note:
#   the context bar then does not show.
# - Antigravity CLI (agy), when installed or configured:
#   - ${AGY_CONFIG_DIR:-${ANTIGRAVITY_APP_DATA_DIR:-~/.gemini/antigravity-cli}}/settings.json:
#     statusLine runs sidebar/statusline.sh (with stack_with_default: true).
#   - ${AGY_HOOKS_DIR:-~/.gemini/config}/hooks.json:
#     adds the `hq-activity` named hook running sidebar/activity.sh.
# - Gemini CLI (gemini), when installed or configured:
#   - ${GEMINI_CLI_HOME:-~/.gemini}/settings.json:
#     adds hooks (BeforeAgent, BeforeTool, AfterTool, AfterModel, AfterAgent,
#     SessionEnd) running sidebar/activity.sh (activity and context bar).
# - Herdr's config file ($HERDR_CONFIG_PATH, or the one `herdr --help` names):
#   gets the agent rows with $ctx, $activity and $mem if it has no
#   [ui.sidebar.agents] yet. The row that an earlier hq added gets $mem
#   added. Rows of your own are kept, with a note. If `herdr config check`
#   rejects the result, the file is put back.
#
# Each file is backed up as <file>.bak-hq-<time> before it changes. Needs jq.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
statusline="$repo/sidebar/statusline.sh"
activity="$repo/sidebar/activity.sh"
stamp=$(date +%Y%m%d-%H%M%S)

say() { echo "sidebar: $*"; }
# Put the content of file $1 into file $2, and remove $1. A config file that
# is a symlink (for example from a dotfiles repo) stays a link: the content
# goes through it to the real file. A plain file is replaced in one step.
replace() { if [ -L "$2" ]; then cat "$1" > "$2" && rm -f "$1"; else mv -f "$1" "$2"; fi; }
note() { echo "sidebar: $*" >&2; }

if ! command -v jq >/dev/null 2>&1; then
  note "jq is not installed, so the sidebar was not set up. Install jq and run $repo/sidebar/setup.sh."
  exit 0
fi

write_json_change() {
  local file=$1 new=$2 created=$3 label=$4 what=$5 tmp
  if [ "$(jq -S . "$file")" = "$(jq -S . <<< "$new")" ]; then
    say "$label already set up ($file)"
  else
    tmp="$file.tmp-hq-$$"
    printf '%s\n' "$new" > "$tmp"
    if [ "$created" -eq 1 ]; then
      replace "$tmp" "$file"
      say "created $file with $what"
    else
      cp -p "$file" "$file.bak-hq-$stamp"
      replace "$tmp" "$file"
      say "added $what to $file (backup: $file.bak-hq-$stamp)"
    fi
  fi
}

# ---- Claude Code settings -------------------------------------------------

claude_settings() {
  if [ -z "${CLAUDE_CONFIG_DIR:-}" ] && ! command -v claude >/dev/null 2>&1 && [ ! -d "$HOME/.claude" ]; then
    return
  fi
  local dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}" file new created=0
  file="$dir/settings.json"
  mkdir -p "$dir"
  if [ ! -s "$file" ]; then echo '{}' > "$file"; created=1; fi
  if ! jq empty "$file" 2>/dev/null; then
    note "$file is not valid JSON, so the statusline and hooks were not added."
    return
  fi

  # Each event gets one entry that runs activity.sh. Entries for activity.sh
  # (this checkout or another one) are removed first, so a second run, or a
  # run from a moved checkout, leaves exactly one.
  new=$(jq --arg sl "$statusline" --arg a "$activity" '
    def ours: (.command // "") | endswith("/sidebar/activity.sh");
    def entry($m; $async):
      {hooks: [{type: "command", command: $a, timeout: 5} + (if $async then {async: true} else {} end)]}
      + (if $m then {matcher: $m} else {} end);
    .hooks = (.hooks // {})
    | reduce (
        ["UserPromptSubmit", null, false],
        ["PreToolUse", "Bash", false],
        ["PostToolUse", "Bash", false],
        ["PostToolUseFailure", "Bash", false],
        ["PostToolBatch", null, true],
        ["Stop", null, false],
        ["StopFailure", null, false],
        ["SessionEnd", null, false]
      ) as [$e, $m, $async] (.;
        .hooks[$e] = (
          [(.hooks[$e] // [])[]
            | .hooks = [(.hooks // [])[] | select(ours | not)]
            | select((.hooks | length) > 0)]
          + [entry($m; $async)]))
    | if .statusLine == null or ((.statusLine.command // "") | endswith("/sidebar/statusline.sh"))
      then .statusLine = {type: "command", command: $sl}
      else . end
  ' "$file")

  write_json_change "$file" "$new" "$created" "Claude Code settings" "the statusline and hooks"

  if [ "$(jq -r '.statusLine.command // ""' "$file")" != "$statusline" ]; then
    note "$file keeps your own statusLine, so the context bar does not show."
    note "  To use hq's: set statusLine.command to $statusline"
  fi
}

# ---- Antigravity CLI (agy) settings & hooks -------------------------------

agy_settings() {
  if [ -z "${AGY_CONFIG_DIR:-}" ] && [ -z "${ANTIGRAVITY_APP_DATA_DIR:-}" ] && [ -z "${AGY_HOOKS_DIR:-}" ] \
     && ! command -v agy >/dev/null 2>&1 \
     && [ ! -d "$HOME/.gemini/antigravity-cli" ] && [ ! -d "$HOME/.gemini/config" ]; then
    return
  fi

  local dir="${AGY_CONFIG_DIR:-${ANTIGRAVITY_APP_DATA_DIR:-$HOME/.gemini/antigravity-cli}}"
  local file="$dir/settings.json" new created=0
  mkdir -p "$dir"
  if [ ! -s "$file" ]; then echo '{}' > "$file"; created=1; fi
  if ! jq empty "$file" 2>/dev/null; then
    note "$file is not valid JSON, so the statusline was not added."
  else
    new=$(jq --arg sl "$statusline" '
      if .statusLine == null or ((.statusLine.command // "") | endswith("/sidebar/statusline.sh"))
      then .statusLine = {type: "command", command: $sl, enabled: true, stack_with_default: true}
      else . end
    ' "$file")

    write_json_change "$file" "$new" "$created" "Antigravity CLI settings" "the statusline"

    if [ "$(jq -r '.statusLine.command // ""' "$file")" != "$statusline" ]; then
      note "$file keeps your own statusLine, so the context bar does not show."
      note "  To use hq's: set statusLine.command to $statusline"
    fi
  fi

  local hdir="${AGY_HOOKS_DIR:-$HOME/.gemini/config}"
  local hfile="$hdir/hooks.json" hnew hcreated=0
  mkdir -p "$hdir"
  if [ ! -s "$hfile" ]; then echo '{}' > "$hfile"; hcreated=1; fi
  if ! jq empty "$hfile" 2>/dev/null; then
    note "$hfile is not valid JSON, so the hooks were not added."
    return
  fi

  # Named hook `hq-activity` lives alongside any other hooks in hooks.json
  # (such as Herdr's own agent-state hook).
  hnew=$(jq --arg a "$activity" '
    .["hq-activity"] = {
      PreInvocation: [{type: "command", command: $a, timeout: 5}],
      PreToolUse: [{matcher: "run_command", hooks: [{type: "command", command: $a, timeout: 5}]}],
      PostToolUse: [{matcher: "run_command", hooks: [{type: "command", command: $a, timeout: 5}]}],
      Stop: [{type: "command", command: $a, timeout: 5}]
    }
  ' "$hfile")

  write_json_change "$hfile" "$hnew" "$hcreated" "Antigravity CLI hooks" "the activity hooks"
}

# ---- Gemini CLI settings & hooks ------------------------------------------

gemini_settings() {
  if [ -z "${GEMINI_CLI_HOME:-}" ] && ! command -v gemini >/dev/null 2>&1 && [ ! -f "$HOME/.gemini/settings.json" ]; then
    return
  fi

  local dir="${GEMINI_CLI_HOME:-$HOME/.gemini}" file new created=0
  file="$dir/settings.json"
  mkdir -p "$dir"
  if [ ! -s "$file" ]; then echo '{}' > "$file"; created=1; fi
  if ! jq empty "$file" 2>/dev/null; then
    note "$file is not valid JSON, so the Gemini CLI hooks were not added."
    return
  fi

  # Gemini CLI hook timeouts are in milliseconds (5000 = 5 s).
  new=$(jq --arg a "$activity" '
    def ours: (.command // "") | endswith("/sidebar/activity.sh");
    def entry($m):
      {hooks: [{name: "hq-activity", type: "command", command: $a, timeout: 5000}]}
      + (if $m then {matcher: $m} else {} end);
    .hooks = (.hooks // {})
    | reduce (
        ["BeforeAgent", null],
        ["BeforeTool", "run_shell_command"],
        ["AfterTool", "run_shell_command"],
        ["AfterModel", null],
        ["AfterAgent", null],
        ["SessionEnd", null]
      ) as [$e, $m] (.;
        .hooks[$e] = (
          [(.hooks[$e] // [])[]
            | .hooks = [(.hooks // [])[] | select(ours | not)]
            | select((.hooks | length) > 0)]
          + [entry($m)]))
  ' "$file")

  write_json_change "$file" "$new" "$created" "Gemini CLI settings" "the hooks"
}

# ---- Herdr config -----------------------------------------------------------

herdr_rows() {
  local file row old_row backup tmp done_text
  file="${HERDR_CONFIG_PATH:-}"
  if [ -z "$file" ] && command -v herdr >/dev/null 2>&1; then
    file=$(herdr --help 2>/dev/null | sed -n 's/^Config: *//p' | head -1)
  fi
  file="${file:-$HOME/.config/herdr/config.toml}"
  row='rows = [["state_icon", "machine", "workspace", "tab"], [{ token = "$ctx", dim = true }, { token = "$activity" }, { token = "$mem" }, "agent"]]'
  # The row that earlier versions of hq added, before the memory token.
  old_row='rows = [["state_icon", "machine", "workspace", "tab"], [{ token = "$ctx", dim = true }, { token = "$activity" }, "agent"]]'

  if grep -q '^[[:space:]]*\[ui\.sidebar\.agents\][[:space:]]*$' "$file" 2>/dev/null; then
    if grep -qF '"$ctx"' "$file" && grep -qF '"$activity"' "$file" && grep -qF '"$mem"' "$file"; then
      say "Herdr sidebar rows already set up ($file)"
      return
    fi
    if ! grep -qxF "$old_row" "$file"; then
      note "$file keeps your own [ui.sidebar.agents] rows. To show context use,"
      note "  activity and memory alerts, add { token = \"\$ctx\", dim = true }, { token = \"\$activity\" }"
      note "  and { token = \"\$mem\" } to a row, for example:"
      note "  $row"
      return
    fi
    # hq's own earlier row: add the memory token to it, and change nothing else.
    tmp="$file.tmp-hq-$stamp"
    awk -v old="$old_row" -v new="$row" '$0 == old { print new; next } { print }' "$file" > "$tmp"
    cp -p "$file" "$file.bak-hq-$stamp"
    replace "$tmp" "$file"
    done_text="added the memory token to the sidebar rows in"
  else
    mkdir -p "$(dirname "$file")"
    if [ -f "$file" ]; then cp -p "$file" "$file.bak-hq-$stamp"; fi
    printf '\n# Added by hq (README, "Sidebar"): context use, activity and memory alerts of each agent.\n[ui.sidebar.agents]\n%s\n' "$row" >> "$file"
    done_text="added the sidebar rows to"
  fi

  if command -v herdr >/dev/null 2>&1 && ! HERDR_CONFIG_PATH="$file" herdr config check >/dev/null 2>&1; then
    if [ -f "$file.bak-hq-$stamp" ]; then replace "$file.bak-hq-$stamp" "$file"; else rm -f "$file"; fi
    note "Herdr rejected $file with the sidebar rows, so it was put back. Add this yourself:"
    note "  [ui.sidebar.agents]"
    note "  $row"
    return
  fi

  backup=""
  if [ -f "$file.bak-hq-$stamp" ]; then backup=" (backup: $file.bak-hq-$stamp)"; fi
  say "$done_text $file$backup"
  # A running Herdr server shows them at once; otherwise they apply when it starts.
  if command -v herdr >/dev/null 2>&1; then herdr server reload-config >/dev/null 2>&1 || true; fi
}

claude_settings
agy_settings
gemini_settings
herdr_rows
