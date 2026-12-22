#!/bin/bash
#diy-part1.sh —— 源码准备阶段：打补丁 + 注入外部包,srt-git方式注入feeds.conf.defaul，仓库符合openwrt feed规范
#
#
FEEDS_CONF="feeds.conf.default"

# ===== 自定义 feed 清单（type|name|url）=====
# type 支持 src-git / src-git-full / src-link；name 唯一；url 后可跟 ;branch
CUSTOM_FEEDS=(
  "src-git|passwall_packages|https://github.com/Openwrt-Passwall/openwrt-passwall-packages.git;main"
  "src-git|passwall2|https://github.com/Openwrt-Passwall/openwrt-passwall2.git;main"
)

# ===== 统一注入逻辑 =====
add_feed() {
  local type="$1" name="$2" url="$3"
  # 幂等：按 name 匹配任意 feed 类型，避免重复注入
  if grep -qE "^src-(git|git-full|link)[[:space:]]+${name}([[:space:]]|$)" "$FEEDS_CONF" 2>/dev/null; then
    echo "feed 已存在，跳过: $name"
    return 0
  fi
  echo "${type} ${name} ${url}" >> "$FEEDS_CONF"
  echo "已添加 feed: ${name} -> ${url}"
}

for entry in "${CUSTOM_FEEDS[@]}"; do
  IFS='|' read -r type name url <<< "$entry"
  if [ -z "$type" ] || [ -z "$name" ] || [ -z "$url" ]; then
    echo "::error::feed 清单格式错误: $entry"
    exit 1
  fi
  add_feed "$type" "$name" "$url"
done


# ================================================================
# diy-part1.sh —— 源码准备阶段：打补丁 + 注入外部包，单个地址注入方式，适合仓库不符合openwrt feed规范。
#
# 运行时机：feeds install 之后、defconfig 之前；工作目录 = 源码根目录。
# 由 workflow 的 plugins 输入注入 DIY_PLUGINS，共四种取值：
#   none（默认）   ttyd 补丁 + xxstyle 主题 + IPTV 依赖
#   common        above + KMS(vlmcsd) + lumen + lucky（前端 + 后端）
#   all           above + ddns-go + PLUGINS 表全部插件及其后端依赖
#   <包名列表>     始终层 + 显式指定的插件（空格分隔，如 "luci-app-tailscale"）
#
# 【关键约定】外部包要真正装进固件必须同时满足：
#   1) 拷进已注册 feed 并建 package/feeds/<feed>/<pkg> 符号链接，
#      否则 apk 索引（PACKAGE_SUBDIRS）扫不到 —— package/custom 不在扫描列表；
#   2) configs/*.config 中存在对应的 CONFIG_PACKAGE_<包名>=y。
#   另注：./scripts/feeds install 读的是 feeds update 阶段的旧索引，动态拷入的
#   新包不在其中，会静默跳过、不建符号链接，因此本脚本一律手动 ln。
#
# 脚本分四部分：通用函数 → 始终层 → 模式分流 → common / all 层。
# 后端依赖统一由 BACKENDS 表驱动（见第四部分 4.5），新增后端只需追加一行。
# ================================================================

set -u

# ---------- 全局配置 ----------
MODE="${DIY_PLUGINS:-none}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "=========================================="
echo "拉取可选插件 (diy-part1.sh): ${MODE}"
echo "=========================================="

# ================================================================
# 第一部分：通用函数
# ================================================================

# 浅克隆仓库；$1=url $2=目标目录 $3=分支（可空则用默认分支）
clone() {
  local url="$1" dir="$2" br="$3"
  if [ -n "$br" ]; then
    git clone --depth 1 -b "$br" "$url" "$dir" >/dev/null 2>&1
  else
    git clone --depth 1 "$url" "$dir" >/dev/null 2>&1
  fi
}

# 源码树中是否已存在同名包；同时识别实体目录与 feeds install 建的符号链接
pkg_present() { find package -maxdepth 6 \( -type d -o -type l \) -name "$1" 2>/dev/null | grep -q .; }

# 【luci feed 模式】拷包进 luci feed 并建符号链接，使其进入 apk 索引
# $1=含 Makefile 的源目录  $2=包名  $3=feed 内目录（默认 feeds/luci/extra）
inject_luci_pkg() {
  local src="$1" name="$2" feed_dir="${3:-feeds/luci/extra}"
  if [ -f "package/feeds/luci/$name/Makefile" ]; then
    echo "跳过 $name：luci feed 符号链接已就绪"
    return 0
  fi
  [ -f "$src/Makefile" ] || { echo "::warning::$name 无 Makefile，跳过"; return 0; }
  mkdir -p "$feed_dir" package/feeds/luci
  rm -rf "package/custom/$name"   # 清理旧缓存里错误注入的副本，避免同名包重复
  [ -d "$feed_dir/$name" ] || cp -r "$src" "$feed_dir/$name"
  ln -sfn "../../../$feed_dir/$name" "package/feeds/luci/$name"
  echo "✅ $name -> $feed_dir/$name (+ luci feed 符号链接)"
}

