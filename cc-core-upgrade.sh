#!/usr/bin/env bash
# =============================================================================
# cc-core-upgrade.sh —— CloudCone（CC）专用：只换核心、不动配置
#
# 做什么：
#   把 /root/agsbx 里实际存在的核心升级：xray → v26.11.9、sing-box → 1.14.4
#   （linux-amd64 官方原版）。两个核心各自独立判定：在主栈里有的才升；
#   缺的（如 CC 主栈是纯 xray 承载、/root/agsbx 下没有 sing-box）明确打印
#   跳过、并在结尾汇总里写明；两个都不在才报错退出。
#   只替换二进制本体，绝不读写任何配置文件 —— CC 的 Hy2 由 xray 承载、
#   配置里有手工 brutal/quicParams 补丁，所以本脚本从头到尾不碰任何
#   .json / .yaml / 配置文件。
#
# 绝不碰：
#   /root/agsbx-lite（精简版试验，其 sing-box 只属于 lite，不在本次范围）、
#   /etc/xray-relay（xray-relay 中转服务）、cloudflared 与 argo 守护、
#   以及其它任何进程和文件。
#
# 纪律（按以往教训写死）：
#   - 按运行进程的 /proc/<pid>/exe 定位在用拷贝，不靠 command -v 首命中；
#   - 按 cgroup 找 systemd 守护再停/启；无守护的会话进程按原命令行拉回；
#   - 幂等：已是目标版本的核心跳过，全部无需升级时直接退出 0；备份只生成
#     一次（xray.bak-pre-v26.11.9 / sing-box.bak-pre-1.14.4，[ -f ] || cp）；
#   - 先下载、验完哈希再停服：下载官方 release，sha256 全串写死比对，
#     不过就中止，此时系统一丝未动；
#   - 停服后任一步失败，自动按备份回滚，并打印手动回滚方法。
#
# 用法（在 CC 上以 root 运行）：  bash cc-core-upgrade.sh
# =============================================================================

set -u
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

AGSBX_DIR="/root/agsbx"
LITE_DIR="/root/agsbx-lite"
RELAY_DIR="/etc/xray-relay"

XRAY_VER="26.11.9"
SB_VER="1.14.4"
XRAY_BAK_SUFFIX="bak-pre-v26.11.9"
SB_BAK_SUFFIX="bak-pre-1.14.4"

XRAY_URL="https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VER}/Xray-linux-64.zip"
XRAY_SHA256="e87bce586acdb9136aa5b1f1d9c8db9f1ea1d145b6d86368c7f6f662f9f6a66d"
SB_URL="https://github.com/SagerNet/sing-box/releases/download/v${SB_VER}/sing-box-${SB_VER}-linux-amd64.tar.gz"
SB_SHA256="1264361b5f8868c8768f7555d3e77e20118bf503c41ac08bb290a0d99056aa3a"
SB_TAR_TOP="sing-box-${SB_VER}-linux-amd64"

# CC 本机订阅口（只读自查用）
SUB_URL_LOCAL="http://127.0.0.1:18081/tuzei2026sub2/jhsub.txt"

WORKDIR=""
NEW_XRAY=""
NEW_SB=""
XRAY_TARGET="" ; SB_TARGET=""
XRAY_UNIT=""   ; SB_UNIT=""
XRAY_INFO=""   ; SB_INFO=""
XRAY_DO=0      ; SB_DO=0
XRAY_STATUS="跳过（主栈无此核心）"
SB_STATUS="跳过（主栈无此核心）"
REPLACED=0
STOPPED_UNITS=()

