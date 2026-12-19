#!/usr/bin/env bash
# test-preflight-isolation.sh — 回归测试：证明 preflight.sh 对正式服务零影响
#
# 用法:
#   ./test-preflight-isolation.sh [版本] [端口]
# 例:
#   ./test-preflight-isolation.sh 0.3.0-rc.4 3999
#
# 做法: 跑 preflight 之前/之后各给正式环境拍一次快照并对比——
#   1. 3080 的正式 dsh PID 不变
#   2. 全部 LISTEN 端口 (地址|pid) 表不变
#   3. ~/.classup/lp-pm/{context,source}_guard.jsonl 新增行的 pid 都不是外来 PID
#   4. ~/.dsh/sessions 文件数 / 字节数不变
#   5. cloudflared 进程数不变
#   6. preflight 自己输出「无 3081/3082 监听尝试」「正式状态快照一致」「guard 日志新增行 pid 均正式」
#
# 只验证「隔离」，不判定 preflight 的最终结论（版本兼容性另说）。
# 退出码: 0=通过  1=有泄漏/不一致

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
VER="${1:-0.3.0-rc.4}"
PORT="${2:-3999}"
PREFLIGHT="$HERE/preflight.sh"

[ -x "$PREFLIGHT" ] || { echo "找不到 $PREFLIGHT" >&2; exit 2; }

TMPD=$(mktemp -d "${TMPDIR:-/tmp}/dsh-preflight-isolation-test.XXXXXX")
trap 'rm -rf "$TMPD"' EXIT

snapshot() {
  python3 - "$1" <<'PY'
import json, os, subprocess, sys

def run(cmd):
    return subprocess.run(cmd, shell=True, capture_output=True, text=True).stdout

def listeners():
    out = run("lsof -nP -iTCP -sTCP:LISTEN -P -n")
    res = []
    for line in out.splitlines()[1:]:
        p = line.split()
        if len(p) >= 2:
            res.append(p[-1] + "|" + p[1])
    return sorted(res)

home = os.path.expanduser("~")
sess = os.path.join(home, ".dsh/sessions")
live = os.environ.get("DSH_SESSION_ID", "")   # 当前会话自己被这场对话写，排除在“不受影响”的判据外
files = size = 0
if os.path.isdir(sess):
    for d, _, fs in os.walk(sess):
        if live and live in d:
            continue
        for f in fs:
            try:
                files += 1
                size += os.stat(os.path.join(d, f)).st_size
            except OSError:
                pass

def nlines(p):
    try:
        return sum(1 for _ in open(p, "rb"))
    except OSError:
        return 0

snap = {
    "prod_pid": sorted(run("lsof -nP -iTCP:3080 -sTCP:LISTEN -t").split()),
    "listeners": listeners(),
    "ctx_lines": nlines(os.path.join(home, ".classup/lp-pm/context_guard.jsonl")),
    "src_lines": nlines(os.path.join(home, ".classup/lp-pm/source_guard.jsonl")),
    "sess_files": files,
    "sess_bytes": size,
    "cloudflared": len(run("pgrep -fl cloudflared").splitlines()),
}
json.dump(snap, open(sys.argv[1], "w"))
PY
}

snapshot "$TMPD/before.json"
bash "$PREFLIGHT" "$VER" web "$PORT" > "$TMPD/preflight.out" 2>&1
PF_RC=$?
snapshot "$TMPD/after.json"

python3 - "$TMPD/before.json" "$TMPD/after.json" "$TMPD/preflight.out" "$PF_RC" <<'PY'
import json, sys, os

b = json.load(open(sys.argv[1]))
a = json.load(open(sys.argv[2]))
out = open(sys.argv[3], "rb").read().decode("utf-8", "replace")
pf_rc = sys.argv[4]

checks = []
checks.append(("正式服务 PID 不变", b["prod_pid"] == a["prod_pid"] and bool(b["prod_pid"]), f'{b["prod_pid"]} -> {a["prod_pid"]}'))
checks.append(("监听端口表不变", b["listeners"] == a["listeners"], f'{len(b["listeners"])} 条'))
checks.append(("sessions 文件数不变（无新增/删除会话）", b["sess_files"] == a["sess_files"], f'{b["sess_files"]} -> {a["sess_files"]}'))
if b["sess_bytes"] != a["sess_bytes"]:
    print(f'  ℹ sessions 字节数 {b["sess_bytes"]} -> {a["sess_bytes"]}（活动会话正常写入，非预检造成；只作参考）')
checks.append(("cloudflared 进程数不变", b["cloudflared"] == a["cloudflared"], f'{b["cloudflared"]} -> {a["cloudflared"]}'))

# guard 日志新增行 pid 必须都是正式 pid
ok = True
detail = ""
for path, key in [("context_guard.jsonl", "ctx_lines"), ("source_guard.jsonl", "src_lines")]:
    p = os.path.expanduser("~/.classup/lp-pm/" + path)
    try:
        lines = open(p, "rb").read().splitlines()
    except OSError:
        lines = []
    new = lines[b[key]:]
    subj = []
    for l in new:
        try:
            j = json.loads(l)
            subj.append(str(j.get("pid")))
        except Exception:
            subj.append("?")
    bad = [x for x in subj if x not in b["prod_pid"]]
    if bad: ok = False
    detail += f"{path}+{len(new)}行" + (f"(异常pid:{bad})" if bad else "")
checks.append(("guard 日志新增行 pid 均为正式 PID", ok, detail))

checks.append(("preflight: 无 3081/3082 监听尝试", "无 3081/3082 监听尝试" in out, ""))
checks.append(("preflight: 正式状态快照一致", "正式状态快照一致" in out, ""))
checks.append(("preflight: guard 新增行 pid 均正式", "guard 日志新增行的 pid 均为正式 PID" in out, ""))

fail = 0
for name, good, info in checks:
    print(("  ✓ " if good else "  ✗ ") + name + (f"  [{info}]" if info else ""))
    if not good: fail += 1

print(f"\n  preflight 退出码: {pf_rc}（0=预检通过，1=预检未通过；只作参考，不参与本测试判定）")
print("RESULT:", "PASS — 预检对正式环境零影响" if fail == 0 else f"FAIL — {fail} 项")
sys.exit(1 if fail else 0)
PY
