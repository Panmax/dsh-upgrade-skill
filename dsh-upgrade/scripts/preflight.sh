#!/usr/bin/env bash
# preflight.sh — 在完全隔离的沙箱里预检一个 dsh 版本，不碰生产
#
# 用法:
#   ./preflight.sh <版本> [profile] [端口]
# 例:
#   ./preflight.sh 0.3.0-rc.4 web 3999
#
# 做的事:
#   1. 装到 ~/.dsh/runtime/<版本>/（空 npm 缓存，绕开缓存过期）
#   2. 建临时根：独立 HOME、DSH_HOME($HOME/.dsh)、TMPDIR、XDG_*
#   3. 复制 profiles/settings/sessions/storages 到沙箱（去掉会触发外部的 state）
#   4. --dump-config 检查结构性错误（重复行 id、插件缺失、provider 丢失）
#   5. 真启动一次（--no-open --port <独立端口>），看能否稳定跑住
#   6. 前后快照对比：正式服务 PID / 监听端口 / guard 日志 / 会话状态 不受影响
#
# 隔离要点（2026-12-19 修复，见 SKILL.md 坑 15）:
#   - 只设 DSH_HOME 不够：插件用 os.homedir() 找 ~/.dsh 和 ~/.classup → 必须连 HOME 一起换
#   - 继承的 DSH_* 环境变量（DSH_SESSION_ID / DSH_PROFILE_DIR / DSH_WEB_URL…）要清掉
#   - dsh-plugin-mobile-gateway 的 lanEnabled 默认 true，会去 listen 3081（cloudflare 3082）
#     → 只在沙箱 profile 的 cordis.patch.yml 里追加 override 把 lanEnabled 关掉
#   - 不把 storages/schedule.json 带进沙箱 → 不触发正式定时任务
#   - 不传 mobile-gateway 的 device/gateway/cloudflare 状态文件 → gateway 自动 disabled
#
# 退出码: 0=预检通过  1=预检失败  2=参数/环境错误

set -uo pipefail

VER="${1:-}"
PROFILE="${2:-web}"
PORT="${3:-3999}"

if [ -z "$VER" ]; then
  echo "用法: $0 <版本> [profile] [端口]" >&2
  exit 2
fi
if [ "$PORT" = "3080" ]; then
  echo "preflight: --port 必须是独立端口（不能是正式端口 3080）" >&2
  exit 2
fi

DSH_HOME_DIR="${DSH_HOME:-$HOME/.dsh}"
RT="$DSH_HOME_DIR/runtime/$VER"
BIN="$RT/node_modules/@deepseek-ai/dsh/lib/bin.js"
FAIL=0

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; }
bad() { printf '  \033[31m✗\033[0m %s\n' "$*"; FAIL=1; }
warn(){ printf '  \033[33m!\033[0m %s\n' "$*"; }

# 本地代理常把 registry 请求间歇性掐断（首个请求必挂、重试就通）。
# 所以所有 HTTP 都必须重试，且不能用 `cmd || echo 000` 写法（会拼成 "000000"）。
retry_http_code() {
  local url="$1" i code
  for i in 1 2 3 4 5; do
    code=$(curl -s --max-time 20 -o /dev/null -w '%{http_code}' "$url" 2>/dev/null) || code=000
    [ "$code" != "000" ] && { printf '%s' "$code"; return 0; }
    sleep 1
  done
  printf '000'
}

retry_http_json() {
  local url="$1" i out
  for i in 1 2 3 4 5; do
    out=$(curl -s --max-time 30 "$url" 2>/dev/null)
    case "$out" in
      \{*) if printf '%s' "$out" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{JSON.parse(s);process.exit(0)}catch{process.exit(1)}})' 2>/dev/null; then
              printf '%s' "$out"; return 0
            fi ;;
    esac
    sleep 1
  done
  printf ''
}

