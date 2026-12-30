#!/usr/bin/env bash
# ==============================================================================
#  UNIFIED AGENT, SUBAGENT, OPENCODE & BACKGROUND JOB LIVE MONITOR (Zed Alt+4)
#  PRJ-1416: Merged watch-agent + watch-bg — noise-free live activity stream:
#    1. Main Agent conversation transcript.jsonl   -> labeled [AGENT    <id>]
#    2. Delegated Subagents (via invoke_subagent)  -> labeled [SUBAGENT <id>]
#    3. OpenCode local agent sessions (SQLite)     -> labeled [OPENCODE <id>]
#    4. Background tasks (task-*.log) & child jobs -> labeled [BG <id>/<task>]
#  Zero heartbeat/idle noise: emits lines ONLY on real agent or BG job activity.
#
#  Usage:
#    watch-agent                        # Unified stream: Agent + Subagent + OpenCode + BG jobs
#    watch-agent --bg-only              # Stream ONLY background jobs (same as watch-bg)
#    watch-bg                           # Same as watch-agent --bg-only
#    watch-agent --subagents-only       # Watch ONLY delegated Subagents & handoffs
#    watch-subagents                    # Same as watch-agent --subagents-only
#    watch-agent <conv-id>              # Watch a specific conversation/subagent ID
#    watch-agent --status               # Non-blocking 1-shot status (agents + BG jobs)
# ==============================================================================
set -u

BRAIN_DIR="${HOME}/.gemini/antigravity-cli/brain"
INVOKED_AS="$(basename "$0")"
FIRST_ARG="${1:-all}"
SECOND_ARG="${2:-}"

MODE_NAME="zedCheck"
SUBAGENTS_ONLY="0"
BG_ONLY="0"

if [ "$INVOKED_AS" = "watch-subagents" ] || [ "$INVOKED_AS" = "watch-subagent" ] || [ "$INVOKED_AS" = "watch-subagents.sh" ]; then
    SUBAGENTS_ONLY="1"
    MODE_NAME="zedSubagents"
elif [ "$INVOKED_AS" = "watch-bg" ] || [ "$INVOKED_AS" = "watch-bg.sh" ]; then
    BG_ONLY="1"
    MODE_NAME="zedBg"
fi

if [ "$FIRST_ARG" = "--subagents-only" ] || [ "$FIRST_ARG" = "--subagents" ] || [ "$FIRST_ARG" = "subagents" ] || [ "$FIRST_ARG" = "-s" ]; then
    SUBAGENTS_ONLY="1"
    MODE_NAME="zedSubagents"
    TARGET_ARG="${SECOND_ARG:-all}"
elif [ "$FIRST_ARG" = "--bg-only" ] || [ "$FIRST_ARG" = "--bg" ] || [ "$FIRST_ARG" = "bg" ]; then
    BG_ONLY="1"
    MODE_NAME="zedBg"
    TARGET_ARG="${SECOND_ARG:-all}"
else
    TARGET_ARG="$FIRST_ARG"
fi

USER_SAFE="$(id -un 2>/dev/null || echo "${USER:-dev}")"
PID_FILE="/tmp/${MODE_NAME}_${USER_SAFE}.pid"
TTY_FILE="/tmp/${MODE_NAME}_${USER_SAFE}.tty"

# Non-status interactive runs replace only the same user+mode monitor instance
if [ "$TARGET_ARG" != "--status" ] && [ "$TARGET_ARG" != "--once" ] && [ "$TARGET_ARG" != "--all" ] && [ "$SECOND_ARG" != "--status" ] && [ "$SECOND_ARG" != "--once" ] && [ "$SECOND_ARG" != "--all" ]; then
    if [ "$MODE_NAME" = "zedCheck" ]; then
        LEGACY_PID_FILE="/tmp/zedCheck.pid"
        if [ -f "$LEGACY_PID_FILE" ]; then
            OLD_PID="$(cat "$LEGACY_PID_FILE" 2>/dev/null || true)"
            if [ -n "$OLD_PID" ] && [ "$OLD_PID" != "$$" ] && kill -0 "$OLD_PID" 2>/dev/null; then
                CMDLINE="$(tr '\0' ' ' < "/proc/$OLD_PID/cmdline" 2>/dev/null || true)"
                if printf '%s' "$CMDLINE" | grep -qE "zedCheck|watch-agent-activity\.sh" && ! printf '%s' "$CMDLINE" | grep -qE "zedSubagents|zedBg|watch-subagent|watch-bg|--subagents|--bg|--status|--once"; then
                    if [ ! -t 0 ]; then
                        exit 0
                    fi
                    kill "$OLD_PID" 2>/dev/null || true
                fi
            fi
        fi
    fi
    if [ -f "$PID_FILE" ]; then
        OLD_PID="$(cat "$PID_FILE" 2>/dev/null || true)"
        if [ -n "$OLD_PID" ] && [ "$OLD_PID" != "$$" ] && kill -0 "$OLD_PID" 2>/dev/null; then
            if [ ! -t 0 ]; then
                exit 0
            fi
            kill "$OLD_PID" 2>/dev/null || true
        fi
    fi
    printf "\033]0;%s\007" "$MODE_NAME"
    echo "$$" > "$PID_FILE" 2>/dev/null || true
    CUR_TTY="$(tty 2>/dev/null || true)"
    if [ -n "$CUR_TTY" ] && [ "${CUR_TTY#/dev/}" != "$CUR_TTY" ]; then
        printf '%s\n' "$CUR_TTY" > "$TTY_FILE" 2>/dev/null || true
    fi
    if [ "$MODE_NAME" = "zedCheck" ]; then
        echo "$$" > "/tmp/zedCheck.pid" 2>/dev/null || true
        if [ -n "$CUR_TTY" ] && [ "${CUR_TTY#/dev/}" != "$CUR_TTY" ]; then
            printf '%s\n' "$CUR_TTY" > "/tmp/zedCheck.tty" 2>/dev/null || true
        fi
    fi
fi

PYTHON_BIN="$(command -v python3 || echo /usr/bin/python3)"
exec -a "$MODE_NAME" "$PYTHON_BIN" - "$BRAIN_DIR" "$TARGET_ARG" "$MODE_NAME" "$SUBAGENTS_ONLY" "$PID_FILE" "$SECOND_ARG" "$BG_ONLY" <<'PY'
import sys, os, glob, json, time, re, shutil, socket, textwrap, subprocess, select, signal, urllib.request, unicodedata
from datetime import datetime
try:
    import termios, tty
except Exception:
    termios = tty = None

brain_dir = sys.argv[1]
target_arg = sys.argv[2] if len(sys.argv) > 2 else "all"
mode_name = sys.argv[3] if len(sys.argv) > 3 else "zedCheck"
subagents_only = (sys.argv[4] == "1") if len(sys.argv) > 4 else False
pid_file = sys.argv[5] if len(sys.argv) > 5 else f"/tmp/{mode_name}.pid"
extra_arg = sys.argv[6] if len(sys.argv) > 6 else ""
bg_only = (sys.argv[7] == "1") if len(sys.argv) > 7 else False

status_only = target_arg in ("--status", "--once", "--all") or extra_arg in ("--status", "--once", "--all")
if target_arg in ("--subagents-only", "--subagents", "subagents", "-s"):
    subagents_only = True
    target_arg = "all"
elif target_arg in ("--bg-only", "--bg", "bg"):
    bg_only = True
    target_arg = "all"

target_conv = target_arg if (target_arg not in ("all", "--status", "--once", "--all") and not target_arg.startswith("-")) else None

if not status_only:
    my_pid = os.getpid()
    try:
        ps_lines = subprocess.check_output(["ps", "-eo", "pid,user,args"], text=True, stderr=subprocess.DEVNULL).splitlines()
        cur_user = os.environ.get("USER") or ""
        for pl in ps_lines:
            parts = pl.strip().split(None, 2)
            if len(parts) == 3 and parts[0].isdigit():
                pid_val = int(parts[0])
                p_user, p_args = parts[1], parts[2]
                if pid_val != my_pid and (not cur_user or p_user == cur_user):
                    if "antigravity-cli/brain" in p_args and f" {mode_name} " in f" {p_args} ":
                        try:
                            os.kill(pid_val, 15)
                        except Exception:
                            pass
    except Exception:
        pass

C_RESET   = "\033[0m"
C_BOLD    = "\033[1m"
C_DIM     = "\033[2m"
C_CYAN    = "\033[36m"
C_BCYAN   = "\033[96m"
C_GREEN   = "\033[32m"
C_BGREEN  = "\033[92m"
C_YELLOW  = "\033[33m"
C_BYELLOW = "\033[93m"
C_BLUE    = "\033[34m"
C_BBLUE   = "\033[94m"
C_MAG     = "\033[35m"
C_BMAG    = "\033[95m"
C_RED     = "\033[31m"
C_BRED    = "\033[91m"
C_WHITE   = "\033[97m"
C_GRAY    = "\033[37m"
C_BORDER  = "\033[38;5;246m"

