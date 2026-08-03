support · 个人运维支持平台

本仓库是本机(Windows 22H2 + Docker Desktop)上常用的**基础组件 + 可观测性平台**的 docker-compose 集合。目标:所有服务一键拉起、互不耦合、跨组件数据互通。

## 目录结构

```
01-support/
├── 01-db/                          # 数据库服务
│   ├── 00-mysql/                   #   MySQL 8.0
│   ├── 01-postgres/                #   PostgreSQL 15
│   └── 02-clickhouse/              #   ClickHouse 22.8  ← 同时作为 trace 长期存储
├── 02-monitor/                     # 可观测性平台(LGTM + OTel)
│   ├── 01-grafana/                 #   展示层
│   ├── 02-prometheus/              #   指标存储
│   ├── 03-loki/                    #   日志存储
│   ├── 05-tempo/                   #   链路追踪存储
│   ├── 06-otel-collector/          #   统一接入与路由
│   ├── 07-skywalking/              #   备选方案(按需启用)
│   └── 08-openobserve/             #   轻量一体备查(已接入 OTel 链路)
└── 99-ai/                          # AI 工具
    └── 01-n8n/                     #   n8n 工作流(连远端 Postgres)
```

---

## 02-monitor 架构

### 设计目标

- **统一接入**:应用只发 OTLP,不用关心后端存哪里
- **三件套闭环**:Metrics / Logs / Traces 全链路可观测
- **可独立启停**:所有服务共享一个外部 Docker 网络,互不依赖
- **数据双写**:链路数据同时写 Tempo(短期查询)和 ClickHouse(长期 SQL 分析)

### 架构图

```
┌──────────────────────────────────────────────────────────────────┐
│                    monitor-net  (external)                        │
│                                                                  │
│  主机 /proc /sys                                                  │
│       │ bind mount                                               │
│       ▼                                                          │
│  ┌────────────────┐    /metrics    ┌────────────────┐            │
│  │ node-exporter  │ ──────────────▶│  Prometheus    │◀─┐         │
│  │   :9100        │                │    :9090       │  │ scrape  │
│  └────────────────┘                └────────────────┘  │ :8888   │
│                                                   │      │         │
│                                                   │      ▼         │
│                                                   │  ┌────────────────┐
│  ┌────────────────┐  OTLP   ┌────────────────┐   │  │ otel-collector  │
│  │   应用服务      │ ──────▶ │ otel-collector  │───┘  │ :4317/:4318/    │
│  │  (Java/Go/..)  │         │   (统一接入)     │      │   :8888/:13133  │
│  └────────────────┘         └─────┬──────────┘      └────┬───────────┘
│                                   │ batch                 │
│                                   │                       │
│              ┌────────────────────┼────────────────────┐  │
│              │                    │                    │  │
│              ▼                    ▼                    ▼  │
│       ┌──────────┐         ┌──────────┐         ┌──────────┐
│       │  Tempo   │         │   Loki   │         │ClickHouse│
│       │  :3200   │         │  :3100   │         │  :9000   │
│       │ (trace)  │         │  (log)   │         │ (trace   │
│       └────▲─────┘         └────▲─────┘         │ 长期存储) │
│            │                    │                └────▲─────┘
│            │                    │                     │
│            └────────┬───────────┘                     │
│                     │ query                          │
│                     ▼                                │
│              ┌────────────────┐                      │
│              │    Grafana     │ ◀────────────────────┘
│              │     :3000      │  SQL 查询
│              └────────────────┘
│
│  上面 3 个 exporter 之外,otlphttp/openobserve 也接收同样数据:
│       ┌──────────────────┐
│       │   OpenObserve    │  轻量备查,自带 UI
│       │      :5080       │
│       └────────▲─────────┘
│                │ (独立查询入口,不依赖 Grafana)
└──────────────────────────────────────────────────────────────────┘
```

### 各组件职责

