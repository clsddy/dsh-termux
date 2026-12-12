#!/data/data/com.termux/files/usr/bin/bash
# dsh-termux-installer
# 在Termux上一键安装DeepSeek Harness (@deepseek-ai/dsh)
# 涵盖pkg更新 | 基础工具/编译链/Node | npm配置与镜像 | common.gypi补丁
#       dsh原生模块源码编译安装| require-builtin JS垫片 | sharp wasm兜底 | 启动包装器
#       sdcard存储授权与默认工作区
#
# 已修复的关键问题：
#   - koffi / node-pty无android预编译，需现场编译
#   - Termux clang默认target API 24，statx()需 API >= 30（-target ...android30）
#   - node-gyp在 ermux上报android_ndk_path未定义（common.gypi 补丁）
#   - npm install-scripts安全门跳过构建脚本（allow-scripts 放行）
#   - sharp 无android-arm64预编译（@img/sharp-wasm32 WebAssembly 兜底）
#   - HMR 插件硬要求--expose-internals（dsh 启动包装器）
#   - node-addon-require-builtin无android-arm64预编译（--expose-internals + JS 垫片）
#
# 用法： bash install.sh [--skip-upgrade] [--cn] [--verify]
#        --cn            使用 npmmirror 镜像源（大陆内推荐）
#        --verify        只检查补丁与依赖是否在位，不重新安装（缺补丁 exit 1）
# 环境： Termux（F-Droid），Android11+，arm64/ armv7

set -euo pipefail
echo "Ciallo～ (∠・ω< )⌒★"

echo "正在异常退出后的清理临时目录=w="
SWDIR="$HOME/.dsh-termux-sw"
trap 'rm -rf "$SWDIR"' EXIT

START_TS="$(date +%s)"

SKIP_UPGRADE=0
CN_MODE=0
VERIFY_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --skip-upgrade) SKIP_UPGRADE=1 ;;
    --cn) CN_MODE=1 ;;
    --verify) VERIFY_ONLY=1 ;;
    -h|--help) sed -n '1,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "未知参数！(´｀;)? : $arg（可用 --skip-upgrade / --cn / --verify）"; exit 1 ;;
  esac
done

