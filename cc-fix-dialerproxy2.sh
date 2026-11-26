#!/usr/bin/env bash
# =============================================================================
# cc-fix-dialerproxy.sh —— CloudCone（CC）专用：xr.json 配置迁移（proxySettings
#                          → streamSettings.sockopt.dialerProxy）
#
# 背景（已实证）：
#   CC 的 /root/agsbx/xr.json 里 tag 为 warp-out 的 outbound 用了旧字段
#   "proxySettings"，Xray v26.11.9 已删除该字段，启动直接报错：
#     The feature outbound "proxySettings" has been removed and migrated to
#     "streamSettings.sockopt.dialerProxy".
#   旧版 xray 26.3.27 两种写法都能跑（sockopt.dialerProxy 是老字段），所以
#   迁移后的配置新旧版本都兼容 —— 先迁配置、再跑 cc-core-upgrade.sh 换芯，
#   中间任何一步停下，现役服务都不受影响。
#
# 做什么（且只做这些）：
#   1. 前置检查：root、xr.json 存在、python3/curl/unzip 可用、现役 xray 在位；
#      任一不满足报错退出、零更改。先 grep 打印全部 proxySettings 位置；
#      一处都没有 → 打印「无需迁移」退出 0。
#   2. 备份只生成一次：xr.json.bak-pre-dialerproxy（[ -f ] || cp -a）。
#   3. 下载官方 Xray v26.11.9 到临时目录、解出本体，sha256 全串写死比对，
#      不过就中止、零更改（此时还没碰 xr.json 本体）。
#   4. 用 python3 改 xr.json 的副本（同目录暂存文件，由 cp -a 生成、保留原
#      权限/属主）：遍历 outbounds，凡含 proxySettings 的，取 proxySettings.tag
#      为目标值；若该 outbound 已有 streamSettings.sockopt.dialerProxy 且值
#      不同 → 报错中止；否则删除 proxySettings、把 dialerProxy 合并写入已有
#      的 streamSettings/sockopt（不覆盖其它键）。逐个打印 tag 与改动摘要。
#      JSON 写出用 indent=2、ensure_ascii=False、保持键序。
#   5. 双验：先用新二进制对副本跑 run -test，再用现役旧二进制
#      /root/agsbx/xray 对副本跑同样测试；两者都必须通过，任一失败则中止、
#      不落盘、打印失败输出。
#   6. 双验通过才把副本原子 mv 覆盖 xr.json；落盘后再用新二进制对正式
#      文件复跑一次 -test 确认（万一失败自动按备份还原并报警）。
#
# 绝不做：不重启任何服务、不替换任何二进制、不碰 xr.json 以外的任何文件。
#
# 用法（在 CC 上以 root 运行）：  bash cc-fix-dialerproxy.sh
# =============================================================================

set -u
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

AGSBX_DIR="/root/agsbx"
XR_JSON="${AGSBX_DIR}/xr.json"
XR_BAK="${AGSBX_DIR}/xr.json.bak-pre-dialerproxy"
CUR_XRAY="${AGSBX_DIR}/xray"

XRAY_VER="26.11.9"
XRAY_URL="https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VER}/Xray-linux-64.zip"
XRAY_SHA256="e87bce586acdb9136aa5b1f1d9c8db9f1ea1d145b6d86368c7f6f662f9f6a66d"

WORKDIR=""
STAGED=""
NEW_XRAY=""

cleanup() {
  [ -n "$WORKDIR" ] && rm -rf "$WORKDIR"
  # 暂存副本若还留在 agsbx 目录里（未落盘就中止的情形），一并清掉
  if [ -n "$STAGED" ] && [ -f "$STAGED" ]; then
    rm -f "$STAGED"
  fi
}
trap cleanup EXIT

die() {
  echo "[X] $*" >&2
  exit 1
}