| 组件 | 镜像 | 角色 |
|---|---|---|
| **Grafana** | `grafana/grafana:11.5.2` | 展示层;provisioning 自动注入 4 个数据源 + 1 个默认面板 |
| **Prometheus** | `prom/prometheus:v2.53.4` | 指标 TSDB;主动拉取 node-exporter 与 otel-collector,30 天保留 |
| **node-exporter** | `prom/node-exporter:v1.8.2` | 暴露主机 CPU/内存/磁盘/网络指标 |
| **Loki** | `grafana/loki:3.5.0` | 日志存储;通过 OTLP HTTP 接收,本地文件存储 |
| **Tempo** | `grafana/tempo:2.7.1` | 链路追踪;OTLP 接收,168h 保留 |
| **OTel Collector** | `otel/opentelemetry-collector-contrib:0.120.0` | 统一接入:收 OTLP → 批量 → 分发到 5 个后端 |
| **ClickHouse** | `clickhouse/clickhouse-server:22.8` | 复用 01-db 中的实例,作为 trace 长期 SQL 存储 |
| **OpenObserve** | `public.ecr.aws/zinclabs/openobserve:latest` | 轻量备查路径,同时收 metrics/logs/traces,自带 UI |

### OTel Collector 路由表

| 信号 | Receiver | Processors | Exporters |
|---|---|---|---|
| **Traces** | `otlp` (gRPC :4317 / HTTP :4318) | `batch` | `otlp/tempo` (短期) + `clickhouse` (长期 SQL) + `otlphttp/openobserve` (备查) |
| **Metrics** | `otlp` | `batch` | `prometheus` (自暴露 :8888 → prometheus 抓取) + `otlphttp/openobserve` (备查) |
| **Logs** | `otlp` | `batch` | `loki` (`http://loki:3100/loki/api/v1/push`) + `otlphttp/openobserve` (备查) |

OTel Collector 的 OpenObserve exporter 通过 `basicauth` 扩展从 `08-openobserve/.env` 读取凭证。

---

## OpenObserve(备查路径)

为避免单点故障和"再装一套备查体系"的高成本,在 02-monitor 顶层加了一台 OpenObserve 作为**冗余的轻量备查**:

- **角色**:与 Tempo/Loki/Prometheus 并列,OTel Collector 三种信号都发一份给它
- **接入**:通过 `basicauth` 扩展 + `otlphttp` exporter,OTLP 协议直推
- **凭证**:`02-monitor/08-openobserve/.env`(`ZO_ROOT_USER_EMAIL` / `ZO_ROOT_USER_PASSWORD`)
- **访问**:http://localhost:5080 (凭据见 .env)
- **数据保留**:默认本地文件存储,容器重启不丢

需要时可在 OpenObserve Web UI 里同时看 metrics/logs/traces,作为 Grafana 失效或被墙时的备查通道。

Collector 同时开启 `health_check` (:13133) 与 `pprof` (:1777) 扩展,Docker 已配置 healthcheck,异常会自动重启。

---

## 端口与服务

### 01-db

| 服务 | 主机端口 | 容器端口 | 凭据 |
|---|---|---|---|
| MySQL | **3307** | 3306 | root / `Root123@` · DB: `ghost` |
| Postgres | **5433** | 5432 | postgres / `Root123@` · DB: `ghost` |
| ClickHouse HTTP | 8123 | 8123 | 无认证 |
| ClickHouse TCP | **9001** | 9000 | 无认证 |

> 主机端口做了偏移,避开本机已装的 MySQL/Postgres/Node 占用。

### 02-monitor

| 服务 | 主机端口 | 访问 |
|---|---|---|
| Grafana | 3000 | http://localhost:3000 (admin / admin) |
| Prometheus | 9090 | http://localhost:9090 |
| Loki | 3100 | http://localhost:3100 |
| Tempo | 3200 | http://localhost:3200 |
| otel-collector gRPC | 4317 | — |
| otel-collector HTTP | 4318 | — |
| otel-collector metrics | 8888 | http://localhost:8888/metrics |
| otel-collector health | 13133 | http://localhost:13133/ |
| otel-collector pprof | 1777 | http://localhost:1777/debug/pprof/ |
| node-exporter | 9100 | http://localhost:9100/metrics |
| OpenObserve | 5080 | http://localhost:5080 (见 `08-openobserve/.env`) |