log()  {
  if [ $# -ge 3 ]; then
    printf '\033[1;36m[%s/%s]\033[0m %s\n' "$1" "$2" "${@:3}"
  else
    printf '\033[1;36m==> %s\033[0m\n' "$*"
  fi
}

# Auto-scan for a DeepSeek API key across common sources, print the first
# match. Priority: environment, dsh credential store, shell rc files, key files.
find_deepseek_key() {
    local key f creds
    if [ -n "${DEEPSEEK_API_KEY:-}" ]; then
        printf '%s' "$DEEPSEEK_API_KEY"; return 0
    fi
    creds="${DSH_HOME:-$HOME/.dsh}/.credentials.yaml"
    if [ -f "$creds" ]; then
        key="$(grep -E 'DEEPSEEK_API_KEY[[:space:]]*:' "$creds" | head -1 \
            | sed -E 's/.*DEEPSEEK_API_KEY[[:space:]]*:[[:space:]]*//' | tr -d " \t\r")"
        key="${key#\"}"; key="${key%\"}"; key="${key#\'}"; key="${key%\'}"
        [ -n "$key" ] && { printf '%s' "$key"; return 0; }
    fi
    for f in "$HOME/.bashrc" "$HOME/.profile" "$HOME/.bash_profile" "$HOME/.zshrc"; do
        [ -f "$f" ] || continue
        key="$(grep -E '^[[:space:]]*export[[:space:]]+DEEPSEEK_API_KEY=' "$f" | head -1 \
            | sed -E 's/^[[:space:]]*export[[:space:]]+DEEPSEEK_API_KEY=//' | tr -d " \t\r")"
        key="${key#\"}"; key="${key%\"}"; key="${key#\'}"; key="${key%\'}"
        [ -n "$key" ] && { printf '%s' "$key"; return 0; }
    done
    for f in "$HOME/.deepseek_api_key" "$HOME/.deepseek"; do
        [ -f "$f" ] || continue
        key="$(head -1 "$f" | tr -d " \t\r\n")"
        key="${key#\"}"; key="${key%\"}"; key="${key#\'}"; key="${key%\'}"
        [ -n "$key" ] && { printf '%s' "$key"; return 0; }
    done
    return 1
}
ok()   { printf '\033[1;32m  ✓ %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m  ! %s\033[0m\n' "$*"; }
fail() { printf '\033[1;31m  ✗ %s\033[0m\n' "$*"; }

monitor_pid=""
mon_seq=0
DSH_TOTAL=${DSH_TOTAL:-0}

# ---- --verify：只检查补丁与依赖是否在位，不重新安装 -------------------------
# 覆盖：6 个 android-compat 标记 + materialize 已 rename + rg 可用 + node 版本。
# 缺任何一项 exit 1；*.orig.bak 只提示，不计失败。不新增 log N/M 步骤。
VERIFY_FAILURES=0
verify_marker() {
  local label="$1" file="$2" marker="$3"
  if [ ! -f "$D/$file" ]; then
    fail "$label —— 缺文件 $file"
    VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
    return 0
  fi
  if grep -q "$marker" "$D/$file"; then
    ok "$label"
  else
    fail "$label —— 标记 $marker 不存在"
    VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
  fi
  return 0
}
verify_installation() {
  local dsh_version node_version major minor
  printf '\033[1;36m==> dsh-termux verify（只检查，不修改任何文件）\033[0m\n'
  if [ ! -d "$D" ]; then
    fail "未找到 dsh 安装目录：$D（请先正常安装一次）"
    return 1
  fi
  dsh_version="$(node -e 'process.stdout.write(require(process.argv[1] + "/package.json").version)' "$D" 2>/dev/null || echo "?")"
  node_version="$(node -v 2>/dev/null || echo "missing")"
  printf '  dsh %s · node %s · %s %s\n' "$dsh_version" "$node_version" "$(uname -s)" "$(uname -m)"

  node_version="$(node -p 'process.versions.node' 2>/dev/null || echo "0.0.0")"
  major="${node_version%%.*}"
  minor="$(printf '%s' "$node_version" | cut -d. -f2)"
  if [ "${major:-0}" -gt 22 ] || { [ "${major:-0}" -eq 22 ] && [ "${minor:-0}" -ge 12 ]; }; then
    ok "node $node_version（>= 22.12）"
  else
    fail "node $node_version 需要 >= 22.12"
    VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
  fi

  verify_marker "attachment-local · fsync 门控"        "node_modules/@deepseek-ai/dsh-attachment-local/lib/index.js"           "android-eacces-fsync"
  verify_marker "attachment-local · 对象发布"          "node_modules/@deepseek-ai/dsh-attachment-local/lib/index.js"           "android-link-fallback"
  verify_marker "attachment-local · 别名发布"          "node_modules/@deepseek-ai/dsh-attachment-local/lib/index.js"           "android-alias-symlink"
  verify_marker "fs-local · 新建文件"                  "node_modules/@deepseek-ai/dsh-fs-local/lib/index.js"                   "android-fs-local-fallback"
  verify_marker "session-persistence · current 指针"   "node_modules/@deepseek-ai/dsh-session-persistence-jsonl/lib/index.js"  "android-session-current-fallback"
  verify_marker "util-ripgrep · PATH 兜底"             "node_modules/@deepseek-ai/dsh-util-ripgrep/lib/index.js"               "android-rg-path-fallback"

  if grep -q "await rename(tmp, finalPath)" "$D/node_modules/@deepseek-ai/dsh-session-persistence-jsonl/lib/index.js" 2>/dev/null; then
    ok "session-persistence · materialize 已是 rename"
  else
    fail "session-persistence · materialize 仍是 link（Android 上会话首次落盘会失败）"
    VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
  fi

  if command -v rg >/dev/null 2>&1; then
    ok "ripgrep：$(command -v rg)"
  else
    fail "ripgrep 不在 PATH（pkg install ripgrep；@vscode/ripgrep 没有 android 包）"
    VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
  fi

  local backup missing_backups=0
  for backup in \
    "node_modules/@deepseek-ai/dsh-attachment-local/lib/index.js.orig.bak" \
    "node_modules/@deepseek-ai/dsh-fs-local/lib/index.js.orig.bak" \
    "node_modules/@deepseek-ai/dsh-session-persistence-jsonl/lib/index.js.orig.bak" \
    "node_modules/@deepseek-ai/dsh-util-ripgrep/lib/index.js.orig.bak"; do
    [ -f "$D/$backup" ] || missing_backups=$((missing_backups + 1))
  done
  if [ "$missing_backups" -eq 0 ]; then
    ok "4 个 *.orig.bak 备份在位"
  else
    warn "$missing_backups 个 *.orig.bak 缺失（不影响功能，只影响回滚）"
  fi

  if [ "$VERIFY_FAILURES" -eq 0 ]; then
    printf '\033[1;32m==> verify 通过：补丁与依赖全部在位\033[0m\n'
    return 0
  fi
  printf '\033[1;31m==> verify 失败：%d 项不满足（重跑 bash install.sh 可重新打补丁）\033[0m\n' "$VERIFY_FAILURES"
  return 1
}

if [ "$VERIFY_ONLY" -eq 1 ]; then
  D="$PREFIX/lib/node_modules/@deepseek-ai/dsh"
  if ! verify_installation; then
    exit 1
  fi
  exit 0
fi

cutc() {
  local s="$1" n="$2"
  if [ ${#s} -gt "$n" ]; then printf '%s' "${s:0:n}"; else printf '%s' "$s"; fi
}

pkg_name_from_log() {
  local f="$1" n
  n="$(tail -n 30 "$f" 2>/dev/null | grep -oE '[^/ ]+\.tgz' | tail -n 1)" || n=""
  if [ -z "$n" ]; then
    n="$(tail -n 30 "$f" 2>/dev/null | grep -a 'http fetch GET 200' | awk '{print $6}' | tail -n 1)" || n=""
    n="${n##*/}"
  fi
  n="${n%.tgz}"
  n="$(printf '%s' "$n" | sed -E 's/-[0-9][0-9A-Za-z.+-]*$//' 2>/dev/null)" || n=""
  printf '%s' "$n"
}

panel_draw() {
  local phase="$1" start="$2" logf="$3"
  local el done_cnt total pct name bar fill i j tgz meta
  el=$(( $(date +%s) - start ))
  total=0
  case "$phase" in *dsh*) total="$DSH_TOTAL" ;; esac
  done_cnt=0
  if [ "$total" -gt 0 ] 2>/dev/null; then
    tgz=$(grep -ac 'http fetch GET 200 .*\.tgz' "$logf" 2>/dev/null) || tgz=0
    [ -n "$tgz" ] || tgz=0
    meta=$(grep -a 'http fetch GET 200' "$logf" 2>/dev/null | grep -av '\.tgz' | awk '{print $6}' | sort -u | wc -l) || meta=0
    [ -n "$meta" ] || meta=0
    if [ "$tgz" -gt 0 ]; then done_cnt="$tgz"; else done_cnt="$meta"; fi
  fi
  if [ "$total" -gt 0 ] 2>/dev/null && [ "$done_cnt" -gt 0 ]; then
    pct=$(( done_cnt * 100 / total )); [ "$pct" -le 100 ] || pct=100
  else
    pct=-1
  fi
  name="$(pkg_name_from_log "$logf")"
  [ -n "$name" ] || name="$phase"
  name="$(cutc "$name" 12)"
  bar=""
  if [ "$pct" -ge 0 ]; then
    fill=$(( pct * 12 / 100 ))
    i=0
    while [ "$i" -lt 12 ]; do
      if [ "$i" -lt "$fill" ]; then bar="$bar#"; else bar="$bar-"; fi
      i=$((i + 1))
    done
    printf '\r\033[K%s:%s %3d%%' "$name" "$bar" "$pct"
  else
    i=$(( (el * 2) % 12 ))
    j=0
    while [ "$j" -lt 12 ]; do
      if [ "$j" -ge "$i" ] && [ "$j" -lt $((i + 3)) ]; then bar="$bar#"; else bar="$bar-"; fi
      j=$((j + 1))
    done
    printf '\r\033[K%s:%s 进行中' "$name" "$bar"
  fi
}

monitor_start() {
  monitor_phase="$1"; monitor_log="$2"; monitor_ts="$(date +%s)"
  ( while :; do panel_draw "$monitor_phase" "$monitor_ts" "$monitor_log" || true; sleep 1; done ) &
  monitor_pid=$!
}

monitor_stop() {
  if [ -n "$monitor_pid" ]; then
    kill "$monitor_pid" 2>/dev/null || true
    wait "$monitor_pid" 2>/dev/null || true
  fi
  monitor_pid=""
  printf '\r\033[K'
}

run_monitored() {
  local phase="$1"; shift
  local rc logf
  mon_seq=$((mon_seq + 1))
  mkdir -p "$SWDIR" 2>/dev/null || true
  logf="$(mktemp "$SWDIR/dsh-mon.XXXXXX" 2>/dev/null)" || logf="$SWDIR/dsh-mon.$$.$mon_seq"
  : > "$logf" 2>/dev/null || true
  monitor_start "$phase" "$logf"
  "$@" >>"$logf" 2>&1
  rc=$?
  monitor_stop
  if [ "$rc" -ne 0 ]; then
    warn "「$phase」失败（退出码 $rc），最后20行输出TwT"
    tail -n 20 "$logf" 2>/dev/null || true
  else
    ok "「$phase」完成"
  fi
  rm -f "$logf" 2>/dev/null || true
  return "$rc"
}

echo "环境预检ing (。ヘ°)？"
if [ -z "${PREFIX:-}" ]; then
  echo "错误！(>囗＜?): 未检测到Termux环境（\$PREFIX 为空）。请在手机Termux里运行本脚本。"
  exit 1
fi

ARCH="$(uname -m)"
case "$ARCH" in
  aarch64)              TARGET="aarch64-linux-android30";;
  armv7l|armv8l)        TARGET="armv7a-linux-androideabi30";;
  x86_64)               TARGET="x86_64-linux-android30";;
  i686)                 TARGET="i686-linux-android30";;
  *)
    warn "未知架构！?(*´･д･)ﾉ $ARCH，按arm64处理，如编译失败请提交issue"
    TARGET="aarch64-linux-android30" ;;
esac
log 1 9 "架构: $ARCH   编译目标: $TARGET"

echo "构建很耗时捏，尽量保持屏幕常亮(-w-)"
if command -v termux-wake-lock >/dev/null 2>&1; then
  termux-wake-lock
fi

echo "1. 系统更新与编译工具链 Ciallo～ (∠・ω< )⌒★"
if [ "$SKIP_UPGRADE" -eq 0 ]; then
  log "pkg update && pkg upgrade（首次运行较久，务必等它完成！TwT）"
  run_monitored "pkg update" pkg update -y
  run_monitored "pkg upgrade" pkg upgrade -y
else
  warn "环境为最新状态～(=･ω･=)～已跳过pkg update/upgrade"
fi

log 2 9 "安装基础工具与编译工具链: git curl cmake clang make python binutils pkg-config libandroid-spawn termux-tools ripgrep"
run_monitored "安装编译工具链" pkg install -y git curl cmake clang make python binutils pkg-config libandroid-spawn termux-tools ripgrep

echo "2. Node.js>=22.12（dsh依赖commander15的硬性要求）(˶ᵔ ᵕ ᵔ˶)"
if ! command -v node >/dev/null 2>&1; then
  log "安装nodejs"
  run_monitored "安装nodejs" pkg install -y nodejs
fi
NODE_MAJOR="$(node -p 'process.versions.node.split(".")[0]')"
NODE_MINOR="$(node -p 'process.versions.node.split(".")[1]')"
if [ "$NODE_MAJOR" -lt 22 ] || { [ "$NODE_MAJOR" -eq 22 ] && [ "$NODE_MINOR" -lt 12 ]; }; then
  echo "错误！T-T: dsh需要Node >= 22.12，当前是 $(node -v)。请先执行pkg upgrade -y && pkg install nodejs再重跑install.sh"
  exit 1
