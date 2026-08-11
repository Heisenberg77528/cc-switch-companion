#!/bin/zsh
set -euo pipefail

script_dir="${0:A:h}"
project_root="${script_dir:h}"
program="$0"
manifest="$project_root/mac-agent/Cargo.toml"
built_agent="$project_root/mac-agent/target/release/cc-switch-remote-agent"
mode="${1:-tailscale}"
https_port="443"
tailscale_cli=""
label="io.ccswitch.remote-agent"
launch_agents="$HOME/Library/LaunchAgents"
plist="$launch_agents/$label.plist"
install_dir="$HOME/Library/Application Support/CCSwitchRemote/bin"
agent="$install_dir/cc-switch-remote-agent"
log_dir="$HOME/Library/Logs/CCSwitchRemote"
stdout_log="$log_dir/agent.log"
stderr_log="$log_dir/agent-error.log"
domain="gui/$UID"
service="$domain/$label"

if [[ $# -gt 0 ]]; then
  shift
fi

usage() {
  echo "用法：$program [tailscale|lan] [HTTPS 端口] [--tailscale-https-port 端口] [--tailscale-cli 路径]" >&2
}

if [[ "$mode" != "tailscale" && "$mode" != "lan" ]]; then
  usage
  exit 64
fi

legacy_port_seen=false
tailscale_option_seen=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --tailscale-https-port)
      if [[ $# -lt 2 ]]; then
        echo "--tailscale-https-port 缺少端口值。" >&2
        exit 64
      fi
      https_port="$2"
      tailscale_option_seen=true
      shift 2
      ;;
    --tailscale-https-port=*)
      https_port="${1#*=}"
      tailscale_option_seen=true
      shift
      ;;
    --tailscale-cli)
      if [[ $# -lt 2 ]]; then
        echo "--tailscale-cli 缺少可执行文件路径。" >&2
        exit 64
      fi
      tailscale_cli="$2"
      tailscale_option_seen=true
      shift 2
      ;;
    --tailscale-cli=*)
      tailscale_cli="${1#*=}"
      tailscale_option_seen=true
      shift
      ;;
    [0-9]*)
      if [[ "$legacy_port_seen" == true ]]; then
        echo "只能指定一个 Tailscale HTTPS 端口。" >&2
        exit 64
      fi
      https_port="$1"
      legacy_port_seen=true
      tailscale_option_seen=true
      shift
      ;;
    *)
      echo "不支持的安装参数：$1" >&2
      usage
      echo "需要传入其他 Agent 参数时，请使用 start_remote_agent.sh foreground。" >&2
      exit 64
      ;;
  esac
done

if [[ "$mode" == "lan" && "$tailscale_option_seen" == true ]]; then
  echo "LAN 模式不接受 Tailscale 参数。" >&2
  exit 64
fi
if [[ "$mode" == "tailscale" && ( ! "$https_port" =~ '^[0-9]+$' || "$https_port" -lt 1 || "$https_port" -gt 65535 ) ]]; then
  echo "Tailscale HTTPS 端口必须在 1 到 65535 之间。" >&2
  exit 64
fi
if [[ -n "$tailscale_cli" && ( ! -f "$tailscale_cli" || ! -x "$tailscale_cli" ) ]]; then
  echo "指定的 Tailscale CLI 不存在或不可执行：$tailscale_cli" >&2
  exit 64
fi

# launchd 的 PATH 通常不含 Homebrew。预检时先解析并固定 CLI 绝对路径，确保后台进程
# 不会改选另一个行为不同的 Tailscale App 内部入口。
if [[ "$mode" == "tailscale" && -z "$tailscale_cli" ]]; then
  detected_cli="$(command -v tailscale 2>/dev/null || true)"
  if [[ -f "$detected_cli" && -x "$detected_cli" ]]; then
    tailscale_cli="$detected_cli"
  else
    for candidate in \
      /opt/homebrew/bin/tailscale \
      /usr/local/bin/tailscale \
      /Applications/Tailscale.app/Contents/MacOS/Tailscale; do
      if [[ -f "$candidate" && -x "$candidate" ]]; then
        tailscale_cli="$candidate"
        break
      fi
    done
  fi
