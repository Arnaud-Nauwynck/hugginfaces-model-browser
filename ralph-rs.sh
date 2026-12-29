#!/usr/bin/env bash
# ralph.sh: Ralph loop over beads. Each iteration claims one ready bead and
# runs a fresh `claude -p` on it. If the bead is not closed afterwards (claude
# crashed, or the agent left the bead in progress), the attempt counts as failed
# and claude is relaunched on the same bead with the next model in MODELS.
# If the agent gives up with a plain unclaim, the next model is tried on the bead.
# If the agent hits an external blocker (missing credentials, a human decision,
# an unavailable dependency), it adds the label ralph-blocked and unclaims; the loop
# then does not escalate, and the bead is skipped by later runs until a human
# removes the label. Epic beads (issue_type "epic" or label "epic"), beads labelled
# ralph-blocked, and beads that already have an assignee are never claimed, and each
# bead is tried at most once per run.
# When the bead is closed, or every model has been tried, the loop moves on.
# When an attempt ends, every process it left behind (dev servers, daemons) is stopped
# before the next attempt or bead starts.
# If the script itself gets SIGINT, SIGTERM or SIGHUP, it stops the running
# claude, every process started by the claudes of this run (daemons included), and
# unclaims the current bead with reason "process stopped".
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
#              (default: "haiku sonnet opus")
#   CLAUDE_ARGS replaces the default claude args (DEFAULT_CLAUDE_ARGS below),
#               split on whitespace; set it to "" to run claude with no extra args
#   KILL_GRACE_SECS  seconds between SIGTERM and SIGKILL when stopping the agent's
#               processes, on a signal or after an attempt (default: 5)
#   HEARTBEAT_SECS  seconds between `bd heartbeat` calls on the claimed bead while
#               claude runs; must stay well below the 5-minute claim lease (default: 60)
#   FAST_FAIL_SECS  a claude attempt that exits non-zero in fewer seconds than this
#               is a quick failure (default: 30)
#   MAX_FAST_FAILS stop the whole run after this many quick failures in a row,
#               across models and beads; the current bead is released and the
#               script exits 1 (default: 3). A clean exit or a longer attempt resets
#               the count. Lets an expired login, usage limit, network outage or
#               bad model name stop the run instead of burning through the backlog.

# set -x

set -uo pipefail

ASSIGNEE="${ASSIGNEE:-ralph-$$}"
MAX_ITER="${MAX_ITER:-50}"
LOG_DIR="${LOG_DIR:-.ralph-logs}"
STOP_FILE="${STOP_FILE:-.ralph-stop}"
MODELS="${MODELS:-haiku sonnet opus}"
FAST_FAIL_SECS="${FAST_FAIL_SECS:-30}"
MAX_FAST_FAILS="${MAX_FAST_FAILS:-3}"
KILL_GRACE_SECS="${KILL_GRACE_SECS:-5}"
HEARTBEAT_SECS="${HEARTBEAT_SECS:-60}"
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
# run `bd` (show/close/unclaim) and the build tools, and look things up on the web
# (some beads need current facts, e.g. licence terms), drive a browser with
# Playwright (`npx playwright ...`, `npx @playwright/test ...`) for UI beads, and
# start a local PostgreSQL for the Pg* tests (initdb and pg_ctl from the PostgreSQL 16
# install). An array, so every rule stays one argument even when it contains a space.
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
  --allowedTools 'Bash(bd:*)' 'Bash(git status:*)' 'Bash(git diff:*)' 'Bash(git log:*)'
                 'Bash(git show:*)' 'Bash(git -C:*)'
                 'Bash(mvn:*)' 'Bash(./mvnw:*)' 'Bash(java:*)' 'Bash(npm:*)'
                 'Bash(npx playwright:*)' 'Bash(npx @playwright/test:*)'
                 'Bash(/usr/lib/postgresql/16/bin/initdb:*)' 'Bash(/usr/lib/postgresql/16/bin/pg_ctl:*)'
                 WebSearch WebFetch
  --disallowedTools 'Bash(git commit:*)' 'Bash(git push:*)' 'Bash(git reset:*)'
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

# Print one field (status, assignee, ...) of a bead. `bd show --json` returns
# the issues in .data, so the field is at .data[0].<field>.
bead_field() {
  bd show "$1" --json 2>/dev/null | jq -r --arg f "$2" '.data[0][$f] // empty'
}