# 【packages feed 模式】拷包进 packages feed 并建符号链接
# $1=含 Makefile 的源目录  $2=包名  $3=feed 内子目录（如 net）
inject_packages_pkg() {
  local src="$1" name="$2" feed_dir="feeds/packages/$3"
  if [ -d "$feed_dir/$name" ] && [ -e "package/feeds/packages/$name" ]; then
    echo "跳过 $name：packages feed 目录与符号链接均已就绪"
    return 0
  fi
  [ -f "$src/Makefile" ] || {
    echo "::warning::$name 源文件缺失，跳过（apk install 可能报 no such package）"
    return 0
  }
  mkdir -p "$feed_dir" package/feeds/packages
  rm -rf "package/custom/$name"   # 清理旧缓存里错误注入的副本，避免同名包重复
  [ -d "$feed_dir/$name" ] || cp -r "$src" "$feed_dir/$name"
  ln -sfn "../../../$feed_dir/$name" "package/feeds/packages/$name"
  if [ -f "package/feeds/packages/$name/Makefile" ]; then
    echo "✅ $name: $feed_dir + package 符号链接就绪"
  else
    echo "::error::$name 符号链接无效，依赖将缺失"
  fi
}

# ================================================================
# 第二部分：始终层（与 MODE 无关，三档都执行）
# ================================================================

# ---- 2.1 ttyd 修复：libwebsockets 5.1.0 下启动后立即退出 ----
# 两套源码 feed 锁定的 packages 提交里 ttyd 仍是 1.7.7-r1，搭配 libwebsockets
# 5.1.0 时会打印 "Listening on port: 7681" 后立即退出（openwrt/packages#31418），
# LuCI 终端因此提示连接被拒绝。这里按上游修复补丁并提升 PKG_RELEASE；
# 若后续 feed 已自带修复则跳过。
TTYD_FIX_PATCH="$SCRIPT_DIR/scripts/ttyd/110-run-libuv-loop-directly.patch"
if [ -f "$TTYD_FIX_PATCH" ]; then
  for ttyd_dir in $(find feeds -maxdepth 4 -type d -name ttyd 2>/dev/null); do
    [ -f "$ttyd_dir/Makefile" ] || continue
    grep -q '^PKG_NAME:=ttyd$' "$ttyd_dir/Makefile" || continue
    if [ -f "$ttyd_dir/patches/110-run-libuv-loop-directly.patch" ]; then
      echo "跳过 ttyd 修复：feed 已自带补丁 ($ttyd_dir)"
      continue
    fi
    grep -q '^PKG_VERSION:=1\.7\.7$' "$ttyd_dir/Makefile" || continue
    grep -q '^PKG_RELEASE:=1$' "$ttyd_dir/Makefile" || continue
    mkdir -p "$ttyd_dir/patches"
    cp "$TTYD_FIX_PATCH" "$ttyd_dir/patches/110-run-libuv-loop-directly.patch"
    sed -i 's/^PKG_RELEASE:=1$/PKG_RELEASE:=2/' "$ttyd_dir/Makefile"
    echo "✅ ttyd 已打 libwebsockets 5.1 修复补丁 -> $ttyd_dir"
  done
fi

# ---- 2.2 XxStyle 主题 4 件套（luci feed）----
# xxosdev/luci-theme-xxstyle v1.3.1，别人 PT1570 固件同款；默认主题切换由
# diy-part2.sh 的 97-luci-theme-default 负责。
XXSTYLE_PKGS="luci-theme-xxstyle luci-app-xxstyle xxstyle-data xxstyle-stun"
XX_FEED_DIR="feeds/luci/xxstyle-suite"
need_xxstyle=0
for p in $XXSTYLE_PKGS; do [ -f "package/feeds/luci/$p/Makefile" ] || need_xxstyle=1; done
if [ "$need_xxstyle" -eq 1 ]; then
  xxtmp="$(mktemp -d)/xxstyle"
  if clone "https://github.com/xxosdev/luci-theme-xxstyle" "$xxtmp" "main" && [ -d "$xxtmp/packages" ]; then
    for p in $XXSTYLE_PKGS; do
      inject_luci_pkg "$xxtmp/packages/$p" "$p" "$XX_FEED_DIR"
    done
  else
    echo "::warning::XxStyle 套件拉取失败，固件将不含 xxstyle 主题"
  fi
else
  echo "XxStyle 4 件套 luci feed 符号链接已齐全，跳过拉取"
