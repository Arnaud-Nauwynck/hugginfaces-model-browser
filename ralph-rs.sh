#!/usr/bin/env bash
# ralph.sh: Ralph loop over beads. Each iteration claims one ready bead and
# runs a fresh `claude -p` on it. If the bead is not closed afterwards (claude
# crashed, or the agent left the bead in progress), the attempt counts as failed
# and claude is relaunched on the same bead with the next model in MODELS.
# The first model depends on the bead's size label: size=S starts with haiku, size=M with
# sonnet, size=L with opus; stronger models in MODELS are then tried on failure.
# If the agent gives up without closing the bead, the next model is tried on the bead.
# If the agent hits an external blocker (missing credentials, a human decision,
# an unavailable dependency), it adds the label ralph-blocked and stops; the loop
# then does not escalate, and the bead is skipped by later runs until a human
# removes the label. Epic beads (issue_type "epic" or label "epic"), beads labelled
# ralph-blocked, and beads that already have an assignee are never claimed, and each
# bead is tried at most once per run. The epic label is ignored on a child bead (one
# with a parent), and a ralph-blocked label that the child inherits from a blocked
# parent does not block it.
# The agent is told not to unclaim its bead: the script keeps the claim across the
# attempts and releases it only after the last claude has exited, so two workers
# never run agents on the same bead at once.
# When the bead is closed, or the last model has been tried, the loop moves on. If a bead
# is given up with edits left in the working tree, they are saved as a patch in LOG_DIR
# and the run stops (exit 1), so the next bead does not start on them. Changes to the
# .beads/*.jsonl exports, LOG_DIR and STOP_FILE do not count. Workers sharing one working tree cannot
# be told apart: edits made meanwhile by another worker are included.
# When an attempt ends, every process it left behind (dev servers, daemons) is stopped
# before the next attempt or bead starts.
# If the script itself gets SIGINT, SIGTERM, SIGHUP or SIGPIPE (its output reader is gone),
# it stops the running claude, every process started by the claudes of this run (daemons
# included), and unclaims the current bead with reason "process stopped".
#
# Usage (from the repo root):
#   bash ralph.sh
#   ASSIGNEE=worker-1 MAX_ITER=10 bash ralph.sh
#   MODELS="sonnet opus" bash ralph.sh
#
# Env vars:
#   ASSIGNEE   name recorded on claimed beads   (default: ralph-<pid>)
#   MAX_ITER   maximum number of iterations      (default: 50)
#   LOG_DIR    where per-bead claude logs go     (default: .ralph-logs)
#   STOP_FILE  create this file to stop cleanly (default: .ralph-stop)
#              Stopping:
#                - all workers sharing the file: touch .ralph-stop. Each worker
#                  stops after its current bead. The file is not removed by the
#                  workers, so every one of them sees it.
#                - one worker only: start it with its own STOP_FILE (for example
#                  STOP_FILE=.ralph-stop-worker-1), then touch that file.
#              Clearing: a worker refuses to start while its stop file exists.
#                Remove the file (rm .ralph-stop) before starting workers again.
#                Starting a worker never cancels a stop still pending for others.
#   MODELS     models tried in order per bead, space-separated
#              (default: "haiku sonnet opus"). A bead labelled size=S, size=M or
#              size=L starts at the first entry containing haiku, sonnet or opus;
#              without a size label, or without such an entry, at the first model
#   CLAUDE_ARGS replaces the default claude args (DEFAULT_CLAUDE_ARGS below),
#               split on whitespace; set it to "" to run claude with no extra args
#   KILL_GRACE_SECS  seconds between SIGTERM and SIGKILL when stopping the agent's
#               processes, on a signal or after an attempt (default: 5)
#   HEARTBEAT_SECS  seconds between `bd heartbeat` calls on the claimed bead while
#               claude runs; must stay well below the 5-minute claim lease (default: 60)
#   BD_TIMEOUT_SECS  upper bound for the bd calls made during a shutdown, so a held
#               database lock cannot hang the script (default: 60)
#   BD_SHOW_TRIES  a failed `bd show` is retried this many times before the bead counts
#               as unreadable; then the run stops and names the bead, it never escalates
#               to a stronger model (default: 5)
#   BD_RETRY_SECS  seconds between those retries (default: 3)
#   MAX_ATTEMPT_SECS  longest time one claude attempt may run; a claude still running
#               then is stopped and the attempt counts as failed (default: 3600)
#   CLOSE_GRACE_SECS  once the bead is closed, claude gets this many seconds to exit on
#               its own (its final answer reaches the log); then it is stopped, so the
#               next bead starts (default: 5)
#   POLL_SECS  seconds between checks of the bead and of claude while it runs (default: 3)
#   MAX_FAST_FAILS stop the whole run after this many failed claude attempts in a row,
#               across models and beads, whatever their length: every non-zero exit
#               (including a time limit stop) counts, and only a clean exit (status 0)
#               resets the count. The current bead is released and the script exits 1
#               (default: 3). Lets an expired login, usage limit, network outage or
#               bad model name stop the run instead of burning through the backlog,
#               even when claude retries for minutes before each failure.

# set -x

set -uo pipefail