---

## 快速启动

```powershell
# 0. 启动 Docker Desktop

# 1. 第一次必须先建外部网络(只需一次)
docker network create monitor-net

# 2. 启动后端存储
cd 01-db/02-clickhouse      && docker compose up -d
cd ../../02-monitor/05-tempo && docker compose up -d
cd ../03-loki               && docker compose up -d
cd ../02-prometheus         && docker compose up -d

# 3. 启动 OTel Collector(会建 clickhouse 表)
cd ../06-otel-collector     && docker compose up -d

# 4. 启动 OpenObserve(备查路径,首次启动较慢约 30s)
cd ../08-openobserve        && docker compose up -d

# 5. 启动 Grafana(首次会装 ClickHouse 插件)
cd ../01-grafana            && docker compose up -d

# 6. 检查
docker compose ps                                 # 所有服务应为 healthy
docker exec -it clickhouse clickhouse-client -q "SHOW TABLES FROM otel"
curl http://localhost:5080/healthz                # OpenObserve 健康
```

---

## 验证三件套

> 下面任一验证脚本发起后,数据会同时落到 4 个后端(Tempo / ClickHouse / Loki / OpenObserve)。
> 验证 OpenObserve 只需登录 http://localhost:5080 在 Streams 页面选 `default` 即可看到对应流。

### 发一条 trace(同时验证 Tempo + ClickHouse + OpenObserve)

```powershell
$body = @'
[{
  "resourceSpans": [{
    "resource": {"attributes":[{"key":"service.name","value":{"stringValue":"trace-test"}}]},
    "scopeSpans": [{
      "spans": [{
        "traceId":"0af7651916cd43dd8448eb211c80319c",
        "spanId":"b7ad6b7169203331",
        "name":"test-span",
        "startTimeUnixNano":"1700000000000000000",
        "endTimeUnixNano":"1700000001000000000",
        "kind":1
      }]
    }]
  }]
}]
'@
Invoke-RestMethod -Method Post -Uri "http://localhost:4318/v1/traces" `
  -ContentType "application/json" -Body $body

# Tempo 查(看 trace)
# http://localhost:3200 → Search traceId
# 或在 Grafana Explore 用 Tempo 数据源查 { trace_id = "0af7651916cd43dd8448eb211c80319c" }

# ClickHouse 查(SQL)
docker exec -it clickhouse clickhouse-client --query "SELECT ServiceName, SpanName FROM otel.otel_traces"

# OpenObserve 查
# http://localhost:5080 → Streams → default → traces → 看最新条目
```

### 发一条 log(同时验证 Loki + OpenObserve)

```powershell
$body = @'
[{
  "resourceLogs": [{
    "resource": {"attributes":[{"key":"service.name","value":{"stringValue":"log-test"}}]},
    "scopeLogs": [{
      "logRecords": [{
        "timeUnixNano":"1700000000000000000",
        "severityText":"INFO",
        "body":{"stringValue":"hello from otel"}
      }]
    }]
  }]
}]
'@
Invoke-RestMethod -Method Post -Uri "http://localhost:4318/v1/logs" `
  -ContentType "application/json" -Body $body
```

- **Grafana**:Explore → Loki 数据源 → `{service_name="log-test"}`
- **OpenObserve**:Streams → default → logs → 看最新条目

### 验证 OpenObserve 独立访问

```powershell
# 1. 登录获取 token
$body = '{"email":"admin@example.com","password":"Admin@123"}'  # 默认凭证,需与 08-openobserve/.env 一致
$token = (Invoke-RestMethod -Method Post -Uri "http://localhost:5080/api/default/auth/login" `
  -ContentType "application/json" -Body $body).data.token