# registry 选择：默认 npmjs，不通则回退 npmmirror（见 SKILL.md 坑 10）
REG="https://registry.npmjs.org"
if [ "$(retry_http_code "$REG/@deepseek-ai%2Fdsh")" != "200" ]; then
  warn "registry.npmjs.org 不可达，回退 npmmirror"
  REG="https://registry.npmmirror.com"
fi
echo "  registry: $REG"

# ---------------------------------------------------------------- 1. 版本存在性
say "检查版本 ${VER} 是否真的发布"
HTTP=$(retry_http_code "$REG/@deepseek-ai/dsh/$VER")
if [ "$HTTP" = "200" ]; then ok "registry 返回 200"; else bad "registry 返回 ${HTTP}（版本不存在或网络问题）"; exit 1; fi

# ---------------------------------------------------------------- 2. Node 门槛
say "检查 Node 要求"
NEED=$(retry_http_json "$REG/@deepseek-ai/dsh/$VER" \
  | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);console.log(j.engines?.node||"(无声明)")}catch{console.log("(解析失败)")}})')
echo "  该版本要求: $NEED"
echo "  当前 node : $(node -v 2>/dev/null || echo '未安装')"
if ! node -e '
const want=process.argv[1], have=process.version;
if(!want || want.startsWith("(")) process.exit(0);
const seg=s=>s.replace(/[^0-9.]/g,"").split(".").map(Number);
const h=seg(have), floor=seg(want);
for(let i=0;i<3;i++){ if((h[i]||0)>(floor[i]||0)) process.exit(0);
                     if((h[i]||0)<(floor[i]||0)) process.exit(1); }
process.exit(0);' "$NEED" 2>/dev/null; then
  warn "当前 Node 可能低于要求；后续步骤可能失败（用 nvm install <版本> 后再跑）"
fi

# ---------------------------------------------------------------- 3. 安装
say "安装到 ${RT}"
if [ ! -f "$BIN" ]; then
  mkdir -p "$RT" || { bad "无法创建 $RT"; exit 2; }
  ( cd "$RT" && npm install --no-audit --no-fund --cache "$(mktemp -d)" \
      --registry="$REG" "@deepseek-ai/dsh@$VER" >/tmp/dsh-preflight-install.log 2>&1 )
  if [ -f "$BIN" ]; then ok "安装完成"; else bad "安装失败，见 /tmp/dsh-preflight-install.log"; tail -20 /tmp/dsh-preflight-install.log; exit 1; fi
else
  ok "已存在，跳过安装"
fi

# ---------------------------------------------------------------- 4. 隔离环境（临时 HOME / DSH_HOME / TMPDIR / XDG）
say "准备隔离环境"
SB_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/dsh-preflight.XXXXXX")
SB_HOME="$SB_ROOT/home"          # 临时 HOME：插件 os.homedir() 全部落在这里
SB="$SB_HOME/.dsh"                 # 临时 DSH_HOME：与真实 $HOME/.dsh 同构
SB_TMP="$SB_ROOT/tmp"
mkdir -p "$SB_HOME" "$SB" "$SB_TMP" "$SB_ROOT/xdg-config" "$SB_ROOT/xdg-cache" "$SB_ROOT/xdg-data" "$SB_ROOT/xdg-state"

cp -a "$DSH_HOME_DIR/profiles" "$SB/" 2>/dev/null || { bad "找不到 $DSH_HOME_DIR/profiles"; exit 2; }
for f in settings.yaml.imported settings.yaml .env .credentials.yaml; do
  [ -f "$DSH_HOME_DIR/$f" ] && cp "$DSH_HOME_DIR/$f" "$SB/" 2>/dev/null
done
[ -d "$DSH_HOME_DIR/sessions" ] && cp -a "$DSH_HOME_DIR/sessions" "$SB/"
[ -d "$DSH_HOME_DIR/storages" ] && cp -a "$DSH_HOME_DIR/storages" "$SB/"

