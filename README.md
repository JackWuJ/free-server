# free-server

用 GitHub Actions 免费额度运行的**临时云端沙盒**（每段约 5.5 小时，自动续期）。

## 它提供什么

- **SSH**：`ssh -p <端口> runner@bore.pub`（通过 [bore.pub](https://bore.pub) 把 2222 端口转发到公网）
- **网页终端**：ttyd + cloudflared quick tunnel 提供的临时 https 地址（带用户名/密码）
- **机器规格**：GitHub 托管 runner（Ubuntu，4 vCPU / 16 GB 内存级别的临时实例）

## 当前状态

每次启动会把最新的访问地址和密码写入 [`status.md`](./status.md)。

## 工作原理

- `.github/workflows/free-server.yml`：每小时第 23 分触发（`schedule`）+ 支持手动 `workflow_dispatch`
- 用 `concurrency` 组保证同一时间只跑一个实例；上一段结束时，排队中的下一段自动接上
- `start.sh`：装 sshd、下载 bore / ttyd / cloudflared，拉起服务并把状态写回 `status.md`

## 注意

- 这是**临时**沙盒：每段结束（或下一次运行开始时）机器重置，磁盘不保留
- 不要存放重要数据或长期服务；GitHub 的服务条款不建议把 Actions 当作常驻托管服务来用，请注意账号风险