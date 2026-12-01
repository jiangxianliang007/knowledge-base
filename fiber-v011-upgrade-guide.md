# Fiber v0.11 V1 数据库迁移运维手册

## 适用范围

从 v0.10.x 迁移到 v0.11.0-rc1 或包含 PR #1812、commit 54669b4 的测试构建。RC 仅用于 Testnet/Devnet，不用于 Mainnet。旧版本数据库布局不匹配时，先使用对应的过渡版本；不要强行更改数据库版本。本文不保证后续版本 CLI 行为不变。

- [Release notes](https://github.com/nervosnetwork/fiber/releases/tag/v0.11.0-rc1)
- [PR #1812](https://github.com/nervosnetwork/fiber/pull/1812)
- [Commit 54669b4](https://github.com/nervosnetwork/fiber/commit/54669b4fa8d5128be3a2784d69595b07d8ac0db2)
- [Shell 工具](scripts/fiber-v1-upgrade.sh)

## 1. 升级前准备

安装 bash、curl、jq、coreutils，使用节点运行用户执行脚本。先检查 systemd 的 ExecStart、WorkingDirectory、配置中的 store 路径及网络，避免操作其他节点的数据。不要把 Token、私钥、密码或真实数据库备份提交到仓库。

旧 FNN 保持运行，新二进制单独准备，默认路径 ../fnn；脚本在节点 base 目录执行，默认 store 为 $PWD/fiber/store。确认新版支持 drop-v1-channel --help。不要提前覆盖旧二进制。

```bash
sudo systemctl show fiber-testnet1.service -p ExecStart -p WorkingDirectory
du -sh ./fiber/store
df -h .
../fnn drop-v1-channel --help
```

## 2. 在线查询（旧版 RPC）

将脚本放在可访问位置，在每个节点的数据目录中运行：

```bash
bash /path/to/fiber-v1-upgrade.sh rpc
# 自定义端口
RPC_URL=http://127.0.0.1:8117 bash /path/to/fiber-v1-upgrade.sh rpc
# 有 Biscuit Token 的节点
read -rs -p "Biscuit Token: " FIBER_RPC_TOKEN; echo
export FIBER_RPC_TOKEN
bash /path/to/fiber-v1-upgrade.sh rpc
unset FIBER_RPC_TOKEN
```

无 Token 时不发送认证头；有 Token 时传递 Bearer。只使用可信本地 RPC 或 HTTPS，避免泄露 Token。脚本分别查询 include_closed 和 only_pending（旧版不支持后者时提示），去重输出全部可见 Channel ID 到 v1-channels.txt。不要只根据状态过滤：Closed(COOPERATIVE) 也可能有 retryable TLC 或 forwarding task 未结束。此列表包含 V2 与已安全关闭的 V1，绝不是删除名单。孤立 Watchtower、缺索引的 actor 和某些 opening/settlement 记录无法通过 RPC 完整发现。

## 3. 停止节点、备份、离线检查

先用旧版正常关闭并结算 V1 Channel，尽量完成 Watchtower、TLC 和跨通道支付任务。维护期间停止自动重启（可用独立 systemd drop-in 配置 Restart=no，并在完成后删除该 drop-in）。确保没有其他进程使用该 store。

```bash
export SERVICE=fiber-testnet1.service
sudo systemctl stop "$SERVICE"
# 在确认磁盘空间充足后完整备份 base 目录、外部 store、配置、密钥及旧二进制。
# 示例：备份到独立路径，不要在源目录内创建备份。
umask 077
BACKUP="/path/to/backup/fiber-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP"
cp -a ./fiber "$BACKUP/"
cp -a ./config.yml "$BACKUP/"
# 按实际部署另外备份 CKB 密钥、旧 FNN 和其他外部目录。
export BACKUP
bash /path/to/fiber-v1-upgrade.sh inspect
```

inspect 使用新版二进制逐个 dry-run，不修改业务记录，输出通过检查的 ID 到 v1-approved.txt。检查失败不会中断后续 ID；退出码 2 表示有未解决项目。already safely closed / not a V1 record 通常不需要人工清理；not found 或 funding conflict 等需进一步判断，不代表安全。逐个打开 RocksDB 有开销，但避免反复扫描历史支付数据。

## 4. 人工审核后清理（仅测试网络）

dry-run 成功只说明工具允许操作，不证明资金安全。优先恢复旧版完成链上结算，不要为了迁移删除仍有资金的 Ready/待结算通道。检查正确网络上的 funding 交易及后续 commitment/TLC 全部结算；unknown 或 Explorer 查不到不足以证明资金安全或交易永远不会确认。

确认备份有效，手工编辑 v1-approved.txt，仅保留已验证可以放弃的 ID。下面命令要求明确输入 ABANDON，逐条处理且保留预检查；不会自动停止或启动节点。

```bash
NETWORK=testnet SERVICE=fiber-testnet1.service BACKUP="$BACKUP" \
  bash /path/to/fiber-v1-upgrade.sh apply
```

普通 V1 actor 及关联记录被归档；孤立本地 V1 Watchtower 与本地 superseded settlement 被永久删除，不创建归档副本。第三方 Watchtower、funding index 与 opening/replay 证据保留（孤立删除路径）。被放弃的资金可能永久丢失，并可能影响关联支付。

仅在明确接受放弃测试资金及保护的风险、且人工审核后，针对单独的冲突 ID 文件使用 FORCE_ORPHAN=1。该开关依赖 54669b4 的 --yes 行为，跳过 funding/settlement/opening/replay/peer-index 证据检查，但仍验证目标身份、数据库版本和 actor 存在情况。不要用于自动升级或整个 RPC 候选列表。未知链上状态应保留旧版保护，不执行清理。

## 5. 启动新版与处理剩余 Watchtower

将新版 FNN 安装到实际 ExecStart 路径，保留旧二进制；不启用 Hosted LSP 时无需新增 LSP 服务/私钥配置。检查 CommitmentLock 链上 V2 支持、RPC 权限、Watchtower 客户端参数。确保确认迁移前有完整备份；systemd StandardInputText=y 会自动确认，必须只在已审核的维护窗口使用。

```bash
sudo systemctl start "$SERVICE"
bash /path/to/fiber-v1-upgrade.sh status
tail -F logs/node.log
```

若失败，先停止服务，再从最新匹配迁移错误块提取去重 ID（不要把历史日志所有 Hash256 混在一起）：

```bash
sudo systemctl stop "$SERVICE"
bash /path/to/fiber-v1-upgrade.sh extract
bash /path/to/fiber-v1-upgrade.sh inspect
```

extract 会覆盖 v1-channels.txt，inspect 会覆盖 v1-approved.txt。确认最新错误确实属于当前节点和当前启动。默认迁移错误最多输出 20 条，异常记录数不等于独立 Channel 数；如有 additional records omitted，仍需分批处理，或请求上游增加完整只读离线扫描工具。对于大量异常，可在独立诊断构建中提高 blocked.len() < 20 的日志限制，使用数据副本检查，不要取消安全判断。

## 6. 迁移进度与故障排查

正常首次迁移通常是两轮 preflight、一次 apply；不同 table/prefix 不是重复执行。每 10000 行输出进度（包含 PR #1812 的构建）。历史支付数量可能达数千万，关闭 Channel 不会清除支付历史。没有日志不一定是死锁；CPU、I/O 和进程状态需共同判断。

```bash
bash /path/to/fiber-v1-upgrade.sh status
PID=$(systemctl show "$SERVICE" -p MainPID --value)
ps -p "$PID" -o pid,stat,pcpu,pmem,etime,time,wchan:30
sudo pidstat -u -r -d -p "$PID" 5 6
sudo ls -l /proc/"$PID"/fd/{1,2}
sudo journalctl -u "$SERVICE" -n 50 --no-pager
```

日志写入文件时 journal 可能只有 systemd 状态。重复 Starting node + Migration failed 表示重启循环；停止服务处理错误。Apply 写入期间不要随意中断。独立 --check-validate 进程不是 RPC 服务，可能来自回滚检查脚本。

成功标志：

```text
Migration complete: 20260925120000 -> 20261121000001
Store sync writes: false
Starting fiber
```

进一步检查 P2P、Watchtower、RPC 和正常 V2 支付；对端 DialerError 不等于本机迁移失败。

```bash
sudo ss -lntp | grep fnn
curl -fsS http://127.0.0.1:8227 -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"node_info","params":[]}'
```

启用认证时使用受限 Token；验证 list_peers、list_channels、支付、重启恢复，并恢复原 restart 策略。不要在新版已签署新 commitment 后恢复旧备份运行；不要用旧二进制打开已迁移数据库。失败时依据数据库版本和最新链上状态评估恢复方案。

## 7. 批量升级建议

每台节点单独执行，避免共用候选文件或操作错误 store。先少量节点验证，保留兼容节点。工具不自动扫描全部 Watchtower，不自动升级、不自动启动节点、不自动确认资金安全。最终以完整 Preflight 和迁移成功日志为准。

实际案例：RPC 获取 636 个 Channel，状态筛选 104 个，dry-run 通过 84 个；清理后剩 38 条异常（包括一个 Closed(COOPERATIVE) 对应两条记录和 36 条 Watchtower 异常）。因此新版脚本默认获取全部 RPC 可见 ID。另一个节点初始 1043 条阻塞记录，分批处理耗时较长，说明完整离线发现功能仍有必要。

脚本基于上述版本源码及实际运维日志设计，未在真实数据库上做独立端到端测试。使用前应在隔离测试节点或备份副本验证。
