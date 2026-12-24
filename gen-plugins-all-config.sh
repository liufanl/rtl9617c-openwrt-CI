#!/usr/bin/env bash
# 生成 configs/plugins-all.config
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="$ROOT/configs/plugins-all.config"

# ===== all 层插件清单（每行一个 CONFIG_PACKAGE_xxx=y 的包名）=====
# 来源说明：
#   - PLUGINS 表注入的：nikki openclash easytier ddns-go mosdns smartdns
#                       tailscale openlist2 owq-wol watchdog taskplan
#   - feed 注入的：passwall2（CUSTOM_FEEDS 清单）
#   - 上游 packages feed：pbr
#   - 后端显式勾选（可选，依赖前端 DEPENDS 自动展开时可省略）
ALL_PKGS=(
  # 代理类
  # "luci-app-passwall2"
  # "luci-app-nikki"
  # "luci-app-easytier"
  "luci-app-openclash"
  "luci-app-ssr-plus"
  "libstd-rust"
  "shadowsocks-rust-sslocal"
  "kcptun-client"
  # 其他
  # "luci-app-ddns-go"
  # "luci-app-pbr"
  # "luci-app-mosdns"
  # "luci-app-smartdns"
  # "luci-app-tailscale"
  # "luci-app-openlist2"
  "luci-app-owq-wol"
  "luci-app-watchdog"
  "watchdog"
  "luci-app-taskplan"
  "luci-app-ddns"
  "luci-app-gecoosac"
  "luci-app-adguardhome"
)

{
  echo "# ================================================================"
  echo "# plugins-all.config —— all 层可选插件（自动生成，勿手改）"
  echo "# 生成脚本：scripts/gen-plugins-all.sh"
  echo "# ================================================================"
  echo ""
  for p in "${ALL_PKGS[@]}"; do
    echo "CONFIG_PACKAGE_${p}=y"
  done
} > "$OUT"

echo "已生成 $OUT（${#ALL_PKGS[@]} 项）"