# Succeed when the bead carries label $2.
bead_has_label() {
  bd show "$1" --json 2>/dev/null | jq -e --arg l "$2" '(.data[0].labels // []) | index($l) != null' >/dev/null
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

# On SIGINT/SIGTERM/SIGHUP: stop the running claude agent and its processes, release
# the bead we hold with reason "process stopped", then exit. --if-assignee makes the
# release a compare-and-swap, so a claim now held by another worker is never clobbered.
on_signal() {
  local sig=$1
  # Ignore repeated signals while cleaning up. Ignored dispositions are inherited by
  # children started afterwards, so bd unclaim is also protected.
  trap '' INT TERM HUP
  echo "ralph: caught SIG$sig, stopping." >&2
  # The signal may arrive after claude was started but before CLAUDE_PID was set.
  if [[ -z "$CLAUDE_PID" && -n "$HEARTBEAT_PID" && "$!" != "$HEARTBEAT_PID" ]]; then CLAUDE_PID=$!; fi
  # Also needed when claude is not running: earlier attempts may have left processes.
  stop_agent
  # Stop renewing the lease before the unclaim, so no heartbeat races with it.
  stop_heartbeat
  if [[ -n "$CURRENT_ID" ]]; then
    echo "ralph: unclaiming $CURRENT_ID (process stopped)." >&2
    if ! bd unclaim "$CURRENT_ID" --reason "process stopped" --if-assignee "$ASSIGNEE" >&2; then
      # A mismatch is normal when the signal arrived before the claim: only report
      # a bead that we still hold and could not release.
      if [[ "$(bead_field "$CURRENT_ID" assignee)" == "$ASSIGNEE" ]]; then
        echo "ralph: could not unclaim $CURRENT_ID; release it by hand with: bd unclaim $CURRENT_ID" >&2
      fi
    fi
  fi
  case "$sig" in INT) exit 130 ;; TERM) exit 143 ;; HUP) exit 129 ;; esac
}
trap 'on_signal INT' INT
trap 'on_signal TERM' TERM
trap 'on_signal HUP' HUP

# Run one claude attempt on $id with $model. Attempt 1 gets the normal prompt;
# later attempts are told that an earlier attempt failed. claude runs in the
# background and is waited on, so a signal reaches the trap while it runs. Processes
# the attempt left behind are stopped before returning claude's exit code.
run_claude() {
  local id=$1 model=$2 attempt=$3 retry_note=""
  if (( attempt > 1 )); then
    retry_note=" A previous attempt at this bead failed and you are the stronger model taking over: run 'bd show $id --include-comments' first to see what was tried, and do not repeat a failed approach blindly."
  fi
  local prompt="Work on bead $id. You ($ASSIGNEE) have already claimed it: the assignee shown by bd show is you, so this is not another worker's claim. Run 'bd show $id' for the details. Implement it and run the relevant tests. Do not commit, push or discard changes in this repository. If the bead needs throwaway fixture repositories, always run git on them as 'git -C <dir> ...' (plain git commit, push, reset, clean, checkout, switch, restore and stash are denied). When it is done: run 'git status --short' to list the files you modified; run: bd comments add $id '<summary of the work, then the list of modified files>'; then run: bd close $id --reason '<one-line summary>'. If you are blocked by something outside your control (missing credentials, a human decision, an unavailable external dependency), run: bd comments add $id '<the blocker>'; then run: bd update $id --add-label $BLOCKED_LABEL; then run: bd unclaim $id; and stop. If you cannot finish it for any other reason (too hard, unclear, tests you cannot fix), run: bd comments add $id '<why it could not be finished>', then run: bd unclaim $id and stop.$retry_note"
  local log="$LOG_DIR/$id.$model.log" rc=0

  # setsid puts claude in its own session, so the terminal's Ctrl-C reaches only
  # this script (its trap stops claude). --wait keeps $! alive until claude exits
  # and returns claude's exit code.
  start_heartbeat "$id"
  env "$AGENT_MARK" setsid --wait claude -p "$prompt" --model "$model" "${CLAUDE_ARGS_LIST[@]}" --output-format text > "$log" 2>&1 &
  CLAUDE_PID=$!
  # setsid does not fork here, so claude's pid is also its session id. Recorded now:
  # it finds leftovers without AGENT_MARK once claude is gone.
  AGENT_SIDS+=" $CLAUDE_PID"
  wait "$CLAUDE_PID" || rc=$?
  CLAUDE_PID=""
  # Before stop_agent: on_signal must not take a later $! for claude's pid.
  stop_heartbeat
  stop_agent
  return "$rc"
}