UUID_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", re.I)
ANSI_RE = re.compile(r"\x1b\[[0-9;]*[a-zA-Z]|\x1b\][^\x07]*\x07")

def get_term_cols():
    for fd in (1, 0, 2):
        try:
            c = os.get_terminal_size(fd).columns
            if c and c > 20:
                return c
        except Exception:
            pass
    return shutil.get_terminal_size((100, 24)).columns

def rule_line(ch="-"):
    cols = get_term_cols()
    return ch * max(40, min(92, cols - 2))

def ts():
    return datetime.now().strftime("%H:%M:%S")

import signal

def _handle_hangup(signum, frame):
    sys.exit(0)

for _sig in ("SIGHUP", "SIGTERM"):
    if hasattr(signal, _sig):
        try:
            signal.signal(getattr(signal, _sig), _handle_hangup)
        except Exception:
            pass

_brain_roots = [brain_dir]
_alt_brain = os.path.expanduser("~/.gemini/antigravity/brain")
if _alt_brain != brain_dir and os.path.isdir(_alt_brain):
    _brain_roots.append(_alt_brain)

def all_transcripts():
    seen_real = set()
    files = []
    for br in _brain_roots:
        for p in glob.glob(os.path.join(br, "*", ".system_generated", "logs", "transcript.jsonl")):
            rp = os.path.realpath(p)
            if rp not in seen_real:
                seen_real.add(rp)
                files.append(p)
    files.sort(key=os.path.getmtime, reverse=True)
    return files

def find_transcript_for_cid(cid):
    for br in _brain_roots:
        cand = os.path.join(br, cid, ".system_generated", "logs", "transcript.jsonl")
        if os.path.isfile(cand):
            return cand
    return os.path.join(brain_dir, cid, ".system_generated", "logs", "transcript.jsonl")

def active_local_sessions():
    qdir = os.path.expanduser("~/.gemini/config/local_llm_state")
    active = []
    if os.path.isdir(qdir):
        for sf in sorted(glob.glob(os.path.join(qdir, "*.json")), key=os.path.getmtime, reverse=True)[:4]:
            try:
                data = json.load(open(sf, "r", encoding="utf-8"))
                if data.get("enabled"):
                    active.append(f"{os.path.basename(sf)[:8]} ({data.get('target', 'spark')})")
            except Exception:
                pass
    return active

conv_meta = {}
seen_steps = {}
seen_parts = {}
task_offsets = {}
sub_scan_state = {}
transcript_tail_state = {}
checked_trunc_steps = set()
MAX_SEEN_STEPS = 2000

def _evict_bounded_caches():
    while len(seen_steps) > MAX_SEEN_STEPS:
        oldest_k = next(iter(seen_steps))
        seen_steps.pop(oldest_k, None)
        seen_parts.pop(oldest_k, None)
    if len(checked_trunc_steps) > MAX_SEEN_STEPS:
        checked_trunc_steps.clear()

def discover_subagents_from_transcript(t_path, parent_id):
    """Incrementally scan a transcript for invoke_subagent calls and tool results to label child conversations."""
    try:
        st = os.stat(t_path)
    except Exception:
        return
    sig = (st.st_mtime_ns, st.st_size)
    prev_sig, prev_off = sub_scan_state.get(t_path, (None, 0))
    if prev_sig == sig:
        return
    seek_pos = 0
    if prev_sig is not None and st.st_size >= prev_off and prev_off > 32768:
        seek_pos = prev_off - 32768
    pending_roles = []
    try:
        with open(t_path, "rb") as fb:
            if seek_pos > 0:
                fb.seek(seek_pos)
                fb.readline()
            chunk_text = fb.read().decode("utf-8", errors="replace")
        for line in chunk_text.splitlines():
            try:
                obj = json.loads(line)
            except Exception:
                continue
            sidx = obj.get("step_index")
            for tc in (obj.get("tool_calls") or []):
                tname = tc.get("name") or tc.get("tool_name") or ""
                if tname == "invoke_subagent":
                    args = tc.get("arguments") or tc.get("args") or {}
                    if isinstance(args, str):
                        try:
                            args = json.loads(args)
                        except Exception:
                            args = {}
                    role = args.get("Role") or args.get("TypeName") or "Subagent"
                    pending_roles.append(role)
            content = obj.get("content") or ""
            if pending_roles and ("conversationId" in content or "Subagent" in content or "subagent" in content or obj.get("truncated_fields")):
                scan_text = content
                trunc_key = (parent_id, sidx)
                if not UUID_RE.findall(scan_text) and obj.get("truncated_fields") and trunc_key not in checked_trunc_steps:
                    checked_trunc_steps.add(trunc_key)
                    full_p = t_path.replace("transcript.jsonl", "transcript_full.jsonl")
                    if os.path.isfile(full_p):
                        try:
                            with open(full_p, "rb") as ff:
                                fsz = os.fstat(ff.fileno()).st_size
                                if fsz > 262144:
                                    ff.seek(fsz - 262144)
                                scan_text = ff.read(262144).decode("utf-8", errors="replace")
                        except Exception:
                            pass
                for m in UUID_RE.findall(scan_text):
                    if m != parent_id and m not in conv_meta:
                        role_label = pending_roles.pop(0)
                        conv_meta[m] = {
                            "role": role_label,
                            "is_subagent": True,
                            "parent": parent_id,
                        }
                        if not pending_roles:
                            break
            if "sender=" in content and ("subagent" in content.lower() or "conversation" in content.lower()):
                for sm in UUID_RE.findall(content):
                    if sm != parent_id and sm not in conv_meta and f"sender={sm}" in content:
                        conv_meta[sm] = {"role": "Subagent", "is_subagent": True, "parent": parent_id}
        sub_scan_state[t_path] = (sig, st.st_size)
    except Exception:
        pass

t_files = all_transcripts()
for tf in t_files[:20]:
    cid = os.path.basename(os.path.dirname(os.path.dirname(os.path.dirname(tf))))
    discover_subagents_from_transcript(tf, cid)

TASK_START_RE = re.compile(r'task id:\s*([0-9a-f-]+)/(task-\d+)', re.IGNORECASE)
TASK_DONE_RE = re.compile(r'Task id\s+\\?"([0-9a-f-]+)/(task-\d+)\\?"\s+(?:finished|was canceled|failed)', re.IGNORECASE)
CHILD_PROC_RE = re.compile(
    r"\b(ssh|rsync|hdiutil|kubectl|python3|curl|tar|scp|git|vllm|llama-server|docker|ctr|opencode|deploy\.sh)\b",
    re.IGNORECASE,
)
NOISE_LINE_RE = re.compile(
    r"^\s*(?:$|[-=_.~*]{4,}$|\[?\d{2}:\d{2}:\d{2}\]?\s*(?:HEARTBEAT|heartbeat|PING|pong|keepalive|idle|waiting|standing by)\b|.*(?:GET|HEAD)\s+/health\b.*200\b|.*heartbeat.*ok\b)",
    re.IGNORECASE,
)

def _is_noise_line(line: str) -> bool:
    clean = ANSI_RE.sub("", line or "").strip()
    if not clean:
        return True
    if NOISE_LINE_RE.match(clean):
        return True
    return False

def _fmt_elapsed(sec: float) -> str:
    s = max(0, int(sec))
    m, s = divmod(s, 60)
    h, m = divmod(m, 60)
    return f"+{h:02d}:{m:02d}:{s:02d}" if h else f"+{m:02d}:{s:02d}"

def _fmt_bytes(n: int) -> str:
    if n < 1024:
        return f"{n} B"
    if n < 1024 * 1024:
        return f"{n / 1024.0:.1f} KB"
    return f"{n / (1024.0 * 1024.0):.1f} MB"

def _all_brain_roots():
    home = os.path.expanduser("~")
    roots = []
    for p in (brain_dir, os.path.join(home, ".gemini/antigravity-cli/brain"), os.path.join(home, ".gemini/antigravity/brain")):
        if p and os.path.isdir(p) and p not in roots:
            roots.append(p)
    return roots

def _scan_conv_bg_tasks(conv_dir: str):
    tp = os.path.join(conv_dir, ".system_generated", "logs", "transcript.jsonl")
    if not os.path.isfile(tp):
        return set(), set()
    started, finished = set(), set()
    try:
        st = os.stat(tp)
        read_bytes = min(st.st_size, 512 * 1024)
        with open(tp, "rb") as f:
            if st.st_size > read_bytes:
                f.seek(st.st_size - read_bytes)
            chunk = f.read().decode("utf-8", errors="replace")
        for m in TASK_START_RE.finditer(chunk):
            started.add(m.group(2))
        for m in TASK_DONE_RE.finditer(chunk):
            finished.add(m.group(2))
    except OSError:
        pass
    return started - finished, finished

