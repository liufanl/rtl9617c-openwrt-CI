#!/usr/bin/env bash
# Compose .config for one profile, apply patches, then run defconfig once.
# Must be called AFTER feeds update/install.
set -euo pipefail

PROFILE="${1:?Usage: prepare-config.sh <profile> [plugins-mode]}"
MODE="${2:-none}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${BUILD_DIR:-$ROOT/openwrt}"
COMMON="$ROOT/configs/common.config"
DEVICE="$ROOT/configs/${PROFILE}.config"
PLUGINS_COMMON="$ROOT/configs/plugins-common.config"
PLUGINS_ALL="$ROOT/configs/plugins-all.config"

[ -f "$COMMON" ] || { echo "缺少 $COMMON" >&2; exit 1; }
[ -f "$DEVICE" ] || { echo "缺少 $DEVICE" >&2; exit 1; }

# 始终层：所有模式共用（含 xxstyle 主题套件、基础包、RTL9617C 专用包）
cat "$COMMON" "$DEVICE" > "$SRC/.config"

# 可选插件按 plugins 模式叠加：
#   none   —— 到此为止，不编译任何可选插件
#   common —— + upnp / kms / samba / ttyd / wol / lumen / lucky
#   all    —— + 全部插件（在 common 基础上再叠加 all 层）
case "$MODE" in
  common|all)
    [ -f "$PLUGINS_COMMON" ] || { echo "缺少 $PLUGINS_COMMON" >&2; exit 1; }
    cat "$PLUGINS_COMMON" >> "$SRC/.config"
    echo "已叠加 common 层插件配置"
    ;;
esac
case "$MODE" in
  all)
    [ -f "$PLUGINS_ALL" ] || { echo "缺少 $PLUGINS_ALL" >&2; exit 1; }
    cat "$PLUGINS_ALL" >> "$SRC/.config"
    echo "已叠加 all 层插件配置"
    ;;
esac

# Keep exactly one device profile selected
sed -i '/^CONFIG_TARGET_taurus_generic_DEVICE_.*=/d' "$SRC/.config"
echo "CONFIG_TARGET_taurus_generic_DEVICE_${PROFILE}=y" >> "$SRC/.config"

# Extra patches: relative paths under patches/ mirror the upstream source tree
if [ -d "$ROOT/patches" ]; then
  while IFS= read -r -d '' patch; do
    rel="${patch#"$ROOT/patches/"}"
    mkdir -p "$SRC/$(dirname "$rel")"
    cp "$patch" "$SRC/$rel"
    echo "应用补丁文件: $rel"
  done < <(find "$ROOT/patches" -type f ! -name 'README.md' -print0)
fi

# Copy optional files/ overlay from this repo (if present)
if [ -d "$ROOT/files" ]; then
  mkdir -p "$SRC/files"
  cp -r "$ROOT/files/." "$SRC/files/"
  echo "已复制 files/ 覆盖层"
fi

# NOTE: defconfig is NOT run here. diy-part2.sh runs after this step,
# then scripts/defconfig.sh expands .config exactly once.
