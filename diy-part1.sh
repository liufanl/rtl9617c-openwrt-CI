#!/bin/bash
# diy-part1.sh —— 源码准备阶段：注入 feed + 打补丁 + 注入外部包
#
# 运行时机（两段式）：
#   1) --feeds-only：feeds update/install 之前，只往 feeds.conf.default 注入自定义 feed
#   2) 不带参数：feeds install 之后、defconfig 之前，做 ttyd 补丁 + 插件注入
#
# 由 workflow 的 plugins 输入注入 DIY_PLUGINS，取值：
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
# 【覆盖策略】本脚本中的 inject_luci_pkg / inject_packages_pkg 为强制覆盖模式：
#   同名包会删除旧 feed 目录/符号链接后重新注入，PLUGINS/BACKENDS 及显式注入项
#   会覆盖上游 feed 中的同名包。
# ================================================================

set -u

FEEDS_ONLY=0
[ "${1:-}" = "--feeds-only" ] && FEEDS_ONLY=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ================================================================
# 第零部分：feed 清单注入（--feeds-only 或完整模式都会先执行）
# ================================================================
FEEDS_CONF="feeds.conf.default"

# ===== 自定义 feed 清单（type|name|url）=====
# type 支持 src-git / src-git-full / src-link；name 唯一；url 后可跟 ;branch
# 可以用 # 注释掉：# 在行首（前面只有空白）时整行忽略；
#                   行尾注释从 # 到行尾忽略，前面的元素正常入数组。
CUSTOM_FEEDS=(
  #"src-git|passwall_packages|https://github.com/Openwrt-Passwall/openwrt-passwall-packages.git;main"
  #"src-git|passwall2|https://github.com/Openwrt-Passwall/openwrt-passwall2.git;main"
  "src-git|helloworld|https://github.com/fw876/helloworld.git;dev"
  "src-git|gecoosac|https://github.com/laipeng668/luci-app-gecoosac.git;main"
)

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

# 删除自带源里的 video feed，防止 Qt5 递归依赖报错
sed -i '/src-git video/d' "$FEEDS_CONF"

if [ "$FEEDS_ONLY" -eq 1 ]; then
  echo "feeds-only 模式完成"
  exit 0
fi

# ================================================================
# 以下为完整模式：feeds install 之后执行
# ================================================================
MODE="${DIY_PLUGINS:-none}"

echo "=========================================="
echo "拉取可选插件 (diy-part1.sh): ${MODE}"
echo "=========================================="

# ================================================================
# 第一部分：通用函数
# ================================================================

clone() {
  local url="$1" dir="$2" br="$3"
  if [ -n "$br" ]; then
    git clone --depth 1 -b "$br" "$url" "$dir" >/dev/null 2>&1
  else
    git clone --depth 1 "$url" "$dir" >/dev/null 2>&1
  fi
}

pkg_present() { find package -maxdepth 6 \( -type d -o -type l \) -name "$1" 2>/dev/null | grep -q .; }

# 【强制覆盖】拷包进 luci feed 并建符号链接，同名包会被覆盖
# $1=含 Makefile 的源目录  $2=包名  $3=feed 内目录（默认 feeds/luci/extra）
inject_luci_pkg() {
  local src="$1" name="$2" feed_dir="${3:-feeds/luci/extra}"
  [ -f "$src/Makefile" ] || { echo "::warning::$name 无 Makefile，跳过"; return 0; }
  mkdir -p "$feed_dir" package/feeds/luci
  rm -rf "package/custom/$name" "$feed_dir/$name" "package/feeds/luci/$name"
  cp -r "$src" "$feed_dir/$name"
  ln -sfn "../../../$feed_dir/$name" "package/feeds/luci/$name"
  echo "✅ 已覆盖注入 $name -> $feed_dir/$name (+ luci feed 符号链接)"
}

