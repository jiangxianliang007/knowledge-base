# AWS RDS PostgreSQL 慢查询日志采集到 OpenObserve 运维指南

本文介绍如何将 AWS RDS PostgreSQL 的慢查询日志集中采集到 OpenObserve，用于定位慢 SQL、分析查询耗时和排查数据库性能问题。采集端在 EC2 上以 Docker Compose 运行，仅采集日志，不采集数据库 Metrics，不需要新增 PostgreSQL 监控账号，也不需要 Firehose、Lambda 或自行开发采集程序。

示例使用 OpenTelemetry Collector Contrib `v0.167.0`，所有区域、实例名、账号 ID、域名和认证信息均为示例，请按实际环境替换。AWS CloudWatch Receiver 的 Logs 稳定性为 Alpha，生产部署前应完成测试环境端到端验证。

## 1. 整体架构

```mermaid
flowchart LR
    subgraph AWS["AWS"]
        direction LR
        DB[("RDS PostgreSQL<br/>慢查询阈值 1000ms")]
        CW["CloudWatch Logs<br/>PostgreSQL log group"]
        subgraph EC2["EC2 · Docker Compose"]
            direction TB
            SDK["AWS SDK<br/>每分钟轮询"]
            F["Filter Processor<br/>保留 duration 日志"]
            Q["OTLP HTTP Exporter<br/>持久队列 + 重试"]
            S[("本地 /data<br/>采集检查点与发送队列")]
            SDK --> F --> Q
            SDK -. "checkpoint" .-> S
            Q -. "queue" .-> S
        end
        ROLE["EC2 IAM Role<br/>CloudWatch 只读权限"]
        DB -->|"Log exports"| CW
        CW -->|"FilterLogEvents"| SDK
        ROLE -. "IMDSv2 临时凭证" .-> SDK
    end
    Q -->|"HTTPS / OTLP"| OB[("OpenObserve<br/>rds_slow_query")]
    classDef db fill:#e0f2fe,stroke:#0284c7,color:#0c4a6e
    classDef collector fill:#fef3c7,stroke:#d97706,color:#78350f
    classDef storage fill:#dcfce7,stroke:#16a34a,color:#14532d
    class DB,CW db
    class SDK,F,Q,ROLE collector
    class S,OB storage
```

| 组件 | 职责 |
| --- | --- |
| AWS RDS PostgreSQL | 按阈值生成慢查询日志 |
| CloudWatch Logs | 接收并保留 PostgreSQL 原始日志 |
| EC2 IAM Role | 向采集器提供自动轮换的 AWS 临时凭证 |
| OpenTelemetry Collector | 主动读取日志、过滤、重试并通过 OTLP/HTTP 发送 |
| OpenObserve | 集中查询、分析与长期保存慢查询日志 |

采集服务器需要 Docker 和 Docker Compose，以及访问 CloudWatch Logs API 和 OpenObserve HTTPS 接口的网络权限。AWS CLI **不是运行依赖**；它仅用于可选的手工验证。采集器无需连接 PostgreSQL 的 5432 端口，也无需开放额外入站端口。

## 2. RDS 开启慢查询日志

### 2.1 确认参数组