# 隔离：不把会触发正式任务的 state 带进沙箱
rm -f "$SB/storages/schedule.json"          # 定时任务状态：缺失 → 沙箱没有可触发的任务
# 说明：mobile-gateway 的 device/state 文件（~/.dsh/mobile-gateway-devices.json*）从不复制
#       → 沙箱里 gatewayState.mode 为空 → gatewayMode=disabled（不监听 3081/3082）
#       → 其 Cloudflare Tunnel 状态文件也不存在 → tunnel disabled
#       它们都在 $DSH_HOME 顶层，不在上面的复制清单里。

# pnpm 给 `link:` 依赖生成的是**相对**软链（../../../../Code/...）。
# 复制到 /tmp 后相对路径失效，会误报 "cannot resolve profile bundle"。
# 这里把沙箱里的相对软链改写成指向原仓库的绝对路径。
fix_relative_links() {
  local src="$1" dst="$2" lnk tgt base real rel
  find "$src" -maxdepth 2 -type l 2>/dev/null | while IFS= read -r lnk; do
    tgt=$(readlink "$lnk" 2>/dev/null) || continue
    case "$tgt" in /*) continue ;; esac
    base=$(cd "$(dirname "$lnk")" 2>/dev/null && cd "$(dirname "$tgt")" 2>/dev/null && pwd) || continue
    real="$base/$(basename "$tgt")"
    [ -e "$real" ] || continue
    rel="${lnk#$src/}"
    [ -L "$dst/$rel" ] && ln -sfn "$real" "$dst/$rel"
  done
}
for nmdir in "$DSH_HOME_DIR"/profiles/*/node_modules; do
  [ -d "$nmdir" ] || continue
  prof=$(basename "$(dirname "$nmdir")")
  fix_relative_links "$nmdir" "$SB/profiles/$prof/node_modules"
done

# 沙箱 profile 的 cordis.patch.yml 追加：关掉 mobile-gateway 的 LAN 监听（否则会抢正式 3081 / 3082）。
# 只动 lanEnabled（并复述该 row 的其余字段 —— cordis patch 的 config 是整块替换）。
GW_PATCH="$SB/profiles/$PROFILE/cordis.patch.yml"
if [ -f "$GW_PATCH" ] && ! grep -q 'dsh-upgrade preflight: mobile-gateway isolation' "$GW_PATCH"; then
  cat >> "$GW_PATCH" <<'YAML'

# dsh-upgrade preflight: mobile-gateway isolation —— 沙箱里关掉会抢 3081/3082 的监听
- id: mobile-gateway
  config:
    gatewayEnabled: false
    phoneContextEnabled: true
    gatewayWaitTimeoutMs: 300000
    requireAuth: true
    adminLoopbackOnly: true
    pairingTtlMs: 300000
    lanEnabled: false
    lanHost: 127.0.0.1
    lanPort: 3081
    publicUrlFile: /etc/dsh-mobile-gateway/public-url
YAML
fi

# 清掉继承的 DSH_* 环境变量（都是正式会话的：DSH_SESSION_ID / DSH_PROFILE_DIR / DSH_WEB_URL…）
SANDBOX_UNSET=()
while IFS= read -r _v; do [ -n "$_v" ] && SANDBOX_UNSET+=(-u "$_v"); done < <(env | sed -n 's/^\(DSH_[A-Za-z0-9_]*\)=.*/\1/p')

sandbox_env() {
  env "${SANDBOX_UNSET[@]}" \
    HOME="$SB_HOME" DSH_HOME="$SB" TMPDIR="$SB_TMP" \
    XDG_CONFIG_HOME="$SB_ROOT/xdg-config" XDG_CACHE_HOME="$SB_ROOT/xdg-cache" \
    XDG_DATA_HOME="$SB_ROOT/xdg-data" XDG_STATE_HOME="$SB_ROOT/xdg-state" \
    "$@"
}

# 正式状态快照（跑之前/之后各一次，用来证明隔离有效）
prod_snapshot() {
  local out="$1"
  {
    printf 'pid %s\n' "$(lsof -nP -iTCP:3080 -sTCP:LISTEN -t 2>/dev/null | sort | tr '\n' ' ')"
    lsof -nP -iTCP -sTCP:LISTEN -P -n 2>/dev/null | awk 'NR>1{print "listen " $9 " " $2}' | sort
    printf 'guardl %s\n' "$([ -f "$HOME/.classup/lp-pm/context_guard.jsonl" ] && wc -l < "$HOME/.classup/lp-pm/context_guard.jsonl" 2>/dev/null | tr -d ' ' || echo 0)"
    printf 'guards %s\n' "$([ -f "$HOME/.classup/lp-pm/source_guard.jsonl" ] && wc -l < "$HOME/.classup/lp-pm/source_guard.jsonl" 2>/dev/null | tr -d ' ' || echo 0)"
    printf 'sessfiles %s\n' "$(find "$DSH_HOME_DIR/sessions" -type f 2>/dev/null | wc -l | tr -d ' ')"
    printf 'sesskb %s\n' "$(du -sk "$DSH_HOME_DIR/sessions" 2>/dev/null | awk '{print $1}')"
    printf 'cloudflared %s\n' "$(pgrep -fl cloudflared 2>/dev/null | wc -l | tr -d ' ')"
  } > "$out"
}
SNAP_PRE="$SB_ROOT/snap-pre.txt"
SNAP_POST="$SB_ROOT/snap-post.txt"
prod_snapshot "$SNAP_PRE"
ok "沙箱根: ${SB_ROOT}（HOME=${SB_HOME}, DSH_HOME=${SB}）"

# ---------------------------------------------------------------- 5. dump-config
say "组装配置"
DUMP=/tmp/dsh-preflight-dump.txt
ERR=/tmp/dsh-preflight-err.txt
sandbox_env timeout 120 node "$BIN" --profile "$PROFILE" --dump-config >"$DUMP" 2>"$ERR"
RC=$?
if [ $RC -ne 0 ]; then bad "dump-config 失败 (exit $RC)"; head -20 "$ERR"; else ok "dump-config 成功"; fi

if [ -s "$ERR" ]; then
  bad "stderr 输出（非空 = 不算通过）:"
  sed 's/^/    /' "$ERR" | head -15
  SKIP=$(grep -c "skipping profile bundle" "$ERR" 2>/dev/null || true)
  [ "${SKIP:-0}" -gt 0 ] && bad "有 ${SKIP} 个 bundle 被跳过（engines.dsh 不兼容，见 SKILL.md 坑 14）: $(grep -oE 'skipping profile bundle "[^"]+"' "$ERR" | cut -d'"' -f2 | tr '\n' ' ')"
else ok "stderr 为空"; fi

DUP=$(grep '^- id:' "$DUMP" 2>/dev/null | sed 's/^- id: //' | sort | uniq -d)
if [ -n "$DUP" ]; then bad "重复行 id（会导致 duplicate loader entry id）:"; echo "$DUP" | sed 's/^/    /'; else ok "无重复行 id"; fi

say "配置里的 provider"
PROVIDERS=$(awk '
  /^    providers:$/ { inp=1; next }
  inp && /^      [a-z0-9-]+:$/ { gsub(/[: ]/,""); print; next }
  inp && /^    [^ ]/ { inp=0 }
' "$DUMP" 2>/dev/null | sort -u)
if [ -n "$PROVIDERS" ]; then
  echo "$PROVIDERS" | sed 's/^/    /'
else
  warn "没看到 provider —— 检查 settings 是否被静默吞掉（见 SKILL.md 坑 4）"
fi

# ---------------------------------------------------------------- 6. 真启动
say "启动测试（端口 ${PORT}）"
BOOT=/tmp/dsh-preflight-boot.log
sandbox_env timeout 25 node "$BIN" --profile "$PROFILE" --no-open --port "$PORT" >"$BOOT" 2>&1
BRC=$?
if grep -q 'dsh web: http' "$BOOT"; then
  ok "已监听: $(grep -o 'http://[^ ]*' "$BOOT" | head -1)"
else
  bad "未启动成功"
fi
if grep -q 'startup failed' "$BOOT"; then
  bad "启动阶段有插件激活失败:"
  sed -n '/startup failed/,/^$/p' "$BOOT" | head -25 | sed 's/^/    /'
fi
if [ $BRC -ne 124 ] && [ $BRC -ne 0 ]; then warn "进程退出码 $BRC"; fi

# 隔离自检：沙箱启动时不该出现 3081/3082 端口的任何尝试
if grep -qE '3081|3082' "$BOOT"; then
  bad "沙箱日志出现 3081/3082（Mobile Gateway / Cloudflare 监听没隔离住）:"
  grep -E '3081|3082' "$BOOT" | head -5 | sed 's/^/    /'
else
  ok "无 3081/3082 监听尝试"
fi

# ---------------------------------------------------------------- 7. 隔离自检
say "隔离自检（正式状态前后对比）"
prod_snapshot "$SNAP_POST"
if diff -u "$SNAP_PRE" "$SNAP_POST" > "$SB_ROOT/snap.diff"; then
  ok "正式状态快照一致：PID / 监听端口 / guard 日志行数 / 会话文件数 / cloudflared 数"
else
  bad "正式状态在预检期间发生了变化:"
  sed 's/^/    /' "$SB_ROOT/snap.diff" | head -20
fi
# guard 日志：只看本次新增的行（按快照里的行数切片），其 pid 必须都是正式 PID
CTX_BEFORE=$(awk '$1=="guardl"{print $2}' "$SNAP_PRE")
SRC_BEFORE=$(awk '$1=="guards"{print $2}' "$SNAP_PRE")
PROD_PID=$(awk '$1=="pid"{print $2}' "$SNAP_PRE" | awk '{print $1}')
if python3 - "$HOME/.classup/lp-pm/context_guard.jsonl" "$CTX_BEFORE" "$HOME/.classup/lp-pm/source_guard.jsonl" "$SRC_BEFORE" "$PROD_PID" <<'PY'
import json,sys
pairs=[(sys.argv[1],int(sys.argv[2] or 0)), (sys.argv[3],int(sys.argv[4] or 0))]
prod=sys.argv[5]
bad=0
for f,n in pairs:
    try: lines=open(f,'r',errors='ignore').read().splitlines()
    except OSError: continue
    for l in lines[n:]:
        try: j=json.loads(l)
        except Exception: continue
        if str(j.get('pid')) != prod: bad+=1
sys.exit(1 if bad else 0)
PY
then ok "guard 日志新增行的 pid 均为正式 PID（无外来注册记录）"; else bad "guard 日志新增行出现非正式 PID（预检隔离泄漏）"; fi

# ---------------------------------------------------------------- 结论
say "结论"
if [ $FAIL -eq 0 ]; then
  printf '  \033[32m预检通过\033[0m —— 可以切换：\n\n'
  printf '    ln -sfn %s %s/runtime/current\n' "$VER" "$DSH_HOME_DIR"
  printf '    kill <当前 PID> && dsh web\n\n'
  printf '  回滚：ln -sfn <旧版本> %s/runtime/current\n' "$DSH_HOME_DIR"
  printf '  日志：%s  %s\n' "$DUMP" "$BOOT"
  rm -rf "$SB_ROOT"
  exit 0
else
  printf '  \033[31m预检未通过\033[0m —— 不要切换。\n'
  printf '  排查顺序见 SKILL.md「故障分诊表」。日志：\n    %s\n    %s\n' "$DUMP" "$BOOT"
  printf '  沙箱保留在 %s（排查完记得删）\n' "$SB_ROOT"
  exit 1
fi