def discover_bg_tasks(conv_filter=None):
    """Discover background task-*.log files across all brain roots (merged from watch-bg)."""
    now = time.time()
    tasks = []
    seen_conv = {}
    for root in _all_brain_roots():
        for log_path in glob.glob(os.path.join(root, "*", ".system_generated", "tasks", "task-*.log")):
            parts = log_path.split(os.sep)
            try:
                t_idx = parts.index("tasks")
                cid = parts[t_idx - 2]
            except (ValueError, IndexError):
                continue
            if conv_filter and not cid.startswith(conv_filter):
                continue
            tid = os.path.splitext(os.path.basename(log_path))[0]
            cdir = os.path.dirname(os.path.dirname(os.path.dirname(log_path)))
            if cdir not in seen_conv:
                seen_conv[cdir] = _scan_conv_bg_tasks(cdir)
            active_set, finished_set = seen_conv[cdir]
            try:
                st = os.stat(log_path)
            except OSError:
                continue
            age = max(0.0, now - st.st_mtime)
            is_active = (tid in active_set and age <= 300.0) or (tid not in finished_set and age <= 15.0)
            tasks.append({
                "conv_id": cid,
                "conv_short": cid[:8],
                "task_id": tid,
                "log_path": log_path,
                "size": st.st_size,
                "mtime": st.st_mtime,
                "age": round(age, 1),
                "active": is_active,
            })
    tasks.sort(key=lambda t: (0 if t["active"] else 1, -t["mtime"]))
    return tasks

def detect_live_child_processes(max_items: int = 6):
    """Detect active non-daemon user background worker processes (change-driven, zero heartbeat)."""
    my_pid = os.getpid()
    ppid = os.getppid()
    user = os.environ.get("USER") or ""
    try:
        out = subprocess.check_output(["ps", "-eo", "pid=,ppid=,user=,etime=,args="], text=True, stderr=subprocess.DEVNULL, timeout=2)
    except Exception:
        return {}
    procs = {}
    for line in out.splitlines():
        parts = line.strip().split(None, 4)
        if len(parts) < 5:
            continue
        pid_s, _, puser, etime, args = parts
        if not pid_s.isdigit():
            continue
        pid = int(pid_s)
        if pid in (my_pid, ppid) or (user and puser != user):
            continue
        if not CHILD_PROC_RE.search(args):
            continue
        if any(skip in args for skip in (
            "watch-bg", "watch-agent-activity", "zedCheck", "zedBg", "zedSubagents",
            "sshd:", "/usr/sbin/", "antigravity-cli", "zed-remote-server", "language_server",
            "jupyter-lab", "agy acp", "acp_local_proxy", "uvicorn", "gunicorn", "mcp_middleware", "[mux]",
            "opencode acp", "opencode serve", "opencode-pty", "ps -eo",
            "LogLevel=ERROR", "StrictHostKeyChecking=no", "tee -a", "ssh -f -n",
        )):
            continue
        short_cmd = args if len(args) <= 110 else (args[:107] + "...")
        procs[pid] = {"pid": pid, "etime": etime, "cmd": short_cmd}
        if len(procs) >= max_items:
            break
    return procs

if status_only:
    sub_items = [
        {"id": cid, "role": m.get("role", "Subagent"), "parent": m.get("parent")}
        for cid, m in conv_meta.items() if m.get("is_subagent")
    ]
    primary_cid = ""
    if t_files:
        primary_cid = os.path.basename(os.path.dirname(os.path.dirname(os.path.dirname(t_files[0]))))
    bg_all = discover_bg_tasks(target_conv)
    bg_active = [
        {"conv": t["conv_short"], "task": t["task_id"], "size": _fmt_bytes(t["size"]), "age_s": t["age"], "log": t["log_path"]}
        for t in bg_all if t["active"]
    ]
    live_procs = list(detect_live_child_processes().values())
    mode_lbl = "bg_only" if bg_only else ("subagents_only" if subagents_only else "unified")
    print(json.dumps({
        "ok": True,
        "snapshot": "watch-bg snapshot" if bg_only else f"{mode_name} snapshot",
        "mode": mode_lbl,
        "session_name": mode_name,
        "brain_dir": brain_dir,
        "transcript_count": len(t_files),
        "active_agent": primary_cid,
        "discovered_subagents": sub_items,
        "active_local_sessions": active_local_sessions(),
        "active_bg_tasks": bg_active,
        "live_bg_processes": live_procs,
    }, indent=2))
    sys.exit(0)

print(f"\033[2J\033[H\033]0;{mode_name}\007", end="", flush=True)
try:
    with open(pid_file, "w", encoding="utf-8") as pf:
        pf.write(str(os.getpid()))
except Exception:
    pass

def get_term_rows():
    for fd in (1, 0, 2):
        try:
            r = os.get_terminal_size(fd).lines
            if r and r > 10:
                return r
        except Exception:
            pass
    return shutil.get_terminal_size((100, 28)).lines

def _char_w(ch):
    o = ord(ch)
    if o < 32 or (0xFE00 <= o <= 0xFE0F) or unicodedata.combining(ch):
        return 0
    if (0x2500 <= o <= 0x257F) or ch in "•✓✔×":
        return 1
    if unicodedata.east_asian_width(ch) in ("W", "F") or o >= 0x1F300:
        return 2
    return 1

def _disp_width(s):
    return sum(_char_w(c) for c in (s or ""))

def _fit_disp(s, width):
    out = []
    cur = 0
    for c in (s or ""):
        cw = _char_w(c)
        if cur + cw > width:
            break
        out.append(c)
        cur += cw
    return "".join(out) + (" " * max(0, width - cur))

def _wrap_disp(s, width):
    words = (s or "").split()
    if not words:
        return [""]
    lines = []
    cur = ""
    cur_w = 0
    for w in words:
        ww = _disp_width(w)
        if cur and cur_w + 1 + ww <= width:
            cur += " " + w
            cur_w += 1 + ww
        elif not cur and ww <= width:
            cur = w
            cur_w = ww
        else:
            if cur:
                lines.append(cur)
                cur = ""
                cur_w = 0
            if ww <= width:
                cur = w
                cur_w = ww
            else:
                chunk = ""
                cw_sum = 0
                for ch in w:
                    cw = _char_w(ch)
                    if cw_sum + cw > width and chunk:
                        lines.append(chunk)
                        chunk = ch
                        cw_sum = cw
                    else:
                        chunk += ch
                        cw_sum += cw
                cur = chunk
                cur_w = cw_sum
    if cur:
        lines.append(cur)
    return lines or [""]

def _dash_widths():
    avail = max(60, get_term_cols()) - 1
    if avail >= 83:
        w1, w2, w3, w4 = 8, 8, 8, 6
        msg_w = max(12, avail - 46)
    else:
        w1, w2, w3, w4 = 6, 8, 7, 5
        msg_w = max(10, avail - 42)
    return w1, w2, w3, w4, msg_w

def _box_line(left, mid, right, fill="─"):
    w1, w2, w3, w4, w5 = _dash_widths()
    return (
        f"{C_BORDER}{left}"
        f"{fill*(w1+2)}{mid}{fill*(w2+2)}{mid}{fill*(w3+2)}{mid}{fill*(w4+2)}{mid}{fill*(w5+2)}"
        f"{right}{C_RESET}"
    )

def _empty_pipe_row():
    w1, w2, w3, w4, w5 = _dash_widths()
    return f"{C_BORDER}│{C_RESET} {' ' * w1} {C_BORDER}│{C_RESET} {' ' * w2} {C_BORDER}│{C_RESET} {' ' * w3} {C_BORDER}│{C_RESET} {' ' * w4} {C_BORDER}│{C_RESET} {' ' * w5} {C_BORDER}│{C_RESET}"

_IS_TTY = sys.stdout.isatty()
_HEADER_ROWS = 7
_ALT_SCREEN_ON = False
_PAUSED = False
_VIEW_BOTTOM_IDX = -1     # index in _event_history of bottom-most visible event (-1 = follow tail)
_CURSOR_NUM = None        # highlighted event num for Space / arrow-key picking
_SCREEN_ROW_MAP = {}      # terminal 1-based row y -> event num (for direct click-to-tick!)
_DIRTY_FRAME = False
_LAST_REDRAW_TS = 0.0
_event_history = []        # list of dicts: {num, ts, who, action, message, meta}
_ticked_nums = []          # ordered list of ticked row numbers
_recent_dedup = {}         # (who, act, clean_text) -> monotonic ts (3s cross-source dedup)

def _enter_alt_screen():
    pass

def _leave_alt_screen():
    if _IS_TTY:
        rows = get_term_rows()
        sys.stdout.write(f"\033[r\033[?25h\033[{rows};1H\n")
        sys.stdout.flush()

def _reset_scroll_region():
    _leave_alt_screen()

_CURRENT_PRJ = "ACTIVE"
_LAST_PRJ_PROBE_TS = 0.0
_CACHED_STATE_PILL = "LIVE"
_LAST_STATE_PILL_TS = 0.0
_PRJ_TOKEN_RE = re.compile(r"\b(PRJ-\d{4})\b")
_body_cursor_row = _HEADER_ROWS + 1