log()  { printf '%s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
err()  { printf '[X] %s\n' "$*" >&2; }
step() { printf '\n===== %s =====\n' "$*"; }

cleanup_workdir() {
  if [ -n "$WORKDIR" ] && [ -d "$WORKDIR" ]; then rm -rf "$WORKDIR"; fi
}
trap cleanup_workdir EXIT

# ---------- 进程普查工具（一切以 /proc/<pid>/exe 为准） ----------

exe_of_pid() {  # $1=pid → 打印真实 exe 路径（去掉 " (deleted)" 后缀）
  local e
  e=$(readlink "/proc/$1/exe" 2>/dev/null) || return 1
  printf '%s' "${e% (deleted)}"
}

unit_of_pid() { # $1=pid → 打印其 systemd 单元名（无则空）
  grep -oE '[A-Za-z0-9_.@-]+\.service' "/proc/$1/cgroup" 2>/dev/null | tail -n 1
}

pid_alive_on() { # $1=目标 exe 路径 → 是否有进程正以此为 exe 运行
  local p pid exe
  for p in /proc/[0-9]*; do
    pid=${p#/proc/}
    exe=$(exe_of_pid "$pid") || continue
    [ "$exe" = "$1" ] && return 0
  done
  return 1
}

kill_by_exe() { # $1=目标 exe 路径 $2=信号(默认 TERM) —— 只杀 exe 精确等于目标的进程
  local target=$1 sig=${2:-TERM} p pid exe
  for p in /proc/[0-9]*; do
    pid=${p#/proc/}
    exe=$(exe_of_pid "$pid") || continue
    if [ "$exe" = "$target" ]; then kill -"$sig" "$pid" 2>/dev/null; fi
  done
  return 0
}

wait_gone() { # $1=目标 exe 路径 $2=最长等待秒数
  local target=$1 max=$2 i
  for i in $(seq 1 "$max"); do
    pid_alive_on "$target" || return 0
    sleep 1
  done
  ! pid_alive_on "$target"
}

has_ver() { # $1=二进制路径 $2=期望版本串
  [ -x "$1" ] || return 1
  "$1" version 2>/dev/null | grep -q "$2"
}

survey() {
  step "普查：全机 xray / sing-box 进程、在用拷贝与守护"
  local p pid exe base unit tag found=0
  for p in /proc/[0-9]*; do
    pid=${p#/proc/}
    exe=$(readlink "$p/exe" 2>/dev/null) || continue
    base=$(basename "${exe% (deleted)}")
    case "$base" in
      xray|sing-box) ;;
      *) continue ;;
    esac
    found=1
    unit=$(unit_of_pid "$pid")
    tag="其他位置（不碰）"
    case "${exe% (deleted)}" in
      "$AGSBX_DIR"/*)  tag="★ /root/agsbx 在用拷贝（本次升级对象）" ;;
      "$LITE_DIR"/*)   tag="agsbx-lite 试验（不碰）" ;;
      "$RELAY_DIR"/*)  tag="xray-relay 中转（不碰）" ;;
    esac
    printf '  PID %-7s %-9s exe=%-45s unit=%-28s [%s]\n' \
      "$pid" "$base" "$exe" "${unit:-（无 systemd 单元）}" "$tag"
  done
  [ "$found" = 1 ] || log "  （当前没有 xray / sing-box 进程在跑）"
}

# 定位某个核心在 /root/agsbx 下的在用拷贝与守护。
# 输出三行：目标文件 / 单元名（可空） / 无守护时的 "cwd<TAB>原命令行"（可空）
locate_core() {
  local core=$1 p pid exe unit found_exe="" found_unit="" found_cwd="" found_cmd=""
  for p in /proc/[0-9]*; do
    pid=${p#/proc/}
    exe=$(exe_of_pid "$pid") || continue
    [ "$(basename "$exe")" = "$core" ] || continue
    case "$exe" in
      "$AGSBX_DIR"/*) ;;
      *) continue ;;
    esac
    found_exe="$exe"
    unit=$(unit_of_pid "$pid")
    if [ -n "$unit" ]; then
      found_unit="$unit"
    else
      found_cwd=$(readlink "$p/cwd" 2>/dev/null)
      found_cmd=$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null)
    fi
    break
  done
  if [ -z "$found_exe" ] && [ -f "$AGSBX_DIR/$core" ]; then
    # 进程没在跑：以目录里的文件为目标，并从单元文件的 ExecStart 反查守护
    found_exe="$AGSBX_DIR/$core"
    found_unit=$(grep -lE "ExecStart=.*${AGSBX_DIR}/${core}( |$)" \
      /etc/systemd/system/*.service 2>/dev/null | head -n 1 | xargs -r basename)
  fi
  printf '%s\n%s\n' "$found_exe" "$found_unit"
  if [ -n "$found_cmd" ]; then
    printf '%s\t%s\n' "$found_cwd" "$found_cmd"
  else
    printf '\n'
  fi
}

# ---------- 停 / 启（只针对普查定位到的守护） ----------

stop_core() { # $1=core $2=unit $3=target
  local core=$1 unit=$2 target=$3
  if [ -n "$unit" ]; then
    log "  停 $core：systemctl stop $unit"
    systemctl stop "$unit" || warn "systemctl stop $unit 返回非零，继续核查进程"
    case " ${STOPPED_UNITS[*]} " in
      *" $unit "*) ;;
      *) STOPPED_UNITS+=("$unit") ;;
    esac
  fi
  if pid_alive_on "$target"; then
    log "  $core 进程仍在，按 exe 路径精确结束（只限 $target 本身）"
    kill_by_exe "$target" TERM
  fi
  if ! wait_gone "$target" 15; then
    warn "$core 进程 15 秒未退，强制结束"
    kill_by_exe "$target" KILL
    wait_gone "$target" 5 || return 1
  fi
  log "  $core 已停"
  return 0
}

start_core() { # $1=core $2=unit $3=standalone_info
  local core=$1 unit=$2 info=$3 cwd cmd
  if [ -n "$unit" ]; then
    log "  启 $core：systemctl start $unit"
    systemctl start "$unit" || { err "systemctl start $unit 失败"; return 1; }
    return 0
  fi
  if [ -n "$info" ]; then
    cwd=${info%%$'\t'*}
    cmd=${info#*$'\t'}
    [ "$cmd" = "$info" ] && cmd=""
    if [ -n "$cmd" ]; then
      [ -n "$cwd" ] || cwd="$AGSBX_DIR"
      log "  $core 无 systemd 守护，按原命令行拉回：$cmd"
      ( cd "$cwd" 2>/dev/null && nohup bash -c "$cmd" >>"$AGSBX_DIR/${core}-upgrade-relaunch.log" 2>&1 & )
      return 0
    fi
  fi
  warn "$core 没找到守护方式，未能自动拉起（见文末手动方法）"
  return 1
}

install_one() { # $1=新二进制 $2=目标路径（同目录临时名 + mv 原子替换）
  local new=$1 target=$2 tmp
  tmp="$target.new.$$"
  cp "$new" "$tmp" || return 1
  chmod 0755 "$tmp" || return 1
  mv -f "$tmp" "$target" || return 1
}

# ---------- 汇总与回滚 ----------

print_summary() {
  log ""
  log "—— 本次结果汇总 ——"
  log "  xray：$XRAY_STATUS"
  log "  sing-box：$SB_STATUS"
}

print_rollback_help() {
  local units="${STOPPED_UNITS[*]:-（普查到的单元名）}"
  cat <<EOF

—— 手动回滚方法（备份只生成一次、不会被后续运行覆盖，放心用）——
  1) 停服务：
       systemctl stop $units
     （无 systemd 守护的会话进程：按路径停 pkill -f '<目标路径>' 等）
EOF
  if [ -n "$XRAY_TARGET" ]; then
    cat <<EOF
  2) 还原 xray：
       cp -a $XRAY_TARGET.$XRAY_BAK_SUFFIX $XRAY_TARGET
EOF
  fi
  if [ -n "$SB_TARGET" ]; then
    cat <<EOF
  3) 还原 sing-box：
       cp -a $SB_TARGET.$SB_BAK_SUFFIX $SB_TARGET
EOF
  fi
  cat <<EOF
  4) 启服务：
       systemctl start $units
EOF
}

rollback() {
  err "开始按备份自动回滚……"
  local u
  for u in "${STOPPED_UNITS[@]}"; do systemctl stop "$u" 2>/dev/null; done
  [ -n "$XRAY_TARGET" ] && kill_by_exe "$XRAY_TARGET" TERM
  [ -n "$SB_TARGET" ] && kill_by_exe "$SB_TARGET" TERM
  sleep 1
  if [ -n "$XRAY_TARGET" ] && [ -f "$XRAY_TARGET.$XRAY_BAK_SUFFIX" ]; then
    cp -a "$XRAY_TARGET.$XRAY_BAK_SUFFIX" "$XRAY_TARGET" && log "  xray 已还原为备份（升级前版本）"
  fi
  if [ -n "$SB_TARGET" ] && [ -f "$SB_TARGET.$SB_BAK_SUFFIX" ]; then
    cp -a "$SB_TARGET.$SB_BAK_SUFFIX" "$SB_TARGET" && log "  sing-box 已还原为备份（升级前版本）"
  fi
  if [ -n "$XRAY_TARGET" ]; then start_core xray "$XRAY_UNIT" "$XRAY_INFO" || true; fi
  if [ -n "$SB_TARGET" ]; then start_core sing-box "$SB_UNIT" "$SB_INFO" || true; fi
  print_rollback_help
}

# =============================================================================
# 主流程
# =============================================================================

step "前置检查（不对就退出，什么都不改）"
[ "$(id -u)" = "0" ] || { err "必须以 root 运行，已退出"; exit 1; }
[ -d "$AGSBX_DIR" ] || { err "找不到 $AGSBX_DIR —— 这台多半不是 CC（或 argosbx 不在此目录），已退出，未做任何更改"; exit 1; }
[ "$(uname -m)" = "x86_64" ] || { err "本机架构是 $(uname -m)，不是 x86_64；本脚本只处理 amd64，已退出"; exit 1; }
for t in curl unzip tar sha256sum systemctl; do
  command -v "$t" >/dev/null 2>&1 || { err "缺少命令：$t，已退出"; exit 1; }
done
AVAIL_KB=$(df -Pk "$AGSBX_DIR" | awk 'NR==2 {print $4}')
if [ "${AVAIL_KB:-0}" -lt 204800 ]; then
  err "磁盘可用空间不足 200MB（当前约 $(( ${AVAIL_KB:-0} / 1024 ))MB），已退出"
  exit 1
fi
log "  主机名：$(hostname)  架构：$(uname -m)  目标目录：$AGSBX_DIR 存在"
log "  本脚本只替换 $AGSBX_DIR 下实际存在的 xray / sing-box 二进制，不碰配置、不碰 lite、不碰 relay"

survey

step "定位在用拷贝与守护（按 /proc/<pid>/exe）"
mapfile -t _L < <(locate_core xray)
XRAY_TARGET=${_L[0]:-} ; XRAY_UNIT=${_L[1]:-} ; XRAY_INFO=${_L[2]:-}
mapfile -t _L < <(locate_core sing-box)
SB_TARGET=${_L[0]:-} ; SB_UNIT=${_L[1]:-} ; SB_INFO=${_L[2]:-}
if [ -z "$XRAY_TARGET" ] && [ -z "$SB_TARGET" ]; then
  err "在 $AGSBX_DIR 下既找不到 xray 也找不到 sing-box（进程没在跑、文件也不存在），已退出，未做任何更改"
  exit 1
fi
if [ -n "$XRAY_TARGET" ]; then
  log "  xray     目标文件：$XRAY_TARGET"
  log "           守护：${XRAY_UNIT:-（无 systemd 单元，停/启按进程与原命令行处理）}"
  log "           现版本：$("$XRAY_TARGET" version 2>/dev/null | head -n 1)"
else
  warn "主栈无 xray（$AGSBX_DIR 下进程没在跑、文件也不存在），本次跳过 xray"
fi
if [ -n "$SB_TARGET" ]; then
  log "  sing-box 目标文件：$SB_TARGET"
  log "           守护：${SB_UNIT:-（无 systemd 单元，停/启按进程与原命令行处理）}"
  log "           现版本：$("$SB_TARGET" version 2>/dev/null | head -n 1)"
else
  warn "主栈无 sing-box（$AGSBX_DIR 下进程没在跑、文件也不存在），本次跳过 sing-box"
  [ -n "$XRAY_TARGET" ] && log "  → 主栈无 sing-box，本次只升级 xray"
fi
[ -z "$XRAY_TARGET" ] && [ -n "$SB_TARGET" ] && log "  → 主栈无 xray，本次只升级 sing-box"

# 两个核心各自独立判定：已是目标版本的跳过，需要升级的才置 DO 标志
if [ -n "$XRAY_TARGET" ]; then
  if has_ver "$XRAY_TARGET" "$XRAY_VER"; then
    XRAY_STATUS="已是新版（Xray $XRAY_VER，本次未动）"
  else
    XRAY_DO=1
  fi
fi
if [ -n "$SB_TARGET" ]; then
  if has_ver "$SB_TARGET" "$SB_VER"; then
    SB_STATUS="已是新版（sing-box $SB_VER，本次未动）"
  else
    SB_DO=1
  fi
fi
if [ "$XRAY_DO" = 0 ] && [ "$SB_DO" = 0 ]; then
  log "没有需要升级的核心：在主栈里的都已是目标版本，缺失的跳过。退出（幂等）。"
  print_summary
  exit 0
fi

step "下载官方二进制并校验 sha256（全串比对；不过就中止，此时系统一丝未动）"
WORKDIR=$(mktemp -d /tmp/cc-core-upgrade.XXXXXX) || { err "建临时目录失败，已退出"; exit 1; }
log "  临时目录：$WORKDIR"
if [ "$XRAY_DO" = 1 ]; then
  log "  下载 xray v${XRAY_VER}：$XRAY_URL"
  curl -fL --retry 5 --retry-delay 5 --connect-timeout 20 --max-time 900 \
    -o "$WORKDIR/xray.zip" "$XRAY_URL" || { err "xray 下载失败，已退出（未停服、未替换）"; exit 1; }
  unzip -o -q "$WORKDIR/xray.zip" xray -d "$WORKDIR/xrayx" \
    || { err "xray 解压失败，已退出（未停服、未替换）"; exit 1; }
  NEW_XRAY="$WORKDIR/xrayx/xray"
  chmod +x "$NEW_XRAY" 2>/dev/null
  HX=$(sha256sum "$NEW_XRAY" | awk '{print $1}')
  log "  xray     解出本体 sha256 = $HX"
  [ "$HX" = "$XRAY_SHA256" ] || { err "xray sha256 与写死值不符（期望 $XRAY_SHA256），中止，未停服、未替换"; exit 1; }
  has_ver "$NEW_XRAY" "$XRAY_VER" || { err "下载的 xray 版本自报不是 $XRAY_VER，中止"; exit 1; }
fi
if [ "$SB_DO" = 1 ]; then
  log "  下载 sing-box v${SB_VER}：$SB_URL"
  curl -fL --retry 5 --retry-delay 5 --connect-timeout 20 --max-time 900 \
    -o "$WORKDIR/sb.tar.gz" "$SB_URL" || { err "sing-box 下载失败，已退出（未停服、未替换）"; exit 1; }
  tar -xzf "$WORKDIR/sb.tar.gz" -C "$WORKDIR" "$SB_TAR_TOP/sing-box" \
    || { err "sing-box 解压失败，已退出（未停服、未替换）"; exit 1; }
  NEW_SB="$WORKDIR/$SB_TAR_TOP/sing-box"
  chmod +x "$NEW_SB" 2>/dev/null
  HS=$(sha256sum "$NEW_SB" | awk '{print $1}')
  log "  sing-box 解出本体 sha256 = $HS"
  [ "$HS" = "$SB_SHA256" ] || { err "sing-box sha256 与写死值不符（期望 $SB_SHA256），中止，未停服、未替换"; exit 1; }
  has_ver "$NEW_SB" "$SB_VER" || { err "下载的 sing-box 版本自报不是 $SB_VER，中止"; exit 1; }
fi
log "  需要升级的核心均已下载：哈希全串一致、版本自报无误，可以动手"

step "停服（只停需要升级的核心的守护）"
if [ "$XRAY_DO" = 1 ]; then
  if ! stop_core xray "$XRAY_UNIT" "$XRAY_TARGET"; then
    err "xray 没能停净，未替换任何文件；尝试恢复服务后退出"
    start_core xray "$XRAY_UNIT" "$XRAY_INFO" || true
    exit 1
  fi
fi
if [ "$SB_DO" = 1 ]; then
  if ! stop_core sing-box "$SB_UNIT" "$SB_TARGET"; then
    err "sing-box 没能停净，未替换任何文件；尝试恢复已停服务后退出"
    [ "$XRAY_DO" = 1 ] && start_core xray "$XRAY_UNIT" "$XRAY_INFO" || true
    start_core sing-box "$SB_UNIT" "$SB_INFO" || true
    exit 1
  fi
fi

step "备份（只生成一次）并替换二进制（配置一字不动）"
if [ "$XRAY_DO" = 1 ]; then
  [ -f "$XRAY_TARGET.$XRAY_BAK_SUFFIX" ] || cp -a "$XRAY_TARGET" "$XRAY_TARGET.$XRAY_BAK_SUFFIX"
  log "  备份：$XRAY_TARGET.$XRAY_BAK_SUFFIX"
fi
if [ "$SB_DO" = 1 ]; then
  [ -f "$SB_TARGET.$SB_BAK_SUFFIX" ] || cp -a "$SB_TARGET" "$SB_TARGET.$SB_BAK_SUFFIX"
  log "  备份：$SB_TARGET.$SB_BAK_SUFFIX"
fi
if [ "$XRAY_DO" = 1 ]; then
  install_one "$NEW_XRAY" "$XRAY_TARGET" || { err "xray 替换失败"; rollback; exit 1; }
  REPLACED=1
fi
if [ "$SB_DO" = 1 ]; then
  install_one "$NEW_SB" "$SB_TARGET" || { err "sing-box 替换失败"; rollback; exit 1; }
  REPLACED=1
fi
if [ "$XRAY_DO" = 1 ]; then
  [ "$(sha256sum "$XRAY_TARGET" | awk '{print $1}')" = "$XRAY_SHA256" ] \
    || { err "替换后 xray 落盘哈希不符"; rollback; exit 1; }
fi
if [ "$SB_DO" = 1 ]; then
  [ "$(sha256sum "$SB_TARGET" | awk '{print $1}')" = "$SB_SHA256" ] \
    || { err "替换后 sing-box 落盘哈希不符"; rollback; exit 1; }
fi
log "  已替换，落盘哈希复核一致"

step "按原守护方式拉起"
if [ "$XRAY_DO" = 1 ]; then
  start_core xray "$XRAY_UNIT" "$XRAY_INFO" || { err "xray 拉起失败"; rollback; exit 1; }
fi
if [ "$SB_DO" = 1 ]; then
  start_core sing-box "$SB_UNIT" "$SB_INFO" || { err "sing-box 拉起失败"; rollback; exit 1; }
fi
sleep 3

step "验收（只验本次实际升级的核心：进程 exe + 版本自报）"
OK=1
if [ "$XRAY_DO" = 1 ]; then
  if pid_alive_on "$XRAY_TARGET"; then
    log "  xray 进程在跑（exe=$XRAY_TARGET），版本自报：$("$XRAY_TARGET" version 2>/dev/null | head -n 1)"
  else
    err "xray 进程没起来"; OK=0
  fi
  has_ver "$XRAY_TARGET" "$XRAY_VER" || { err "xray 版本自报不含 $XRAY_VER"; OK=0; }
fi
if [ "$SB_DO" = 1 ]; then
  if pid_alive_on "$SB_TARGET"; then
    log "  sing-box 进程在跑（exe=$SB_TARGET），版本自报：$("$SB_TARGET" version 2>/dev/null | head -n 1)"
  else
    err "sing-box 进程没起来"; OK=0
  fi
  has_ver "$SB_TARGET" "$SB_VER" || { err "sing-box 版本自报不含 $SB_VER"; OK=0; }
fi
if [ "$OK" != 1 ]; then
  err "验收未通过"
  rollback
  exit 1
fi
[ "$XRAY_DO" = 1 ] && XRAY_STATUS="已升级（Xray $XRAY_VER 正在运行）"
[ "$SB_DO" = 1 ] && SB_STATUS="已升级（sing-box $SB_VER 正在运行）"
log "  核心验收通过：本次升级的核心均已在 $AGSBX_DIR 下以新版本运行"

log ""
log "  本机监听端口（ss，参考）："
if command -v ss >/dev/null 2>&1; then
  ss -tlnp 2>/dev/null | grep -E 'xray|sing-box' | sed 's/^/    /' || log "    （ss 未列出，可能需要 root 或端口未监听）"
fi
log "  本机订阅自查：curl -s $SUB_URL_LOCAL | wc -l（正常应为 7 行）"
SUB_LINES=$(curl -s -m 10 "$SUB_URL_LOCAL" 2>/dev/null | wc -l)
log "  实测订阅返回行数：$SUB_LINES（此项仅作提示，不作本次升级成败判据；判据是上面的进程 exe 与版本自报）"

print_rollback_help
print_summary
log ""
log "完成：只换了二进制，配置未动。"
exit 0