# 【强制覆盖】拷包进 packages feed 并建符号链接，同名包会被覆盖
# $1=含 Makefile 的源目录  $2=包名  $3=feed 内子目录（如 net）
inject_packages_pkg() {
  local src="$1" name="$2" feed_dir="feeds/packages/$3"
  [ -f "$src/Makefile" ] || {
    echo "::warning::$name 源文件缺失，跳过（apk install 可能报 no such package）"
    return 0
  }
  mkdir -p "$feed_dir" package/feeds/packages
  rm -rf "package/custom/$name" "$feed_dir/$name" "package/feeds/packages/$name"
  cp -r "$src" "$feed_dir/$name"
  ln -sfn "../../../$feed_dir/$name" "package/feeds/packages/$name"
  if [ -f "package/feeds/packages/$name/Makefile" ]; then
    echo "✅ 已覆盖注入 $name: $feed_dir + package 符号链接"
  else
    echo "::error::$name 符号链接无效，依赖将缺失"
  fi
}

# ---- 1.7 修复 helloworld/shadowsocks-rust 静态 libstd（绕过 libstd-rust 依赖）----
SS_RUST_MK=$(find feeds/helloworld -path '*/shadowsocks-rust/Makefile' 2>/dev/null | head -1)
if [ -n "$SS_RUST_MK" ]; then
  sed -i '/^include \$(INCLUDE_DIR)\/package.mk/i RUST_PREFER_DYNAMIC:=0' "$SS_RUST_MK"
  echo "✅ 已为 helloworld/shadowsocks-rust 启用静态 libstd 链接: $SS_RUST_MK"
else
  echo "未找到 helloworld/shadowsocks-rust Makefile，跳过静态链接修复"
fi

# ================================================================
# 第二部分：始终层（与 MODE 无关，三档都执行）
# ================================================================

# ---- 2.1 ttyd 修复：libwebsockets 5.1.0 下启动后立即退出 ----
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

# ---- 2.2 XxStyle 主题 4 件套（强制覆盖）----
XXSTYLE_PKGS="luci-theme-xxstyle luci-app-xxstyle xxstyle-data xxstyle-stun"
XX_FEED_DIR="feeds/luci/xxstyle-suite"
xxtmp="$(mktemp -d)/xxstyle"
if clone "https://github.com/xxosdev/luci-theme-xxstyle" "$xxtmp" "main" && [ -d "$xxtmp/packages" ]; then
  for p in $XXSTYLE_PKGS; do
    inject_luci_pkg "$xxtmp/packages/$p" "$p" "$XX_FEED_DIR"
  done
else
  echo "::warning::XxStyle 套件拉取失败，固件将不含 xxstyle 主题"
fi
rm -rf "$xxtmp"

# ---- 2.3 IPTV v2 依赖（强制覆盖）----
IPTV_SRC="$(mktemp -d)/packages"
if clone "https://github.com/immortalwrt/packages" "$IPTV_SRC" "master"; then
  for p in msd_lite rtp2httpd; do
    src=""
    for cand in "$IPTV_SRC/net/$p" "$IPTV_SRC/packages/net/$p"; do
      [ -f "$cand/Makefile" ] && { src="$cand"; break; }
    done
    inject_packages_pkg "$src" "$p" "net"
  done
else
  echo "::warning::IPTV 依赖源拉取失败，固件将缺 msd_lite/rtp2httpd"
fi
rm -rf "$IPTV_SRC"

# ---- 2.4 ZMesh 跨厂商 Mesh 套件（luci + packages feed，始终层）----
# xxosdev/zmesh：luci-app-zmesh 前端（luci feed）+ zmesh/ 目录下的单 Makefile
#   定义 zmeshd-ir / zmeshd / zmesh-ctl / zmesh-mod-* 共 10 个包（packages feed）；
#   luci-app-zmesh 的 LUCI_DEPENDS:=+luci-base +rpcd-mod-ucode +zmeshd +zmesh-ctl，
#   zmeshd 又 DEPENDS:=+ip-bridge +zmeshd-ir，依赖链上游自带，只需注入这三个目录。
# xxosdev/zmesh-agent：zmesh-agent 受控端微代理（packages feed），纯 C11 零外部库依赖；
#   与本机 zmeshd 运行时自动互斥（controller 角色下 agent 退让），可同时编译进固件。
ZM_LUCI_OK=0
ZM_PKG_OK=0
ZM_AGENT_OK=0
[ -f "package/feeds/luci/luci-app-zmesh/Makefile" ] && ZM_LUCI_OK=1
[ -f "package/feeds/packages/zmesh/Makefile" ] && ZM_PKG_OK=1
[ -f "package/feeds/packages/zmesh-agent/Makefile" ] && ZM_AGENT_OK=1
if [ "$ZM_LUCI_OK" -eq 0 ] || [ "$ZM_PKG_OK" -eq 0 ]; then
  zmtmp="$(mktemp -d)/zmesh"
  if clone "https://github.com/xxosdev/zmesh" "$zmtmp" "main"; then
    inject_luci_pkg "$zmtmp/luci-app-zmesh" "luci-app-zmesh" "feeds/luci/zmesh-suite"
    inject_packages_pkg "$zmtmp/zmesh" "zmesh" "net"
  else
    echo "::warning::zmesh 拉取失败，固件将不含 zmeshd/luci-app-zmesh"
  fi