fi
ok "Node $(node -v)"

echo "3. npm镜像与install-scripts放行"
echo "Ciallo～ (∠・ω<)⌒★"

ALLOW_LIST="@deepseek-ai/dsh-subprocess-local,koffi,node-pty,@google/genai,protobufjs,pnpm"
log 3 9 "配置 npm 镜像与 install-scripts 放行"
if npm config set allow-scripts="$ALLOW_LIST" --location=user 2>/dev/null; then
  ok "npm install-scripts 已放行（新npm安全门）"
else
  warn "当前npm不支持 allow-scripts（较旧版本）——旧npm默认会执行构建脚本，可忽略此警告"
fi

if [ "$CN_MODE" -eq 1 ]; then
  log "使用npmmirror 镜像源（--cn）"
  npm config set registry https://registry.npmmirror.com --location=user
  warn "如果pkg更新源也慢/失败，可运行termux-change-repo选择国内镜像(>囗＜?)"
fi

echo "加大npm下载超时与重试(。ヘ°)"
npm config set fetch-retries 5 --location=user 2>/dev/null || true
npm config set fetch-retry-mintimeout 20000 --location=user 2>/dev/null || true
npm config set fetch-retry-maxtimeout 120000 --location=user 2>/dev/null || true
npm config set fetch-timeout 300000 --location=user 2>/dev/null || true

echo "Ciallo～ (∠・ω< )⌒★"
echo "4. node-gyp common.gypi 补丁（android_ndk_path）"

log 4 9 "预下载 Node 头文件并修补 common.gypi"
NODE_GYP="$(npm root -g)/npm/node_modules/node-gyp/bin/node-gyp.js"
if [ -f "$NODE_GYP" ]; then
  run_monitored "node-gyp预下载" node "$NODE_GYP" install || warn "node-gyp头文件预下载失败（安装过程会自动重试）"
fi