在 [RDS 控制台](https://console.aws.amazon.com/rds/) 选择目标 Region，进入：

**Databases → 目标 DB instance → Configuration（配置）→ DB parameter group（数据库参数组）**

注意不要将 **Option group（选项组）** 与 DB parameter group 混淆。选项组显示为 `default:postgres-18` 并不代表数据库参数组仍为默认配置。

- 若已经关联自定义参数组，可直接编辑该参数组。
- 若使用 `default.postgres18` 等不可编辑的默认参数组，则创建与数据库主版本相匹配的自定义 DB parameter group，再通过 **Databases → Modify → DB parameter group** 将其关联到实例。保留原有非默认参数配置。
- 若多个实例共用一个参数组，编辑参数将影响所有关联实例；建议先在独立的测试实例或测试参数组验证。

### 2.2 设置参数

进入 **Parameter groups → 实际关联的自定义参数组 → Edit**，搜索参数并保存。

| 参数 | 默认值或常见初始值 | 建议值 | 说明 |
| --- | --- | --- | --- |
| `log_min_duration_statement` | `-1` | **`1000`** | 记录达到 1000ms 的语句耗时和 SQL |
| `log_statement` | `none` | 保持 `none` | 避免记录全部 SQL |
| `log_duration` | `off` | 保持 `0` / `off` | 避免记录全部语句耗时 |
| `log_min_duration_sample` | `-1` | 保持 `-1` | 不额外采样查询 |
| `log_destination` | `stderr` | 保持 `stderr` | RDS PostgreSQL 日志导出使用的格式 |
| `log_min_messages` | `warning` | 保持当前合理值 | PostgreSQL 日志级别 |

如果其他参数本来就符合要求，只修改 `log_min_duration_statement` 即可。直接修改已关联并生效的自定义参数组中的动态参数通常无需重启，使用立即应用方式；**新关联参数组后，其修改过的静态和动态参数需在实例重启后应用**。不要为了开启慢查询直接重启生产数据库；先核实参数关联状态及维护窗口。

建议从 1 秒开始，根据实际日志量及 RDS CPU 使用情况调整。`0` 会记录所有语句耗时，通常不适合长期生产采集；`-1` 禁用该项。

### 2.3 验证实际生效值

使用已有授权数据库账号连接对应实例，执行：

```sql
SELECT name, setting, unit, source, pending_restart
FROM pg_settings
WHERE name IN (
  'log_min_duration_statement',
  'log_min_duration_sample',
  'log_statement',
  'log_duration',
  'log_destination',
  'log_min_messages'
)
ORDER BY name;
```

预期 `log_min_duration_statement` 的 `setting` 为 `1000`、`unit` 为 `ms`。

```sql
SHOW log_min_duration_statement;
-- 预期：1s
```

如果仍为 `-1`，检查实际连接的数据库、参数组名称、Apply status 是否为 `in-sync`、是否有数据库级/角色级/会话级覆盖。`pg_settings.pending_restart = false` 不代表 AWS 新参数组一定已经关联生效。

## 3. 将 RDS 日志导出到 CloudWatch Logs

### 3.1 开启 Log exports

在 RDS 控制台进入 **Databases → 目标实例 → Modify → Log exports（日志导出）**，勾选 **PostgreSQL log**，提交修改。

不需要勾选 Upgrade log 或 IAM database authentication error log。日志导出本身立即应用，无需重启实例；提交前确认没有其他待应用的数据库变更。启用后只会导出新生成的日志，不会自动补传此前的历史文件。

### 3.2 确认完整日志组名称

进入 [CloudWatch 控制台](https://console.aws.amazon.com/cloudwatch/) → **Logs → Log groups（日志组）**，确认账号和 Region 与 RDS 一致。普通 RDS PostgreSQL 通常为：

```text
/aws/rds/instance/app-test/postgresql
/aws/rds/instance/app-prod/postgresql
```

Aurora PostgreSQL 通常使用 `/aws/rds/cluster/<cluster-name>/postgresql`，其参数组与导出操作也有集群级差异；本文按普通 RDS DB instance 编写。

RDS 会创建相应的日志组和日志流。将控制台显示的**完整日志组路径**记录下来，后续 IAM 与 Collector 均按实际名称填写。

建议根据审计要求设置 CloudWatch 保留期，例如 7 天（须覆盖可接受的采集中断时长）。RDS 本地日志保留期与 CloudWatch 保留期独立。

### 3.3 产生一条测试慢查询

在测试实例执行：

```sql
SELECT pg_sleep(3); /* rds_slow_query_probe */
```

该语句不会修改业务数据。等待日志导出后，在 CloudWatch **Logs Insights** 选择目标日志组及最近 15 分钟，执行：

```sql
fields @timestamp, @message, @logStream
| filter @message like /duration:/
| filter @message like /pg_sleep/
| sort @timestamp desc
| limit 20
```

预期示例（实际前缀因参数组而异）：

```text
2026-12-16 06:30:00 UTC:10.0.0.10(51234):app@postgres:[12345]:LOG:  duration: 3003.126 ms  statement: SELECT pg_sleep(3); /* rds_slow_query_probe */
```

CloudWatch 中还会看到 Checkpoint、ERROR、连接等普通 PostgreSQL 日志，这是正常的。不要为了采集慢查询而关闭其他有价值的数据库日志；在 Collector 中过滤即可。

## 4. 为采集服务器 EC2 配置 IAM Role

### 4.1 创建角色及权限

进入 [IAM 控制台](https://console.aws.amazon.com/iam/) → **Roles → Create role**：

1. Trusted entity type：选择 **AWS service**。
2. Use case：选择 **EC2**。
3. 添加权限。测试可选择 AWS 托管策略 `CloudWatchLogsReadOnlyAccess`。
4. Role name 填写 `rds-log-collector-role`，创建角色。

如果从 EC2 的快捷创建入口进入，可能自动附带 SSM 或 CloudWatch Agent 相关策略。这些策略不是本方案所需的读取权限；需要额外添加 CloudWatch 读取策略。专用采集服务器宜从 IAM 创建最小权限角色。

**推荐生产最小权限方案：** 在 IAM → Policies → Create policy → JSON 中创建自定义策略，并将其附加到角色。对于本版本使用指定日志组（`named`）的 Receiver，读取数据调用 `logs:FilterLogEvents`；以下示例仅允许读取两组 PostgreSQL 日志。

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "ReadSelectedRDSLogGroups",
      "Effect": "Allow",
      "Action": "logs:FilterLogEvents",
      "Resource": [
        "arn:aws:logs:us-west-1:123456789012:log-group:/aws/rds/instance/app-test/postgresql:*",
        "arn:aws:logs:us-west-1:123456789012:log-group:/aws/rds/instance/app-prod/postgresql:*"
      ]
    }
  ]
}
```

替换 Region、AWS 账号 ID 与日志组名称。若使用自动发现或需要 CLI 列出日志组，另加 `logs:DescribeLogGroups`（`Resource: "*"`）。固定组采集无需给角色授予 RDS 修改权限。Receiver 也会调用 STS GetCallerIdentity 补充账号标识，该 API 无需显式授权；如果网络阻止 STS 调用，可能缺失账号属性。

托管只读策略权限较广；切换到最小权限策略并验证成功后，去除仅为本次测试临时附加的宽权限策略。不要删除其他业务依赖的权限。

### 4.2 绑定到 EC2 实例

进入 [EC2 控制台](https://console.aws.amazon.com/ec2/) → **Instances → 目标采集服务器 → Actions → Security → Modify IAM role**，选择 `rds-log-collector-role`，点击 **Update IAM role**。

如果 EC2 已有 IAM Role，不要随意替换；先评估其他应用依赖，再向已有角色增加必要策略。绑定角色一般不需要重启 EC2。

```mermaid
sequenceDiagram
    participant Ops as 运维人员
    participant IAM as IAM / Instance profile
    participant EC2 as EC2 IMDSv2
    participant OTEL as Collector 内置 AWS SDK
    participant CW as CloudWatch Logs
    Ops->>IAM: 创建 EC2 角色和只读策略
    Ops->>EC2: 绑定角色
    OTEL->>EC2: 获取 IMDSv2 token 和临时凭证
    EC2-->>OTEL: 临时凭证（自动轮换）
    OTEL->>CW: FilterLogEvents
    CW-->>OTEL: 已授权的日志事件