fi

echo "正在构建 Mac Agent..."
cargo build --release --manifest-path "$manifest"

tailscale_args=(--tailscale-https-port "$https_port")
public_base_url=""
serve_absent_before=false
if [[ -n "$tailscale_cli" ]]; then
  tailscale_args+=(--tailscale-cli "$tailscale_cli")
fi
if [[ "$mode" == "tailscale" ]]; then
  echo "正在只读检查 Tailscale..."
  tailscale_report="$("$built_agent" --check-tailscale "${tailscale_args[@]}")"
  print -r -- "$tailscale_report"
  public_base_url="$(print -r -- "$tailscale_report" | /usr/bin/awk '/^App URL:/ { sub(/^App URL:[[:space:]]*/, ""); print; exit }')"
  if [[ "$public_base_url" != https://* ]]; then
    echo "无法从 Tailscale 预检结果取得 HTTPS App URL；当前服务未修改。" >&2
    exit 1
  fi
  if [[ "$tailscale_report" == *"HTTPS $https_port: 尚未配置"* ]]; then
    serve_absent_before=true
  fi
fi

mkdir -p "$launch_agents" "$install_dir" "$log_dir"
chmod 700 "$install_dir" "$log_dir"
touch "$stdout_log" "$stderr_log"
chmod 600 "$stdout_log" "$stderr_log"
log_offset="$(/usr/bin/wc -c < "$stdout_log" | /usr/bin/tr -d '[:space:]')"

xml_escape() {
  local value="$1"
  value="${value//&/&amp;}"
  value="${value//</&lt;}"
  value="${value//>/&gt;}"
  value="${value//\"/&quot;}"
  value="${value//\'/&apos;}"
  print -r -- "$value"
}

agent_xml="$(xml_escape "$agent")"
stdout_xml="$(xml_escape "$stdout_log")"
stderr_xml="$(xml_escape "$stderr_log")"
public_base_url_xml="$(xml_escape "$public_base_url")"
transaction_dir="$(mktemp -d "${TMPDIR:-/tmp}/cc-switch-remote-agent.XXXXXX")"
temporary_plist="$transaction_dir/$label.plist"
candidate_agent="$install_dir/.cc-switch-remote-agent.next.$$"
candidate_plist="$launch_agents/.$label.next.$$.plist"
old_plist="$transaction_dir/previous.plist"
old_agent="$transaction_dir/previous-agent"
old_plist_exists=false
old_agent_exists=false
old_service_loaded=false
transaction_started=false
serve_created_this_run=false
serve_cleanup_pending=false

cleanup() {
  local exit_code=$?
  trap - EXIT
  if [[ "$exit_code" -ne 0 ]]; then
    if [[ "$transaction_started" == true ]]; then
      restore_previous_service
    elif [[ "$serve_created_this_run" == true || "$serve_cleanup_pending" == true ]]; then
      remove_new_serve
    fi
  fi
  /bin/rm -rf "$transaction_dir"
  /bin/rm -f "$candidate_agent" "$candidate_plist"
  exit "$exit_code"
}
trap cleanup EXIT

if [[ -f "$plist" ]]; then
  /bin/cp -p "$plist" "$old_plist"
  old_plist_exists=true
fi
if [[ -f "$agent" ]]; then
  /bin/cp -p "$agent" "$old_agent"
  old_agent_exists=true
fi
if /bin/launchctl print "$service" >/dev/null 2>&1; then
  old_service_loaded=true
fi

if [[ "$mode" == "tailscale" ]]; then
  listener_pids="$(/usr/sbin/lsof -nP -iTCP:17890 -sTCP:LISTEN -t 2>/dev/null | /usr/bin/sort -u || true)"
  old_service_pid=""
  if [[ "$old_service_loaded" == true ]]; then
    old_service_pid="$(/bin/launchctl print "$service" | /usr/bin/awk '$1 == "pid" && $2 == "=" { print $3; exit }')"
  fi
  if [[ -n "$listener_pids" && "$listener_pids" != "$old_service_pid" ]]; then
    /usr/sbin/lsof -nP -iTCP:17890 -sTCP:LISTEN >&2 || true
    echo "端口 17890 不是由当前受管 Agent 独占；为避免把不明服务接入 Tailnet，Tailscale Serve 未修改。" >&2
    exit 1
  fi

fi

{
  print -r -- '<?xml version="1.0" encoding="UTF-8"?>'
  print -r -- '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
  print -r -- '<plist version="1.0">'
  print -r -- '<dict>'
  print -r -- '  <key>Label</key>'
  print -r -- "  <string>$label</string>"
  print -r -- '  <key>ProgramArguments</key>'
  print -r -- '  <array>'
  print -r -- "    <string>$agent_xml</string>"
  print -r -- '    <string>--access-mode</string>'
  print -r -- "    <string>$mode</string>"
  if [[ "$mode" == "tailscale" ]]; then
    print -r -- '    <string>--tailscale-https-port</string>'
    print -r -- "    <string>$https_port</string>"
    print -r -- '    <string>--tailscale-preconfigured</string>'
    print -r -- '    <string>--public-base-url</string>'
    print -r -- "    <string>$public_base_url_xml</string>"
  fi
  print -r -- '  </array>'
  print -r -- '  <key>RunAtLoad</key>'
  print -r -- '  <true/>'
  print -r -- '  <key>KeepAlive</key>'
  print -r -- '  <true/>'
  print -r -- '  <key>ThrottleInterval</key>'
  print -r -- '  <integer>15</integer>'
  print -r -- '  <key>ProcessType</key>'
  print -r -- '  <string>Background</string>'
  print -r -- '  <key>StandardOutPath</key>'
  print -r -- "  <string>$stdout_xml</string>"
  print -r -- '  <key>StandardErrorPath</key>'
  print -r -- "  <string>$stderr_xml</string>"
  print -r -- '</dict>'
  print -r -- '</plist>'
} > "$temporary_plist"

/usr/bin/plutil -lint "$temporary_plist"
/usr/bin/install -m 755 "$built_agent" "$candidate_agent"
/bin/cp "$temporary_plist" "$candidate_plist"
/bin/chmod 600 "$candidate_plist"

remove_new_serve() {
  if [[ "$serve_created_this_run" != true && "$serve_cleanup_pending" != true ]]; then
    return
  fi
  if [[ "$serve_created_this_run" == true ]]; then
    echo "正在撤销本次新建的 Tailnet HTTPS 入口..." >&2
  else
    echo "正在确认失败的配置没有遗留 Tailnet HTTPS 入口..." >&2
  fi
  if ! "$built_agent" \
    --access-mode tailscale \
    --remove-tailscale-serve \
    "${tailscale_args[@]}"; then
    echo "警告：自动撤销 Tailnet HTTPS 入口失败。请核对 'tailscale serve status'，确认后手动运行 'tailscale serve --https=$https_port off'。" >&2
  fi
  serve_created_this_run=false
  serve_cleanup_pending=false
}

restore_previous_service() {
  set +e
  /bin/launchctl bootout "$service" >/dev/null 2>&1
  remove_new_serve
  if [[ "$old_agent_exists" == true ]]; then
    /bin/cp -p "$old_agent" "$agent"
  else
    /bin/rm -f "$agent"
  fi
  if [[ "$old_plist_exists" == true ]]; then
    /bin/cp -p "$old_plist" "$plist"
  else
    /bin/rm -f "$plist"
  fi
  if [[ "$old_service_loaded" == true && "$old_plist_exists" == true ]]; then
    /bin/launchctl bootstrap "$domain" "$plist" >/dev/null 2>&1
  fi
  transaction_started=false
  set -e
}

fail_and_restore() {
  local message="$1"
  echo "$message" >&2
  if [[ "$transaction_started" == true ]]; then
    echo "正在恢复切换前的 Agent 配置..." >&2
    restore_previous_service
  fi
  exit 1
}

if [[ "$mode" == "tailscale" ]]; then
  # Tailscale 的 macOS CLI 需要交互式用户会话。先在安装器中完成受控配置，
  # 后台 Agent 只使用已验证的 HTTPS URL，不再从 launchd 子进程调用 GUI CLI。
  echo "正在配置 Tailnet HTTPS 入口..."
  serve_cleanup_pending="$serve_absent_before"
  serve_prepare_output="$("$built_agent" \
    --access-mode tailscale \
    --configure-tailscale-serve \
    "${tailscale_args[@]}")"
  print -r -- "$serve_prepare_output"
  if [[ "$serve_prepare_output" == *"TAILSCALE_SERVE_CHANGED=true"* ]]; then
    serve_created_this_run=true
  fi
  serve_cleanup_pending=false
fi

if [[ "$old_service_loaded" == true ]]; then
  echo "正在停止现有 Agent，准备切换到 $mode 模式..."
  if ! /bin/launchctl bootout "$service"; then
    echo "无法停止现有登录自启 Agent；当前配置未修改。" >&2
    remove_new_serve
    exit 1
  fi
fi
transaction_started=true

port_released=false
for _ in {1..50}; do
  if ! /usr/sbin/lsof -nP -iTCP:17890 -sTCP:LISTEN >/dev/null 2>&1; then
    port_released=true
    break
  fi
  /bin/sleep 0.1
done
if [[ "$port_released" != true ]]; then
  /usr/sbin/lsof -nP -iTCP:17890 -sTCP:LISTEN >&2 || true
  fail_and_restore "端口 17890 在 5 秒后仍被其他进程占用；未终止未知进程。"
fi

/bin/mv -f "$candidate_agent" "$agent"
/bin/chmod 755 "$agent"
/bin/mv -f "$candidate_plist" "$plist"
/bin/chmod 600 "$plist"
if ! /bin/launchctl bootstrap "$domain" "$plist"; then
  fail_and_restore "无法注册新的登录自启 Agent。"
fi

agent_ready=false
for _ in {1..120}; do
  if /usr/bin/curl --fail --silent --max-time 1 http://127.0.0.1:17890/healthz >/dev/null 2>&1; then
    agent_ready=true
    break
  fi
  /bin/sleep 0.25
done
if [[ "$agent_ready" != true ]]; then
  fail_and_restore "新 Agent 已注册，但 30 秒内没有通过健康检查。错误日志：$stderr_log"
fi

if [[ "$mode" == "tailscale" ]]; then
  remote_ready=false
  for _ in {1..60}; do
    if /usr/bin/curl --fail --silent --max-time 2 "$public_base_url/healthz" >/dev/null 2>&1; then
      remote_ready=true
      break
    fi
    /bin/sleep 0.5
  done
  if [[ "$remote_ready" != true ]]; then
    fail_and_restore "本机 Agent 已启动，但 Tailnet HTTPS 健康检查未通过：$public_base_url/healthz"
  fi
fi

transaction_started=false
echo "已安装登录自启服务：$label"
echo "模式：$mode"
if [[ "$mode" == "tailscale" ]]; then
  echo "Tailnet HTTPS 端口：$https_port"
fi
echo "状态：launchctl print $service"
echo "日志：$stdout_log"
echo "错误日志：$stderr_log"
echo ""
echo "本次启动生成的唯一配对信息："
/usr/bin/tail -c "+$((log_offset + 1))" "$stdout_log"
echo "以后需要新配对码时运行：$project_root/scripts/refresh_pairing_code.sh"