patch_common_gypi() {
  local patched=0
  local f
  for f in "$HOME"/.cache/node-gyp/*/include/node/common.gypi; do
    [ -f "$f" ] || continue
    if grep -q "android_ndk_path%'" "$f"; then
      patched=1
      continue
    fi
    python3 - "$f" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
i = s.index("'variables': {") + len("'variables': {")
s = s[:i] + "\n    'android_ndk_path%': ''," + s[i:]
open(p, "w").write(s)
PY
    ok "已修补 $f"
    patched=1
  done
  if [ "$patched" -eq 0 ]; then
    warn "未找到node-gyp缓存(ΩДΩ)！若安装时node-pty报 android_ndk_path，重跑本脚本即可"
  fi
  return 0
}
patch_common_gypi

echo "Ciallo～ (∠・ω< )⌒★"
echo "5. 全局安装 @deepseek-ai/dsh"

if [ "$CN_MODE" -eq 0 ]; then
  if ! curl -fsS --max-time 8 -o /dev/null https://registry.npmjs.org/-/ping 2>/dev/null; then
    warn "registry.npmjs.org 连接超时 → 自动切换 npmmirror 镜像源"
    npm config set registry https://registry.npmmirror.com --location=user
  fi
fi

log 5 9 "安装 @deepseek-ai/dsh（最耗时：原生模块编译，约 5~15 分钟）"
log "下载阶段可能长时间无输出，属正常，请保持屏幕常亮，不要关闭Termux"
export CFLAGS="-target $TARGET"
export CXXFLAGS="-target $TARGET"

export CMAKE_BUILD_PARALLEL_LEVEL="${CMAKE_BUILD_PARALLEL_LEVEL:-2}"

TOTAL_CACHE="$HOME/.dsh-termux-npm-total"
DSH_TOTAL=0
if [ -f "$TOTAL_CACHE" ]; then DSH_TOTAL="$(cat "$TOTAL_CACHE" 2>/dev/null || true)"; fi
case "$DSH_TOTAL" in ''|*[!0-9]*) DSH_TOTAL=0 ;; esac
if [ "$DSH_TOTAL" -le 0 ]; then
  echo "首次统计依赖包数量用于下载百分比，约1~2分钟TwT"
  mkdir -p "$SWDIR"
  rm -f "$SWDIR/dry.json"
  run_monitored "统计依赖包数量" sh -c "npm install -g --dry-run --json --no-audit --no-fund @deepseek-ai/dsh > '$SWDIR/dry.json' 2>&1" || true
  DSH_TOTAL="$(python3 -c 'import json,sys;print(len(json.load(open(sys.argv[1])).get("add") or []) + len(json.load(open(sys.argv[1])).get("change") or []))' "$SWDIR/dry.json" 2>/dev/null)" || DSH_TOTAL=0
  case "$DSH_TOTAL" in ''|*[!0-9]*) DSH_TOTAL=0 ;; esac
  if [ "$DSH_TOTAL" -gt 0 ]; then printf '%s\n' "$DSH_TOTAL" > "$TOTAL_CACHE"; fi
fi
export DSH_TOTAL

if ! run_monitored "安装dsh（下载+编译）" npm install -g --foreground-scripts --loglevel=http --no-audit --no-fund @deepseek-ai/dsh; then
  warn "首次安装失败，修补common.gypi后重试一次"
  patch_common_gypi
  if [ "$CN_MODE" -eq 0 ]; then
    warn "仍失败则自动切换npmmirror镜像源再试（中国大陆网络常见）"
    npm config set registry https://registry.npmmirror.com --location=user || true
  fi
  run_monitored "安装dsh（重试）" npm install -g --foreground-scripts --loglevel=http --no-audit --no-fund @deepseek-ai/dsh
fi
unset CFLAGS CXXFLAGS CMAKE_BUILD_PARALLEL_LEVEL

echo "检查dsh命令ing......"

if ! command -v dsh >/dev/null 2>&1; then
  echo ""
  echo "✗✗ 错误: npm安装结束后仍未找到dsh命令✗✗"
  echo "   说明上面npm install实际失败了（常见原因）："
  echo "   1) Network timeout 安装阶段长时间（>15分钟）无任何输出 用 --cn 参数重跑，或确认VPN/代理"
  echo '   2) 进程被杀 手机内存不足（OOM）或Termux被系统回收，请杀掉后台重新执行install.sh，在电源管理中将Termux设置为"无限制"'
  echo "   3) 磁盘空间不足 请检查有足够的存储空间"
  echo "   4) 编译失败 向上翻终端找\"npm error\" 开头的行，把最后20行提交至到仓库issue"
  echo "   5) 本脚本幂等，任何一步失败直接重跑即可续上"
  exit 1
fi
ok "dsh 命令已就位: $(command -v dsh)"

D="$PREFIX/lib/node_modules/@deepseek-ai/dsh"
[ -d "$D" ] || { echo "错误: 安装完成后未找到 $D"; exit 1; }

# ==== android-compat layer (fork-local) ================================== #
# 本区段的所有补丁只为 Android/Termux 的 untrusted_app 限制服务：
#   1) AOSP sepolicy neverallow all_untrusted_apps file_type:file link 禁止 link(2)
#   2) /data/data 等祖先目录只可穿越，open()+fsync 报 EACCES
#   3) @vscode/ripgrep 没有 android-<arch> 预编译包，PATH 里的 rg 永远不被找到
# 所有回退都以 EACCES 为门，桌面平台行为不变；上游修好后可整块删除本区段。
# 标记均为 [a-z0-9-]+，供 check-install.py / doctor 审计与退役。
COMPAT_PATCHED=0
COMPAT_MISSED=0

compat_backup() {
  local f="$1"
  [ -f "$f.orig.bak" ] || cp -p "$f" "$f.orig.bak"
}

compat_fail() {
  fail "补丁未命中：$1"
  echo "   上游结构可能已变化：请用干净 npm tarball 重新核对锚点并更新 install.sh。"
  echo "   若上游已自行修复、锚点因此消失，可设 DSH_TERMUX_ALLOW_MISS=1 重跑（显式 SKIP，不静默）。"
  COMPAT_MISSED=$((COMPAT_MISSED + 1))
}

compat_done() {
  if grep -q "$2" "$1"; then
    ok "已修补 $3"
    COMPAT_PATCHED=$((COMPAT_PATCHED + 1))
  else
    compat_fail "$3（替换后标记仍未出现）"
  fi
}


# ---- 5.5 link() > rename() 补丁（部分定制ROM全局禁用link()系统调用）---------
# 症状：会话保存报EACCES: permission denied, link '...session.jsonl.zstd.tmp' >'...'
# 方案来自upstream discussion #248：把dsh-session-persistence-jsonl与
# dsh-attachment-local里的原子发布从link()改为rename()（rename同目录原子且
# 在所有ROM上都可用）
# 幂等：已修补则跳过
patch_link_rename() {
  local f="$D/node_modules/@deepseek-ai/dsh-session-persistence-jsonl/lib/index.js"

  # session materialize：link() -> rename()（rename 同目录原子，且所有 ROM 都可用）
  # 注意：attachment 的对象/别名发布不在这里——它由 5.9 的 android-compat 层以
  # EACCES 门控 + no-clobber 语义处理。本函数早期版本的 attachment 分支锚点是
  # `link(temporary, target)`，在 0.2.2-rc.5 上必然不命中（原文是 staged.path），
  # 已迁出并修正，避免"session 命中就把漏补静默掉"。
  if [ ! -f "$f" ]; then
    fail "未找到 $f"
    echo "   请确认 dsh 已安装完成后再重跑本脚本。"
    exit 1
  fi
  if grep -q "await rename(tmp, finalPath)" "$f"; then
    ok "session materialize 已是 rename（幂等跳过）"
    return 0
  fi
  if ! grep -q "await link(tmp, finalPath)" "$f"; then
    fail "session materialize 锚点未命中：await link(tmp, finalPath)"
    echo "   上游结构可能已变化：请用干净 tarball 重新核对锚点并更新 install.sh。"
    echo "   若上游已自行修复，可设 DSH_TERMUX_ALLOW_MISS=1 重跑（显式 SKIP）。"
    if [ "${DSH_TERMUX_ALLOW_MISS:-0}" = "1" ]; then
      warn "已按 DSH_TERMUX_ALLOW_MISS=1 跳过 session materialize"
      return 0
    fi
    exit 1
  fi

  compat_backup "$f"
  python3 - "$f" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "await link(tmp, finalPath);"
if old not in s:
    sys.exit("anchor: materialize link")
s = s.replace(old, "await rename(tmp, finalPath);", 1)
open(p, "w").write(s)
PY
  if ! grep -q "await rename(tmp, finalPath)" "$f"; then
    fail "session materialize 替换后断言失败"
    exit 1
  fi
  ok "已修补 session materialize（link -> rename，已备份 $f.orig.bak）"
}
patch_link_rename

# ---- 5.6 node-addon-require-builtin JS垫片（Android无预编译原生二进制）---------
# 症状：dsh web启动报
#   Cannot find module '.../node-addon-require-builtin/build/napi/napi-v9-android-arm64/require_builtin.node'
# 原因：node-addon-require-builtin@0.1.x 没有 android-arm64 预编译产物，且其JS兜底
#       （node-addon-native-custom-loader）仍会强制加载该原生二进制
#       但启动包装器已强制--expose-internals，该flag下require('internal/...')
#       可直接解析 Node 内部模块，故用纯 JS 垫片等价顶替，无需现场编译
# 幂等：文件已含"js-fallback"标记则跳过，首次写入前备份为 *.orig.bak
patch_require_builtin_shim() {
  local f="$D/node_modules/node-addon-require-builtin/lib/index.js"
  [ -f "$f" ] || { warn "未找到node-addon-require-builtin，跳过JS垫片"; return 0; }
  if grep -q "js-fallback" "$f"; then
    ok "node-addon-require-builtin JS 垫片已存在"
    return 0
  fi
  cp -p "$f" "$f.orig.bak"
  cat > "$f" <<'SHIM_EOF'
"use strict";
// JS fallback for node-addon-require-builtin on platforms without a prebuilt
// native binding (Android/Termux). Under Node --expose-internals, require()
// resolves Node's internal builtin modules directly, so this shim provides the
// same API without the native require_builtin.node.
function requireBuiltin(moduleId) { return require(moduleId); }
function isAllowedInternalId(moduleId) { return true; }
function getBindingInfo() {
  return { mode: 'js-fallback', product: 'require-builtin', backend: 'js',
           abi: 'expose-internals', bindingPath: null, bindingSource: 'js-fallback' };
}
exports.requireBuiltin = requireBuiltin;
exports.isAllowedInternalId = isAllowedInternalId;
exports.getBindingInfo = getBindingInfo;
exports.default = { requireBuiltin, isAllowedInternalId, getBindingInfo };
SHIM_EOF
  ok "已写入node-addon-require-builtin JS垫片"
}
patch_require_builtin_shim


# ---- 5.7 Android上flock原生绑定缺失的兜底（会话持久化要用）(˶ᵔ ᵕ ᵔ˶)------
# 症状：dsh web里跑任务报flock不支持Android-arm64，会话写盘失败
# 原因：@deepseek-ai/node-addon-system只预编译darwin与linux，android-arm64没有绑定，
#       flock.js遇到非linux/darwin平台直接抛ERR_FLOCK_UNSUPPORTED_PLATFORM
# 处理：用锁文件加pid存活检测的纯JS兜底，保留"会话已被占用"的判定，幂等
patch_android_flock() {
  local f="$D/node_modules/@deepseek-ai/node-addon-system/lib/flock.js"
  [ -f "$f" ] || { warn "未找到node-addon-system，跳过flock兜底"; return 0; }
  if grep -q "android-flock-fallback" "$f"; then
    ok "flock Android兜底已存在"
    return 0
  fi
  cp -p "$f" "$f.orig.bak"
  python3 - "$f" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
if "android-flock-fallback" in s:
    print("    already patched")
    sys.exit(0)
old = "import { getSystemErrorName } from 'node:util';"
if old in s:
    s = s.replace(old, old + "\nimport { readlink, stat, open, readFile, unlink } from 'node:fs/promises';", 1)
helper = '''/* android-flock-fallback: Android没有预编译绑定，改用锁文件加pid存活检测兜底 */
async function androidTryLock(fd) {
    let target;
    try {
        target = await readlink('/proc/self/fd/' + fd);
    } catch {
        return;
    }
    const lockPath = target + '.flock';
    const takeLock = async () => {
        const fh = await open(lockPath, 'wx');
        await fh.writeFile(String(process.pid));
        await fh.close();
    };
    try {
        await takeLock();
        return;
    } catch (error) {
        if (error?.code !== 'EEXIST') return;
    }
    let owner = '';
    try { owner = (await readFile(lockPath, 'utf8')).trim(); } catch {}
    const pid = Number.parseInt(owner, 10);
    if (Number.isInteger(pid) && pid > 0 && pid !== process.pid) {
        let alive = false;
        try { await stat('/proc/' + pid); alive = true; } catch {}
        if (alive) {
            throw Object.assign(new Error('EAGAIN: flock failed'), { code: 'EAGAIN', errno: 11, syscall: 'flock' });
        }
        await unlink(lockPath).catch(() => {});
        try { await takeLock(); } catch {}
    }
}

export async function tryLockExclusive(fd) {
    if (process.platform === 'android') {
        await androidTryLock(fd);
        return;
    }'''
anchor = "export async function tryLockExclusive(fd) {"
if anchor not in s:
    print("    anchor not found, skip")
    sys.exit(0)
s = s.replace(anchor, helper, 1)
open(p, "w").write(s)
print("    patched", p)
PY
  ok "已写入flock Android兜底"
}
patch_android_flock

# ---- 5.8 补rename导入（link改rename后import漏项会报rename未定义）(˶ᵔ ᵕ ᵔ˶)------
# 症状：运行时报rename未定义
# 原因：某些版本的import行与补丁预期不一致，调用被改成rename()但没把rename加进import
# 处理：扫三个用到的包，只要出现rename(调用而import里没有rename就补上，幂等
patch_rename_import() {
  local f
  for f in \
    "$D/node_modules/@deepseek-ai/dsh-session-persistence-jsonl/lib/index.js" \
    "$D/node_modules/@deepseek-ai/dsh-attachment-local/lib/index.js" \
    "$D/node_modules/@deepseek-ai/dsh-fs-local/lib/index.js"; do
    [ -f "$f" ] || continue
    python3 - "$f" <<'PY'
import re, sys
p = sys.argv[1]
s = open(p).read()
if 'rename(' not in s:
    sys.exit(0)
m = re.search(r'import \{([^}]*)\} from "node:fs/promises";', s)
if not m:
    print('    no fs/promises import, skip', p)
    sys.exit(0)
names = m.group(1)
if re.search(r'\brename\b', names):
    sys.exit(0)
fixed = 'import {' + names.rstrip() + ', rename } from "node:fs/promises";'
s = s.replace(m.group(0), fixed, 1)
open(p, 'w').write(s)
print('    added rename to', p)
PY
  done
}
patch_rename_import

# ---- 5.9 android-compat patches（详见交接文档 §3.2）----------------------
# 每个补丁：标记幂等守卫 → 改前 *.orig.bak 备份 → 精确 python 替换 → 断言命中
COMPAT_LAYER_VERSION=1

# ---- 5.9.1 attachment-local: 目录 fsync 只吞 EACCES ----------------------
patch_attachment_fsync() {
  local f="$D/node_modules/@deepseek-ai/dsh-attachment-local/lib/index.js"
  [ -f "$f" ] || { compat_fail "dsh-attachment-local 不存在"; return 0; }
  if grep -q "android-eacces-fsync" "$f"; then
    ok "attachment fsync 门控 已在位（幂等跳过）"
    COMPAT_PATCHED=$((COMPAT_PATCHED + 1))
    return 0
  fi
  compat_backup "$f"
  if ! python3 - "$f" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = '\tconst handle = await open(path, constants.O_RDONLY);\n\ttry {\n\t\tawait handle.sync();'
new = '''\tlet handle;
\ttry {
\t\thandle = await open(path, constants.O_RDONLY);
\t} catch (error) {
\t\t/* android-eacces-fsync: Android untrusted_app 只能穿越 /data/data 等祖先目录，
\t\t   open()+fsync 必报 EACCES；这些目录项由系统负责且早已落盘，跳过即可。
\t\t   EPERM 不吞：它可能来自真实的 SELinux/ACL 配置错误。 */
\t\tif (error?.code === "EACCES") return;
\t\tif (error?.code === "EPERM") console.warn("dsh-attachment-local: cannot fsync directory " + path + " (EPERM)", error);
\t\tthrow error;
\t}
\ttry {
\t\tawait handle.sync();'''
if old not in s:
    sys.exit("anchor: syncDirectory open()")
s = s.replace(old, new, 1)
open(p, "w").write(s)
PY
  then
    compat_fail "attachment fsync 门控（锚点未找到）"
    return 0
  fi
  compat_done "$f" "android-eacces-fsync" "attachment fsync 门控"
}

# ---- 5.9.2 attachment-local: 对象发布 link -> rename（仅 EACCES）----------
patch_attachment_object_link() {
  local f="$D/node_modules/@deepseek-ai/dsh-attachment-local/lib/index.js"
  [ -f "$f" ] || { compat_fail "dsh-attachment-local 不存在"; return 0; }
  if grep -q "android-link-fallback" "$f"; then
    ok "attachment 对象发布 已在位（幂等跳过）"
    COMPAT_PATCHED=$((COMPAT_PATCHED + 1))
    return 0
  fi
  compat_backup "$f"
  if ! python3 - "$f" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = ('\t\ttry {\n'
       '\t\t\tawait link(staged.path, target);\n'
       '\t\t} catch (error) {\n'
       '\t\t\t/* v8 ignore next -- Private same-filesystem directories make EEXIST the only recoverable link race. */\n'
       '\t\t\tif (!(error instanceof Error && "code" in error && error.code === "EEXIST")) throw error;\n'
       '\t\t\tif (await digestFile(target) !== staged.sha256) throw new AttachmentError("Stored attachment failed integrity verification.", "ATTACHMENT_CORRUPT");\n'
       '\t\t}\n'
       '\t\tawait unlink(staged.path);')
new = ('\t\tlet stagedMoved = false;\n'
       '\t\ttry {\n'
       '\t\t\tawait link(staged.path, target);\n'
       '\t\t} catch (error) {\n'
       '\t\t\tconst code = error instanceof Error && "code" in error ? error.code : void 0;\n'
       '\t\t\tif (code === "EEXIST") {\n'
       '\t\t\t\tif (await digestFile(target) !== staged.sha256) throw new AttachmentError("Stored attachment failed integrity verification.", "ATTACHMENT_CORRUPT");\n'
       '\t\t\t} else if (code === "EACCES") {\n'
       '\t\t\t\t/* android-link-fallback: AOSP sepolicy 对全部 untrusted_app 禁止 link(2)，\n'
       '\t\t\t\t   Android 上这里必然 EACCES。staging 与目标同在一个附件根下，用 rename\n'
       '\t\t\t\t   原子发布，语义与 link 的 no-clobber 一致。只对 EACCES 回退。 */\n'
       '\t\t\t\tawait rename(staged.path, target);\n'
       '\t\t\t\tstagedMoved = true;\n'
       '\t\t\t} else {\n'
       '\t\t\t\tthrow error;\n'
       '\t\t\t}\n'
       '\t\t}\n'
       '\t\tif (!stagedMoved) await unlink(staged.path);')
if old not in s:
    sys.exit("anchor: publishStagedObject link")
s = s.replace(old, new, 1)
open(p, "w").write(s)
PY
  then
    compat_fail "attachment 对象发布（锚点未找到）"
    return 0
  fi
  compat_done "$f" "android-link-fallback" "attachment 对象发布"
}

# ---- 5.9.3 attachment-local: 别名发布 软链优先/复制兜底 ------------------
patch_attachment_alias_link() {
  local f="$D/node_modules/@deepseek-ai/dsh-attachment-local/lib/index.js"
  [ -f "$f" ] || { compat_fail "dsh-attachment-local 不存在"; return 0; }
  if grep -q "android-alias-symlink" "$f"; then
    ok "attachment 别名发布 已在位（幂等跳过）"
    COMPAT_PATCHED=$((COMPAT_PATCHED + 1))
    return 0
  fi
  compat_backup "$f"
  if ! python3 - "$f" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()

def rep(s, old, new, label):
    if old not in s:
        sys.exit("anchor: " + label)
    return s.replace(old, new, 1)

s = rep(s,
        'import { dirname, join, parse, resolve } from "node:path";',
        'import { dirname, join, parse, relative, resolve } from "node:path";',
        "path import")
s = rep(s,
        'import { chmod, link, mkdir, open, readFile, rename, rm, unlink, writeFile } from "node:fs/promises";',
        'import { chmod, copyFile, link, mkdir, open, readFile, rename, rm, symlink, unlink, writeFile } from "node:fs/promises";',
        "fs/promises import")
s = rep(s,
        ('\t\ttry {\n'
         '\t\t\tawait link(source, target);\n'
         '\t\t} catch (error) {\n'
         '\t\t\t/* v8 ignore next -- Private same-filesystem directories make EEXIST the only recoverable link race. */\n'
         '\t\t\tif (!(error instanceof Error && "code" in error && error.code === "EEXIST")) throw error;\n'
         '\t\t\tif (await digestFile(target) !== sha256) throw new AttachmentError("Stored attachment failed integrity verification.", "ATTACHMENT_CORRUPT");\n'
         '\t\t}'),
        ('\t\ttry {\n'
         '\t\t\tawait link(source, target);\n'
         '\t\t} catch (error) {\n'
         '\t\t\tconst code = error instanceof Error && "code" in error ? error.code : void 0;\n'
         '\t\t\tif (code === "EEXIST") {\n'
         '\t\t\t\tif (await digestFile(target) !== sha256) throw new AttachmentError("Stored attachment failed integrity verification.", "ATTACHMENT_CORRUPT");\n'
         '\t\t\t} else if (code === "EACCES" || code === "EPERM" || code === "ENOSYS") {\n'
         '\t\t\t\t/* android-alias-symlink: 别名是既有内容寻址对象的第二个名字，绝不能搬走或\n'
         '\t\t\t\t   复制对象本体。link(2) 被禁时用相对软链保持“第二个名字”的语义且不多占空间；\n'
         '\t\t\t\t   软链也不可用时才退回字节复制。EEXIST 仍然做摘要校验。 */\n'
         '\t\t\t\tawait publishImmutableAliasFallback(source, target, sha256);\n'
         '\t\t\t} else {\n'
         '\t\t\t\tthrow error;\n'
         '\t\t\t}\n'
         '\t\t}'),
        "alias link block")
s = rep(s,
        'async function stageImmutableObject(root, data, signal) {',
        ('/**\n'
         '* Fallback alias publication for filesystems/policies that forbid `link(2)`.\n'
         '* Tries a relative symlink first (a second name, no extra bytes) and copies the\n'
         '* object last (a second independent file) if symlinks are unavailable too.\n'
         '* @param source - existing content-addressed object below the attachment root.\n'
         '* @param target - new alias below the attachment root.\n'
         '* @param sha256 - expected object digest for an existing-target race.\n'
         '*/\n'
         'async function publishImmutableAliasFallback(source, target, sha256) {\n'
         '\ttry {\n'
         '\t\t/* 相对软链：整体迁移 DSH_HOME 后别名依然有效。 */\n'
         '\t\tawait symlink(relative(dirname(target), source), target);\n'
         '\t\treturn;\n'
         '\t} catch (error) {\n'
         '\t\tconst code = error instanceof Error && "code" in error ? error.code : void 0;\n'
         '\t\tif (code === "EEXIST") {\n'
         '\t\t\tif (await digestFile(target) !== sha256) throw new AttachmentError("Stored attachment failed integrity verification.", "ATTACHMENT_CORRUPT");\n'
         '\t\t\treturn;\n'
         '\t\t}\n'
         '\t\tif (code !== "EACCES" && code !== "EPERM" && code !== "ENOSYS" && code !== "ENOTSUP" && code !== "EOPNOTSUPP") throw error;\n'
         '\t}\n'
         '\t/* COPYFILE_EXCL 保留被替换的 link() 的 no-clobber 语义。 */\n'
         '\tawait copyFile(source, target, constants.COPYFILE_EXCL);\n'
         '}\n'
         'async function stageImmutableObject(root, data, signal) {'),
        "alias fallback helper")
open(p, "w").write(s)
PY
  then
    compat_fail "attachment 别名发布（锚点未找到）"
    return 0
  fi
  compat_done "$f" "android-alias-symlink" "attachment 别名发布"
}

# ---- 5.9.4 fs-local: 新建文件保持 no-clobber，absent 时 rename -------------
patch_fs_local_create() {
  local f="$D/node_modules/@deepseek-ai/dsh-fs-local/lib/index.js"
  [ -f "$f" ] || { compat_fail "dsh-fs-local 不存在"; return 0; }
  if grep -q "android-fs-local-fallback" "$f"; then
    ok "fs-local 新建文件 已在位（幂等跳过）"
    COMPAT_PATCHED=$((COMPAT_PATCHED + 1))
    return 0
  fi
  compat_backup "$f"
  if ! python3 - "$f" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = ('\t\tif (options.createIfAbsent) try {\n'
       '\t\t\tawait linkFile(tempPath, absolutePath);\n'
       '\t\t} catch (error) {\n'
       '\t\t\tawait throwGuardedCreateFailure(error, absolutePath, displayPath, inspectPublicationTarget);\n'
       '\t\t}')
new = ('\t\tif (options.createIfAbsent) try {\n'
       '\t\t\tawait linkFile(tempPath, absolutePath);\n'
       '\t\t} catch (error) {\n'
       '\t\t\tif (error?.code !== "EACCES") {\n'
       '\t\t\t\tawait throwGuardedCreateFailure(error, absolutePath, displayPath, inspectPublicationTarget);\n'
       '\t\t\t} else {\n'
       '\t\t\t\t/* android-fs-local-fallback: AOSP sepolicy 对全部 untrusted_app 禁止 link(2)，\n'
       '\t\t\t\t   no-replace 原语在 Android 上必然 EACCES。先探测目标：存在则维持拒绝覆盖，\n'
       '\t\t\t\t   只有不存在才用 rename 发布（staging 在同目录，原子且不会出现半文件）。 */\n'
       '\t\t\t\tlet existing;\n'
       '\t\t\t\ttry {\n'
       '\t\t\t\t\texisting = await inspectPublicationTarget(absolutePath);\n'
       '\t\t\t\t} catch (metadataError) {\n'
       '\t\t\t\t\tif (!isENOENT(metadataError) && !isENOTDIR(metadataError)) throw metadataError;\n'
       '\t\t\t\t}\n'
       '\t\t\t\tif (existing !== void 0) await throwGuardedCreateFailure(error, absolutePath, displayPath, inspectPublicationTarget);\n'
       '\t\t\t\telse await rename(tempPath, absolutePath);\n'
       '\t\t\t}\n'
       '\t\t}')
if old not in s:
    sys.exit("anchor: writeFileAtomic createIfAbsent")
s = s.replace(old, new, 1)
open(p, "w").write(s)
PY
  then
    compat_fail "fs-local 新建文件（锚点未找到）"
    return 0
  fi
  compat_done "$f" "android-fs-local-fallback" "fs-local 新建文件"
}

# ---- 5.9.5 session-persistence: current 指针保持 EEXIST 语义 --------------
patch_session_current_link() {
  local f="$D/node_modules/@deepseek-ai/dsh-session-persistence-jsonl/lib/index.js"
  [ -f "$f" ] || { compat_fail "dsh-session-persistence-jsonl 不存在"; return 0; }
  if grep -q "android-session-current-fallback" "$f"; then
    ok "session current 指针 已在位（幂等跳过）"
    COMPAT_PATCHED=$((COMPAT_PATCHED + 1))
    return 0
  fi
  compat_backup "$f"
  if ! python3 - "$f" <<'PY'
import re
import sys
p = sys.argv[1]
s = open(p).read()

def rep(s, old, new, label):
    if old not in s:
        sys.exit("anchor: " + label)
    return s.replace(old, new, 1)

# rename 必须可见：internals.fs 走默认实现时需要顶层 rename 已导入
m = re.search(r'import \{([^}]*)\} from "node:fs/promises";', s)
if not m:
    sys.exit("anchor: node:fs/promises import")
if not re.search(r'\brename\b', m.group(1)):
    s = s.replace(m.group(0),
                  'import {' + m.group(1).rstrip() + ', rename } from "node:fs/promises";', 1)

s = rep(s,
        '\tlink,\n\trm: (path) => rm(path, { force: true })',
        '\tlink,\n\trename: (from, to) => rename(from, to),\n\trm: (path) => rm(path, { force: true })',
        "defaultFileSystem rename")

s = rep(s,
        ('\ttry {\n'
         '\t\tawait internals.fs.link(staged, currentPath);\n'
         '\t} catch (error) {\n'
         '\t\t/* v8 ignore else -- a non-collision filesystem error propagates unchanged. */\n'
         '\t\tif (isEEXIST(error)) return false;\n'
         '\t\t/* v8 ignore next -- the filesystem error is already complete. */\n'
         '\t\tthrow error;\n'
         '\t}'),
        ('\ttry {\n'
         '\t\tawait internals.fs.link(staged, currentPath);\n'
         '\t} catch (error) {\n'
         '\t\tif (error?.code === "EACCES") {\n'
         '\t\t\t/* android-session-current-fallback: AOSP sepolicy 对全部 untrusted_app 禁止 link(2)，\n'
         '\t\t\t   Android 上这里必然 EACCES。staged 与目标同目录，rename 可原子发布，但它会覆盖\n'
         '\t\t\t   已存在的 current 指针而不是像 link 那样失败。先探测目标，存在则把冲突交回上层\n'
         '\t\t\t   （由上层校验既有 generation），不覆盖。 */\n'
         '\t\t\tlet exists = true;\n'
         '\t\t\ttry {\n'
         '\t\t\t\tawait internals.fs.lstat(currentPath);\n'
         '\t\t\t} catch {\n'
         '\t\t\t\texists = false;\n'
         '\t\t\t}\n'
         '\t\t\tif (exists) return false;\n'
         '\t\t\tawait internals.fs.rename(staged, currentPath);\n'
         '\t\t} else {\n'
         '\t\t\t/* v8 ignore else -- a non-collision filesystem error propagates unchanged. */\n'
         '\t\t\tif (isEEXIST(error)) return false;\n'
         '\t\t\t/* v8 ignore next -- the filesystem error is already complete. */\n'
         '\t\t\tthrow error;\n'
         '\t\t}\n'
         '\t}'),
        "publishCurrentExclusive link")
open(p, "w").write(s)
PY
  then
    compat_fail "session current 指针（锚点未找到）"
    return 0
  fi
  compat_done "$f" "android-session-current-fallback" "session current 指针"
}

# ---- 5.9.6 dsh-util-ripgrep: PATH 上的 rg 兜底 ---------------------------
patch_rg_path_fallback() {
  local f="$D/node_modules/@deepseek-ai/dsh-util-ripgrep/lib/index.js"
  [ -f "$f" ] || { compat_fail "dsh-util-ripgrep 不存在"; return 0; }
  if grep -q "android-rg-path-fallback" "$f"; then
    ok "ripgrep PATH 兜底 已在位（幂等跳过）"
    COMPAT_PATCHED=$((COMPAT_PATCHED + 1))
    return 0
  fi
  compat_backup "$f"
  if ! python3 - "$f" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()

def rep(s, old, new, label):
    if old not in s:
        sys.exit("anchor: " + label)
    return s.replace(old, new, 1)

s = rep(s,
        'import { existsSync } from "node:fs";',
        'import { accessSync, constants, existsSync } from "node:fs";',
        "node:fs import")
s = rep(s,
        '* this call, not package loading. No system executable or remote fallback is used.',
        '* this call, not package loading. A platform without a packaged build falls back to `rg` on PATH.',
        "resolveRgPath JSDoc")
s = rep(s,
        ('\t\tconst dependency = (await import("@vscode/ripgrep")).rgPath;\n'
         '\t\treturn process.versions.electron === void 0 ? dependency : dependency.replace(/\\.asar(?=[\\\\/])/u, ".asar.unpacked");'),
        ('\t\tlet packagedFailure;\n'
         '\t\ttry {\n'
         '\t\t\tconst dependency = (await import("@vscode/ripgrep")).rgPath;\n'
         '\t\t\treturn process.versions.electron === void 0 ? dependency : dependency.replace(/\\.asar(?=[\\\\/])/u, ".asar.unpacked");\n'
         '\t\t} catch (error) {\n'
         '\t\t\t/* android-rg-path-fallback: @vscode/ripgrep 没有 android-<arch> 包，解析必然失败；\n'
         '\t\t\t   改用 PATH 上的 rg（Termux 用 pkg install ripgrep 安装）。 */\n'
         '\t\t\tpackagedFailure = error;\n'
         '\t\t}\n'
         '\t\tconst fromPath = rgOnPath();\n'
         '\t\tif (fromPath !== void 0) return fromPath;\n'
         '\t\tthrow packagedFailure;'),
        "resolveRgPath body")
s = rep(s,
        '/**\n* Start packaged ripgrep with explicit subprocess settings.',
        ('/**\n'
         '* Find an executable `rg` on `PATH`, the last-resort provider for platforms\n'
         '* without a packaged ripgrep build (Android/Termux: `pkg install ripgrep`).\n'
         '* @returns the first executable `rg` on `PATH`, or undefined when none is runnable.\n'
         '*/\n'
         'function rgOnPath() {\n'
         '\tconst delimiter = process.platform === "win32" ? ";" : ":";\n'
         '\tconst names = process.platform === "win32" ? ["rg.exe", "rg"] : ["rg"];\n'
         '\tfor (const directory of (process.env.PATH ?? "").split(delimiter)) {\n'
         '\t\tif (directory === "") continue;\n'
         '\t\tfor (const name of names) {\n'
         '\t\t\tconst candidate = join(directory, name);\n'
         '\t\t\ttry {\n'
         '\t\t\t\tif (!existsSync(candidate)) continue;\n'
         '\t\t\t\taccessSync(candidate, constants.X_OK);\n'
         '\t\t\t\treturn candidate;\n'
         '\t\t\t} catch {}\n'
         '\t\t}\n'
         '\t}\n'
         '\treturn void 0;\n'
         '}\n'
         '/**\n* Start packaged ripgrep with explicit subprocess settings.'),
        "rgOnPath helper")
open(p, "w").write(s)
PY
  then
    compat_fail "ripgrep PATH 兜底（锚点未找到）"
    return 0
  fi
  compat_done "$f" "android-rg-path-fallback" "ripgrep PATH 兜底"
}

patch_attachment_fsync
patch_attachment_object_link
patch_attachment_alias_link
patch_fs_local_create
patch_session_current_link
patch_rg_path_fallback

if [ "$COMPAT_MISSED" -gt 0 ]; then
  if [ "${DSH_TERMUX_ALLOW_MISS:-0}" = "1" ]; then
    warn "android-compat v$COMPAT_LAYER_VERSION：$COMPAT_MISSED 处未命中，已按 DSH_TERMUX_ALLOW_MISS=1 跳过（SKIP）"
  else
    fail "android-compat v$COMPAT_LAYER_VERSION：$COMPAT_MISSED 处补丁未命中，安装中止（fail-closed）"
    echo "   这不是静默降级：请按上面的提示核对锚点后重跑，或显式 DSH_TERMUX_ALLOW_MISS=1 跳过。"
    exit 1
  fi
else
  ok "android-compat 层 v$COMPAT_LAYER_VERSION：$COMPAT_PATCHED 处补丁全部到位"
fi

echo "Ciallo～ (∠・ω< )⌒★"
echo "6. sharp WebAssembly兜底"
SHARP_VER="$(python3 -c "import json;print(json.load(open('$D/node_modules/sharp/package.json'))['version'])")"
if [ -z "$SHARP_VER" ]; then
  fail "读取sharp版本失败（$D/node_modules/sharp/package.json 不存在？）"
  exit 1
fi
log 6 9 "安装 sharp@$SHARP_VER 的 WebAssembly 兜底"

# 注意！@img/sharp-wasm32包内没有名为sharp.node的文件，顶层"./sharp.node"是
# exports映射到index.cjs的虚拟入口，真实产物是lib/sharp-wasm32-<ver>.node.{js,wasm}，
# 所以用包目录 + lib/*.wasm判断是否就位
wasm_present() { [ -d "$1" ] && ls "$1"/lib/*.wasm >/dev/null 2>&1; }

if wasm_present "$D/node_modules/@img/sharp-wasm32"; then
  ok "@img/sharp-wasm32已存在，skip"
else
  rm -rf "$SWDIR"                 # 清掉上次失败可能留下的残留
  mkdir -p "$SWDIR"
  cd "$SWDIR" || { fail "无法进入 $SWDIR"; exit 1; }
  npm init -y >/dev/null 2>&1 || true   # 失败无所谓，npm install不需要package.json
  log "下载@img/sharp-wasm32@$SHARP_VER ..."
  if ! run_monitored "npm下载sharp-wasm32" npm install --no-save --no-audit --no-fund "@img/sharp-wasm32@$SHARP_VER"; then
    warn "官方源安装失败，改用npmmirror重试"
    if ! run_monitored "sharp-wasm32镜像" npm install --no-save --no-audit --no-fund --registry=https://registry.npmmirror.com "@img/sharp-wasm32@$SHARP_VER"; then
      fail "@img/sharp-wasm32下载/安装失败（见上方输出）请检查网络后重跑本脚本"
      exit 1
    fi
  fi
  if ! wasm_present node_modules/@img/sharp-wasm32; then
    fail "sharp-wasm32安装结果异常（未找到lib/*.wasm）"
    exit 1
  fi
  rm -rf "$D/node_modules/@img/sharp-wasm32" "$D/node_modules/@emnapi"
  mkdir -p "$D/node_modules/@img"
  cp -r node_modules/@img/sharp-wasm32 "$D/node_modules/@img/"
  if [ -d node_modules/@emnapi ]; then
    cp -r node_modules/@emnapi "$D/node_modules/"
  fi
  cd "$HOME" || exit 1
  rm -rf "$SWDIR"
  if ! wasm_present "$D/node_modules/@img/sharp-wasm32"; then
    fail "sharp-wasm32复制到dsh失败"
    exit 1
  fi
  ok "sharp wasm兜底已就位"
fi

echo "Ciallo～ (∠・ω< )⌒★"
echo "7. dsh 启动包装器（HMR插件硬要求--expose-internals）"
log 7 9 "安装 dsh 启动包装器（--expose-internals）"
rm -f "$PREFIX/bin/dsh"
cat > "$PREFIX/bin/dsh" <<EOF
#!$PREFIX/bin/sh
exec node --expose-internals $D/lib/bin.js "\$@"
EOF
chmod +x "$PREFIX/bin/dsh"
ok "包装器已写入 $PREFIX/bin/dsh"

echo "安装开始！Ciallo～ (∠・ω< )⌒★"
echo "8. pnpm（dsh plugin子命令依赖）"
log 8 9 "安装 pnpm（dsh plugin 依赖）"
if ! command -v pnpm >/dev/null 2>&1; then
  run_monitored "npm安装pnpm" npm install -g --no-audit --no-fund pnpm
fi

# ---- 8.5 sdcard存储权限 + 默认工作区（Android 11+ 作用域存储）------------------
# 网页版无法读sdcard通常有两层原因：
#   1) Termux应用没有存储权限 > termux-setup-storage授权并生成 ~/storage/shared
#   2) dsh默认工作区是启动目录 > 在cordis.patch.yml里把fs-sandbox.cwd
#      固定到sdcard，浏览器UI的文件树/工作区就直接落在手机存储上
# 可用环境变量覆盖：DSH_WORKSPACE=/path/to/dir或DSH_WORKSPACE=""跳过此步
log 9 9 "配置 sdcard 访问与默认工作区"
if command -v termux-setup-storage >/dev/null 2>&1; then
  echo '  → 若弹出存储权限对话框，请点击"允许"；Android 11+ 会跳转"所有文件访问"设置页'
  termux-setup-storage || warn "termux-setup-storage 未完成，请手动授权后重跑本脚本"
fi

WORKSPACE="${DSH_WORKSPACE:-$HOME/storage/shared}"
if [ -n "$WORKSPACE" ]; then
  if [ -d "$WORKSPACE" ]; then
    mkdir -p "$HOME/.dsh/profiles/web"
    PATCH="$HOME/.dsh/profiles/web/cordis.patch.yml"
    if grep -q "id: fs-sandbox" "$PATCH" 2>/dev/null; then
      ok "cordis.patch.yml 已含 fs-sandbox 工作区配置"
    elif [ -s "$PATCH" ] && ! grep -qE '^[[:space:]]*\[\][[:space:]]*$' "$PATCH"; then
      printf '\n- id: fs-sandbox\n  config:\n    cwd: %s\n' "$WORKSPACE" >> "$PATCH"
      ok "已追加fs-sandbox工作区配置 -> $WORKSPACE"
    else
      cat > "$PATCH" <<EOF
# dsh profile patch layer (generated by android-termux-dsh)
# 默认工作区固定在sdcard,如需修改请改下面cwd，或删除本段恢复默认
- id: fs-sandbox
  config:
    cwd: $WORKSPACE
EOF
      ok "已写入默认工作区配置 > $WORKSPACE"
    fi
  else
    warn "未找到 $WORKSPACE sdcard权限未生效!"
    warn '请到系统设置 > 应用 > Termux > 权限，允许"文件和媒体"（Android11+为"所有文件访问"），然后重跑本脚本'
  fi
else
  warn "已跳过sdcard工作区配置（DSH_WORKSPACE为空）"
fi

echo "→ 配置 DeepSeek API Key"
PERSIST_KEY=""
if [ -n "${DEEPSEEK_API_KEY:-}" ]; then
  ok "DEEPSEEK_API_KEY 已在环境变量中设置"
  PERSIST_KEY="$DEEPSEEK_API_KEY"
else
  printf '  请粘贴 DeepSeek API Key（输入不回显，直接回车则扫描已有 Key）: '
  IFS= read -r -s PERSIST_KEY || true
  echo
  if [ -n "$PERSIST_KEY" ]; then
    ok "已读取 Key（未回显）"
    export DEEPSEEK_API_KEY="$PERSIST_KEY"
  elif PERSIST_KEY="$(find_deepseek_key)"; then
    ok "找到已有 DeepSeek API Key"
    export DEEPSEEK_API_KEY="$PERSIST_KEY"
  else
    warn "未配置 Key；稍后可用 export DEEPSEEK_API_KEY=sk-... 或在 Web UI 设置"
  fi
fi
if [ -n "${PERSIST_KEY:-}" ]; then
  RC="$HOME/.bashrc"
  touch "$RC"
  grep -v '^export DEEPSEEK_API_KEY=' "$RC" > "$RC.tmp" 2>/dev/null || true
  printf "export DEEPSEEK_API_KEY='%s'\n" "$PERSIST_KEY" >> "$RC.tmp"
  mv "$RC.tmp" "$RC"
  ok "已保存 DEEPSEEK_API_KEY 到 $RC"
fi

echo "Ciallo～ (∠・ω< )⌒★"
echo "==================== 验证 ===================="
FAIL=0
if dsh --version >/dev/null 2>&1; then ok "dsh"; else fail "dsh"; FAIL=1; fi
if (cd "$D" && node --input-type=module -e "await import('koffi')" >/dev/null 2>&1); then
  ok "koffi（原生FFI可加载）"
else
  fail "koffi无法加载"; FAIL=1
fi
if [ -f "$D/node_modules/node-pty/build/Release/pty.node" ]; then
  ok "node-pty（pty.node已编译）"
else
  fail "node-pty未编译"; FAIL=1
fi
if (cd "$D" && node --input-type=module -e "const s=(await import('sharp')).default; if(!s.versions)process.exit(1)" >/dev/null 2>&1); then
  ok "sharp（WebAssembly 版可加载）"
else
  fail "sharp无法加载"; FAIL=1
fi
if grep -q "js-fallback" "$D/node_modules/node-addon-require-builtin/lib/index.js" 2>/dev/null; then
  ok "require-builtin（JS 垫片已就位）"
else
  fail "require-builtin JS 垫片缺失"; FAIL=1
fi
if timeout 30 dsh web --help >/dev/null 2>&1; then
  ok "dsh web 可启动（profile组装通过）"
else
  fail "dsh web启动失败"; FAIL=1
fi
if [ -d "$HOME/storage/shared" ]; then
  ok "sdcard（$HOME/storage/shared）可访问，默认工作区已就绪"
else
  warn "sdcard暂不可访问——运行dsh web后如无法读取手机存储，请先执行termux-setup-storage并授权"
fi

echo ""
ELAPSED="$(( $(date +%s) - START_TS ))"
echo "   总耗时: $((ELAPSED / 60)) 分 $((ELAPSED % 60)) 秒"
echo ""
if [ "$FAIL" -eq 0 ]; then
  echo "Ciallo～ (∠・ω< )⌒★ 全部通过！"
  echo ""
  echo "   默认工作区已固定在sdcard（~/storage/shared），网页版可直接读写手机存储,需要控制底层文件时请赋权root给浏览器与Termux"
  echo "   注意：重新npm安装dsh后，需重跑本脚本恢复sharp兜底，启动包装器与工作区配置"
  echo ""
  echo "   启动DSH服务请使用："
  echo "   dsh web"
  echo "   如果需要大肥鱼(DSH)进行/目录的文件管理操作请使用："
  echo "   sudo dsh web  拉起服务，一定要先给Termux赋权再sudo！"
  echo ""
  echo "   请复制dsh web服务生成的回环地址+token粘贴到浏览器中访问Web UI！否则无校验webui"
else
  echo "(>囗＜?) ！！！部分验证未通过，请查看上方报错项，或截图与保存报错块，上至GitHub仓库提交issue"
  exit 1
fi
