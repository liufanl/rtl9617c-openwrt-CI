#!/bin/bash
# ================================================================
# diy-part2.sh —— 默认值定制（.config 已写入、make defconfig 之前执行）
#
# 内容按作用时机分两组：
#   【首次开机默认值】——改 config_generate + 写 3 个 uci-defaults
#     1) 主机名 = 机型名（config_generate + 96-hostname-model）
#     2) LuCI 默认语言 zh_cn（98-luci-lang-cn）
#     3) 默认主题 XxStyle（97-luci-theme-default）
#        主题套件本体由 diy-part1.sh 注入 luci feed。
#   【编译期杂项】
#     4) WiFi 首次开机默认启用（wifi-scripts 补丁）
#     5) 固件版本号只追加构建时间（openwrt_release / os-release）
#
# 时区保持上游默认 GMT0 / UTC，不注入 CST-8 / Asia/Shanghai（与 crysister 固件一致）。
# 写入 .config 的 CONFIG_PACKAGE_* 会由随后的 defconfig 展开。
# ================================================================

set -euo pipefail

FW_BUILD_TIME="${FW_BUILD_TIME:-}"
FW_DESC_SUFFIX="${FW_DESC_SUFFIX:-}"

echo "=========================================="
echo "默认值定制 (diy-part2.sh)"
echo "=========================================="

# ================================================================
# 通用函数
# ================================================================

# 机型名：去掉网口与形态后缀（4GE / 2P5G / CU / CT / ASIC）
#   youhua_pt1570_h10_cu_2p5g -> PT1570-H10
#   tianyi_tyfza1_2p5g_asic   -> TYFZA1
profile_hostname() {
  printf '%s' "${1:-}" \
    | tr '[:lower:]' '[:upper:]' \
    | sed -E 's/^(TIANYI|YOUHUA)_//; s/_(4GE|2P5G|CU|CT|ASIC)//g; s/_/-/g'
}

# 安全替换模板文件中的整行：用环境变量传文本，值里的 / | # & 也不会破坏语法
# 优先 perl（GitHub runner 自带），本地无 perl 时用 python3 兜底
replace_line() {
  local file="$1" pattern="$2" value="$3"
  if command -v perl >/dev/null 2>&1; then
    REPLACE_FILE="$file" REPLACE_PATTERN="$pattern" REPLACE_VALUE="$value" \
      perl -i -pe 's/$ENV{REPLACE_PATTERN}/$ENV{REPLACE_VALUE}/' "$file"
  else
    REPLACE_FILE="$file" REPLACE_PATTERN="$pattern" REPLACE_VALUE="$value" \
      python3 -c 'import os,re
p=os.environ["REPLACE_FILE"]
s=open(p,encoding="utf-8").read()
s=re.sub(os.environ["REPLACE_PATTERN"],lambda m:os.environ["REPLACE_VALUE"],s,flags=re.M)
open(p,"w",encoding="utf-8").write(s)'
  fi
}

# ================================================================
# 首次开机默认值：改 config_generate + 写 uci-defaults
# ================================================================

# ---- 1. 主机名（config_generate）----
# 首次开机生成 /etc/config/system 时写死，从源头避免仍是 OpenWrt / ImmortalWrt。
# 时区保持上游默认 GMT0 / UTC，不改动 config_generate 的 timezone / zonename。
HOSTNAME_MODEL="$(profile_hostname "${PROFILE:-}")"

CFG="package/base-files/files/bin/config_generate"
if [ -f "$CFG" ]; then
  if [ -n "$HOSTNAME_MODEL" ]; then
    sed -i -E "s/(set system\.@system\[-1\]\.hostname=).*/\1'${HOSTNAME_MODEL}'/" "$CFG"
    echo "✅ 默认主机名 -> $HOSTNAME_MODEL (profile=${PROFILE:-})"
  else
    echo "::warning::无法确定主机名（PROFILE='${PROFILE:-}'），跳过"
  fi
else
  echo "::warning::未找到 $CFG，跳过"
fi

mkdir -p files/etc/uci-defaults

# ---- 1b. 主机名兜底（96-hostname-model）----
# sysupgrade -c 保留配置时 config_generate 不会重跑，这里仅当仍是默认值时改成机型名，
# 不覆盖用户手动改过的主机名。
if [ -n "$HOSTNAME_MODEL" ]; then
  cat > files/etc/uci-defaults/96-hostname-model <<EOF
#!/bin/sh
cur="\$(uci -q get system.@system[0].hostname)"
case "\$cur" in
  ''|OpenWrt|ImmortalWrt)
    uci -q set system.@system[0].hostname='${HOSTNAME_MODEL}'
    uci -q commit system
    ;;
esac
exit 0
EOF
  chmod +x files/etc/uci-defaults/96-hostname-model
  echo "✅ uci-defaults 主机名兜底 -> $HOSTNAME_MODEL"
fi

# ---- 2. LuCI 默认语言 zh_cn（98-luci-lang-cn）----
# 翻译包安装后只在语言下拉框注册 zh_cn，不会自动切换；仅在未设置或 auto 时写入。
cat > files/etc/uci-defaults/98-luci-lang-cn <<'EOF'
#!/bin/sh
lang="$(uci -q get luci.main.lang)"
case "$lang" in
  ''|auto)
    uci -q set luci.main.lang='zh_cn'
    uci -q commit luci
    ;;
esac
exit 0
EOF
chmod +x files/etc/uci-defaults/98-luci-lang-cn
echo "✅ uci-defaults LuCI 默认语言 -> zh_cn"