```

### 4.3 检查 IMDSv2

对于 Docker bridge 网络，进入 EC2 → **Actions → Instance settings → Modify instance metadata options**：

| 配置 | 建议 |
| --- | --- |
| Instance metadata service | Enabled |
| IMDS version | V2 only（token required） |
| Metadata response hop limit | `2`（Docker bridge 场景） |

AWS SDK 默认凭证链可直接获取实例角色临时凭证，不用在配置中设置 AWS Access Key / Secret Key。共享 EC2 上可能有其他容器利用 IMDS 访问同一角色，应限制不可信容器访问元数据服务，并尽量使用专用实例。修改 IMDS 选项前确认其他应用兼容 IMDSv2。

## 5. Docker Compose 部署 OpenTelemetry Collector

### 5.1 创建目录

```bash
mkdir -p ~/rds-log-collector
cd ~/rds-log-collector
sudo install -d -m 0700 -o 10001 -g 10001 data
touch .env
chmod 600 .env
```

目录结构：

```text
rds-log-collector/
├── docker-compose.yml
├── config.yaml
├── .env                 # 凭证，不提交到 Git
└── data/                # 采集状态和发送队列
```

### 5.2 docker-compose.yml

```yaml
services:
  otel-collector:
    image: otel/opentelemetry-collector-contrib:0.167.0
    container_name: rds-log-collector
    restart: unless-stopped
    user: "10001:10001"
    command: ["--config=/etc/otelcol/config.yaml"]
    env_file:
      - .env
    volumes:
      - ./config.yaml:/etc/otelcol/config.yaml:ro
      - ./data:/data
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
```

不配置 `ports`；本方案只主动访问 AWS API 和 OpenObserve。只运行一个采集副本，多个副本配置相同日志组会重复采集。

### 5.3 .env

```dotenv
AWS_REGION=us-west-1
OPENOBSERVE_ENDPOINT=https://ob.example.com/api/default
OPENOBSERVE_USERNAME=collector@example.com
OPENOBSERVE_PASSWORD='REPLACE_WITH_PASSWORD'
```

Region 填 **RDS 所在区域**，而非 EC2 所在区域。OpenObserve Endpoint 末尾为 `/api/<organization>`，不要再拼接 `/v1/logs`；OTLP HTTP Exporter 会自动追加。

使用 OpenObserve 专用写入账号和 HTTPS，不使用 root 账号。Basic Auth Extension 自动生成认证头，不用预先计算 Base64。`.env` 仅允许运维人员访问，不提交到仓库；有 Docker 管理权限的用户仍可读取容器环境变量，生产环境可进一步使用受限密钥文件或 Secret 管理系统。

### 5.4 config.yaml

以下配置针对 `v0.167.0`，使用新组件 ID（`aws_cloudwatch`、`basic_auth`、`otlp_http`），不再使用已弃用的 `batch` Processor。

```yaml
extensions:
  file_storage:
    directory: /data

  basic_auth/openobserve:
    client_auth:
      username: "${env:OPENOBSERVE_USERNAME}"
      password: "${env:OPENOBSERVE_PASSWORD}"