else
  echo "跳过 zmesh：luci-app-zmesh + zmesh 符号链接已就绪"
fi
if [ "$ZM_AGENT_OK" -eq 0 ]; then
  zamt="$(mktemp -d)/zmesh-agent"
  if clone "https://github.com/xxosdev/zmesh-agent" "$zamt" "main"; then
    inject_packages_pkg "$zamt/zmesh-agent" "zmesh-agent" "net"
  else
    echo "::warning::zmesh-agent 拉取失败，固件将不含 zmesh-agent"
  fi
else
  echo "跳过 zmesh-agent：zmesh-agent 符号链接已就绪"
fi

# ================================================================
# 第三部分：模式分流
# ================================================================
if [ "$MODE" = "none" ] || [ -z "$MODE" ]; then
  echo "none 模式：仅注入 xxstyle 主题套件 + IPTV 依赖 + ZMesh 套件，不拉任何可选插件"
  exit 0
fi

# ================================================================
# 第四部分：common / all 层
# ================================================================

# ---- 4.1 KMS（vlmcsd）—— common / all（强制覆盖）----
case "$MODE" in
  common|all)
    vltmp="$(mktemp -d)/vlmcsd"
    if clone "https://github.com/immortalwrt/luci" "$vltmp/luci" "master"; then
      inject_luci_pkg "$vltmp/luci/applications/luci-app-vlmcsd" luci-app-vlmcsd
    fi
    if clone "https://github.com/immortalwrt/packages" "$vltmp/pkgs" "master"; then
      inject_packages_pkg "$vltmp/pkgs/net/vlmcsd" vlmcsd net
    fi
    rm -rf "$vltmp"
    ;;
esac

# ---- 4.2 lumen —— common / all（强制覆盖）----
case "$MODE" in
  common|all)
    lmtmp="$(mktemp -d)/lumen"
    if clone "https://github.com/xxosdev/luci-app-lumen" "$lmtmp" "main"; then
      inject_luci_pkg "$lmtmp" "luci-app-lumen"
    else
      echo "::warning::luci-app-lumen 拉取失败，跳过"
    fi
    rm -rf "$lmtmp"
    ;;
esac

# ---- 4.4 插件清单：名称|仓库|分支|子目录（可空）----
PLUGINS=(
  # 代理类
  "luci-app-openclash|https://github.com/vernesong/OpenClash|master|luci-app-openclash"
  "luci-app-nikki|https://github.com/nikkinikki-org/OpenWrt-nikki|main|luci-app-nikki"
  "luci-app-easytier|https://github.com/EasyTier/luci-app-easytier|main|luci-app-easytier"
  # 其他
  "luci-app-mosdns|https://github.com/sbwml/luci-app-mosdns|v5|luci-app-mosdns"
  "luci-app-smartdns|https://github.com/pymumu/luci-app-smartdns|master|"
  "luci-app-tailscale|https://github.com/asvow/luci-app-tailscale|main|"
  "luci-app-openlist2|https://github.com/sbwml/luci-app-openlist2|main|luci-app-openlist2"
  "luci-app-lucky|https://github.com/sirpdboy/luci-app-lucky|main|luci-app-lucky"
  "luci-app-owq-wol|https://github.com/isalikai/luci-app-owq-wol|main|"
  "luci-app-watchdog|https://github.com/sirpdboy/luci-app-watchdog|main|luci-app-watchdog"
  "luci-app-taskplan|https://github.com/sirpdboy/luci-app-taskplan|main|luci-app-taskplan"
  "luci-app-ddns-go|https://github.com/xxosdev/luci-app-ddns-go|main|luci-app-ddns-go"
  "luci-app-adguardhome|https://github.com/JaneCCP/luci-app-adguardhome|master|"
)

