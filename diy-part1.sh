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

inject_luci_pkg() {
  local src="$1" name="$2" feed_dir="${3:-feeds/luci/extra}"
  if [ -f "package/feeds/luci/$name/Makefile" ]; then
    echo "跳过 $name：luci feed 符号链接已就绪"
    return 0
  fi
  [ -f "$src/Makefile" ] || { echo "::warning::$name 无 Makefile，跳过"; return 0; }
  mkdir -p "$feed_dir" package/feeds/luci
  rm -rf "package/custom/$name"
  [ -d "$feed_dir/$name" ] || cp -r "$src" "$feed_dir/$name"
  ln -sfn "../../../$feed_dir/$name" "package/feeds/luci/$name"
  echo "✅ $name -> $feed_dir/$name (+ luci feed 符号链接)"
}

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
  rm -rf "package/custom/$name"
  [ -d "$feed_dir/$name" ] || cp -r "$src" "$feed_dir/$name"
  ln -sfn "../../../$feed_dir/$name" "package/feeds/packages/$name"
  if [ -f "package/feeds/packages/$name/Makefile" ]; then
    echo "✅ $name: $feed_dir + package 符号链接就绪"
  else
    echo "::error::$name 符号链接无效，依赖将缺失"
  fi
}

# ---- 1.4 禁用 qos v1 + 打断 FTTR 递归依赖 ----
# QOS_V1_MK=$(find feeds/rtl9617c -path '*luci-app-rtl9617c-qos/Makefile' 2>/dev/null | head -1)
# if [ -n "$QOS_V1_MK" ]; then
#   mv "$QOS_V1_MK" "${QOS_V1_MK}.disabled"
#   echo "✅ 已禁用 qos v1 Makefile: $QOS_V1_MK"
# fi
#
# # 按包定义符号定位 openwrt-fttr 的 Makefile
# FTTR_MKS=$(grep -rl 'define Package/openwrt-fttr' feeds package 2>/dev/null)
# if [ -n "$FTTR_MKS" ]; then
#   for mk in $FTTR_MKS; do
#     mv "$mk" "${mk}.disabled"
#     echo "✅ 已禁用 openwrt-fttr Makefile: $mk"
#   done
# else
#   echo "::warning::未找到 define Package/openwrt-fttr 的 Makefile"
# fi


# ---- 1.5 修复 helloworld/dns2tcp 哈希不匹配（git 打包哈希不稳定）----
# DNS2TCP_MK=$(find feeds/helloworld -path '*/dns2tcp/Makefile' 2>/dev/null | head -1)
# if [ -n "$DNS2TCP_MK" ]; then
#   sed -i 's/^PKG_HASH:=.*/PKG_HASH:=skip/; s/^PKG_MIRROR_HASH:=.*/PKG_MIRROR_HASH:=skip/' "$DNS2TCP_MK"
#   echo "✅ 已跳过 dns2tcp 哈希校验: $DNS2TCP_MK"
# else
#   echo "未找到 helloworld/dns2tcp Makefile，跳过哈希修复"
# fi

# ---- 1.6 修复 helloworld/lua-neturl 的 APK 版本格式 ----
# LUA_NETURL_MK=$(find feeds/helloworld -path '*/lua-neturl/Makefile' 2>/dev/null | head -1)
# if [ -n "$LUA_NETURL_MK" ]; then
#   # 把 PKG_VERSION:=1.1-1 改成 PKG_VERSION:=1.1（去掉 -1 后缀）
#   sed -i 's/^PKG_VERSION:=\([0-9.]*\)-[0-9]*$/PKG_VERSION:=\1/' "$LUA_NETURL_MK"
#   echo "✅ 已修复 lua-neturl APK 版本格式: $LUA_NETURL_MK"
#   grep '^PKG_VERSION' "$LUA_NETURL_MK"
# else
#   echo "未找到 helloworld/lua-neturl Makefile，跳过版本修复"
# fi

# ---- 1.7 修复 helloworld/shadowsocks-rust 静态 libstd（绕过 libstd-rust 依赖）----
SS_RUST_MK=$(find feeds/helloworld -path '*/shadowsocks-rust/Makefile' 2>/dev/null | head -1)
if [ -n "$SS_RUST_MK" ]; then
  # 在 include package.mk 之前插入 RUST_PREFER_DYNAMIC:=0
  sed -i '/^include \$(INCLUDE_DIR)\/package.mk/i RUST_PREFER_DYNAMIC:=0' "$SS_RUST_MK"
  echo "✅ 已为 helloworld/shadowsocks-rust 启用静态 libstd 链接: $SS_RUST_MK"
else
  echo "未找到 helloworld/shadowsocks-rust Makefile，跳过静态链接修复"
fi

# ---- 1.8 注入 3proxy（上游 scripts/openwrt/ 自带 OpenWrt 包定义）----
if [ ! -d "package/3proxy" ]; then
  TP_TMP="$(mktemp -d)/3proxy"
  if clone "https://github.com/3proxy/3proxy.git" "$TP_TMP" "master" && [ -d "$TP_TMP/scripts/openwrt" ]; then
    mkdir -p package/3proxy
    cp -r "$TP_TMP/scripts/openwrt/." package/3proxy/
    echo "✅ 已从 3proxy 上游 scripts/openwrt/ 注入 OpenWrt 包定义"
  else
    echo "::warning::3proxy 上游拉取失败或 scripts/openwrt/ 不存在，跳过注入"
  fi
  rm -rf "$TP_TMP"
else
  echo "3proxy 已存在，跳过注入"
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

# ---- 2.2 XxStyle 主题 4 件套（luci feed）----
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
IPTV_SRC=""
for p in msd_lite rtp2httpd; do
  if [ -d "feeds/packages/net/$p" ] && [ -e "package/feeds/packages/$p" ]; then
    echo "跳过 $p：packages feed 目录与符号链接均已就绪"
    continue
  fi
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
# 数组元素，可用 # 注释掉单条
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

for entry in "${PLUGINS[@]}"; do
  IFS='|' read -r name url br sub <<< "$entry"
  [ -z "$name" ] && continue
  case " $ENABLED " in
    *" $name "*) add_plugin "$name" "$url" "$br" "$sub" ;;
  esac
done

# ---- 4.5 monorepo 后端依赖（packages feed，表驱动）----
# 前端包名|后端仓库|分支|"包名:feed子目录 包名:子目录 ..."
# 数组元素，可用 # 注释掉单条
BACKENDS=(
  "luci-app-lucky|https://github.com/sirpdboy/luci-app-lucky|main|lucky:net"
  "luci-app-watchdog|https://github.com/sirpdboy/luci-app-watchdog|main|watchdog:net"
  "luci-app-nikki|https://github.com/nikkinikki-org/OpenWrt-nikki|main|nikki:net mihomo-meta:net"
  "luci-app-ddns-go|https://github.com/xxosdev/luci-app-ddns-go|main|ddns-go:net"
)

inject_backends() {
  local front="$1" url="$2" br="$3" list="$4"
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
    [ "$sub" = "$item" ] && sub="net"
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

echo "diy-part1.sh 完成"