# 2. 列出 stream
Invoke-RestMethod -Headers @{Authorization="Basic $token"} `
  -Uri "http://localhost:5080/api/default/streams" | ConvertTo-Json -Depth 3
```

> 上面的凭证是占位默认值,实际凭据以 `02-monitor/08-openobserve/.env` 为准。

### 应用侧接入(Spring Boot 示例)

```yaml
# application.yml
otel:
  service:
    name: my-app
  exporter:
    otlp:
      endpoint: http://otel-collector:4317
      protocol: grpc
  metrics:
    exporter: otlp
  traces:
    exporter: otlp
  logs:
    exporter: otlp
```

业务代码直接 `log.info("...")` 即可同时落地 metrics/traces/logs 三件套,无需额外接后端。

---

## Grafana 内置

- **数据源**(自动 provisioning):Prometheus、Loki、Tempo、ClickHouse
- **默认面板**:`Observability / Observability Overview` 包含:
  - 节点 CPU 使用率
  - Trace 接收速率
  - 日志流入速率
  - 最近 Trace 列表
- **关联**:Tempo 已配 `tracesToLogsV2` → Loki,可从 trace 直接跳到对应日志

---

## OpenObserve 备查入口

不依赖 Grafana 的独立查询 UI,Grafana 不可用时仍能查所有数据。

| 项 | 值 |
|---|---|
| Web UI | http://localhost:5080 |
| 默认凭据 | `02-monitor/08-openobserve/.env` 中的 `ZO_ROOT_USER_EMAIL` / `ZO_ROOT_USER_PASSWORD` |
| 凭证变更 | 只需改 `.env`,同时 `06-otel-collector` 会通过 `env_file` 自动同步 |
| 启停 | `cd 02-monitor/08-openobserve && docker compose up/down -d` |
| 仪表盘 | Streams → default → traces / logs / metrics 三选一 |

**何时用 OpenObserve**:
- Grafana 插件加载失败、起不来、被代理墙了
- 想用统一 UI 一次性看 metrics+logs+traces 关联
- 想做轻量的临时 SQL 查询(类似 ClickHouse 体验)

---

## 网络拓扑

所有 02-monitor 服务 + ClickHouse 都挂在同一个外部网络 `monitor-net` 上。MySQL/Postgres 因为只供本机应用使用,未加入该网络,各自使用默认 bridge。

```powershell
docker network inspect monitor-net --format '{{range .Containers}}{{.Name}} {{end}}'
# 应输出大致:grafana prometheus node-exporter otel-collector tempo loki clickhouse openobserve
```

---

## 关键设计决策

| 决策 | 原因 |
|---|---|
| 统一外部网络 `monitor-net` | 任意服务可独立启停,`docker compose down` 不会误删网络 |
| OTel Collector 统一接入 | 切换后端只改 Collector,应用侧零改动 |
| 链路双写 Tempo + ClickHouse | Tempo 适合按 trace_id 快查,ClickHouse 适合长期 SQL 聚合 |
| 主机端口偏移(3307/5433/9001) | 避开本机已装的服务端口冲突 |
| 数据全部 bind mount 到本地 | 简单透明,直接复制即可备份 |
| Loki 走 OTel 而非 promtail | 复用同一接入层,减少组件 |
| OpenObserve 通过 basicauth + otlphttp 接入 | 与 Grafana 互为独立查询入口,凭证集中在 `.env` |

---

## 已知缺口

- [ ] 告警通道(目前只有数据可视化,无 Alertmanager)
- [ ] Exemplar 关联(metrics traceId 关联)
- [ ] 采样率策略(全量采集,生产前需加 tail_sampling)
- [ ] 多副本 / 高可用(单机部署,适合本地开发)
- [ ] 远端备份(loki/tempo 长期数据未外发 S3/MinIO)
- [ ] OpenObserve 接入到 6 个独立端口(9091/5081 等)以避免端口冲突
- [ ] OpenObserve 仪表盘 provisioning(目前需手动建)
