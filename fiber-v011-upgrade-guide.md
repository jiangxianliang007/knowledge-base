# Fiber v0.11.0 升级运维指南

本文介绍如何将已有 Fiber 节点升级到 v0.11.0，包括升级前检查、V1 Channel 处理、数据库迁移和升级验证。适用于不同部署方式，不依赖特定进程管理工具。

本文流程基于 v0.11.0 的候选版本验证；使用正式版本前请确认其 CLI 与迁移行为一致。候选版本及本文涉及的主动丢弃记录操作仅用于测试网络。

## 1. 为什么需要进行数据库迁移？

v0.11.0 移除了 V1 Channel 支持，保留 V2 Channel。旧数据库可能同时包含两种版本的 Channel，以及支付、结算和 Watchtower 记录。

数据库迁移会检查旧记录是否已经安全关闭。如果存在未完成的链上结算、TLC 交付、Channel 建立流程，或者无法验证的 Watchtower 记录，迁移将被阻止，以免丢失仍需要使用的状态。

| 记录类型 | 处理原则 |
| --- | --- |
| 正常 V2 Channel | 保留 |
| 已安全关闭的 V1 Channel | 由迁移自动归档 |
| 未安全关闭的 V1 Channel | 使用旧版本完成关闭与结算 |
| 孤立 V1 Watchtower | 检查链上状态及保护需求后再决定处理方式 |

注意：Channel 状态显示 Closed 不等于已经满足安全迁移条件。例如，协商关闭后仍可能存在未完成的内部转发任务。

## 2. 升级流程

```mermaid
flowchart TD
    A["旧版本节点运行中"] --> B["查询全部 Channel"]
    B --> C["使用旧版本完成关闭与结算"]
    C --> D["停止节点并完整备份"]
    D --> E["使用新版二进制离线检查"]
    E --> F{"存在异常记录？"}
    F -->|"是"| G["核实链上状态与保护需求"]
    G -->|"仍需保护"| C
    G -->|"确认可处理"| H["审核后处理记录"]
    H --> I["启动新版，执行数据库迁移"]
    F -->|"否"| I
    I --> J{"迁移成功？"}
    J -->|"否，存在阻塞记录"| K["停止节点，提取异常 ID"]
    K --> E
    J -->|"是"| L["验证 RPC、P2P、Channel 和支付"]
```

## 3. 准备升级工具

下载与目标版本和系统架构匹配的 FNN 二进制，保留旧版本二进制，不要立即覆盖。

下载本仓库的 [fiber-v1-upgrade.sh](scripts/fiber-v1-upgrade.sh)。脚本依赖 Bash、curl、jq 及常用 Linux 命令。以下命令均在节点的工作目录执行，路径按实际部署调整。

```bash
export FNN=/path/to/new/fnn
export STORE=/path/to/fiber/store
export RPC_URL=http://127.0.0.1:8227
export LOG=/path/to/node.log

"$FNN" --version
"$FNN" drop-v1-channel --help
du -sh "$STORE"
df -h "$STORE"
```

如果使用容器部署，需要确保检查工具可以访问正确的数据库挂载目录，并且二进制与执行环境兼容。

## 4. 在线查询 Channel

在旧版本节点仍正常运行时执行：

```bash
bash fiber-v1-upgrade.sh rpc
```

如果 RPC 启用了 Biscuit Token：

```bash
read -rs -p "Biscuit Token: " FIBER_RPC_TOKEN
echo
export FIBER_RPC_TOKEN
bash fiber-v1-upgrade.sh rpc
unset FIBER_RPC_TOKEN
```

如果没有启用认证，不需要设置 Token。请通过可信本地连接或 HTTPS 使用认证。

脚本查询全部可见 Channel，包括已关闭和待建立的 Channel，并将去重后的 ID 保存到 v1-channels.txt。

为什么查询全部，而不是只查询异常状态？因为 RPC 无法可靠区分所有 V1/V2 记录，也无法显示全部待处理内部任务。仅按状态过滤会遗漏部分迁移阻塞记录。

v1-channels.txt 是候选列表，不是删除名单。孤立 Watchtower 等没有对应 Channel Actor 的记录也可能不在此列表中。

## 5. 停止节点并备份

先使用旧版本完成可正常关闭的 V1 Channel，并等待相关链上结算及支付任务完成。如果有无法完成的结算，应保留原有保护并进一步调查。

通过自己的部署方式正常停止节点，确认没有进程访问数据库，且维护期间不会自动启动。备份完整节点数据、配置、密钥、外部存储及旧版本二进制，确保备份位于源数据目录之外并有足够磁盘空间。

以下为备份示例，需补充实际部署使用的所有数据路径：

```bash
umask 077
export BACKUP="/path/to/backup/fiber-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP"
cp -a "$STORE" "$BACKUP/store"
# 另外备份节点配置、密钥、其他数据目录和旧版二进制。
```

数据库迁移会修改数据结构，完整离线备份是必要的恢复准备，但不意味着任意时刻都可以安全回滚。

## 6. 离线检查 V1 Channel

```bash
OFFLINE=1 bash fiber-v1-upgrade.sh inspect
```