def _detect_state_pill():
    global _CACHED_STATE_PILL, _LAST_STATE_PILL_TS
    now_m = time.monotonic()
    if (now_m - _LAST_STATE_PILL_TS) < 2.0:
        return _CACHED_STATE_PILL
    _LAST_STATE_PILL_TS = now_m
    try:
        act = [t["task_id"] for t in discover_bg_tasks(target_conv) if t.get("active")]
        _CACHED_STATE_PILL = f"RUNNING [BG {act[0]}]" if act else "LIVE"
    except Exception:
        _CACHED_STATE_PILL = "LIVE"
    return _CACHED_STATE_PILL

def _detect_active_prj():
    global _CURRENT_PRJ, _LAST_PRJ_PROBE_TS
    for ev in reversed(_event_history[-40:]):
        m = _PRJ_TOKEN_RE.search(ev.get("message") or "")
        if m:
            _CURRENT_PRJ = m.group(1)
            return _CURRENT_PRJ
    now_m = time.monotonic()
    if (now_m - _LAST_PRJ_PROBE_TS) < 5.0:
        return _CURRENT_PRJ
    _LAST_PRJ_PROBE_TS = now_m
    try:
        logs = sorted(glob.glob("/tmp/local-agent-PRJ-*.log"), key=os.path.getmtime, reverse=True)
        if logs:
            m = _PRJ_TOKEN_RE.search(os.path.basename(logs[0]))
            if m:
                _CURRENT_PRJ = m.group(1)
                return _CURRENT_PRJ
    except Exception:
        pass
    return _CURRENT_PRJ

def _build_header_lines():
    w1, w2, w3, w4, w5 = _dash_widths()
    total_inner = (w1 + 2) + (w2 + 2) + (w3 + 2) + (w4 + 2) + (w5 + 2) + 4
    inner_txt_w = total_inner - 2
    mode_suffix = ""
    if bg_only:
        mode_suffix = "  •  [MODE: BG-ONLY]"
    elif subagents_only:
        mode_suffix = "  •  [MODE: SUBAGENTS-ONLY]"
    title = f"QUARKS AI LAB • UNIFIED AGENT MONITOR{mode_suffix}"
    host_short = (socket.gethostname() or "cluster").split(".")[0]
    prj_pill = _detect_active_prj()
    state_pill = _detect_state_pill()
    status_pills = f"[HOST: {host_short}]  [SESSION: {mode_name}]  [MODEL: FRONTIER + LOCAL ($0)]  [PRJ: {prj_pill}]  [STATE: {state_pill}]"
    portal_url = "http://portal.lan:8000/?tab=agent-watch"
    keys_plain = f"Portal: {portal_url}  |  Keys: [r] Redraw  [q / Ctrl+C] Quit  |  Native Scroll"
    fitted_keys = _fit_disp(keys_plain, inner_txt_w)
    if _IS_TTY and portal_url in fitted_keys:
        osc8_url = f"\033]8;;{portal_url}\033\\{portal_url}\033]8;;\033\\"
        fitted_keys = fitted_keys.replace(portal_url, osc8_url, 1)
    return [
        f"{C_BORDER}┌{'─'*total_inner}┐{C_RESET}",
        f"{C_BORDER}│{C_RESET} {C_BOLD}{C_BCYAN}{_fit_disp(title, inner_txt_w)}{C_RESET} {C_BORDER}│{C_RESET}",
        f"{C_BORDER}│{C_RESET} {C_BOLD}{C_BGREEN}{_fit_disp(status_pills, inner_txt_w)}{C_RESET} {C_BORDER}│{C_RESET}",
        f"{C_BORDER}│{C_RESET} {C_BYELLOW}{fitted_keys}{C_RESET} {C_BORDER}│{C_RESET}",
        _box_line("├", "┬", "┤"),
        (
            f"{C_BORDER}│{C_RESET} {C_BOLD}{C_WHITE}{_fit_disp('#', w1)}{C_RESET} "
            f"{C_BORDER}│{C_RESET} {C_BOLD}{C_WHITE}{_fit_disp('TIME', w2)}{C_RESET} "
            f"{C_BORDER}│{C_RESET} {C_BOLD}{C_WHITE}{_fit_disp('WHO', w3)}{C_RESET} "
            f"{C_BORDER}│{C_RESET} {C_BOLD}{C_WHITE}{_fit_disp('ACTION', w4)}{C_RESET} "
            f"{C_BORDER}│{C_RESET} {C_BOLD}{C_WHITE}{_fit_disp('MESSAGE', w5)}{C_RESET} {C_BORDER}│{C_RESET}"
        ),
        _box_line("├", "┼", "┤"),
    ]

def _format_event_lines(num, t_str, who_key, act_key, clean_text, ticked=False):
    w1, w2, w3, w4, w5 = _dash_widths()
    wc = WHO_COLORS.get(who_key, C_CYAN)
    ac = ACTION_COLORS.get(act_key, C_WHITE)
    mc = _story_msg_color(who_key, act_key, clean_text)
    digits_w = max(1, w1 - 3)
    if len(str(num)) > digits_w:
        raw_num = f"✓{str(num)[-(w1 - 1):]:>{w1 - 1}}" if ticked else f"·{str(num)[-(w1 - 1):]:>{w1 - 1}}"
    else:
        raw_num = f"[✓]{num:>{digits_w}}" if ticked else f"[ ]{num:>{digits_w}}"
    fitted_num = _fit_disp(raw_num, w1)
    num_cell = f"{C_BOLD}{C_BGREEN}{fitted_num}{C_RESET}" if ticked else f"{C_GRAY}{fitted_num}{C_RESET}"
    wrapped = _wrap_disp(clean_text, w5)
    out_lines = []
    for idx_w, part in enumerate(wrapped):
        pad_msg = _fit_disp(part, w5)
        if idx_w == 0:
            out_lines.append(
                f"{C_BORDER}│{C_RESET} {num_cell} "
                f"{C_BORDER}│{C_RESET} {C_GRAY}{_fit_disp(t_str, w2)}{C_RESET} "
                f"{C_BORDER}│{C_RESET} {wc}{_fit_disp(who_key, w3)}{C_RESET} "
                f"{C_BORDER}│{C_RESET} {ac}{_fit_disp(act_key, w4)}{C_RESET} "
                f"{C_BORDER}│{C_RESET} {mc}{pad_msg}{C_RESET} {C_BORDER}│{C_RESET}"
            )
        else:
            out_lines.append(
                f"{C_BORDER}│{C_RESET} {' ' * w1} "
                f"{C_BORDER}│{C_RESET} {' ' * w2} "
                f"{C_BORDER}│{C_RESET} {' ' * w3} "
                f"{C_BORDER}│{C_RESET} {' ' * w4} "
                f"{C_BORDER}│{C_RESET} {mc}{pad_msg}{C_RESET} {C_BORDER}│{C_RESET}"
            )
    out_lines.append(_box_line("├", "┼", "┤"))
    return out_lines

def _write_body_line(line_str):
    global _body_cursor_row
    if not _IS_TTY:
        print(line_str, flush=True)
        return
    rows = get_term_rows()
    if rows < _HEADER_ROWS + 3:
        print(line_str, flush=True)
        return
    last_body_row = rows - 1
    if _body_cursor_row <= last_body_row:
        sys.stdout.write(f"\033[{_body_cursor_row};1H\033[2K{line_str}")
        _body_cursor_row += 1
    else:
        sys.stdout.write(f"\033[{last_body_row};1H\n\033[{last_body_row};1H\033[2K{line_str}")
    sys.stdout.flush()

def _refresh_header_pills_if_changed(prev_prj):
    if not _IS_TTY or get_term_rows() < _HEADER_ROWS + 3:
        return
    cur_prj = _detect_active_prj()
    if cur_prj != prev_prj:
        hdr_lines = _build_header_lines()
        if len(hdr_lines) >= 3:
            sys.stdout.write(f"\033[s\033[3;1H\033[2K{hdr_lines[2]}\033[u")
            sys.stdout.flush()

def _redraw_full_screen():
    global _body_cursor_row
    if not _IS_TTY:
        for ln in _build_header_lines():
            print(ln, flush=True)
        return
    rows = get_term_rows()
    header_lines = _build_header_lines()
    if rows < _HEADER_ROWS + 3:
        sys.stdout.write("\033[r\033[2J\033[1;1H")
        for ln in header_lines:
            print(ln, flush=True)
        return
    body_cap = rows - _HEADER_ROWS - 1
    rendered_tail = []
    for ev in reversed(_event_history[-max(8, body_cap):]):
        ev_lines = _format_event_lines(
            ev["num"], ev["ts"], ev["who"], ev["action"], ev["message"],
            ticked=(ev["num"] in _ticked_nums),
        )
        rendered_tail = ev_lines + rendered_tail
        if len(rendered_tail) >= body_cap:
            break
    if len(rendered_tail) > body_cap:
        rendered_tail = rendered_tail[-body_cap:]

    sys.stdout.write("\033[r\033[2J\033[1;1H")
    for idx_h, ln in enumerate(header_lines, start=1):
        sys.stdout.write(f"\033[{idx_h};1H\033[2K{ln}")
    cur_r = _HEADER_ROWS + 1
    for bln in rendered_tail:
        sys.stdout.write(f"\033[{cur_r};1H\033[2K{bln}")
        cur_r += 1
    _body_cursor_row = cur_r
    while cur_r <= rows - 1:
        sys.stdout.write(f"\033[{cur_r};1H\033[2K{_empty_pipe_row()}")
        cur_r += 1
    sys.stdout.write(f"\033[{rows};1H\033[2K{_box_line('└', '┴', '┘')}")
    target_r = min(_body_cursor_row, rows - 1)
    sys.stdout.write(f"\033[{_HEADER_ROWS + 1};{rows - 1}r\033[{target_r};1H")
    sys.stdout.flush()