receivers:
  aws_cloudwatch:
    region: "${env:AWS_REGION}"
    storage: file_storage
    logs:
      poll_interval: 1m
      initial_lookback: 1h
      delay: 2m
      groups:
        named:
          /aws/rds/instance/app-test/postgresql: {}
          /aws/rds/instance/app-prod/postgresql: {}

processors:
  filter/slow_query:
    error_mode: ignore
    log_conditions:
      - 'not IsMatch(log.body, "LOG:[[:space:]]+duration:[[:space:]]+[0-9]+([.][0-9]+)?[[:space:]]+ms")'

exporters:
  otlp_http/openobserve:
    endpoint: "${env:OPENOBSERVE_ENDPOINT}"
    auth:
      authenticator: basic_auth/openobserve
    headers:
      stream-name: rds_slow_query
    sending_queue:
      enabled: true
      storage: file_storage
      batch:
        enabled: true
        sizer: items
        flush_timeout: 10s
        min_size: 500
    retry_on_failure:
      enabled: true

service:
  extensions: [file_storage, basic_auth/openobserve]
  pipelines:
    logs:
      receivers: [aws_cloudwatch]
      processors: [filter/slow_query]
      exporters: [otlp_http/openobserve]
```

| 配置项 | 说明 |
| --- | --- |
| `groups.named` | 填入精确日志组名；跨 Region 时使用不同的 Receiver 实例 |
| `poll_interval: 1m` | 定期主动获取 CloudWatch 日志 |
| `initial_lookback: 1h` | 无历史检查点时，从启动前 1 小时开始读取 |
| `delay: 2m` | 查询窗口延迟，降低 CloudWatch 迟到日志被跳过的概率 |
| `log_conditions` | 匹配失败即丢弃日志，保留包含 PostgreSQL duration 的事件 |
| `file_storage` | 保存 Receiver 检查点和 Exporter 发送队列 |
| `sending_queue.batch` | Exporter 内批量发送，替代已弃用的 Batch Processor |
| `stream-name` | 指定 OpenObserve 日志 Stream |

慢查询耗时阈值由数据库控制，Collector 不再重复判断阈值。此过滤器识别常见 stderr 慢查询格式，保留 `statement` 和扩展查询协议的 `parse / bind / execute` 耗时记录，过滤 Checkpoint 等普通事件。若数据库另行启用了全量 duration 或采样日志，需要调整过滤条件。

**多行 SQL 注意事项：** 如果 CloudWatch 将 SQL 或 DETAIL 参数拆成独立事件，只保留 duration 记录可能遗漏后续内容；必须依据实际日志样本验证，必要时放宽过滤再做关联解析。扩展协议的不同阶段各自记录耗时，不能直接将日志条数视为完整 SQL 执行次数。

### 5.5 校验、启动

确保 `config.yaml` 对容器 UID 10001 可读（不在该文件中保存实际密码）。

```bash
chmod 644 config.yaml
docker compose run --rm otel-collector validate --config=/etc/otelcol/config.yaml
docker compose up -d
docker compose ps
docker compose logs -f --tail=100
```

正常启动会出现：

```text
Everything is ready. Begin running and processing data.
```

这只表示配置加载和组件启动成功，仍需验证 AWS 读取与 OpenObserve 写入。若修改 `.env`，使用 `docker compose up -d --force-recreate`，单独 restart 不会重新注入环境变量。

## 6. 在 OpenObserve 验证及分析慢查询

再次在测试 RDS 执行 `SELECT pg_sleep(3);`，确认 CloudWatch 已收到，然后等待轮询及延迟窗口（通常数分钟，实际取决于入库延迟）。

进入 OpenObserve → **Logs → rds_slow_query**，选择最近 15–30 分钟，查询 `pg_sleep`。也可先用 SQL 查看实际字段：

```sql
SELECT *
FROM "rds_slow_query"
ORDER BY _timestamp DESC
LIMIT 20
```

OTLP 的日志 body 保存原始 PostgreSQL 文本；Receiver 还会附带 `cloudwatch.log.group.name`、日志流以及 event ID 等属性，以便区分来源和辅助排查重复采集。OpenObserve 的实际扁平化字段名以 Stream Schema 为准。

若 Schema 中存在字符串类型的 `body` 字段，可执行：

```sql
SELECT *
FROM "rds_slow_query"
WHERE body LIKE '%pg_sleep%'
ORDER BY _timestamp DESC
LIMIT 20
```

后续可在 OpenObserve Pipeline 中提取 `duration_ms`、数据库名和 SQL 文本，制作慢查询趋势图或耗时告警。解析规则应基于实际 PostgreSQL 前缀和日志格式，并验证查询参数等敏感内容不会泄露。

## 7. 常见问题及排查

```mermaid
flowchart TD
    A["OpenObserve 中没有慢查询"] --> B{"SHOW 参数是否为 1s？"}
    B -->|"否"| C["检查 DB parameter group<br/>关联状态、覆盖配置"]
    B -->|"是"| D{"CloudWatch 是否有测试慢查询？"}
    D -->|"否"| E["检查 Log exports、Region<br/>实例及日志时间范围"]
    D -->|"是"| F{"Collector 读取是否报错？"}
    F -->|"ResourceNotFound"| G["核对 Region、账号和完整日志组名"]
    F -->|"AccessDenied / Credentials"| H["检查 IAM Role、策略和 IMDSv2"]
    F -->|"没有读错误"| I{"Exporter 是否报错？"}
    I -->|"是"| J["检查 HTTPS、Endpoint、认证和队列"]
    I -->|"否"| K["检查过滤条件、延迟窗口<br/>Stream 和查询时间范围"]
    C --> B
    E --> D
    G --> F
    H --> F
    J --> I
    classDef step fill:#e0f2fe,stroke:#0284c7,color:#0c4a6e
    classDef fix fill:#fef3c7,stroke:#d97706,color:#78350f
    class A,B,D,F,I step
    class C,E,G,H,J,K fix