echo "===== 前置检查（不对就退出，什么都不改） ====="
[ "$(id -u)" = "0" ] || die "必须以 root 运行"
[ -f "$XR_JSON" ] || die "找不到配置文件：$XR_JSON"
[ -x "$CUR_XRAY" ] || die "找不到现役 xray 二进制：$CUR_XRAY"
command -v python3 >/dev/null 2>&1 || die "python3 不可用"
command -v curl >/dev/null 2>&1 || die "curl 不可用"
command -v unzip >/dev/null 2>&1 || die "unzip 不可用"
command -v sha256sum >/dev/null 2>&1 || die "sha256sum 不可用"
echo "  主机名：$(hostname)  目标文件：$XR_JSON 存在"

echo
echo "===== 清理上次残留的临时副本 ====="
LEFTOVER_N=0
for f in "${AGSBX_DIR}"/.xr.json.dialerproxy.*; do
  [ -f "$f" ] || continue
  rm -f "$f" && LEFTOVER_N=$((LEFTOVER_N + 1))
done
echo "  已清理残留副本 $LEFTOVER_N 个（只删 .xr.json.dialerproxy.* 临时文件，不碰 xr.json 本体与备份）"

echo
echo "===== 记录：xr.json 中 proxySettings 出现位置 ====="
if ! grep -n "proxySettings" "$XR_JSON"; then
  echo "  一处都没有 —— 无需迁移"
  exit 0
fi

echo
echo "===== 备份（只生成一次） ====="
if [ -f "$XR_BAK" ]; then
  echo "  备份已存在，沿用：$XR_BAK"
else
  cp -a "$XR_JSON" "$XR_BAK" || die "备份失败"
  echo "  已备份：$XR_BAK"
fi

echo
echo "===== 下载官方 Xray v${XRAY_VER}（只下到临时目录，不替换现役） ====="
WORKDIR="$(mktemp -d)" || die "建临时目录失败"
curl -fL --retry 3 --connect-timeout 15 -o "$WORKDIR/xray.zip" "$XRAY_URL" \
  || die "下载失败，xr.json 未做任何更改"
unzip -o -q "$WORKDIR/xray.zip" -d "$WORKDIR/xray" || die "解压失败"
NEW_XRAY="$WORKDIR/xray/xray"
[ -x "$NEW_XRAY" ] || die "压缩包里找不到 xray 本体"
GOT_SHA="$(sha256sum "$NEW_XRAY" | awk '{print $1}')"
echo "  xray 本体 sha256 = $GOT_SHA"
[ "$GOT_SHA" = "$XRAY_SHA256" ] || die "sha256 不一致，中止（xr.json 未做任何更改）"
echo "  哈希全串一致、官方原版无误"

echo
echo "===== 生成迁移副本（python3，只改副本） ====="
STAGED="${AGSBX_DIR}/.xr.json.dialerproxy.$$.json"
cp -a "$XR_JSON" "$STAGED" || die "生成副本失败"
PY_OUT="$(python3 - "$STAGED" 2>&1 <<'PYEOF'
import json
import sys

path = sys.argv[1]

try:
    with open(path, "r", encoding="utf-8") as f:
        cfg = json.load(f)
except Exception as e:
    print("解析 JSON 失败：%s" % e)
    sys.exit(1)

outbounds = cfg.get("outbounds")
if not isinstance(outbounds, list):
    print("配置里没有 outbounds 列表")
    sys.exit(1)

changed = 0
for ob in outbounds:
    if not isinstance(ob, dict):
        continue
    if "proxySettings" not in ob:
        continue
    ob_tag = ob.get("tag", "<无tag>")
    ps = ob.get("proxySettings")
    if not isinstance(ps, dict) or not ps.get("tag"):
        print("outbound(tag=%s) 的 proxySettings 里没有 tag，无法迁移" % ob_tag)
        sys.exit(1)
    target = ps["tag"]
    ss = ob.setdefault("streamSettings", {})
    if not isinstance(ss, dict):
        print("outbound(tag=%s) 的 streamSettings 不是对象，无法合并" % ob_tag)
        sys.exit(1)
    sockopt = ss.setdefault("sockopt", {})
    if not isinstance(sockopt, dict):
        print("outbound(tag=%s) 的 sockopt 不是对象，无法合并" % ob_tag)
        sys.exit(1)
    existing = sockopt.get("dialerProxy")
    if existing is not None and existing != target:
        print("outbound(tag=%s) 已有 dialerProxy=%r，与 proxySettings.tag=%r 不一致，冲突中止"
              % (ob_tag, existing, target))
        sys.exit(1)
    del ob["proxySettings"]
    sockopt["dialerProxy"] = target
    changed += 1
    print("  改 outbound tag=%s：删除 proxySettings，写入 streamSettings.sockopt.dialerProxy=%s"
          % (ob_tag, target))