_RESIZE_PENDING = False

def _print_dashboard_header(is_repeat=False):
    global _RESIZE_PENDING
    _redraw_full_screen()
    _RESIZE_PENDING = False

def _on_resize(*_):
    global _RESIZE_PENDING
    _RESIZE_PENDING = True

try:
    signal.signal(signal.SIGWINCH, _on_resize)
    _RESIZE_PENDING = False
except Exception:
    pass

_print_dashboard_header()

if not t_files:
    while not t_files:
        time.sleep(2.5)
        t_files = all_transcripts()

for tf in t_files[:20]:
    cid = os.path.basename(os.path.dirname(os.path.dirname(os.path.dirname(tf))))
    discover_subagents_from_transcript(tf, cid)

primary_t = t_files[0]
primary_conv_dir = os.path.dirname(os.path.dirname(os.path.dirname(primary_t)))
primary_id = os.path.basename(primary_conv_dir)

if target_conv:
    primary_id = target_conv
    if primary_id not in conv_meta:
        conv_meta[primary_id] = {"role": "Agent", "is_subagent": False, "parent": None}
elif primary_id not in conv_meta:
    conv_meta[primary_id] = {"role": "Agent", "is_subagent": False, "parent": None}

AUDIT_LOG_PATH = os.path.expanduser("~/.local/share/antigravity-tools/watch-activity.jsonl")
TICK_REVIEW_PATH = os.path.expanduser("~/.local/share/antigravity-tools/watch-ticked-review.md")
WHO_COLORS = {
    "FRONTIER": f"{C_BOLD}{C_BCYAN}",
    "SUB-FRNT": f"{C_BOLD}{C_BRED}",
    "LOCAL":    f"{C_BOLD}{C_BMAG}",
    "SUB-LOC":  f"{C_BOLD}{C_BGREEN}",
    "BG JOB":   f"{C_BOLD}{C_BYELLOW}",
}
ACTION_COLORS = {
    "USER":  f"{C_BOLD}{C_BBLUE}",
    "THINK": C_MAG,
    "TOOL":  C_BYELLOW,
    "REPLY": C_BGREEN,
    "SPAWN": f"{C_BOLD}{C_BMAG}",
    "START": C_BYELLOW,
    "LOG":   C_CYAN,
    "DONE":  C_BGREEN,
    "ERROR": f"{C_BOLD}{C_BRED}",
}

_BENIGN_NON_ERROR_RE = re.compile(
    r"(?:LogLevel=ERROR|2>/dev/null|--no-error|--ignore-errors|\bfail[\s_-]*(?:loud(?:ly)?|fast|safe|over|open|closed)\b|\bfalse[\s_-]*idle\b|\b0\s+(?:error|errors|fail|failed|failure|failures|alert|alerts|critical|vulnerabilities|pageerror(?:\(s\))?)\b)",
    re.IGNORECASE,
)
_EXPLICIT_PASS_RE = re.compile(
    r"(?:->\s*Pass(?:ed)?\b|\bstatus\s*[:=]\s*['\"]?Pass(?:ed)?\b)",
    re.IGNORECASE,
)
_REAL_ERROR_RE = re.compile(
    r"(?:\b(?:fail(?:ed|ure)?|traceback|exception|alert|critical|permission denied|oomkilled)\b|\bhttp\s+(?:429|50[0-9])\b|\berror\s*:|❌)",
    re.IGNORECASE,
)
_REAL_OK_RE = re.compile(
    r"(?:\b(?:passed|completed|healthy|synced|up\s*\(http\s*200\))\b|\bok\||✅)",
    re.IGNORECASE,
)
_PURE_SEP_RE = re.compile(r"^[\s\-=_.~*─━═│|+]{4,}$")

def _story_msg_color(who_key, act_key, text):
    # Strip benign CLI flags & governance terms (e.g. Fail-Loud, 0 errors, LogLevel=ERROR) before classifying severity
    sanitized = _BENIGN_NON_ERROR_RE.sub("", text or "")
    lo = sanitized.lower()
    if act_key != "ERROR" and _EXPLICIT_PASS_RE.search(sanitized):
        return C_BGREEN
    if act_key == "ERROR" or _REAL_ERROR_RE.search(sanitized):
        return f"{C_BOLD}{C_BRED}"
    if act_key == "DONE" or _REAL_OK_RE.search(sanitized):
        return C_BGREEN
    if any(k in lo for k in ("warn", "stale", "retry", "deferred", "stage ")):
        return C_BYELLOW
    if "leave alone (ready)" in lo:
        return C_DIM
    if act_key == "USER":
        return f"{C_BOLD}{C_WHITE}"
    if act_key == "THINK":
        return C_MAG
    if act_key == "TOOL":
        return C_BCYAN if who_key in ("LOCAL", "SUB-LOC") else C_YELLOW
    if act_key == "REPLY":
        return C_BGREEN if who_key in ("FRONTIER", "SUB-FRNT") else C_BCYAN
    if act_key in ("START", "SPAWN"):
        return C_BYELLOW if who_key == "BG JOB" else C_BMAG
    return C_BCYAN if who_key == "BG JOB" else C_WHITE

def _record_audit(who, action, msg, meta=None):
    try:
        os.makedirs(os.path.dirname(AUDIT_LOG_PATH), exist_ok=True)
        if os.path.isfile(AUDIT_LOG_PATH) and os.path.getsize(AUDIT_LOG_PATH) > 5 * 1024 * 1024:
            os.replace(AUDIT_LOG_PATH, AUDIT_LOG_PATH + ".1")
        rec = {"ts": datetime.now().isoformat(timespec="seconds"), "who": who, "action": action, "message": msg}
        if meta:
            rec.update({k: v for k, v in meta.items() if v is not None})
        with open(AUDIT_LOG_PATH, "a", encoding="utf-8") as af:
            af.write(json.dumps(rec, ensure_ascii=False) + "\n")
    except Exception:
        pass

def _print_row(num, t_str, who_key, act_key, clean_text, ticked=False):
    for row_ln in _format_event_lines(num, t_str, who_key, act_key, clean_text, ticked=ticked):
        _write_body_line(row_ln)

def emit_event(who, action, msg_text, meta=None, color_msg=""):
    stripped = ANSI_RE.sub("", msg_text or "")
    stripped = re.sub(r"[\x00-\x08\x0b-\x1f\x7f]", "", stripped)
    clean_text = " ".join(ln.strip() for ln in stripped.splitlines() if ln.strip())
    if not clean_text or not re.search(r"[A-Za-z0-9]", clean_text) or _PURE_SEP_RE.match(clean_text):
        return
    # Self-echo guard: never re-ingest watch-agent's own rendered table output
    if "│" in clean_text and (
        "BG JOB" in clean_text
        or "FRONTIER" in clean_text
        or "[ ]" in clean_text
        or "CLUSTER AI OBSERVABILITY" in clean_text
        or "QUARKS AI LAB" in clean_text
        or "UNIFIED AGENT MONITOR" in clean_text
        or "portal.lan:8000/?tab=agent-watch" in clean_text
    ):
        return
    who_key = (who or "FRONTIER").upper()[:8]
    act_key = (action or "LOG").upper()[:6]
    # 3-second cross-source deduplication (prevents task-*.log + live-cmd.log double-printing)
    now_m = time.monotonic()
    dkey = (who_key, act_key, clean_text)
    if (now_m - _recent_dedup.get(dkey, 0.0)) < 3.0:
        return
    _recent_dedup[dkey] = now_m
    if len(_recent_dedup) > 512:
        cutoff = now_m - 5.0
        for k in [k for k, v in _recent_dedup.items() if v < cutoff]:
            _recent_dedup.pop(k, None)
    _record_audit(who, action, clean_text, meta=meta)
    if len(clean_text) > 360:
        clean_text = clean_text[:357] + "..."
    t_str = ts()
    num = len(_event_history) + 1
    prev_prj = _CURRENT_PRJ
    _event_history.append({
        "num": num, "ts": t_str, "who": who_key, "action": act_key,
        "message": clean_text, "meta": meta or {},
    })
    if len(_event_history) > 2000:
        _event_history.pop(0)
    _print_row(num, t_str, who_key, act_key, clean_text, ticked=False)
    _refresh_header_pills_if_changed(prev_prj)