```

| 现象 | 原因及处理 |
| --- | --- |
| `SHOW log_min_duration_statement` 返回 `-1` | 数据库未生效；检查真实 DB parameter group、Apply status 与连接目标，不要误看 Option group |
| CloudWatch 无慢查询，只有 checkpoint | Checkpoint 是正常后台写盘日志；执行测试 SQL 并检查慢查询参数、日志导出与时间范围 |
| `ResourceNotFoundException: The specified log group does not exist` | 核对 Region、AWS 账号、完整日志组名，确认非 Aurora 路径误用；修改后重启采集器 |
| `AccessDeniedException` | 核对 EC2 当前绑定角色、策略 ARN、账号及 Region |
| `NoCredentialProviders` 或 IMDS 错误 | 检查实例角色、IMDSv2、Hop Limit 与容器网络；不要将长期 Access Key 写入配置绕过问题 |
| `permission denied` 或 storage 初始化失败 | 确保数据目录可由容器 UID 10001 读写，不用 chmod 777 |
| HTTP 401 / 403 | 检查 OpenObserve 用户密码、组织及写入权限 |
| HTTP 404 | 核对 `/api/<organization>/v1/logs` 实际路由及反代配置 |
| 发送成功但 Stream 无数据 | 检查 `stream-name`、查询时间范围、filter 条件与 OpenObserve 响应；调试时不要在生产 stdout 打印含敏感 SQL 的完整 payload |
| 日志迟到或漏采 | 比较 CloudWatch 事件时间与入库时间，按观察到的延迟增加 `delay`；检查队列、错误及持久化状态 |

可选：在安装了 AWS CLI 的授权管理端或采集服务器上验证（如果用最小权限策略，列出日志组需要额外授权）。

```bash
aws sts get-caller-identity

