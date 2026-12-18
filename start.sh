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
# GitHub 的 runner 账号在 /etc/shadow 里是锁定状态（密码字段 ! 开头），sshd 会报 "account is locked" 直接拒绝公钥登录，先解锁成 *（无密码，仅允许公钥）
sudo usermod -U runner >/dev/null 2>&1 || true
sudo sed -i -E 's/^runner:!/runner:*/' /etc/shadow 2>/dev/null || true
sudo ssh-keygen -A >/dev/null 2>&1 || true
cat > "$WORK/sshd_config" <<EOF
Port $SSH_PORT
ListenAddress 0.0.0.0
PermitRootLogin no
PubkeyAuthentication yes
StrictModes no
LogLevel VERBOSE
PasswordAuthentication no
KbdInteractiveAuthentication no
AuthorizedKeysFile .ssh/authorized_keys
UsePAM no
PidFile $WORK/sshd.pid
Subsystem sftp internal-sftp
EOF
sudo /usr/sbin/sshd -f "$WORK/sshd_config" -E "$WORK/sshd.log" || log "sshd start failed"
sleep 1
{
  echo "== id =="; id
  echo "== home =="; ls -ld "$HOME" "$HOME/.ssh"; ls -la "$HOME/.ssh"
  echo "== passwd =="; getent passwd runner
  echo "== shadow =="; sudo grep '^runner:' /etc/shadow | cut -d: -f1,2
  echo "== sshd =="; pgrep -a sshd || true
  echo "== sshd.log =="; sudo tail -n 20 "$WORK/sshd.log" 2>&1 || true
} > "$WORK/dbg.txt" 2>&1 || true

# ---------- Pinggy：把 SSH 端口通过免费 TCP 隧道暴露到公网 ----------
PINGGY_HOST=""
PINGGY_PORT=""
PINGGY_STARTED=0

start_pinggy() {
  pkill -f "tcp@a.pinggy.io" >/dev/null 2>&1 || true
  nohup ssh -p 443 \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o ExitOnForwardFailure=yes \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=3 \
    -o BatchMode=yes \
    -R0:localhost:${SSH_PORT} tcp@a.pinggy.io > "$WORK/pinggy.log" 2>&1 < /dev/null &
  PINGGY_STARTED=$(date +%s)
  sleep 10
  local addr
  addr=$(grep -aoE 'tcp://[A-Za-z0-9.-]+:[0-9]+' "$WORK/pinggy.log" | head -n1 | sed 's#tcp://##' || true)
  if [ -n "$addr" ]; then
    PINGGY_HOST=${addr%:*}
    PINGGY_PORT=${addr##*:}
  fi
  log "PINGGY=$PINGGY_HOST:$PINGGY_PORT"
  tail -n 3 "$WORK/pinggy.log" 2>/dev/null || true
}
start_pinggy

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
    echo "> 更新时间：$(date -u +'%Y-%m-%d %H:%M') UTC（每次启动/隧道重连自动更新）"
    echo
    echo "| 项目 | 值 |"
    echo "|---|---|"
    echo "| 网页终端 | ${CF_URL:-未获取到} |"
    echo "| 用户名 | \`$WEB_USER\` |"
    echo "| 密码 | \`$WEB_PASS\` |"
    if [ -n "$PINGGY_HOST" ]; then
      echo "| SSH | \`ssh -p $PINGGY_PORT -o StrictHostKeyChecking=no -i ~/.ssh/id_ed25519 runner@$PINGGY_HOST\` |"
    else
      echo "| SSH | 未获取到（查看 Actions 日志） |"
    fi
    echo "| 机器 | $(nproc) vCPU · $(free -h | awk '/Mem:/{print $2}') 内存 · $(df -h / | awk 'NR==2{print $4}') 可用磁盘 |"
    echo
    echo "> 网页终端地址在本次运行期间固定；SSH 走 Pinggy 免费隧道（约 60 分钟换一次地址，自动重连后本文件会更新）。"
    echo "> 这是临时的免费沙盒，每段约 5.5 小时后自动换新，请不要存放重要数据。"
  } > status.md

  {
    cat "$WORK/dbg.txt" 2>/dev/null || true
    echo "== listen =="
    ss -ltnp 2>/dev/null | grep -E ':(2222|8080)\b' || true
    echo "== procs =="
    pgrep -af 'pinggy|cloudflared|ttyd' || true
    echo "== pinggy.log =="
    tail -n 30 "$WORK/pinggy.log" 2>/dev/null || true
    echo "== sshd.log (live) =="
    sudo tail -n 200 "$WORK/sshd.log" 2>/dev/null || true
  } > debug.log

  {
    echo "## free-server 已启动"
    echo
    echo "- 网页终端: ${CF_URL:-未获取到}"
    echo "- 用户名: $WEB_USER"
    echo "- 密码: $WEB_PASS"
    echo "- SSH: ssh -p $PINGGY_PORT -o StrictHostKeyChecking=no -i ~/.ssh/id_ed25519 runner@$PINGGY_HOST"
  } >> "$GITHUB_STEP_SUMMARY" 2>/dev/null || true

  git config user.name "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  git add status.md debug.log
  git commit -m "server status: $(date -u +'%Y-%m-%d %H:%M UTC')" >/dev/null 2>&1 || true
  git push -q origin "HEAD:${GITHUB_REF_NAME:-main}" 2>/dev/null || log "push failed"
}
write_status

# ---------- 保活：隧道挂了/快到期就拉起来 ----------
FIRST=1
END=$(( $(date +%s) + RUN_SECONDS ))
while [ "$(date +%s)" -lt "$END" ]; do
  sleep 60
  if [ "$FIRST" = "1" ]; then FIRST=0; write_status; fi
  # 每分钟把 sshd/pinggy 诊断刷新到仓库（有变化才提交）
  {
    cat "$WORK/dbg.txt" 2>/dev/null || true
    echo "== listen =="
    ss -ltnp 2>/dev/null | grep -E ':(2222|8080)\b' || true
    echo "== procs =="
    pgrep -af 'pinggy|cloudflared|ttyd' || true
    echo "== pinggy.log =="
    tail -n 30 "$WORK/pinggy.log" 2>/dev/null || true
    echo "== sshd.log (live) =="
    sudo tail -n 200 "$WORK/sshd.log" 2>/dev/null || true
  } > debug.log
  if ! git diff --quiet -- debug.log 2>/dev/null; then
    git add debug.log && git commit -m "debug: refresh $(date -u +'%H:%M UTC')" >/dev/null 2>&1 && git push -q origin "HEAD:${GITHUB_REF_NAME:-main}" 2>/dev/null || true
  fi
  if ! pgrep -x cloudflared >/dev/null 2>&1; then
    log "cloudflared died, restarting"
    nohup "$WORK/cloudflared" tunnel --no-autoupdate --url "http://127.0.0.1:$WEB_PORT" > "$WORK/cf.log" 2>&1 &
    sleep 12
    CF_URL=$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' "$WORK/cf.log" | head -n1 || true)
    write_status
  fi
  if ! pgrep -f "tcp@a.pinggy.io" >/dev/null 2>&1 || [ $(( $(date +%s) - PINGGY_STARTED )) -gt 3000 ]; then
    log "restarting pinggy (alive check / 50min rotation)"
    start_pinggy
    write_status
  fi
done
log "time is up, exiting"