def _explain_single_item(ev):
    msg = ev["message"]
    lo = msg.lower()
    who = ev["who"]
    act = ev["action"]
    meta = ev.get("meta") or {}
    # Try $0 local-reasoning (Mac Studio Metal) for concise 1-2 sentence explanation
    try:
        payload = json.dumps({
            "model": "local-reasoning",
            "max_tokens": 110,
            "temperature": 0.1,
            "messages": [
                {"role": "system", "content": "You are a concise Ubuntu/K3s cluster SRE assistant. In 1-2 short sentences, explain what this dashboard event means, whether it indicates an issue, and the recommended next step. /no_think"},
                {"role": "user", "content": f"WHO={who} ACTION={act} MESSAGE={msg} META={json.dumps(meta)[:240]}"},
            ],
        }).encode("utf-8")
        req = urllib.request.Request(
            "http://192.168.1.150:30089/v1/chat/completions",
            data=payload,
            headers={"Content-Type": "application/json", "Authorization": "Bearer local-airtight"},
        )
        with urllib.request.urlopen(req, timeout=4.5) as resp:
            d = json.loads(resp.read().decode("utf-8"))
            txt = (((d.get("choices") or [{}])[0].get("message") or {}).get("content") or "").strip()
            txt = re.sub(r"<think>.*?</think>", "", txt, flags=re.S).strip()
            if txt:
                return " ".join(txt.splitlines())[:280]
    except Exception:
        pass
    # Deterministic cluster-aware fallback explanation
    if "429" in lo:
        return "Upstream cloud API rate/quota limit (HTTP 429). Wait for quota reset or route work to $0 LOCAL models."
    if "503" in lo or "rfc_communication_failure" in lo or "offline_fallback" in lo:
        return "SAP S/4HANA RFC on tower (192.168.1.151) was unreachable. Verify SAPHDB_02 and SAPS4H_00/01 are started."
    lo_san = _BENIGN_NON_ERROR_RE.sub("", msg or "").lower()
    if act == "ERROR" or (not _EXPLICIT_PASS_RE.search(msg or "") and _REAL_ERROR_RE.search(lo_san)):
        return f"Failure/error recorded during {who} {act}. Inspect the associated command/log and remediate root cause."
    if who in ("FRONTIER", "SUB-FRNT"):
        toks = meta.get("input_tokens") or meta.get("output_tokens")
        tok_note = f" (in={meta.get('input_tokens', 0)}, cache={meta.get('cache_read_tokens', 0)}, out={meta.get('output_tokens', 0)})" if toks else ""
        return f"Metered cloud {who} {act} step{tok_note}. Consider delegating routine edits/checks to $0 LOCAL OpenCode."
    if who in ("LOCAL", "SUB-LOC"):
        return f"Zero-cost local GPU {who} {act} step (no Frontier quota consumed)."
    return f"Background job {act} activity on the cluster (meta: conv={str(meta.get('conv_id',''))[:8]}, task={meta.get('task_id','')}, pid={meta.get('pid','')})."

def _render_ticked_explanations():
    if not _ticked_nums:
        return
    ev_by_num = {e["num"]: e for e in _event_history}
    w1, w2, w3, w4, w5 = _dash_widths()
    total_inner = (w1 + 2) + (w2 + 2) + (w3 + 2) + (w4 + 2) + (w5 + 2) + 4
    print(_box_line("└", "┴", "┘"), flush=True)
    print(f"\n{C_BORDER}┌{'─'*total_inner}┐{C_RESET}", flush=True)
    hdr = f"✓ TICKED ITEMS EXPLANATION SUMMARY ({len(_ticked_nums)} marked)"
    print(f"{C_BORDER}│{C_RESET} {C_BOLD}{C_BGREEN}{hdr[:total_inner-2]:<{total_inner-2}}{C_RESET} {C_BORDER}│{C_RESET}", flush=True)
    print(f"{C_BORDER}├{'─'*total_inner}┤{C_RESET}", flush=True)
    md_lines = [f"# Watch-Agent Ticked Items Review ({datetime.now().isoformat(timespec='seconds')})\n"]
    for n in _ticked_nums:
        ev = ev_by_num.get(n)
        if not ev:
            continue
        expl = _explain_single_item(ev)
        meta_s = ", ".join(f"{k}={v}" for k, v in (ev.get("meta") or {}).items() if v is not None)
        head_ln = f"✓ #{n} [{ev['ts']}] {ev['who']} / {ev['action']}: {ev['message']}"
        for p in textwrap.wrap(head_ln, width=total_inner - 2) or [head_ln]:
            print(f"{C_BORDER}│{C_RESET} {C_BOLD}{C_BYELLOW}{p:<{total_inner-2}}{C_RESET} {C_BORDER}│{C_RESET}", flush=True)
        for p in textwrap.wrap(f"  → {expl}", width=total_inner - 2) or [expl]:
            print(f"{C_BORDER}│{C_RESET} {C_WHITE}{p:<{total_inner-2}}{C_RESET} {C_BORDER}│{C_RESET}", flush=True)
        if meta_s:
            for p in textwrap.wrap(f"  [meta] {meta_s}", width=total_inner - 2):
                print(f"{C_BORDER}│{C_RESET} {C_GRAY}{p:<{total_inner-2}}{C_RESET} {C_BORDER}│{C_RESET}", flush=True)
        print(f"{C_BORDER}├{'─'*total_inner}┤{C_RESET}", flush=True)
        md_lines.append(f"- **#{n} [{ev['ts']}] `{ev['who']}` `{ev['action']}`**: {ev['message']}\n  - **Explanation**: {expl}\n  - **Meta**: `{meta_s}`\n")
    print(f"{C_BORDER}└{'─'*total_inner}┘{C_RESET}", flush=True)
    try:
        os.makedirs(os.path.dirname(TICK_REVIEW_PATH), exist_ok=True)
        with open(TICK_REVIEW_PATH, "w", encoding="utf-8") as mf:
            mf.write("\n".join(md_lines) + "\n")
        print(f"{C_DIM}  Saved ticked review -> {TICK_REVIEW_PATH}{C_RESET}", flush=True)
    except Exception:
        pass

def _who_for_step(conv_id, obj):
    meta = conv_meta.get(conv_id, {})
    mdl = str(obj.get("model") or "").lower()
    is_local = any(k in mdl for k in ("local", "qwen", "llama", "deepseek-r1-distill", "ollama"))
    if meta.get("is_subagent"):
        return "SUB-LOC" if is_local else "SUB-FRNT"
    return "LOCAL" if is_local else "FRONTIER"

def _fmt_tok(n):
    try:
        v = int(n or 0)
    except Exception:
        return "0"
    if v >= 1000:
        return f"{v / 1000.0:.1f}k"
    return str(v)

def _frontier_tok_suffix(obj, who, parts_done):
    if who not in ("FRONTIER", "SUB-FRNT") or "tok_shown" in parts_done:
        return ""
    in_t = int(obj.get("input_tokens") or 0)
    out_t = int(obj.get("output_tokens") or 0)
    cache_t = int(obj.get("cache_read_tokens") or 0)
    if not (in_t or out_t or cache_t):
        return ""
    parts_done.add("tok_shown")
    bits = [f"in:{_fmt_tok(in_t)}"]
    if cache_t:
        bits.append(f"cache:{_fmt_tok(cache_t)}")
    bits.append(f"out:{_fmt_tok(out_t)}")
    return f" [tok {' '.join(bits)}]"

def _first_meaningful_reply_line(text):
    for ln in (text or "").splitlines():
        s = ln.strip()
        if not s:
            continue
        if s.lower().startswith("conversation id:"):
            continue
        return s.lstrip("#").strip()
    return ""

