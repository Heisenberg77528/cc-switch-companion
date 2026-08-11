#!/bin/zsh
set -euo pipefail

label="io.ccswitch.remote-agent"
service="gui/$UID/$label"
log="$HOME/Library/Logs/CCSwitchRemote/agent.log"

if ! /bin/launchctl print "$service" >/dev/null 2>&1; then
  echo "Mac Agent 尚未作为登录自启服务运行。请先执行 install_remote_agent_launchd.sh。" >&2
  exit 1
fi

/usr/bin/touch "$log"
/bin/chmod 600 "$log"
log_offset="$(/usr/bin/wc -c < "$log" | /usr/bin/tr -d '[:space:]')"

echo "正在生成新的 10 分钟配对码..."
/bin/launchctl kickstart -k "$service"

for _ in {1..120}; do
  latest="$(/usr/bin/tail -c "+$((log_offset + 1))" "$log")"
  if [[ "$latest" == *"CC Switch Remote Agent listening"* ]]; then
    print -r -- "$latest"
    echo "上方是本次新生成的二维码和配对码，请优先使用这一组。"
    exit 0
  fi
  /bin/sleep 0.25
done

echo "30 秒内没有取得新的配对信息。请检查：$HOME/Library/Logs/CCSwitchRemote/agent-error.log" >&2
exit 1