fi

# ---- 2.3 IPTV v2 依赖（packages feed）----
# luci-app-rtl9617c-iptv-v2 在 common.config 始终层勾选，其依赖 msd_lite /
# rtp2httpd 只存在于 ImmortalWrt 的 packages feed；lyq1996 源锁定的是 OpenWrt
# 官方 packages（不含这两个包），defconfig 会静默丢弃缺失依赖，直到 apk install
# 才报 "no such package" 使编译失败。ImmortalWrt 源自带，靠 pkg_present 跳过。
IPTV_SRC=""
for p in msd_lite rtp2httpd; do
  if [ -d "feeds/packages/net/$p" ] && [ -e "package/feeds/packages/$p" ]; then
    echo "跳过 $p：packages feed 目录与符号链接均已就绪"
    continue
  fi
  # 两个包都在同一上游仓库，只需 clone 一次
  if [ -z "$IPTV_SRC" ]; then
    IPTV_SRC="$(mktemp -d)/packages"
    clone "https://github.com/immortalwrt/packages" "$IPTV_SRC" "master" \
      || echo "::warning::IPTV 依赖源拉取失败，固件将缺 msd_lite/rtp2httpd"
  fi
  src=""
  for cand in "$IPTV_SRC/net/$p" "$IPTV_SRC/packages/net/$p"; do
    [ -f "$cand/Makefile" ] && { src="$cand"; break; }
  done
  inject_packages_pkg "$src" "$p" "net"
done

# ================================================================
# 第三部分：模式分流
# ================================================================
if [ "$MODE" = "none" ] || [ -z "$MODE" ]; then
  echo "none 模式：仅注入 xxstyle 主题套件 + IPTV 依赖，不拉任何可选插件"
  exit 0
fi

# ================================================================
# 第四部分：common / all 层
# ================================================================

# ---- 4.1 KMS（vlmcsd）—— common / all ----
# lyq 源的 openwrt feed 不带，从 immortalwrt 官方源补齐前后端。
# 前端进 luci feed、后端进 packages feed； ImmortalWrt 源自带则跳过。
case "$MODE" in
  common|all)
    if ! pkg_present luci-app-vlmcsd || ! pkg_present vlmcsd; then
      vltmp="$(mktemp -d)/vlmcsd"
      if clone "https://github.com/immortalwrt/luci" "$vltmp/luci" "master"; then
        inject_luci_pkg "$vltmp/luci/applications/luci-app-vlmcsd" luci-app-vlmcsd
      fi
      if clone "https://github.com/immortalwrt/packages" "$vltmp/pkgs" "master"; then
        inject_packages_pkg "$vltmp/pkgs/net/vlmcsd" vlmcsd net
      fi
    fi
    ;;
esac

# ---- 4.2 lumen —— common / all ----
# 与 xxstyle 同走 luci feed，不能放 package/custom。
case "$MODE" in
  common|all)
    if [ ! -f "package/feeds/luci/luci-app-lumen/Makefile" ]; then
      lmtmp="$(mktemp -d)/lumen"
      if clone "https://github.com/xxosdev/luci-app-lumen" "$lmtmp" "main"; then
        inject_luci_pkg "$lmtmp" "luci-app-lumen"
      else
        echo "::warning::luci-app-lumen 拉取失败，跳过"
      fi
    fi
    ;;
esac

# ---- 4.4 插件清单：名称|仓库|分支|子目录（可空）----
# all 模式全量启用；common 模式只拉 lucky；自定义包名模式只拉显式列出的包。
PLUGINS="
luci-app-openclash|https://github.com/vernesong/OpenClash|master|luci-app-openclash
luci-app-mosdns|https://github.com/sbwml/luci-app-mosdns|v5|luci-app-mosdns
luci-app-smartdns|https://github.com/pymumu/luci-app-smartdns|master|
luci-app-tailscale|https://github.com/asvow/luci-app-tailscale|main|
luci-app-openlist2|https://github.com/sbwml/luci-app-openlist2|main|luci-app-openlist2
luci-app-lucky|https://github.com/sirpdboy/luci-app-lucky|main|luci-app-lucky
luci-app-owq-wol|https://github.com/isalikai/luci-app-owq-wol|main|
luci-app-watchdog|https://github.com/sirpdboy/luci-app-watchdog|main|luci-app-watchdog
luci-app-taskplan|https://github.com/sirpdboy/luci-app-taskplan|main|luci-app-taskplan
luci-app-easytier|https://github.com/EasyTier/luci-app-easytier|main|luci-app-easytier
luci-app-nikki|https://github.com/nikkinikki-org/OpenWrt-nikki|main|luci-app-nikki
luci-app-ddns-go|https://github.com/xxosdev/luci-app-ddns-go|main|luci-app-ddns-go
"