case "$MODE" in
  common) ENABLED="luci-app-lucky" ;;
  all)
    ENABLED=""
    for entry in "${PLUGINS[@]}"; do
      IFS='|' read -r name _ <<< "$entry"
      ENABLED="$ENABLED $name"
    done
    ;;
  *) ENABLED="$MODE" ;;   # 自定义包名模式
esac

add_plugin() {
  local name="$1" url="$2" br="$3" sub="$4"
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

for entry in "${PLUGINS[@]}"; do
  IFS='|' read -r name url br sub <<< "$entry"
  [ -z "$name" ] && continue
  case " $ENABLED " in
    *" $name "*) add_plugin "$name" "$url" "$br" "$sub" ;;
  esac
done
for entry in "${PLUGINS[@]}"; do
  IFS='|' read -r name url br sub <<< "$entry"
  [ -z "$name" ] && continue
  case " $ENABLED " in
    *" $name "*) add_plugin "$name" "$url" "$br" "$sub" ;;
  esac
done

# ---- luci-app-adguardhome: 确保 init 脚本有执行权限 ----
ADG_DIR="feeds/luci/extra/luci-app-adguardhome"
if [ -d "$ADG_DIR" ]; then
  find "$ADG_DIR" -type f -path '*/etc/init.d/*' -exec chmod 0755 {} + 2>/dev/null || true
  echo "✅ 已修正 luci-app-adguardhome init 脚本执行权限"
fi


# ---- 4.5 monorepo 后端依赖（packages feed，表驱动，强制覆盖）----
BACKENDS=(
  "luci-app-lucky|https://github.com/sirpdboy/luci-app-lucky|main|lucky:net"
  "luci-app-watchdog|https://github.com/sirpdboy/luci-app-watchdog|main|watchdog:net"
  "luci-app-nikki|https://github.com/nikkinikki-org/OpenWrt-nikki|main|nikki:net mihomo-meta:net"
  "luci-app-ddns-go|https://github.com/xxosdev/luci-app-ddns-go|main|ddns-go:net"
)

inject_backends() {
  local front="$1" url="$2" br="$3" list="$4"
  local tmp; tmp="$(mktemp -d)/be"
  if ! clone "$url" "$tmp" "$br"; then
    echo "::warning::$front 后端仓库拉取失败，编译可能缺依赖"
    return 0
  fi

  local sub src cand p item
  for item in $list; do
    p="${item%%:*}"
    sub="${item#*:}"
    [ "$sub" = "$item" ] && sub="net"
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

inject_all_backends() {
  local entry front url br list
  for entry in "${BACKENDS[@]}"; do
    IFS='|' read -r front url br list <<< "$entry"
    [ -z "$front" ] && continue
    case " $ENABLED " in
      *" $front "*) inject_backends "$front" "$url" "$br" "$list" ;;
    esac
  done
}

inject_all_backends


# ---- 4.6 额外后端包（packages feed，强制覆盖）----
# 名称|仓库|分支|仓库内子目录|feed子目录
EXTRA_PKGS=(
  "3proxy|https://github.com/3proxy/3proxy|master|scripts/openwrt|net"
)

inject_extra_pkgs() {
  local entry name url br sub feed_sub tmp src cand
  for entry in "${EXTRA_PKGS[@]}"; do
    IFS='|' read -r name url br sub feed_sub <<< "$entry"
    [ -z "$name" ] && continue
    tmp="$(mktemp -d)/extra"
    if ! clone "$url" "$tmp" "$br"; then
      echo "::warning::$name 拉取失败，跳过"
      continue
    fi
    src=""
    for cand in "$tmp/$sub" "$tmp/$name" "$tmp/packages/$name"; do
      [ -f "$cand/Makefile" ] && { src="$cand"; break; }
    done
    if [ -z "$src" ]; then
      echo "::warning::$name 未找到 Makefile（sub=$sub），跳过"
      continue
    fi
    inject_packages_pkg "$src" "$name" "${feed_sub:-net}"
  done
}

inject_extra_pkgs


echo "diy-part1.sh 完成"