def format_step(conv_id, obj):
    meta = conv_meta.get(conv_id, {})
    is_sub = bool(meta.get("is_subagent", False))
    role_prefix = f"[{meta.get('role', 'Subagent')}] " if is_sub and meta.get("role") else ""
    who = _who_for_step(conv_id, obj)

    idx = obj.get("step_index", "?")
    stype = obj.get("type", "")
    source = obj.get("source", "")
    content = (obj.get("content") or "").strip()
    thinking = (obj.get("thinking") or "").strip()
    tcalls = obj.get("tool_calls") or []
    parts_done = seen_parts.setdefault((conv_id, idx), set())
    audit_meta = {
        "conv_id": conv_id,
        "step": idx,
        "model": obj.get("model"),
        "metered_frontier": who in ("FRONTIER", "SUB-FRNT"),
        "input_tokens": obj.get("input_tokens"),
        "cache_read_tokens": obj.get("cache_read_tokens"),
        "output_tokens": obj.get("output_tokens"),
    }

    if stype in ("USER_INPUT", "SYSTEM_MESSAGE"):
        if "input" in parts_done:
            return
        is_subagent_handoff = ("subagent" in content.lower() or "conversationId" in content)
        if subagents_only and not is_sub and not is_subagent_handoff:
            parts_done.add("input")
            return
        parts_done.add("input")
        if "<SYSTEM_MESSAGE>" in content and "Task id" in content:
            _record_audit("BG JOB", "DONE", "Background command resumed agent", meta=audit_meta)
            return
        elif is_subagent_handoff:
            first = content.replace("<SYSTEM_MESSAGE>", "").replace("</SYSTEM_MESSAGE>", "").strip().splitlines()[0] if content else ""
            emit_event(who if is_sub else "SUB-FRNT", "LOG", first, meta=audit_meta)
        else:
            clean = content.split("<ADDITIONAL_METADATA>")[0].replace("<USER_REQUEST>", "").replace("</USER_REQUEST>", "").strip()
            clean_lines = [ln.strip() for ln in clean.splitlines() if ln.strip()]
            user_msg = " ".join(clean_lines) if clean_lines else ""
            emit_event(who, "USER", f"{role_prefix}{user_msg}", meta=audit_meta)

    elif stype == "PLANNER_RESPONSE":
        if thinking and "thinking" not in parts_done:
            parts_done.add("thinking")
            if not subagents_only or is_sub:
                first_t = " ".join(ln.strip() for ln in thinking.splitlines() if ln.strip())
                tok_s = _frontier_tok_suffix(obj, who, parts_done)
                emit_event(who, "THINK", f"{role_prefix}{first_t}{tok_s}", meta=audit_meta)
        for tc_i, tc in enumerate(tcalls):
            tc_key = f"tool_{tc_i}"
            if tc_key in parts_done:
                continue
            parts_done.add(tc_key)
            tname = tc.get("name") or tc.get("tool_name") or "tool"
            args = tc.get("arguments") or tc.get("args") or {}
            if isinstance(args, str):
                try:
                    args = json.loads(args)
                except Exception:
                    args = {}
            if tname == "invoke_subagent":
                role = args.get("Role") or "Subagent"
                t_type = args.get("TypeName") or "self"
                prompt_preview = " ".join(ln.strip() for ln in (args.get("Prompt") or "").strip().splitlines() if ln.strip())
                emit_event(who, "SPAWN", f"{role} ({t_type}) — {prompt_preview}", meta=audit_meta)
            elif tname in ("send_message", "define_subagent", "manage_subagents"):
                rcpt = (args.get("Recipient") or args.get("Name") or args.get("Action") or "")[:18]
                msg = " ".join(ln.strip() for ln in (args.get("Message") or args.get("Description") or "").splitlines() if ln.strip())
                emit_event(who, "TOOL", f"{tname} -> {rcpt} ({msg})" if msg else f"{tname} ({rcpt})", meta=audit_meta)
            elif not subagents_only or is_sub:
                if tname == "update_steps":
                    _record_audit(who, "TOOL", "update_steps", meta=audit_meta)
                    continue
                summary = args.get("toolSummary") or args.get("Path") or args.get("Action") or args.get("query") or ""
                tok_s = _frontier_tok_suffix(obj, who, parts_done)
                tool_text = (f'{tname}: {summary}' if summary else tname) + tok_s
                emit_event(who, "TOOL", tool_text, meta=audit_meta)
        if content and "content" not in parts_done:
            parts_done.add("content")
            if not subagents_only or is_sub:
                first_c = _first_meaningful_reply_line(content)
                tok_s = _frontier_tok_suffix(obj, who, parts_done)
                emit_event(who, "REPLY", f"{role_prefix}{first_c}{tok_s}", meta=audit_meta)

    elif "TOOL" in stype or source == "TOOL" or stype == "GENERIC":
        if "running as a background task" in content and "bgtask" not in parts_done:
            parts_done.add("bgtask")
            _record_audit("BG JOB", "START", "Background task launched", meta=audit_meta)

def _active_bg_tasks_for_conv(cid):
    """PRJ-1232: Return sorted list of active task-XXXX IDs for conversation `cid` so STATE never reports false IDLE."""
    tp = find_transcript_for_cid(cid)
    conv_dir = os.path.dirname(os.path.dirname(os.path.dirname(tp)))
    tasks_dir = os.path.join(conv_dir, ".system_generated", "tasks")
    if not os.path.isdir(tasks_dir):
        return []
    started = set()
    finished = set()
    if os.path.isfile(tp):
        try:
            st = os.stat(tp)
            read_sz = min(st.st_size, 512 * 1024)
            with open(tp, "rb") as tf:
                if st.st_size > read_sz:
                    tf.seek(st.st_size - read_sz)
                chunk = tf.read().decode("utf-8", errors="replace")
            for m in re.finditer(r'task id:\s*[0-9a-f-]+/(task-\d+)', chunk, re.IGNORECASE):
                started.add(m.group(1))
            for m in re.finditer(r'Task id\s+\\?"[0-9a-f-]+/(task-\d+)\\?"\s+finished', chunk, re.IGNORECASE):
                finished.add(m.group(1))
        except OSError:
            pass
    now_t = time.time()
    active = []
    for tl in sorted(glob.glob(os.path.join(tasks_dir, "task-*.log"))):
        tid = os.path.splitext(os.path.basename(tl))[0]
        if tid in finished:
            continue
        try:
            age = max(0.0, now_t - os.stat(tl).st_mtime)
        except OSError:
            continue
        if (tid in started and age <= 300.0) or age <= 15.0:
            active.append(tid)
    return active


def _line_has_subagent_event(cid, raw_line):
    if conv_meta.get(cid, {}).get("is_subagent"):
        return True
    if any(k in raw_line for k in ("invoke_subagent", "send_message", "define_subagent", "manage_subagents", "conversationId")):
        return True
    return False

initial_printed = [0]
_orig_emit_event = emit_event
def emit_event(who, action, msg_text, meta=None, color_msg=""):
    initial_printed[0] += 1
    return _orig_emit_event(who, action, msg_text, meta=meta, color_msg=color_msg)

initial_convs = [] if bg_only else ([primary_id] + [cid for cid, m in conv_meta.items() if cid != primary_id and m.get("is_subagent")])
for cid in initial_convs:
    tp = find_transcript_for_cid(cid)
    if not os.path.exists(tp):
        continue
    try:
        st_init = os.stat(tp)
        with open(tp, "rb") as fb:
            if st_init.st_size > 262144:
                fb.seek(st_init.st_size - 262144)
                fb.readline()
            lines = fb.read().decode("utf-8", errors="replace").splitlines(True)
        if subagents_only and not conv_meta.get(cid, {}).get("is_subagent"):
            sub_indices = [idx_i for idx_i, rl in enumerate(lines) if _line_has_subagent_event(cid, rl)]
            replay_set = set(sub_indices[-10:])
            for idx_i, l in enumerate(lines):
                try:
                    o = json.loads(l)
                    sidx = o.get("step_index")
                    seen_steps[(cid, sidx)] = (o.get("status"), len(l))
                    if idx_i in replay_set:
                        format_step(cid, o)
                    else:
                        seen_parts[(cid, sidx)] = {"input", "thinking", "content", "bgtask"} | {f"tool_{i}" for i in range(len(o.get("tool_calls") or []))}
                except Exception:
                    pass
        else:
            tail_count = 8 if conv_meta.get(cid, {}).get("is_subagent") else 5
            for l in lines[:-tail_count]:
                try:
                    o = json.loads(l)
                    sidx = o.get("step_index")
                    seen_steps[(cid, sidx)] = (o.get("status"), len(l))
                    seen_parts[(cid, sidx)] = {"input", "thinking", "content", "bgtask"} | {f"tool_{i}" for i in range(len(o.get("tool_calls") or []))}
                except Exception:
                    pass
            for l in lines[-tail_count:]:
                try:
                    o = json.loads(l)
                    sidx = o.get("step_index")
                    seen_steps[(cid, sidx)] = (o.get("status"), len(l))
                    format_step(cid, o)
                except Exception:
                    pass
        transcript_tail_state[tp] = ((st_init.st_mtime_ns, st_init.st_size), st_init.st_size)
        _evict_bounded_caches()
    except Exception:
        pass
    cdir_init = os.path.dirname(os.path.dirname(os.path.dirname(tp)))
    for tl in glob.glob(os.path.join(cdir_init, ".system_generated", "tasks", "task-*.log")):
        try:
            task_offsets[tl] = os.path.getsize(tl)
        except Exception:
            pass

if subagents_only and initial_printed[0] == 0:
    emit_event("SUBAGENT", "READY", "Live listener ready — waiting for invoke_subagent / [SUBAGENT] activity (Ctrl+C to stop)...")

startup_mtime = time.time()
_cached_transcripts = []
_last_glob_ts = 0.0
_cached_bg_tasks = []
_last_bg_discover_ts = 0.0
_bg_active_meta = {}       # log_path -> {"start_ts": float, "key": str, "last_line": str}
_known_bg_procs = {}       # pid -> {"cmd": str, "start_ts": float}
_last_proc_poll_ts = 0.0

# Prime existing background logs so startup does not flood old completed history
for _t in discover_bg_tasks(target_conv):
    _lp = _t["log_path"]
    if _t["active"]:
        task_offsets[_lp] = max(0, _t["size"] - 2048)
        _bg_active_meta[_lp] = {"start_ts": time.time() - _t["age"], "key": f"{_t['conv_short']}/{_t['task_id']}", "conv_id": _t["conv_id"], "task_id": _t["task_id"], "last_line": ""}
        emit_event("BG JOB", "START", f"Active background task ({_fmt_bytes(_t['size'])})", meta={"conv_id": _t["conv_id"], "task_id": _t["task_id"]})
    else:
        task_offsets[_lp] = _t["size"]