case "$MODE" in
  common) ENABLED="luci-app-lucky" ;;
  all)    ENABLED=$(printf '%s\n' "$PLUGINS" | cut -d'|' -f1 | tr '\n' ' ') ;;
  *)      ENABLED="$MODE" ;;   # 自定义包名模式
esac

# 插件表全是 luci-app-* 前端，统一注入 luci feed（源码树已有同名包则 inject 内部跳过）
add_plugin() {
  local name="$1" url="$2" br="$3" sub="$4"
  if [ -f "package/feeds/luci/$name/Makefile" ] || pkg_present "$name"; then
    echo "跳过 $name：源码树已存在同名包"
    return 0
  fi
  local tmp src=""
  tmp="$(mktemp -d)/src"
  if ! clone "$url" "$tmp" "$br"; then
    echo "::warning::$name 拉取失败，跳过"
    return 0
  fi
  if [ -n "$sub" ] && [ -f "$tmp/$sub/Makefile" ]; then
    src="$tmp/$sub"
  elif [ -f "$tmp/$name/Makefile" ]; then
    src="$tmp/$name"
  elif [ -f "$tmp/Makefile" ]; then
    src="$tmp"
  fi
  if [ -z "$src" ]; then
    echo "::warning::$name 未找到 Makefile，跳过"
    return 0
  fi
  inject_luci_pkg "$src" "$name"
}

while IFS='|' read -r name url br sub; do
  [ -z "$name" ] && continue
  case " $ENABLED " in
    *" $name "*) add_plugin "$name" "$url" "$br" "$sub" ;;
  esac
done <<EOF
$PLUGINS
EOF

# ---- 4.5 monorepo 后端依赖（packages feed，表驱动）----
# 前端包名|后端仓库|分支|"包名:feed子目录 包名:子目录 ..."
# 说明：
#   - 字段 4 用空格分隔多个后端，支持一对多（如 nikki -> nikki + mihomo-meta）；
#   - 每个后端写 包名:子目录，子目录缺省回退 net；
#   - 后端仓库可与前端仓库不同（如 lucky 前后端同仓库，但表里独立记录）；
#   - 只要某个前端被 ENABLED 命中，就拉取其全部后端。
BACKENDS="
luci-app-lucky|https://github.com/sirpdboy/luci-app-lucky|main|lucky:net
luci-app-watchdog|https://github.com/sirpdboy/luci-app-watchdog|main|watchdog:net
luci-app-nikki|https://github.com/nikkinikki-org/OpenWrt-nikki|main|nikki:net mihomo-meta:net
luci-app-ddns-go|https://github.com/xxosdev/luci-app-ddns-go|main|ddns-go:net
"

# 注入一个前端的全部后端依赖
# $1=前端包名 $2=仓库 $3=分支 $4=后端清单（空格分隔的 包名:子目录）
inject_backends() {
  local front="$1" url="$2" br="$3" list="$4"
  # 全部后端已就绪则整段跳过，避免无谓克隆
  local need=0 item p
  for item in $list; do
    p="${item%%:*}"
    pkg_present "$p" || need=1
  done
  if [ "$need" -eq 0 ]; then
    echo "跳过 $front 后端：均已存在"
    return 0
  fi

  local tmp; tmp="$(mktemp -d)/be"
  if ! clone "$url" "$tmp" "$br"; then
    echo "::warning::$front 后端仓库拉取失败，编译可能缺依赖"
    return 0
  fi

  local sub src cand
  for item in $list; do
    p="${item%%:*}"
    sub="${item#*:}"
    [ "$sub" = "$item" ] && sub="net"   # 未写 :子目录 则回退 net
    # 幂等：该后端已就绪则跳过
    if [ -d "feeds/packages/$sub/$p" ] && [ -e "package/feeds/packages/$p" ]; then
      echo "跳过 $p：packages feed 目录与符号链接均已就绪"
      continue
    fi
    src=""
    for cand in "$tmp/$p" "$tmp/packages/$p" "$tmp/$sub/$p"; do
      [ -f "$cand/Makefile" ] && { src="$cand"; break; }
    done
    if [ -z "$src" ]; then
      echo "::warning::$front 的后端 $p 未找到 Makefile，跳过"
      continue
    fi
    inject_packages_pkg "$src" "$p" "$sub"
  done
}

# 按 ENABLED 遍历 BACKENDS 表
inject_all_backends() {
  local front url br list
  while IFS='|' read -r front url br list; do
    [ -z "$front" ] && continue
    case " $ENABLED " in
      *" $front "*) inject_backends "$front" "$url" "$br" "$list" ;;
    esac
  done <<EOF
$BACKENDS
EOF
}

inject_all_backends

echo "diy-part1.sh 完成"