# ---- 3. 默认主题 XxStyle（97-luci-theme-default）----
DEF_THEME_NAME='XxStyle'
DEF_THEME_BASE='/luci-static/xxstyle'
cat > files/etc/uci-defaults/97-luci-theme-default <<'EOF'
#!/bin/sh
# 默认主题兜底 / 失效主题回退（由 diy-part2.sh 按固件实际主题生成）
cur="$(uci -q get luci.main.mediaurlbase 2>/dev/null || true)"
changed=0
need_default=0
case "$cur" in
  ''|'/luci-static/bootstrap'|'/luci-static/bootstrap-dark')
    need_default=1 ;;
  /luci-static/*)
    d="${cur#/luci-static/}"
    [ -d "/www/luci-static/${d%%/*}" ] || need_default=1 ;;
  *)
    need_default=1 ;;
esac

# 清理已卸载主题的残留注册项（保留配置升级后仍会留在 /etc/config/luci）
for name in $(uci -q show luci.themes 2>/dev/null | sed -n 's/^luci\.themes\.\([^=]*\)=.*/\1/p'); do
  base="$(uci -q get "luci.themes.$name" 2>/dev/null || true)"
  case "$base" in
    /luci-static/*)
      d="${base#/luci-static/}"
      if [ ! -d "/www/luci-static/${d%%/*}" ]; then
        uci -q delete "luci.themes.$name"
        changed=1
      fi ;;
  esac
done

if [ "$need_default" = 1 ]; then
  uci -q set luci.themes.__DEF_THEME_NAME__=__DEF_THEME_BASE__
  uci -q set luci.main.mediaurlbase=__DEF_THEME_BASE__
  changed=1
fi
[ "$changed" = 1 ] && uci -q commit luci
exit 0
EOF
sed -i "s|__DEF_THEME_NAME__|${DEF_THEME_NAME}|g; s|__DEF_THEME_BASE__|${DEF_THEME_BASE}|g" files/etc/uci-defaults/97-luci-theme-default
chmod +x files/etc/uci-defaults/97-luci-theme-default
echo "✅ uci-defaults 默认主题兜底 -> $DEF_THEME_NAME ($DEF_THEME_BASE)"

# ================================================================
# 编译期杂项：WiFi / 版本信息
# ================================================================

# ---- 4. WiFi 首次开机默认启用 ----
# 上游 ucode detect 脚本 mac80211.uc 生成 /etc/config/wireless：
#   - lyq1996/rtl9617c-openwrt (refactor)：disabled='${defaults ? 0 : 1}'，
#     本仓库 board.d/04_wireless 只设国家码 CN、无默认 SSID，defaults 为空
#     -> disabled=1，首次开机 WiFi 不启动。
#   - crysister/rtl9617c-immortalwrt (master)：已是 disabled='0'（无需改）。
# 编译期统一改成 '0'：全新配置首次开机即带出启用的 AP，跟源码无关。
DETECT_UC="package/network/config/wifi-scripts/files/lib/wifi/mac80211.uc"
if [ -f "$DETECT_UC" ]; then
  if grep -qF "disabled='\${defaults ? 0 : 1}'" "$DETECT_UC"; then
    sed -i "s/disabled='\${defaults ? 0 : 1}'/disabled='0'/" "$DETECT_UC"
    echo "✅ WiFi 首次开机启用：$DETECT_UC disabled -> 0"
  else
    echo "✅ WiFi 首次开机启用：$DETECT_UC 已是 disabled=0，无需修改"
  fi
else
  echo "::warning::未找到 $DETECT_UC，跳过编译期 WiFi 启用补丁"
fi

# ---- 5. 固件版本信息：只追加构建时间----
[ -z "$FW_BUILD_TIME" ] && FW_BUILD_TIME="$(TZ="${TZ:-Asia/Shanghai}" date '+%m-%d')"
VER_CODE="$(sed -n 's/^CONFIG_VERSION_CODE="\(.*\)"$/\1/p' .config 2>/dev/null || true)"
if [ -n "$VER_CODE" ]; then
  DESC_BODY='%D %V %C'
else
  DESC_BODY='%D %V'
fi
[ -z "$FW_DESC_SUFFIX" ] && FW_DESC_SUFFIX="· ${FW_BUILD_TIME}"

FW_DESC_LINE="DISTRIB_DESCRIPTION='${DESC_BODY} ${FW_DESC_SUFFIX}'"
OSREL_LINE="OPENWRT_RELEASE=\"${DESC_BODY} ${FW_DESC_SUFFIX}\""
export FW_DESC_LINE OSREL_LINE

RELEASE_TPL="package/base-files/files/etc/openwrt_release"
OSREL_TPL="package/base-files/files/usr/lib/os-release"

if [ -f "$RELEASE_TPL" ]; then
  replace_line "$RELEASE_TPL" '^DISTRIB_DESCRIPTION=.*' "$FW_DESC_LINE"
  echo "✅ 固件版本 -> $FW_DESC_LINE"
else
  echo "::warning::未找到 $RELEASE_TPL，固件版本不带构建信息"
fi
if [ -f "$OSREL_TPL" ]; then
  replace_line "$OSREL_TPL" '^OPENWRT_RELEASE=.*' "$OSREL_LINE"
  echo "✅ os-release 已同步"
fi

echo "🎉 diy-part2.sh 完成 (hostname=${HOSTNAME_MODEL:-?})"