aws logs describe-log-groups \
  --region us-west-1 \
  --log-group-name-prefix /aws/rds/ \
  --query 'logGroups[].logGroupName' \
  --output json \
  --no-cli-pager

aws logs filter-log-events \
  --region us-west-1 \
  --log-group-name /aws/rds/instance/app-test/postgresql \
  --start-time "$(date -d '15 minutes ago' +%s)000" \
  --filter-pattern '"duration:"' \
  --query 'events[].message' \
  --output json \
  --no-cli-pager
```

AWS CLI 无输出时，先去掉 query/table 格式、明确 Region 与账号。以上日期命令适用于 GNU/Linux。

## 8. 日常运维与验收

- 在 CloudWatch、OpenObserve 设置符合审计与成本要求的保留期，例如分别 7 天、30 天。CloudWatch 日志写入、存储和 API 调用可能产生费用。
- 保留 `data/`，定期检查磁盘使用量、队列积压、发送失败及采集延迟；队列与重试均有容量/时限限制，并非无限存储。
- 持久化检查点和发送队列可降低重启丢失风险，但不保证 exactly-once；迟到日志、队列耗尽、磁盘故障及超出重试期限仍可能造成漏采，重试也可能产生重复。
- 更新 Collector 前查看版本变更，保留配置并在停止服务后备份持久化目录。更换 Receiver/Exporter 的组件 ID、Region 或日志组可能改变采集状态的对应关系，需确认队列已排空，避免遗漏或重采。
- 慢查询可能携带敏感 SQL 字面量或 bind 参数值。限制日志读取权限、使用 HTTPS、按需求设置保留期，并根据数据保护要求评估 `log_parameter_max_length` 与脱敏规则。
- 如慢查询日志量过大，先提高 `log_min_duration_statement`，并观察 RDS 开销。需要回退时，可停止 Collector 并将参数恢复到修改前的值；不要删除已有日志和持久化状态。关闭 CloudWatch 导出会影响其他日志消费者，应单独评估。

验收清单（先测试，后生产）：

- [ ] 实际数据库参数为 1s，且关联的 DB parameter group 同步。
- [ ] CloudWatch 能查询到测试慢查询日志。
- [ ] EC2 使用 IAM Role 临时凭证，未配置长期 AWS 密钥。
- [ ] Collector 配置校验通过，持续轮询无错误。
- [ ] OpenObserve 收到慢查询日志，能区分来源、查看 SQL 和耗时；正常 Checkpoint 日志未进入慢查询 Stream。
- [ ] 验证多行 SQL、扩展协议日志及采集器重启后的行为。
- [ ] 验证发送失败时的重试、队列和恢复情况，确认 IAM 权限及日志保留期。

## 9. 参考文档

- [AWS RDS PostgreSQL 日志文件和 CloudWatch 导出](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_LogAccess.Concepts.PostgreSQL.html)
- [AWS 修改 DB 参数组](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_WorkingWithParamGroups.Modifying.html)
- [AWS 关联 DB 参数组](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_WorkingWithParamGroups.Associating.html)
- [PostgreSQL 日志参数（18）](https://www.postgresql.org/docs/18/runtime-config-logging.html)
- [AWS EC2 绑定 IAM Role](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/attach-iam-role.html)
- [AWS IMDS 配置](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-instance-metadata-options.html)
- [CloudWatch Logs 权限](https://docs.aws.amazon.com/service-authorization/latest/reference/list_logs.html)
- [OpenTelemetry AWS CloudWatch Receiver v0.167.0](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/receiver/awscloudwatchreceiver)
- [OpenTelemetry Basic Auth Extension v0.167.0](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/extension/basicauthextension)
- [OpenTelemetry Filter Processor v0.167.0](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/processor/filterprocessor)
- [Collector Batch Processor 迁移说明](https://opentelemetry.io/blog/2026/collector-batching-migration/)
- [OpenObserve OTLP 日志接入](https://openobserve.ai/docs/ingestion/logs/otlp/)

本文配置依据上述版本文档及采集链路设计整理，部署时请以实际 `validate` 结果和端到端验收为准。
