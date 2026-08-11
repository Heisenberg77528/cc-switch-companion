#!/bin/zsh
set -euo pipefail

script_dir="${0:A:h}"
project_root="${script_dir:h}"
manifest="$project_root/mac-agent/Cargo.toml"
agent="$project_root/mac-agent/target/release/cc-switch-remote-agent"
installer="$script_dir/install_remote_agent_launchd.sh"
command_name="${1:-tailscale}"
label="io.ccswitch.remote-agent"
service="gui/$UID/$label"

if [[ $# -gt 0 ]]; then
  shift
fi

build_agent_if_needed() {
  local source_update
  source_update="$(find "$project_root/mac-agent/src" -type f -newer "$agent" -print -quit 2>/dev/null || true)"
  if [[ ! -x "$agent" || "$manifest" -nt "$agent" || -n "$source_update" ]]; then
    echo "正在构建 Mac Agent..."
    cargo build --release --manifest-path "$manifest"
  fi
}

case "$command_name" in
  tailscale|remote)
    # 常规启动始终复用同一个 LaunchAgent，因此从 LAN 切换时不会产生第二个实例。
    exec "$installer" tailscale "$@"
    ;;
  lan)
    exec "$installer" lan "$@"
    ;;
  check)
    build_agent_if_needed
    exec "$agent" --check-tailscale "$@"
    ;;
  foreground)
    foreground_mode="${1:-}"
    if [[ -z "$foreground_mode" ]]; then
      echo "用法：$0 foreground [tailscale|lan] [Agent 参数...]" >&2
      exit 64
    fi
    shift
    if [[ "$foreground_mode" != "tailscale" && "$foreground_mode" != "lan" ]]; then
      echo "前台模式只支持 tailscale 或 lan。" >&2
      exit 64
    fi
    if /bin/launchctl print "$service" >/dev/null 2>&1; then
      echo "登录自启 Agent 正在运行，不能再启动前台实例。" >&2
      echo "请直接用 '$0 $foreground_mode' 切换受管服务；如确需调试，请先手动 bootout $service。" >&2
      exit 1
    fi
    build_agent_if_needed
    exec "$agent" --access-mode "$foreground_mode" "$@"
    ;;
  *)
    echo "用法：$0 [tailscale|lan|check|foreground] [参数...]" >&2
    echo "  tailscale  安装或平滑切换到 Tailnet HTTPS 自启服务（默认）" >&2
    echo "  lan        安装或平滑切换到局域网自启服务" >&2
    echo "  check      只读检查 Tailscale，不启动或切换 Agent" >&2
    echo "  foreground 显式启动前台调试实例，后接 tailscale 或 lan" >&2
    exit 64
    ;;
esac