for _pid, _info in detect_live_child_processes().items():
    _known_bg_procs[_pid] = {"cmd": _info["cmd"], "start_ts": time.time()}
    emit_event("BG JOB", "START", _info["cmd"], meta={"pid": _pid, "etime": _info["etime"]})

sys.path.insert(0, os.path.expanduser("~/.local/share/antigravity-tools"))
try:
    from opencode_watch_tailer import poll_opencode_db as _poll_oc
except Exception:
    _poll_oc = None

_tty_fd = None
_tty_fd_owned = False
_orig_tty_attrs = None
if _IS_TTY and termios and tty:
    for _cand in (1, "/dev/tty"):
        try:
            _fd = os.open(_cand, os.O_RDONLY | os.O_NONBLOCK) if isinstance(_cand, str) else _cand
            _orig_tty_attrs = termios.tcgetattr(_fd)
            tty.setcbreak(_fd)
            _tty_fd = _fd
            _tty_fd_owned = isinstance(_cand, str)
            break
        except Exception:
            _tty_fd = None
            _orig_tty_attrs = None

def _restore_tty():
    global _tty_fd
    if _tty_fd is not None and _orig_tty_attrs is not None:
        try:
            termios.tcsetattr(_tty_fd, termios.TCSADRAIN, _orig_tty_attrs)
        except Exception:
            pass
    if _tty_fd is not None and _tty_fd_owned:
        try:
            os.close(_tty_fd)
        except Exception:
            pass
    _tty_fd = None

def _poll_keyboard():
    global _RESIZE_PENDING
    if _tty_fd is None:
        return False
    try:
        rdy, _, _ = select.select([_tty_fd], [], [], 0)
        if not rdy:
            return False
        raw_bytes = os.read(_tty_fd, 16).decode("utf-8", errors="ignore")
    except Exception:
        return False
    if not raw_bytes:
        return False
    ch0 = raw_bytes[0].lower()
    if ch0 == "r":
        _RESIZE_PENDING = True
        return False
    return ch0 == "q"

try:
    while True:
        try:
            if _poll_keyboard():
                break
            if _RESIZE_PENDING:
                _RESIZE_PENDING = False
                _redraw_full_screen()
            now_ts = time.monotonic()
            if not bg_only:
                if not _cached_transcripts or (now_ts - _last_glob_ts) >= 3.0:
                    _cached_transcripts = all_transcripts()
                    _last_glob_ts = now_ts
                current_files = _cached_transcripts

                for tp in current_files[:12]:
                    cdir = os.path.dirname(os.path.dirname(os.path.dirname(tp)))
                    cid = os.path.basename(cdir)
                    discover_subagents_from_transcript(tp, cid)

                for tp in current_files[:12]:
                    try:
                        st_cur = os.stat(tp)
                        mtime = st_cur.st_mtime
                    except Exception:
                        continue
                    cdir = os.path.dirname(os.path.dirname(os.path.dirname(tp)))
                    cid = os.path.basename(cdir)
                    if target_conv and cid != target_conv:
                        continue
                    if cid not in conv_meta and mtime < startup_mtime - 5:
                        continue

                    if cid not in conv_meta:
                        conv_meta[cid] = {"role": "Agent", "is_subagent": False, "parent": None}
                        _record_audit("FRONTIER", "START", "Attached to new main Agent session", meta={"conv_id": cid})

                    cur_sig = (st_cur.st_mtime_ns, st_cur.st_size)
                    prev_sig, prev_off = transcript_tail_state.get(tp, (None, 0))
                    if cur_sig != prev_sig:
                        seek_pos = 0
                        if prev_sig is not None and st_cur.st_size >= prev_off and prev_off > 65536:
                            seek_pos = prev_off - 65536
                        elif prev_sig is None and st_cur.st_size > 131072:
                            seek_pos = st_cur.st_size - 131072
                        try:
                            with open(tp, "rb") as fb:
                                if seek_pos > 0:
                                    fb.seek(seek_pos)
                                    fb.readline()
                                tail_chunk = fb.read().decode("utf-8", errors="replace")
                            for l in tail_chunk.splitlines(True):
                                try:
                                    o = json.loads(l)
                                    sidx = o.get("step_index")
                                    key = (o.get("status"), len(l))
                                    if seen_steps.get((cid, sidx)) != key:
                                        seen_steps[(cid, sidx)] = key
                                        format_step(cid, o)
                                except Exception:
                                    pass
                            transcript_tail_state[tp] = (cur_sig, st_cur.st_size)
                            _evict_bounded_caches()
                        except Exception:
                            pass

            # Unified Background Task Log Stream (merged watch-bg, zero heartbeat noise)
            if not subagents_only:
                if (now_ts - _last_bg_discover_ts) >= 1.5:
                    _cached_bg_tasks = discover_bg_tasks(target_conv)
                    _last_bg_discover_ts = now_ts
                active_paths = set()
                for bt in _cached_bg_tasks:
                    lp = bt["log_path"]
                    bkey = f"{bt['conv_short']}/{bt['task_id']}"
                    if bt["active"]:
                        active_paths.add(lp)
                        if lp not in _bg_active_meta:
                            _bg_active_meta[lp] = {"start_ts": time.time(), "key": bkey, "conv_id": bt["conv_id"], "task_id": bt["task_id"], "last_line": ""}
                            if lp not in task_offsets:
                                task_offsets[lp] = 0
                            emit_event("BG JOB", "START", "Background task started", meta={"conv_id": bt["conv_id"], "task_id": bt["task_id"]})
                    try:
                        sz = os.path.getsize(lp)
                    except OSError:
                        continue
                    prev = task_offsets.get(lp, sz if not bt["active"] else 0)
                    if sz < prev:
                        prev = 0
                    if sz > prev:
                        try:
                            with open(lp, "r", encoding="utf-8", errors="replace") as tf:
                                tf.seek(prev)
                                chunk = tf.read()
                                task_offsets[lp] = tf.tell()
                            meta = _bg_active_meta.setdefault(lp, {"start_ts": time.time(), "key": bkey, "conv_id": bt["conv_id"], "task_id": bt["task_id"], "last_line": ""})
                            for tline in chunk.splitlines():
                                tline_s = ANSI_RE.sub("", tline).strip()
                                if _is_noise_line(tline_s):
                                    continue
                                if tline_s == meta.get("last_line"):
                                    continue
                                meta["last_line"] = tline_s
                                emit_event("BG JOB", "LOG", tline_s, meta={"conv_id": bt["conv_id"], "task_id": bt["task_id"]})
                        except Exception:
                            pass
                # Announce background task completions (once, no polling noise)
                for done_lp in [lp for lp in list(_bg_active_meta.keys()) if lp not in active_paths]:
                    meta = _bg_active_meta.pop(done_lp, None)
                    if meta:
                        try:
                            final_sz = os.path.getsize(done_lp)
                        except OSError:
                            final_sz = 0
                        elapsed = _fmt_elapsed(time.time() - meta["start_ts"])
                        emit_event("BG JOB", "DONE", f"Completed ({elapsed}, {_fmt_bytes(final_sz)})", meta={"conv_id": meta.get("conv_id"), "task_id": meta.get("task_id")})

                # Change-driven background child-process start/exit notifications (suppressed during active task-*.log streaming to avoid subshell churn)
                if not active_paths and (now_ts - _last_proc_poll_ts) >= 2.0:
                    _last_proc_poll_ts = now_ts
                    cur_procs = detect_live_child_processes()
                    for pid, info in cur_procs.items():
                        if pid not in _known_bg_procs:
                            _known_bg_procs[pid] = {"cmd": info["cmd"], "start_ts": time.time()}
                            emit_event("BG JOB", "START", info["cmd"], meta={"pid": pid})
                    for gone_pid in [p for p in list(_known_bg_procs.keys()) if p not in cur_procs]:
                        pinfo = _known_bg_procs.pop(gone_pid, None)
                        if pinfo:
                            elapsed = _fmt_elapsed(time.time() - pinfo["start_ts"])
                            emit_event("BG JOB", "DONE", f"Finished ({elapsed}): {pinfo['cmd']}", meta={"pid": gone_pid})

            if _poll_oc and not bg_only and not subagents_only:
                _poll_oc(ts, C_BOLD, C_CYAN, C_GREEN, C_CYAN, C_YELLOW, C_DIM, C_RED, C_RESET, emit_fn=emit_event)
            time.sleep(0.15)
        except (KeyboardInterrupt, BrokenPipeError, EOFError):
            break
finally:
    _restore_tty()
    _reset_scroll_region()
    if _ticked_nums:
        _render_ticked_explanations()
    else:
        print(_box_line("└", "┴", "┘"), flush=True)
    label_stop = "Background Jobs Dashboard" if bg_only else ("Delegated Subagents Dashboard" if subagents_only else "Cluster AI Observability Dashboard")
    print(f"{C_CYAN}Stopped {label_stop}.{C_RESET}", flush=True)
PY