OFFLINE=1 表示操作者已经确认节点和其他数据库使用者全部停止，并非脚本自动检测进程。

新版工具使用 drop-v1-channel --dry-run 逐个检查候选 ID，不修改业务记录。通过检查的 ID 写入 v1-approved.txt，其他结果输出至终端。

| 检查结果 | 含义 |
| --- | --- |
| Eligible | 工具允许处理，仍需人工核实 |
| Skipped | 已安全关闭或非 V1 等已识别情况 |
| Unresolved | 其他错误，需进一步调查 |

退出码 2 表示存在未解决项目。不要把所有失败记录视为正常，也不要把 dry-run 成功视为资金已经结算。

## 7. 处理异常 Channel（仅测试网络）

优先使用旧版本完成正常关闭和结算。仅在确认对应记录可以放弃后，手工审核并编辑 v1-approved.txt，移除所有仍需要链上保护的 ID。

```bash
OFFLINE=1 NETWORK=testnet BACKUP="$BACKUP" \
  bash fiber-v1-upgrade.sh apply
```

脚本要求输入 ABANDON 确认，逐条处理审核后的记录，保留工具自身的证据检查，不默认强制跳过校验。

**风险说明：** 普通 V1 Channel 记录可能被归档，孤立本地 Watchtower 及关联结算历史可能被永久删除。此操作不等同于链上关闭 Channel，也不会自动退回资金。对于 funding 冲突、链上状态不明或无法验证的记录，保留旧版保护并调查原因，不应直接强制清理。主网不使用此清理流程。

## 8. 启动新版并执行数据库迁移

按自己的部署方式替换或切换到新版 FNN，使用原有节点数据和配置启动，确认迁移提示并观察日志。

```bash
bash fiber-v1-upgrade.sh status
tail -F "$LOG"
```

数据库迁移主要分为两个阶段：

```mermaid
flowchart LR
    A["读取旧数据库"] --> B["Preflight 安全检查"]
    B --> C{"检查通过？"}
    C -->|"否"| D["输出阻塞记录，不执行本次迁移写入"]
    C -->|"是"| E["Apply 转换及归档"]
    E --> F["更新数据库版本"]
    F --> G["启动节点服务"]
```

实际启动过程中可能出现多轮 Preflight。每轮会扫描多个数据表，例如 Channel、Watchtower、Payment Sessions 和 Payment Attempts。不同 table 的扫描计数会重新开始，不能仅凭重复日志判断迁移卡住。

历史支付数据较多时，迁移可能耗时较长。关闭 Channel 并不会自动清除支付历史。RPC 在迁移结束前可能尚未监听。Apply 写入期间不要随意中断进程。

## 9. 迁移失败：处理剩余异常记录

典型错误：

```text
Migration 20261113000001 failed:
Found ... V1 or unverifiable records that are not safely closed.
```

如果出现 Local V1 watchtower entry has no safely closed matching local channel and funding keys，说明本地 Watchtower 记录缺少可验证的安全关闭证据。这类记录可能没有对应的 Channel Actor，因此在线 RPC 查询无法完整发现。

停止新版节点，确认日志属于当前节点和最新一次失败，再执行：

```bash
bash fiber-v1-upgrade.sh extract
OFFLINE=1 bash fiber-v1-upgrade.sh inspect
```

extract 从最新匹配错误块提取 ID 并去重，覆盖 v1-channels.txt；inspect 重新生成 v1-approved.txt。按第 7 节核实并处理后再启动新版。

如果日志包含 additional records omitted，说明还有未列出的记录。相关构建默认最多显示 20 条异常记录，且同一个 Channel 可能对应多个异常。需要分批处理，不能认为提取出的 ID 就是全部阻塞项。

## 10. 升级验证与回滚

迁移成功时通常会看到：

```text
Migration complete: ...
Starting fiber
```

确认节点持续运行，RPC 恢复监听，P2P 连接正常，V2 Channel 状态符合预期，Watchtower 正常工作，并执行小额测试支付。

例如未开启 RPC 认证时：

```bash
curl -fsS "$RPC_URL" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"node_info","params":[]}'
```

启用认证的节点需要使用对应的受限 Token。

不要直接使用旧版二进制打开已经迁移的数据库。如果新版已经签署新的 commitment 或产生新链上状态，恢复旧备份可能导致资金损失。回滚前必须核实数据库版本及最新链上状态。

## 11. 脚本命令速查

| 命令 | 用途 | 节点状态 |
| --- | --- | --- |
| rpc | 获取候选 Channel | 旧版运行中 |
| inspect | 离线 dry-run | 已停止 |
| apply | 处理人工确认的记录 | 已停止，仅测试网络 |
| extract | 提取最新迁移错误中的 ID | 建议已停止 |
| status | 查看迁移日志 | 任意 |

每台节点应使用独立工作目录和候选文件，避免混用。先在测试节点验证，逐步扩大升级范围。

脚本基于候选版本源码及实际迁移日志设计，尚未在真实数据库上独立完成端到端测试。它不能自动证明资金安全，也不能一次性发现全部孤立 Watchtower；最终以完整数据库迁移及升级后验证为准。