# Beads already tried in this run (claim refused, blocker signalled, or every
# model failed), as a JSON array. They can still be listed by `bd ready`, so they
# are excluded explicitly: otherwise the first one would be picked forever.
TRIED='[]'

# Consecutive quick non-zero claude exits, across models and beads. Reset by any
# clean exit or attempt that ran at least FAST_FAIL_SECS seconds.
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
  id=$(jq -r --argjson tried "$TRIED" --arg blocked "$BLOCKED_LABEL" '
    [.data[]
     | select((.issue_type // "") != "epic")
     | select((.labels // []) | index("epic") | not)
     | select((.labels // []) | index($blocked) | not)
     | select(.id as $id | $tried | index($id) | not)][0].id // empty' <<<"$ready")
  if [[ -z "$id" ]]; then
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
  for ((a = 0; a < ${#MODEL_LIST[@]}; a++)); do
    model=${MODEL_LIST[a]}
    attempt=$((a + 1))
    if (( a > 0 )); then
      # A failed attempt may have released the claim: take it back before retrying.
      if [[ "$(bead_field "$id" assignee)" != "$ASSIGNEE" ]] && ! claim_bead "$id"; then
        echo "ralph: could not re-claim $id for retry, giving up on it." >&2
        break
      fi
    fi
    echo "   attempt $attempt/${#MODEL_LIST[@]}: model=$model"
    rc=0
    attempt_start=$SECONDS
    run_claude "$id" "$model" "$attempt" || rc=$?
    attempt_secs=$((SECONDS - attempt_start))
    attempt_log="$LOG_DIR/$id.$model.log"
    if (( rc != 0 )); then
      echo "ralph: claude exited non-zero on $id with $model (log: $attempt_log)" >&2
    fi
    if (( rc != 0 && attempt_secs < FAST_FAIL_SECS )); then
      fast_fails=$((fast_fails + 1))
    else
      fast_fails=0
    fi

    if [[ "$(bead_field "$id" status)" == "closed" ]]; then
      closed=1
      break
    fi
    # An explicit blocker signal (the ralph-blocked label) means the agent hit an
    # external blocker that a stronger model cannot fix, so do not escalate.
    if bead_has_label "$id" "$BLOCKED_LABEL"; then
      echo "ralph: $id blocked by $model (label $BLOCKED_LABEL, see its comments); not escalating."
      break
    fi
    # Repeated quick failures point at the environment (login, quota, network,
    # model name, CLAUDE_ARGS), not at the bead: stop the run instead of trying
    # the rest of the backlog.
    if (( fast_fails >= MAX_FAST_FAILS )); then
      echo "ralph: $fast_fails quick failures in a row (last: $id with $model, ${attempt_secs}s); stopping." >&2
      echo "ralph: log of the failed attempt: $attempt_log" >&2
      echo "ralph: last lines of that log:" >&2
      tail -n 20 "$attempt_log" >&2 2>/dev/null || true
      abort=1
      break
    fi
    # Any other give-up (plain unclaim, crash, still in progress) escalates to the next model.
    echo "ralph: $id not closed after attempt with $model."
  done

  # Safety net: if no attempt closed the bead, release it so it does not stay
  # stuck in in_progress. Only unclaim when we still hold it, never another
  # worker's claim.
  if (( ! closed )); then
    status=$(bead_field "$id" status)
    assignee=$(bead_field "$id" assignee)
    if [[ "$status" == "in_progress" && "$assignee" == "$ASSIGNEE" ]]; then
      echo "ralph: $id still in_progress, unclaiming."
      if ! bd unclaim "$id"; then
        echo "ralph: could not unclaim $id; release it by hand with: bd unclaim $id" >&2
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
  if (( abort )); then
    echo "ralph: aborted after $MAX_FAST_FAILS quick failures in a row; no bead left claimed by this run." >&2
    exit 1
  fi
done

echo "ralph: reached MAX_ITER=$MAX_ITER."