ASSIGNEE="${ASSIGNEE:-ralph-$$}"
MAX_ITER="${MAX_ITER:-50}"
LOG_DIR="${LOG_DIR:-.ralph-logs}"
STOP_FILE="${STOP_FILE:-.ralph-stop}"
MODELS="${MODELS:-haiku sonnet opus}"
MAX_FAST_FAILS="${MAX_FAST_FAILS:-3}"
KILL_GRACE_SECS="${KILL_GRACE_SECS:-5}"
HEARTBEAT_SECS="${HEARTBEAT_SECS:-60}"
BD_TIMEOUT_SECS="${BD_TIMEOUT_SECS:-60}"
# A bd show that fails is retried this many times, BD_RETRY_SECS apart, before the
# bead counts as unreadable (the run then stops instead of escalating).
BD_SHOW_TRIES="${BD_SHOW_TRIES:-5}"
BD_RETRY_SECS="${BD_RETRY_SECS:-3}"
MAX_ATTEMPT_SECS="${MAX_ATTEMPT_SECS:-3600}"
CLOSE_GRACE_SECS="${CLOSE_GRACE_SECS:-5}"
POLL_SECS="${POLL_SECS:-3}"
read -r -a MODEL_LIST <<<"$MODELS"
if (( ${#MODEL_LIST[@]} == 0 )); then
  echo "ralph: MODELS is empty" >&2
  exit 1
fi
# Every bd call made by this script (and by the claude agents it starts)
# records ASSIGNEE as the actor, so claims are attributed to this worker.
export BEADS_ACTOR="$ASSIGNEE"
# JAVA_HOME: the agents inherit it from this script, so mvn and java use the JDK
# set here. RALPH_JAVA_HOME, when set, overrides the caller's JAVA_HOME. There is no
# allow rule for it: a `JAVA_HOME=...` prefix rule would also approve whatever
# command follows the assignment.
if [[ -n "${RALPH_JAVA_HOME:-}" ]]; then JAVA_HOME=$RALPH_JAVA_HOME; fi
if [[ -n "${JAVA_HOME:-}" ]]; then export JAVA_HOME; fi
# Repository the agents work in. Plain `git -C <this repo>` is denied below, so
# fixture repositories are the only targets for `git -C`.
REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || true)
REPO_DENY_RULES=('Bash(git -C .:*)')
if [[ -n "$REPO_ROOT" ]]; then REPO_DENY_RULES+=("Bash(git -C $REPO_ROOT:*)"); fi
# Default permissions for the headless agents: edit files without prompting,
# run the `bd` subcommands the prompt uses (show, comments, create, update, close;
# not unclaim, which the prompt forbids, and not delete or dolt push, which are denied
# below) and the build tools, and look things up on the web
# (some beads need current facts, e.g. licence terms), drive a browser with
# Playwright (`npx playwright ...`, `npx @playwright/test ...`) for UI beads, and
# start a local PostgreSQL for the Pg* tests (initdb and pg_ctl from the PostgreSQL 16
# install). An array, so every rule stays one argument even when it contains a space.
# bd: only the subcommands above are allowed, with no global option in front. A command
# such as `bd -C <dir> delete` or `bd --db <x> dolt push` matches no allow rule, so it is
# refused in headless mode; `bd delete` and `bd dolt push` are also denied outright.
# git: only status, diff, log and show run in this repo. `git -C <dir> ...` is allowed
# so that fixture repositories can be built and committed, and the rules above deny
# every `git -C` aimed at this repo. Plain `git commit|push|reset|clean|checkout|switch|
# restore|stash` stay denied. Other git forms (`git -c`, `git --git-dir`, `git add`
# in this repo) are not allowed at all.
# This is a guard against mistakes, not a sandbox. Known limits:
#   - `git -C` can name this repo by a relative or symlinked path the deny rules miss.
#   - mvn, npm, java, npx and the agents' file edits can run arbitrary code (or edit
#     .git/config and hooks); WebSearch and WebFetch let fetched text steer the agent.
#   Real isolation needs a container or sandbox.
DEFAULT_CLAUDE_ARGS=(
  --permission-mode acceptEdits
  --allowedTools 'Bash(bd show:*)' 'Bash(bd comments:*)' 'Bash(bd create:*)'
                 'Bash(bd update:*)' 'Bash(bd close:*)'
                 'Bash(git status:*)' 'Bash(git diff:*)' 'Bash(git log:*)'
                 'Bash(git show:*)' 'Bash(git -C:*)'
                 'Bash(mvn:*)' 'Bash(./mvnw:*)' 'Bash(java:*)' 'Bash(npm:*)'
                 'Bash(npx playwright:*)' 'Bash(npx @playwright/test:*)'
                 'Bash(/usr/lib/postgresql/16/bin/initdb:*)' 'Bash(/usr/lib/postgresql/16/bin/pg_ctl:*)'
                 WebSearch WebFetch
  --disallowedTools 'Bash(bd delete:*)' 'Bash(bd dolt push:*)'
                    'Bash(git commit:*)' 'Bash(git push:*)' 'Bash(git reset:*)'
                    'Bash(git clean:*)' 'Bash(git checkout:*)' 'Bash(git switch:*)'
                    'Bash(git restore:*)' 'Bash(git stash:*)'
                    "${REPO_DENY_RULES[@]}"
)
# A CLAUDE_ARGS env var replaces the defaults. It is split on whitespace, so it
# only suits flags whose values contain no spaces; CLAUDE_ARGS="" means no extra args.
if [[ -n "${CLAUDE_ARGS+x}" ]]; then
  read -r -a CLAUDE_ARGS_LIST <<<"$CLAUDE_ARGS"
else
  CLAUDE_ARGS_LIST=("${DEFAULT_CLAUDE_ARGS[@]}")
fi

# Opt in to the v2 JSON envelope early (silences bd's v2.0 NOTE). With it,
# --json output is {"data": [...], "schema_version": ...}, so read .data[0].
export BD_JSON_ENVELOPE=1

for cmd in bd claude jq setsid pgrep ps awk grep; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "ralph: missing command: $cmd" >&2; exit 1; }
done

# A stop file left over from an earlier stop, or one already touched for workers
# that are still running, must not be cancelled by a new worker: refuse to start
# until the user removes it. Workers never delete the stop file themselves.
if [[ -e "$STOP_FILE" ]]; then
  echo "ralph: stop file $STOP_FILE exists; refusing to start. Remove it (rm $STOP_FILE) to run workers again." >&2
  exit 1
fi

mkdir -p "$LOG_DIR"

# Claim a bead for $ASSIGNEE. --claim is atomic: it sets the assignee to us and
# status to in_progress. Verify the assignee afterwards: a claim can report
# success without changing the owner when another worker holds a live claim.
claim_bead() {
  local id=$1
  bd update "$id" --claim >/dev/null || return 1
  [[ "$(bead_field "$id" assignee)" == "$ASSIGNEE" ]]
}

# Print the `bd show --json` answer for bead $1. A failed bd call (lock held, timeout,
# unreadable answer) is retried BD_SHOW_TRIES times, BD_RETRY_SECS apart; it fails
# (returns 1, prints nothing) when every try fails. Callers must not read a failure
# as a value: a closed bead that cannot be read must never start another model.
bead_json() {
  local try out
  for ((try = 1; try <= BD_SHOW_TRIES; try++)); do
    if out=$(bd_isolated show "$1" --json </dev/null 2>/dev/null) &&
       jq -e '.data[0]' <<<"$out" >/dev/null 2>&1; then
      printf '%s\n' "$out"
      return 0
    fi
    if (( try < BD_SHOW_TRIES )); then sleep "$BD_RETRY_SECS"; fi
  done
  return 1
}

# Print one field (status, assignee, ...) of a bead. `bd show --json` returns
# the issues in .data, so the field is at .data[0].<field>. Fails when the bead
# cannot be read; prints nothing when the field is empty.
bead_field() {
  local json
  json=$(bead_json "$1") || return 1
  jq -r --arg f "$2" '.data[0][$f] // empty' <<<"$json"
}

# Succeed when the bead JSON $1 (from bead_json) carries label $2.
json_has_label() {
  jq -e --arg l "$2" '(.data[0].labels // []) | index($l) != null' <<<"$1" >/dev/null
}

# Succeed when the bead carries label $2, fail when it does not or cannot be read.
bead_has_label() {
  local json
  json=$(bead_json "$1") || return 1
  json_has_label "$json" "$2"
}

# Print the index in MODEL_LIST of the first model to try on bead $1, from its size
# label (size=S: haiku, size=M: sonnet, size=L: opus; case-insensitive). Prints 0 when
# the bead has no known size or MODEL_LIST has no matching model. If a bead carries
# several size labels, the largest wins. Fails when the bead cannot be read.
start_model_index() {
  local labels family="" k json
  json=$(bead_json "$1") || return 1
  labels=$(jq -r '(.data[0].labels // [])[] | ascii_downcase' <<<"$json")
  if grep -qxF 'size=l' <<<"$labels"; then family=opus
  elif grep -qxF 'size=m' <<<"$labels"; then family=sonnet
  elif grep -qxF 'size=s' <<<"$labels"; then family=haiku
  fi
  if [[ -n "$family" ]]; then
    for ((k = 0; k < ${#MODEL_LIST[@]}; k++)); do
      if [[ "${MODEL_LIST[k]}" == *"$family"* ]]; then echo "$k"; return; fi
    done
  fi
  echo 0
}

# Label an agent adds to a bead when it hits an external blocker. It stops escalation.
BLOCKED_LABEL="ralph-blocked"

# Bead and claude process currently in flight, read by the signal handler.
CURRENT_ID=""
CLAUDE_PID=""
# Background heartbeat loop for the bead claimed by the running claude attempt.
HEARTBEAT_PID=""

# Print the pids of every descendant of pid $1, depth first.
descendant_pids() {
  local child
  for child in $(pgrep -P "$1" 2>/dev/null); do
    echo "$child"
    descendant_pids "$child"
  done
}

# Environment entry given to every claude started by this run and inherited by the
# processes it starts. It identifies daemons that left claude's process tree and
# session (e.g. a server started by pg_ctl), also those of earlier attempts.
AGENT_MARK="RALPH_AGENT_RUN=$$-$(date +%s%N)"
# Sessions the agent's processes were seen in, space-separated. A process keeps its
# session when its parent dies, so it is still found after claude itself is gone.
AGENT_SIDS=""

# Set AGENT_PIDS to the live (non-zombie) processes of the agent: claude, every process
# carrying AGENT_MARK, every process in a session of AGENT_SIDS, and all their
# descendants. Adds the sessions found to AGENT_SIDS, never this script's own session.
find_agent_pids() {
  local own_sid marked pid sid
  own_sid=$(ps -o sid= -p $$ | tr -d ' ')
  marked=$(grep -lzxF -- "$AGENT_MARK" /proc/[0-9]*/environ 2>/dev/null | cut -d/ -f3 | tr '\n' ' ')
  AGENT_PIDS=""
  while read -r pid sid; do
    AGENT_PIDS+=" $pid"
    if [[ "$sid" != "$own_sid" && " $AGENT_SIDS " != *" $sid "* ]]; then AGENT_SIDS+=" $sid"; fi
  done < <(ps -e -o pid=,ppid=,sid=,stat= |
    awk -v own="$own_sid" -v pids="$CLAUDE_PID $marked" -v sids="$AGENT_SIDS" '
      BEGIN {
        n = split(pids, p, " "); for (i = 1; i <= n; i++) member[p[i]] = 1
        n = split(sids, s, " "); for (i = 1; i <= n; i++) session[s[i]] = 1
      }
      $4 !~ /^Z/ { parent[$1] = $2; sid[$1] = $3 }
      END {
        do {
          changed = 0
          for (pid in parent) {
            if (!(pid in member) && ((parent[pid] in member) || (sid[pid] in session))) {
              member[pid] = 1; changed = 1
            }
            if ((pid in member) && sid[pid] != own && !(sid[pid] in session)) {
              session[sid[pid]] = 1; changed = 1
            }
          }
        } while (changed)
        for (pid in parent) if (pid in member) print pid, sid[pid]
      }')
}

# Succeed while process $1 is running. An exited process that nobody has waited for yet
# (a zombie) counts as gone, because kill -0 would still succeed on it.
agent_alive() {
  local st
  st=$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ') || return 1
  [[ -n "$st" && "$st" != Z* ]]
}

# Send SIGTERM to the agent's processes, wait up to KILL_GRACE_SECS for them to exit,
# then SIGKILL whatever is still alive. Ends by reaping claude. The known sessions are
# forgotten once they are empty, because their ids can then be reused by other programs.
stop_agent() {
  local tick
  find_agent_pids
  if [[ -n "$AGENT_PIDS" ]]; then kill -TERM $AGENT_PIDS 2>/dev/null; fi
  for ((tick = 0; tick < KILL_GRACE_SECS * 10; tick++)); do
    find_agent_pids
    [[ -n "$AGENT_PIDS" ]] || break
    sleep 0.1
  done
  # Repeated, because a process can fork between the scan and the SIGKILL.
  for ((tick = 0; tick < 10; tick++)); do
    find_agent_pids
    [[ -n "$AGENT_PIDS" ]] || break
    kill -KILL $AGENT_PIDS 2>/dev/null
    sleep 0.1
  done
  if [[ -n "$AGENT_PIDS" ]]; then
    echo "ralph: agent processes still running:$AGENT_PIDS" >&2
  else
    AGENT_SIDS=""
  fi
  if [[ -n "$CLAUDE_PID" ]]; then wait "$CLAUDE_PID" 2>/dev/null; fi
}

# Start a background loop that refreshes the lease of bead $1 every HEARTBEAT_SECS.
# Without it the 5-minute claim lease expires during a longer attempt and
# `bd reclaim` could hand the bead to a second worker. The loop polls its parent pid
# and ends within 2 seconds when this script is gone (even by SIGKILL), so a dead
# worker's lease expires. A heartbeat on a closed or reclaimed bead just fails, which
# is harmless. It runs outside the agent's session, so stop_agent does not kill it.
start_heartbeat() {
  local id=$1 owner=$$
  (
    next=$((SECONDS + HEARTBEAT_SECS))
    while sleep 2; do
      # /proc/<pid>/stat: pid (comm) state ppid ...
      read -r _ _ _ parent _ <"/proc/$BASHPID/stat"
      [[ "$parent" == "$owner" ]] || break
      if (( SECONDS >= next )); then
        bd heartbeat "$id" || true
        next=$((SECONDS + HEARTBEAT_SECS))
      fi
    done
  ) >/dev/null 2>&1 &
  HEARTBEAT_PID=$!
}

# Stop the heartbeat loop started by start_heartbeat, including its sleep and bd
# children, and reap it. Safe to call when no loop is running.
stop_heartbeat() {
  [[ -n "$HEARTBEAT_PID" ]] || return 0
  local pids
  pids=$(descendant_pids "$HEARTBEAT_PID")
  kill -TERM $pids "$HEARTBEAT_PID" 2>/dev/null
  wait "$HEARTBEAT_PID" 2>/dev/null
  HEARTBEAT_PID=""
}

# Run a bd command in its own session, bounded by BD_TIMEOUT_SECS. bd is a Go program
# with its own INT/TERM/HUP handlers, so a terminal Ctrl-C (or a held key) that reaches
# the script's foreground group would cancel it mid-release. Ignored dispositions are
# not enough for that: the new session has no controlling terminal and gets no such signal.
bd_isolated() {
  setsid --wait timeout "$BD_TIMEOUT_SECS" bd "$@"
}

# Release every unclosed bead still assigned to $ASSIGNEE, whatever status the agent
# left it in: an in_progress bead is unclaimed, any other one only loses its assignee.
# Covers the bead picked by the script and any other bead the agent claimed. Each
# release is a compare-and-swap on $ASSIGNEE, so beads of other workers are never
# touched. A release that fails is reported and the sweep goes on.
# Returns 0 only when the listing worked and every release succeeded, so a caller can
# tell "nothing is left claimed" from "some release failed".
release_own_beads() {
  local listing rows id status failed=0
  listing=$(bd_isolated list --assignee "$ASSIGNEE" --limit 0 --json </dev/null 2>/dev/null) ||
    { echo "ralph: could not list the beads of $ASSIGNEE; check them with: bd list --assignee $ASSIGNEE" >&2; return 1; }
  rows=$(jq -r '.data[] | select((.status // "") != "closed") | "\(.id) \(.status // "")"' <<<"$listing") || return 1
  while read -r id status; do
    [[ -n "$id" ]] || continue
    echo "ralph: releasing $id (status=$status, assignee $ASSIGNEE)."
    if [[ "$status" == "in_progress" ]]; then
      bd_isolated unclaim "$id" --if-assignee "$ASSIGNEE" </dev/null >&2
    else
      bd_isolated update "$id" --assignee "" --if-assignee "$ASSIGNEE" </dev/null >&2
    fi || { failed=1; echo "ralph: could not release $id; release it by hand with: bd update $id --assignee '' --if-assignee $ASSIGNEE" >&2; }
  done <<<"$rows"
  return "$failed"
}

# Stop the run because bead $1 cannot be read (bd show failed on every try), so its
# status is unknown and it may still be claimed. Nothing is escalated. Releases what
# can be released, then exits 1. $2 says what could not be read. Call it only from the
# main shell: it exits.
stop_on_unreadable_bead() {
  local id=$1 reason=$2
  echo "ralph: stopping: could not read $reason of $id after $BD_SHOW_TRIES bd show tries." >&2
  if release_own_beads; then
    echo "ralph: no bead left claimed by this run." >&2
  elif bd_isolated unclaim "$id" --if-assignee "$ASSIGNEE" </dev/null >/dev/null 2>&1; then
    echo "ralph: released $id, the only bead left claimed by this run." >&2
  else
    echo "ralph: $id may still be claimed by $ASSIGNEE; check it with: bd show $id, release it with: bd unclaim $id --if-assignee $ASSIGNEE" >&2
  fi
  exit 1
}

# Clear the assignee of a bead this run closed. A closed bead that a human reopens
# keeps its assignee otherwise, and `bd ready --unassigned` would never list it again.
# The compare-and-swap on $ASSIGNEE leaves a bead of another worker alone.
clear_closed_assignee() {
  local id=$1
  bd_isolated update "$id" --assignee "" --if-assignee "$ASSIGNEE" </dev/null >&2 ||
    echo "ralph: could not clear the assignee of closed $id; clear it by hand with: bd update $id --assignee '' --if-assignee $ASSIGNEE" >&2
}

# Print the open and in_progress beads that still have an assignee, which is why
# `bd ready --unassigned` skipped them, and how to free them. Prints nothing when
# there are none. Listing failures are reported and do not stop the run.
report_assigned_beads() {
  local listing rows id status assignee
  listing=$(bd_isolated list --limit 0 --json </dev/null 2>/dev/null) ||
    { echo "ralph: could not list the assigned beads; check them with: bd list --json" >&2; return 0; }
  rows=$(jq -r '.data[]
    | select((.status // "") == "open" or (.status // "") == "in_progress")
    | select((.assignee // "") != "")
    | "\(.id) \(.status) \(.assignee)"' <<<"$listing") || return 0
  [[ -n "$rows" ]] || return 0
  echo "ralph: open beads skipped because they still have an assignee:"
  while read -r id status assignee; do
    echo "   $id status=$status assignee=$assignee"
  done <<<"$rows"
  echo "ralph: a worker that died keeps its claim until the lease expires; free expired leases with: bd reclaim"
  echo "ralph: or free one by hand with: bd update <id> --assignee '' --if-assignee <assignee>"
}

# On SIGINT/SIGTERM/SIGHUP/SIGPIPE: stop the running claude agent and its processes, release
# the bead we hold with reason "process stopped", then exit. --if-assignee makes the
# release a compare-and-swap, so a claim now held by another worker is never clobbered.
on_signal() {
  local sig=$1 held_status="" held_assignee=""
  # Ignore repeated signals while cleaning up: a held key or a second Ctrl-C must not
  # stop the release. PIPE is ignored too: with `ralph-rs.sh 2>&1 | tee run.log`,
  # Ctrl-C also kills tee, and the next echo would otherwise die of SIGPIPE before the
  # bead is unclaimed. The bd calls below are isolated from the terminal (bd_isolated).
  trap '' INT TERM HUP PIPE
  echo "ralph: caught SIG$sig, stopping." >&2
  # The signal may arrive after claude was started but before CLAUDE_PID was set.
  if [[ -z "$CLAUDE_PID" && -n "$HEARTBEAT_PID" && "$!" != "$HEARTBEAT_PID" ]]; then CLAUDE_PID=$!; fi
  # Also needed when claude is not running: earlier attempts may have left processes.
  stop_agent
  # Stop renewing the lease before the unclaim, so no heartbeat races with it.
  stop_heartbeat
  if [[ -n "$CURRENT_ID" ]]; then
    echo "ralph: unclaiming $CURRENT_ID (process stopped)." >&2
    if ! bd_isolated unclaim "$CURRENT_ID" --reason "process stopped" --if-assignee "$ASSIGNEE" >&2; then
      # A mismatch is normal when the signal arrived before the claim: only report
      # a bead that we still hold and could not release. A closed bead keeps its
      # assignee, so it is excluded explicitly. The hint names the holder, so it works
      # when pasted by a user whose actor name differs.
      read -r held_status held_assignee <<<"$(bd_isolated show "$CURRENT_ID" --json 2>/dev/null |
        jq -r '.data[0] | "\(.status // "") \(.assignee // "")"' 2>/dev/null)"
      if [[ "$held_assignee" == "$ASSIGNEE" && "$held_status" != "closed" ]]; then
        echo "ralph: could not unclaim $CURRENT_ID; release it by hand with: bd unclaim $CURRENT_ID --if-assignee $ASSIGNEE" >&2
      fi
    fi
  fi
  # Other beads the agent claimed during this attempt are released too.
  release_own_beads || true
  case "$sig" in INT) exit 130 ;; TERM) exit 143 ;; HUP) exit 129 ;; PIPE) exit 141 ;; esac
}
trap 'on_signal INT' INT
trap 'on_signal TERM' TERM
trap 'on_signal HUP' HUP
# SIGPIPE: the reader of our output (e.g. tee or head) is gone. Clean up the same way,
# so the bead is released and the agent stopped even when nobody can read the log.
trap 'on_signal PIPE' PIPE

# Run one claude attempt on $id with $model. Attempt 1 gets the normal prompt;
# later attempts are told that an earlier attempt failed. claude runs in the
# background and is waited on, so a signal reaches the trap while it runs. Processes
# the attempt left behind are stopped before returning claude's exit code.
run_claude() {
  local id=$1 model=$2 attempt=$3 retry_note=""
  if (( attempt > 1 )); then
    retry_note=" A previous attempt at this bead failed and you are the stronger model taking over: run 'bd show $id --include-comments' first to see what was tried, and do not repeat a failed approach blindly."
  fi
  local prompt="Work on bead $id. You ($ASSIGNEE) have already claimed it: the assignee shown by bd show is you, so this is not another worker's claim. Run 'bd show $id' for the details. Implement it and run the relevant tests. Do not commit, push or discard changes in this repository. If the bead needs throwaway fixture repositories, always run git on them as 'git -C <dir> ...' (plain git commit, push, reset, clean, checkout, switch, restore and stash are denied). When it is done: run 'git status --short' to list the files you modified; run: bd comments add $id '<summary of the work, then the list of modified files>'; then run: bd close $id --reason '<one-line summary>'. If you are blocked by something outside your control (missing credentials, a human decision, an unavailable external dependency), run: bd comments add $id '<the blocker>'; then run: bd update $id --add-label $BLOCKED_LABEL; and stop. If you cannot finish it for any other reason (too hard, unclear, tests you cannot fix), run: bd comments add $id '<why it could not be finished>', and stop. Do not unclaim the bead yourself: leave the claim as it is, the script releases it after you stop.$retry_note"
  local log="$LOG_DIR/$id.$model.log" rc=0 stop_reason="" started closed_at=""

  # setsid puts claude in its own session, so the terminal's Ctrl-C reaches only
  # this script (its trap stops claude). --wait keeps $! alive until claude exits
  # and returns claude's exit code.
  start_heartbeat "$id"
  env "$AGENT_MARK" setsid --wait claude -p "$prompt" --model "$model" "${CLAUDE_ARGS_LIST[@]}" --output-format text > "$log" 2>&1 &
  CLAUDE_PID=$!
  # setsid does not fork here, so claude's pid is also its session id. Recorded now:
  # it finds leftovers without AGENT_MARK once claude is gone.
  AGENT_SIDS+=" $CLAUDE_PID"
  # Watch claude instead of waiting for it without a limit. A claude that keeps running
  # (e.g. a background dev server holds it open) is stopped once the bead is closed and
  # the grace period is over, or once MAX_ATTEMPT_SECS have passed. The sleep runs in the
  # background and is waited on, so a signal's trap runs at once rather than after the sleep.
  started=$SECONDS
  while agent_alive "$CLAUDE_PID"; do
    if [[ -z "$closed_at" && "$(bead_field "$id" status)" == "closed" ]]; then closed_at=$SECONDS; fi
    if [[ -n "$closed_at" ]] && (( SECONDS - closed_at >= CLOSE_GRACE_SECS )); then
      stop_reason="bead closed"
      break
    fi
    if (( SECONDS - started >= MAX_ATTEMPT_SECS )); then
      stop_reason="attempt time limit ${MAX_ATTEMPT_SECS}s reached"
      break
    fi
    sleep "$POLL_SECS" &
    wait $!
  done
  if [[ -n "$stop_reason" ]]; then
    echo "ralph: stopping claude on $id with $model ($stop_reason)." >&2
    # Stopping claude is ours to do, so only the time limit counts as a failed attempt.
    if [[ "$stop_reason" != "bead closed" ]]; then rc=124; fi
    stop_agent # also reaps claude
  else
    wait "$CLAUDE_PID" || rc=$?
  fi
  CLAUDE_PID=""
  # Before stop_agent: on_signal must not take a later $! for claude's pid.
  stop_heartbeat
  stop_agent
  return "$rc"
}

# Print the tree object of the working tree (tracked and untracked, minus ignored
# files), without touching the user's index or files: a copy of the index is updated
# with `git add -A` and written out as a tree. Starting from a copy keeps the tracked
# files that match an ignore rule. Fails when REPO_ROOT is unknown.
tree_snapshot() {
  local dir index tree="" rc=0
  [[ -n "$REPO_ROOT" ]] || return 1
  dir=$(mktemp -d) || return 1
  index=$(cd "$REPO_ROOT" && realpath -m "$(git rev-parse --git-path index)") || rc=1
  if (( rc == 0 )) && [[ -f "$index" ]]; then cp -p "$index" "$dir/index" || rc=1; fi
  if (( rc == 0 )) && GIT_INDEX_FILE="$dir/index" git -C "$REPO_ROOT" add -A >/dev/null 2>&1; then
    tree=$(GIT_INDEX_FILE="$dir/index" git -C "$REPO_ROOT" write-tree 2>/dev/null) || rc=1
  else
    rc=1
  fi
  rm -rf "$dir"
  if (( rc == 0 )); then echo "$tree"; fi
  return "$rc"
}

# Set DIFF_PATHS to the pathspecs compared between two snapshots: the whole repo
# except what changes without any edit by the agent, namely this script's logs and
# stop file (when inside the repo) and the beads files that `bd` itself rewrites.
set_diff_paths() {
  local path rel
  DIFF_PATHS=(':(top)' ':(top,exclude).beads/issues.jsonl' ':(top,exclude).beads/interactions.jsonl')
  for path in "$LOG_DIR" "$STOP_FILE"; do
    rel=$(realpath -m --relative-to="$REPO_ROOT" -- "$path") || continue
    if [[ "$rel" != "." && "$rel" != ".." && "$rel" != ../* ]]; then
      DIFF_PATHS+=(":(top,exclude,literal)$rel")
    fi
  done
}

# Save the edits a given-up bead left in the working tree (diff between two tree
# snapshots taken before and after its attempts) as a patch in LOG_DIR, and list
# the files on stderr. An earlier patch of the same bead is never overwritten.
# diff-tree is used so that the user's diff settings cannot alter the patch.
# Args: bead id, tree before, tree after. Sets PATCH_FILE.
save_unfinished_patch() {
  local id=$1 before=$2 after=$3 n=1
  PATCH_FILE="$LOG_DIR/$id.unfinished.patch"
  while [[ -e "$PATCH_FILE" ]]; do
    n=$((n + 1))
    PATCH_FILE="$LOG_DIR/$id.unfinished.$n.patch"
  done
  if git -C "$REPO_ROOT" diff-tree -r -p --binary "$before" "$after" -- "${DIFF_PATHS[@]}" > "$PATCH_FILE"; then
    echo "ralph: $id gave up and left unfinished edits in the working tree; patch saved to $PATCH_FILE:" >&2
  else
    echo "ralph: $id gave up and left unfinished edits in the working tree; writing the patch $PATCH_FILE FAILED:" >&2
  fi
  git -C "$REPO_ROOT" diff-tree -r --name-only "$before" "$after" -- "${DIFF_PATHS[@]}" | sed 's/^/   /' >&2
}

# Beads already tried in this run (claim refused, blocker signalled, or every
# model failed), as a JSON array. They can still be listed by `bd ready`, so they
# are excluded explicitly: otherwise the first one would be picked forever.
TRIED='[]'

# Set when a given-up bead left edits in the working tree. The run then stops, so
# the next bead never starts on top of them.
leftover_id=""

# Consecutive non-zero claude exits, across models and beads, whatever their duration.
# Reset only by a clean exit (status 0).
fast_fails=0

for ((i = 1; i <= MAX_ITER; i++)); do
  # The stop file is not removed here: every worker sharing it must see it.
  if [[ -e "$STOP_FILE" ]]; then
    echo "ralph: stop file $STOP_FILE found, stopping."
    exit 0
  fi

  # `bd ready --json` returns {"data": [...]}; take the first ready issue that
  # is not an epic. Epics are umbrella beads (issue_type "epic", or a bead
  # hand-labelled "epic") that one agent cannot close in one session, so they
  # are never claimed. Beads labelled ralph-blocked wait for a human to remove
  # the label. --unassigned leaves
  # out open beads that still have an assignee: --claim would refuse them.
  ready=$(bd ready --unassigned --limit 0 --json) || { echo "ralph: bd ready failed" >&2; exit 1; }
  # One row per candidate: "<id> <parent id or -> <1 if labelled ralph-blocked, else 0>".
  # `bd create --parent` copies the parent's labels to the child, so the epic label
  # only counts for a bead without a parent, and the blocked mark is checked below.
  rows=$(jq -r --argjson tried "$TRIED" --arg blocked "$BLOCKED_LABEL" '
    .data[]
    | select((.issue_type // "") != "epic")
    | select(.id as $id | $tried | index($id) | not)
    | ([.dependencies[]? | select(.type == "parent-child") | .depends_on_id][0] // "") as $parent
    | (.labels // []) as $labels
    | select($parent != "" or ($labels | index("epic") | not))
    | "\(.id) \(if $parent == "" then "-" else $parent end) \(if ($labels | index($blocked)) then 1 else 0 end)"' <<<"$ready")
  id=""
  while read -r cand parent blocked; do
    [[ -n "$cand" ]] || continue
    # A blocked mark on a child is inherited when its parent carries it too: skip
    # only a child whose own mark is not explained by the parent's.
    if [[ "$blocked" == 1 ]]; then
      [[ "$parent" != "-" ]] || continue
      # An unreadable parent can neither explain the mark nor clear it: stop, claim nothing.
      parent_json=$(bead_json "$parent") ||
        { echo "ralph: could not read the parent $parent of $cand; stopping before any claim." >&2; exit 1; }
      json_has_label "$parent_json" "$BLOCKED_LABEL" || continue
    fi
    id=$cand
    break
  done <<<"$rows"
  if [[ -z "$id" ]]; then
    report_assigned_beads
    echo "ralph: no untried ready beads left after $((i - 1)) iterations."
    exit 0
  fi

  TRIED=$(jq -c --arg id "$id" '. + [$id]' <<<"$TRIED")

  # CURRENT_ID is set before the claim so a signal at any point after this line
  # releases the bead (the handler's unclaim is a no-op when we do not hold it).
  CURRENT_ID="$id"
  if ! claim_bead "$id"; then
    echo "ralph: could not claim $id for $ASSIGNEE (held by another worker?), skipping." >&2
    # The claim may have succeeded before the verification failed: release it.
    # --if-assignee makes this a no-op when another worker holds the bead.
    bd unclaim "$id" --if-assignee "$ASSIGNEE" >/dev/null 2>&1 || true
    CURRENT_ID=""
    continue
  fi

  echo "== iteration $i/$MAX_ITER: $id"
  closed=0
  abort=0
  # Working tree before the attempts: edits made by this bead are the difference
  # from this snapshot. Edits already there (the user's own) are never touched.
  tree_before=$(tree_snapshot) || { tree_before=""; echo "ralph: cannot snapshot the working tree; leftover edits of $id will not be detected." >&2; }
  first=$(start_model_index "$id") || stop_on_unreadable_bead "$id" "the labels"
  unreadable_id=""
  for ((a = first; a < ${#MODEL_LIST[@]}; a++)); do
    model=${MODEL_LIST[a]}
    attempt=$((a - first + 1))
    if (( attempt > 1 )); then
      # The claim is normally still ours. Take it back if the agent released it anyway.
      if [[ "$(bead_field "$id" assignee)" != "$ASSIGNEE" ]] && ! claim_bead "$id"; then
        echo "ralph: could not re-claim $id for retry, giving up on it." >&2
        break
      fi
    fi
    echo "   attempt $attempt/$((${#MODEL_LIST[@]} - first)): model=$model"
    rc=0
    attempt_start=$SECONDS
    run_claude "$id" "$model" "$attempt" || rc=$?
    attempt_secs=$((SECONDS - attempt_start))
    attempt_log="$LOG_DIR/$id.$model.log"
    if (( rc != 0 )); then
      echo "ralph: claude exited non-zero on $id with $model (log: $attempt_log)" >&2
    fi
    if (( rc != 0 )); then
      fast_fails=$((fast_fails + 1))
    else
      fast_fails=0
    fi

    # Read the bead once for both checks. When it cannot be read, or has no status,
    # nothing is known: a closed bead must not get a stronger model, so the run stops.
    if ! state=$(bead_json "$id"); then
      unreadable_id=$id
      break
    fi
    status=$(jq -r '.data[0].status // ""' <<<"$state")
    if [[ -z "$status" ]]; then
      unreadable_id=$id
      break
    fi
    if [[ "$status" == "closed" ]]; then
      closed=1
      break
    fi
    # An explicit blocker signal (the ralph-blocked label) means the agent hit an
    # external blocker that a stronger model cannot fix, so do not escalate.
    if json_has_label "$state" "$BLOCKED_LABEL"; then
      echo "ralph: $id blocked by $model (label $BLOCKED_LABEL, see its comments); not escalating."
      break
    fi
    # Repeated failed attempts point at the environment (login, quota, network,
    # model name, CLAUDE_ARGS), not at the bead: stop the run instead of trying
    # the rest of the backlog.
    if (( fast_fails >= MAX_FAST_FAILS )); then
      echo "ralph: $fast_fails failed attempts in a row (last: $id with $model, ${attempt_secs}s, rc=$rc); stopping." >&2
      echo "ralph: log of the failed attempt: $attempt_log" >&2
      echo "ralph: last lines of that log:" >&2
      tail -n 20 "$attempt_log" >&2 2>/dev/null || true
      abort=1
      break
    fi
    # Any other give-up (plain unclaim, crash, still in progress) escalates to the next model.
    echo "ralph: $id not closed after attempt with $model."
  done

  # A closed bead gives up its assignee, so a later reopen makes it ready again.
  if (( closed )); then
    clear_closed_assignee "$id"
  fi
  # Release the bead if no attempt closed it, so it does not stay stuck in
  # in_progress. run_claude has returned, so no agent of ours is still editing.
  # The sweep also covers beads the agent set to open, blocked or deferred, and any
  # other bead it claimed, so no unclosed bead stays assigned to this worker.
  release_ok=0
  release_own_beads && release_ok=1
  # A bead given up with edits left in the working tree: keep them as a patch and
  # stop the run after reporting, so no later bead starts on them.
  if (( ! closed )) && [[ -n "$tree_before" ]]; then
    tree_after=$(tree_snapshot) || tree_after=""
    if [[ -z "$tree_after" ]]; then
      echo "ralph: cannot snapshot the working tree after $id; leftover edits not checked." >&2
    else
      set_diff_paths
      if ! git -C "$REPO_ROOT" diff-tree -r --quiet "$tree_before" "$tree_after" -- "${DIFF_PATHS[@]}"; then
        save_unfinished_patch "$id" "$tree_before" "$tree_after"
        leftover_id=$id
      fi
    fi
  fi
  CURRENT_ID=""

  # Report the outcome of this bead: its final status and latest comment.
  result=$(bd show "$id" --json --include-comments 2>/dev/null)
  final_status=$(jq -r '.data[0].status // "unknown"' <<<"$result")
  final_assignee=$(jq -r '.data[0].assignee // "none"' <<<"$result")
  last_comment=$(jq -r '(.data[0].comments // []) | last | (.text // .body // .content // empty)' <<<"$result")
  echo "== result $id: status=$final_status assignee=$final_assignee"
  if [[ -n "$last_comment" ]]; then
    echo "   last comment: $last_comment"
  else
    echo "   last comment: (none)"
  fi
  if [[ -n "$unreadable_id" ]]; then
    echo "ralph: stopping: could not read the status of $unreadable_id after $BD_SHOW_TRIES bd show tries; not escalating." >&2
    # The claim is still ours unless released: --if-assignee makes this safe on any status.
    unreadable_released=0
    if (( ! release_ok )) && bd_isolated unclaim "$unreadable_id" --if-assignee "$ASSIGNEE" </dev/null >/dev/null 2>&1; then
      unreadable_released=1
    fi
    if (( release_ok )); then
      echo "ralph: no bead left claimed by this run." >&2
    elif (( unreadable_released )); then
      echo "ralph: released $unreadable_id, but some other release failed (see above); check: bd list --assignee $ASSIGNEE" >&2
    else
      echo "ralph: $unreadable_id may still be claimed by $ASSIGNEE; check it with: bd show $unreadable_id, release it with: bd unclaim $unreadable_id --if-assignee $ASSIGNEE" >&2
    fi
    exit 1
  fi
  if (( abort )); then
    if (( release_ok )); then
      echo "ralph: aborted after $MAX_FAST_FAILS failed attempts in a row; no bead left claimed by this run." >&2
    else
      echo "ralph: aborted after $MAX_FAST_FAILS failed attempts in a row; some beads may still be claimed by $ASSIGNEE (see the release errors above)." >&2
    fi
    exit 1
  fi
  if [[ -n "$leftover_id" ]]; then
    echo "ralph: stopping: $leftover_id left edits in the working tree (patch in $PATCH_FILE). Review them, then restart the run." >&2
    exit 1
  fi
done

echo "ralph: reached MAX_ITER=$MAX_ITER."
