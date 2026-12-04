# Shared session handling for the coding agent launchers.

running() { tmux has-session -t "=$1" 2>/dev/null </dev/null; }

# tmux may report the pane's shell even while a child agent is running.
# Walk the process tree for every live pane, including inactive windows.
agent_panes() {
  local panes processes
  panes=$(tmux list-panes -s -t "=$1:" -F '#{pane_id} #{pane_pid} #{pane_dead}') || return 2
  [ -n "$panes" ] || return 2
  processes=$(ps -ww -eo pid=,ppid=,stat=,comm=,args=) || return 2
  LC_ALL=C awk -v panes="$panes" -v agent="$AGENT" -v executable="${AGENT_BIN##*/}" '
    function basename(path) { sub(/^.*\//, "", path); return path }
    function owner(name) { return name == executable ? agent : agents[name] }
    BEGIN {
      agents["agy"] = agents["antigravity-cli"] = "agy"
      agents["claude"] = "claude"
      agents["codex"] = agents["codex.js"] = "codex"
      agents["omp"] = "omp"
      agents["vibe"] = agents["vibe-rs"] = "vibe"
      count = split(panes, rows, "\n")
      for (i = 1; i <= count; i++) {
        split(rows[i], pane, " ")
        if (pane[3] == 0) roots[pane[2]] = pane[1]
      }
    }
    $3 !~ /^Z/ {
      parents[$1] = $2
      first = basename($5)
      kind = owner(first)
      if (!kind && first ~ /^(sh|bash|dash|zsh|node|bun|env|python[0-9.]*)$/) {
        if ($6 == "-c" || $6 == "-lc") {
          # The runner is live from startup until it execs the fallback shell.
          if (match($0, / tmux-agent-(agy|claude|codex|omp|vibe)$/))
            kind = substr($0, RSTART + length(" tmux-agent-"))
        } else {
          kind = owner(basename($6))
        }
      }
      if (!kind) kind = owner($4)
      if (kind) owners[$1] = kind
    }
    END {
      for (pid in owners) {
        for (p = pid; p in parents; p = parents[p]) {
          if (p in roots) {
            if (!seen[roots[p], owners[pid]]++) print roots[p], owners[pid]
            break
          }
        }
      }
    }
  ' <<< "$processes"
}

mark_ours() { tmux set-option -t "=$1:" @agent "$AGENT" </dev/null; }

session_ours() {
  local owner panes
  running "$1" || return 1
  owner=$(tmux show-option -qv -t "=$1:" @agent </dev/null) || return 1
  if [ -n "$owner" ]; then
    [ "$owner" = "$AGENT" ]
    return
  fi
  panes=$(agent_panes "$1") || return 1
  if [ -n "$panes" ]; then
    # An unmarked session with agents of several kinds has no single owner.
    awk -v agent="$AGENT" '$2 != agent { foreign = 1 } END { exit foreign }' <<< "$panes" || return 1
  else
    legacy_ours "$1" || return 1
  fi
  mark_ours "$1"
}

agent_stopped() {
  local panes
  panes=$(agent_panes "$1") || return 1
  [ -z "$panes" ]
}

attach() {
  local name="$1" panes pane target
  session_ours "$name" || return 1
  target=$(tmux display-message -p -t "=$name:" '#{session_id}') || return 1
  [ -n "$target" ] || return 1
  panes=$(agent_panes "$name") || panes=
  pane=$(awk -v agent="$AGENT" '$2 == agent { print $1; exit }' <<< "$panes")
  # Keep the current pane when it already contains this agent.
  if [ -n "$pane" ]; then
    local current
    current=$(tmux display-message -p -t "=$name:" '#{pane_id}') || return 1
    if ! awk -v agent="$AGENT" -v pane="$current" '$1 == pane && $2 == agent { found = 1 } END { exit !found }' <<< "$panes"; then
      target="$target:.$pane"
    fi
  fi
  if [ -n "${TMUX:-}" ]; then
    tmux switch-client -t "$target"
  else
    tmux attach-session -t "$target"
  fi
}

# The previous lock inode may still be held by a tmux server started before
# launch_command closed fd 9. Use a fresh lock for all current launchers.
with_registry_lock() (
  flock -x 9 || return 1
  "$@"
) 9>>"$REG.lock.v2"

# Always recheck while holding the lock, even when the menu showed a stopped session.
prepare_session() {
  local name="$1" dir="$2" sid="$3" mode="$4" existing
  if [ "$mode" = resume ] && [ -n "$sid" ]; then
    while IFS= read -r existing; do
      if session_ours "$existing" && ! agent_stopped "$existing"; then
        printf '%s\n' "$existing"
        return
      fi
    done < <(awk -F'\t' -v id="$sid" '$3 == id { print $1 }' "$REG")
  fi
  if running "$name"; then
    session_ours "$name" || { echo "Sesiunea '$name' aparține altui tool." >&2; return 1; }
    if ! agent_stopped "$name"; then
      printf '%s\n' "$name"
      return
    fi
  fi
  launch "$name" "$dir" "$sid" "$mode" || return 1
  reg_set "$name" "$dir" "$sid" || return 1
  printf '%s\n' "$name"
}

open_session() {
  local name
  name=$(with_registry_lock prepare_session "$@") || return 1
  attach "$name"
}

launch_command() {
  local name="$1" dir="$2" cmd="$3" target
  local runner=("$BASH" -lc "$cmd; exec \"\${SHELL:-bash}\"" "tmux-agent-$AGENT")
  if running "$name"; then
    target=$(tmux display-message -p -t "=$name:" '#{session_id}') || return 1
    [ -n "$target" ] || return 1
    session_ours "$name" && agent_stopped "$name" || return 1
    tmux new-window -t "$target:" -c "$dir" "${runner[@]}" 9>&-
  else
    # This runs under with_registry_lock. Keep the lock in the caller, but do
    # not let a newly started tmux server inherit it for its entire lifetime.
    tmux new-session -d -s "$name" -c "$dir" "${runner[@]}" \; set-option -t "=$name:" @agent "$AGENT" 9>&-
  fi
}

close_session() {
  session_ours "$1" && tmux kill-session -t "=$1" && reg_del "$1"
}

reg_get() { awk -F'\t' -v n="$1" '$1 == n {print; exit}' "$REG"; }

# Writers hold the registry lock. Publish the whole row in one rename so menu
# readers always see either the previous or the updated registry.
reg_write() {
  local name="$1" tmp
  shift
  tmp=$(mktemp -- "$REG.XXXXXX") || return 1
  if {
    awk -F'\t' -v n="$name" '$1 != n && $1 != ""' "$REG" &&
      { [ "$#" -eq 0 ] || printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$@"; }
  } > "$tmp" && mv -- "$tmp" "$REG"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

reg_del() { reg_write "$1"; }

reg_set() {
  local created activity
  IFS=' ' read -r created activity < <(
    tmux display-message -p -t "=$1:" '#{session_created} #{session_activity}' 2>/dev/null </dev/null
  )
  # A dash preserves an unknown conversation ID as a field in the TSV.
  reg_write "$1" "$2" "${3:--}" "$(date '+%Y-%m-%d %H:%M')" "$AGENT" "${created:--}" "${activity:--}"
}

reg_touch() {
  local sid
  session_ours "$1" || return 1
  sid=$(awk -F'\t' -v n="$1" '$1 == n {print $3; exit}' "$REG")
  reg_set "$1" "$2" "$sid"
}
