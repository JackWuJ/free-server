#!/usr/bin/env bash
# free-server: 由 GitHub Actions 托管的临时云端沙盒
set -uo pipefail

# ---------- 参数 ----------
SSH_PORT=2222
WEB_PORT=8080
WEB_USER="jack"
WEB_PASS="$(openssl rand -hex 8)"
RUN_SECONDS=$((5 * 3600 + 30 * 60))   # 每段约 5.5 小时
PUBKEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFuv9GSeBvY52QiAAsGzPvGryqjx77Y1xRax2wUPq1Tu JackWuJ"
SSH_ALIAS="js-$(openssl rand -hex 8)"

WORK=/tmp/free-server
mkdir -p "$WORK"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

# ---------- SSH ----------
if ! command -v sshd >/dev/null 2>&1; then
  log "installing openssh-server ..."
  sudo apt-get update -qq
  sudo apt-get install -y -qq openssh-server
fi
mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"
grep -qxF "$PUBKEY" "$HOME/.ssh/authorized_keys" 2>/dev/null || echo "$PUBKEY" >> "$HOME/.ssh/authorized_keys"
chmod 600 "$HOME/.ssh/authorized_keys"
sudo mkdir -p /run/sshd
sudo ssh-keygen -A >/dev/null 2>&1 || true
cat > "$WORK/sshd_config" <<EOF
Port $SSH_PORT
ListenAddress 0.0.0.0
PermitRootLogin no
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
AuthorizedKeysFile .ssh/authorized_keys
UsePAM no
PidFile $WORK/sshd.pid
Subsystem sftp internal-sftp
EOF
sudo /usr/sbin/sshd -f "$WORK/sshd_config" -E "$WORK/sshd.log" || log "sshd start failed"

# ---------- serveo：把 SSH 端口通过私有别名暴露出去 ----------
# 本机连接方式: ssh -J serveo.net runner@<SSH_ALIAS>
start_serveo() {
  nohup ssh -NT \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o ExitOnForwardFailure=yes \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=3 \
    -R "${SSH_ALIAS}:22:localhost:${SSH_PORT}" serveo.net > "$WORK/serveo.log" 2>&1 &
  sleep 8
}
start_serveo
SERVEO_OK=0
pgrep -f "serveo.net" >/dev/null 2>&1 && SERVEO_OK=1
log "SERVEO_OK=$SERVEO_OK alias=$SSH_ALIAS"
cat "$WORK/serveo.log" 2>/dev/null | tail -n 5

# ---------- ttyd：网页终端 ----------
if [ ! -x "$WORK/ttyd" ]; then
  log "downloading ttyd ..."
  curl -fsSL -o "$WORK/ttyd" https://github.com/tsl0922/ttyd/releases/download/1.7.7/ttyd.x86_64 \
    && chmod +x "$WORK/ttyd"
fi
nohup "$WORK/ttyd" -p "$WEB_PORT" -c "$WEB_USER:$WEB_PASS" -W -t fontSize=15 bash > "$WORK/ttyd.log" 2>&1 &

# ---------- cloudflared：给网页终端一个临时 https 地址 ----------
if [ ! -x "$WORK/cloudflared" ]; then
  log "downloading cloudflared ..."
  curl -fsSL -o "$WORK/cloudflared" https://github.com/cloudflare/cloudflared/releases/download/2026.12.2/cloudflared-linux-amd64 \
    && chmod +x "$WORK/cloudflared"
fi
nohup "$WORK/cloudflared" tunnel --no-autoupdate --url "http://127.0.0.1:$WEB_PORT" > "$WORK/cf.log" 2>&1 &

# ---------- 等 cloudflared 地址就绪 ----------
CF_URL=""
for i in $(seq 1 45); do
  CF_URL=$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' "$WORK/cf.log" | head -n1 || true)
  [ -n "$CF_URL" ] && break
  sleep 2
done
log "CF_URL=$CF_URL"

# ---------- 写状态并推回仓库 ----------
write_status() {
  {
    echo "<!-- freeserver-status -->"
    echo "# free-server 状态"
    echo
    echo "> 更新时间：$(date -u +'%Y-%m-%d %H:%M') UTC（每次启动自动更新）"
    echo
    echo "| 项目 | 值 |"
    echo "|---|---|"
    echo "| 网页终端 | ${CF_URL:-未获取到} |"
    echo "| 用户名 | \`$WEB_USER\` |"
    echo "| 密码 | \`$WEB_PASS\` |"
    echo "| SSH 别名 | \`$SSH_ALIAS\` |"
    echo "| SSH 命令 | \`ssh -J serveo.net -i ~/.ssh/id_ed25519 runner@$SSH_ALIAS\` |"
    echo "| 机器 | $(nproc) vCPU · $(free -h | awk '/Mem:/{print $2}') 内存 · $(df -h / | awk 'NR==2{print $4}') 可用磁盘 |"
    echo
    echo "> 这是临时的免费沙盒，每段约 5.5 小时后自动换新，请不要存放重要数据。"
  } > status.md

  {
    echo "## free-server 已启动"
    echo
    echo "- 网页终端: ${CF_URL:-未获取到}"
    echo "- 用户名: $WEB_USER"
    echo "- 密码: $WEB_PASS"
    echo "- SSH: ssh -J serveo.net -i ~/.ssh/id_ed25519 runner@$SSH_ALIAS"
  } >> "$GITHUB_STEP_SUMMARY" 2>/dev/null || true

  git config user.name "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  git add status.md
  git commit -m "server status: $(date -u +'%Y-%m-%d %H:%M UTC')" >/dev/null 2>&1 || true
  git push -q origin "HEAD:${GITHUB_REF_NAME:-main}" 2>/dev/null || log "push failed"
}
write_status

# ---------- 保活：隧道挂了就拉起来 ----------
END=$(( $(date +%s) + RUN_SECONDS ))
while [ "$(date +%s)" -lt "$END" ]; do
  sleep 60
  if ! pgrep -x cloudflared >/dev/null 2>&1; then
    log "cloudflared died, restarting"
    nohup "$WORK/cloudflared" tunnel --no-autoupdate --url "http://127.0.0.1:$WEB_PORT" > "$WORK/cf.log" 2>&1 &
    sleep 12
    CF_URL=$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' "$WORK/cf.log" | head -n1 || true)
    write_status
  fi
  if ! pgrep -f "serveo.net" >/dev/null 2>&1; then
    log "serveo died, restarting"
    start_serveo
    write_status
  fi
done
log "time is up, exiting"