if changed == 0:
    print("outbounds 里没有可迁移的 proxySettings")
    sys.exit(1)

try:
    with open(path, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2, ensure_ascii=False)
        f.write("\n")
except Exception as e:
    print("写回副本失败：%s" % e)
    sys.exit(1)

print("__CHANGED_COUNT__=%d" % changed)
PYEOF
)" || {
  echo "$PY_OUT" >&2
  die "副本迁移失败，中止（xr.json 未做任何更改）"
}
printf '%s\n' "$PY_OUT" | grep -v '^__CHANGED_COUNT__='
CHANGED="$(printf '%s\n' "$PY_OUT" | sed -n 's/^__CHANGED_COUNT__=//p' | tail -1)"
[ -n "$CHANGED" ] || die "没读到迁移计数，中止（xr.json 未做任何更改）"
echo "  共迁移 $CHANGED 处"

echo
echo "===== 双验：新旧两个二进制都对副本跑 run -test ====="
echo "--- 1/2 新版 Xray v${XRAY_VER} 验副本 ---"
if ! TEST_OUT_NEW="$("$NEW_XRAY" run -test -config "$STAGED" 2>&1)"; then
  echo "$TEST_OUT_NEW" >&2
  die "新版二进制验副本未通过，中止、不落盘（xr.json 未做任何更改）"
fi
printf '%s\n' "$TEST_OUT_NEW" | tail -3
echo "--- 2/2 现役旧版 xray 验副本 ---"
if ! TEST_OUT_OLD="$("$CUR_XRAY" run -test -config "$STAGED" 2>&1)"; then
  echo "$TEST_OUT_OLD" >&2
  die "现役旧版二进制验副本未通过，中止、不落盘（xr.json 未做任何更改）"
fi
printf '%s\n' "$TEST_OUT_OLD" | tail -3
echo "  双验通过：迁移后的配置新旧版本都能跑"

echo
echo "===== 落盘（同目录 mv，原子覆盖） ====="
mv -f "$STAGED" "$XR_JSON" || die "覆盖 xr.json 失败（备份在 $XR_BAK）"
STAGED=""  # 已落盘，退出清理不要删它
echo "  已覆盖：$XR_JSON"
echo "--- 落盘后用新版二进制对正式文件复验 ---"
if ! FINAL_OUT="$("$NEW_XRAY" run -test -config "$XR_JSON" 2>&1)"; then
  echo "$FINAL_OUT" >&2
  echo "[X] 落盘后复验未通过，自动按备份还原 xr.json" >&2
  cp -a "$XR_BAK" "$XR_JSON" || echo "[X] 自动还原也失败，请手动：cp -a $XR_BAK $XR_JSON" >&2
  exit 1
fi
printf '%s\n' "$FINAL_OUT" | tail -3

echo
echo "===== 完成 ====="
echo "  改动：$CHANGED 处（proxySettings → streamSettings.sockopt.dialerProxy）"
echo "  正式文件：$XR_JSON（未重启任何服务，现役旧版照常在跑、且能读新配置）"
echo "  备份：$XR_BAK"
echo "  手动回滚方法：cp -a $XR_BAK $XR_JSON （把备份复制回来即可）"
echo "  下一步：重跑 cc-core-upgrade.sh 换芯（xray → v${XRAY_VER}），这次配置已兼容、不会再被回滚"

exit 0
