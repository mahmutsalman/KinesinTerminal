#!/bin/sh
# Claude Code SessionStart hook: records which conversation runs in which terminal (tty).
#
# Kinesin Terminal reads ~/.claude/tab-sessions.json to know which conversation each tab holds, so it can bring
# them all back after a quit, crash or shutdown. Only the claude process knows its own session id, so it has to
# record it here while it is alive.
#
# The tty is read from the claude ANCESTOR, not this process: Claude Code runs hooks without a controlling terminal.
# If no claude ancestor with a real terminal is found, nothing is recorded (a wrong tty would resume the wrong
# conversation in a tab, so this fails closed).
#
# Input: hook JSON on stdin. Output: none.

STORE="$HOME/.claude/tab-sessions.json"

# Find the `claude` process that invoked this hook and take ITS tty.
#
# 🔴 Do NOT simply walk up to the first ancestor with a tty. Measured 2026-09-07: a claude with
# no controlling terminal made that walk climb PAST it into an unrelated parent claude, and the
# session was recorded against the wrong terminal. A wrong tty means "Revive" would drop you into
# another tab's conversation, so this fails CLOSED: no claude tty, no record.
claude_ancestor() {
  pid=$PPID
  i=0
  while [ $i -lt 4 ] && [ -n "$pid" ] && [ "$pid" != "0" ] && [ "$pid" != "1" ]; do
    comm=$(ps -o comm= -p "$pid" 2>/dev/null | sed 's|.*/||')
    case "$comm" in
      claude|node)
        t=$(ps -o tty= -p "$pid" 2>/dev/null | tr -d ' ')
        [ -n "$t" ] && [ "$t" != "??" ] || return 1   # claude has no terminal -> record nothing
        echo "$t $pid"
        return 0
        ;;
    esac
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    i=$((i + 1))
  done
  return 1
}

FOUND=$(claude_ancestor) || exit 0
TTY=${FOUND% *}
CLAUDE_PID=${FOUND#* }

INPUT=$(cat)

TTY="$TTY" CLAUDE_PID="$CLAUDE_PID" STORE="$STORE" python3 - "$INPUT" <<'PY'
import json, os, sys, time, tempfile

store = os.environ["STORE"]
tty = os.environ["TTY"]
pid = os.environ.get("CLAUDE_PID") or ""

try:
    hook = json.loads(sys.argv[1]) if len(sys.argv) > 1 and sys.argv[1].strip() else {}
except Exception:
    hook = {}

sid = hook.get("session_id")
if not sid:
    sys.exit(0)

try:
    with open(store) as fh:
        data = json.load(fh)
    if not isinstance(data, dict):
        data = {}
except Exception:
    data = {}

data[tty] = {
    "session_id": sid,
    "pid": int(pid) if pid.isdigit() else None,
    "cwd": hook.get("cwd"),
    "transcript": hook.get("transcript_path"),
    "updated": time.strftime("%Y-%m-%dT%H:%M:%S"),
}

# Atomic write: the terminal reads this file, and a torn read would show a wrong session.
d = os.path.dirname(store)
fd, tmp = tempfile.mkstemp(dir=d, prefix=".tab-sessions-")
with os.fdopen(fd, "w") as fh:
    json.dump(data, fh, indent=2)
os.replace(tmp, store)
PY
