# free-server

用 GitHub Actions 免费额度运行的**临时云端沙盒**（每段约 5.5 小时，自动续期）。

## 它提供什么

- **网页终端**：ttyd + cloudflared quick tunnel 提供的临时 https 地址（带用户名/密码，本次运行期间固定）
- **SSH**：通过 [Pinggy](https://pinggy.io) 免费 TCP 隧道转发（无账号，约 60 分钟自动换地址）
- **机器规格**：GitHub 托管 runner（Ubuntu，4 vCPU / 16 GB 内存 / 90 GB 可用盘）

## 当前状态

每次启动/隧道重连都会把最新的访问地址、密码、SSH 命令写入 [`status.md`](./status.md)。

## 工作原理

- `.github/workflows/free-server.yml`：每小时第 23 分触发（`schedule`）+ 支持手动 `workflow_dispatch`
- 用 `concurrency` 组保证同一时间只跑一个实例；上一段结束时，排队中的下一段自动接上
- `start.sh`：装 sshd、下载 ttyd / cloudflared、起 Pinggy TCP 隧道，把状态写回 `status.md`

## 怎么用

- 打开 [`status.md`](./status.md) 看当前这段的**网页终端地址 + 用户名/密码**（浏览器直接开，进去就是一个 bash）
- 或者按 `status.md` 里的 SSH 命令连：用本机 `~/.ssh/id_ed25519`（公钥已写死在 `start.sh` 的 `PUBKEY`）
- 登录后的 `runner` 用户有免密 `sudo`，机器上预装了 docker / python / node / git 等
- SSH 隧道地址约 50–60 分钟轮换一次（Pinggy 免费版限制），脚本会自动重连并刷新 `status.md`；网页终端地址在一次运行内固定

## 注意

- 这是**临时**沙盒：每段约 5.5 小时，到点后由下一段自动接上，但机器会换新（磁盘不保留）。要留东西请 `git push` 回这个仓库或上传到别处
- 这是**公开仓库**，`status.md` 里的网页终端密码任何人都能看到；不要在里面放隐私数据或长期服务
- 用 GitHub Actions 跑常驻服务违反 GitHub 可接受使用政策，存在账号被限制的风险，请自行权衡