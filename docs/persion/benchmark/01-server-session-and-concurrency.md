# Server、Session 与并发性能 Benchmark 计划

> 主要入口：`benchmark/custom/session_contention_benchmark.py`。
>
> 本计划覆盖 HTTP/SDK、资源导入、检索、Session、后台队列、模型和持久化共同构成的端到端链路。

## 1. 要回答的问题

1. 健康检查和轻量 API 的基础开销是多少？
2. `add_resource`/`commit_session` 返回 task id 后，真正完成和可检索还要多久？
3. 纯检索与资源/Session 混合写入时，p95/p99 退化多少？
4. SDK、复用 HTTP client 的 CLI、每请求启动 CLI 子进程各自增加多少开销？
5. 客户端并发、HTTP worker、Queue worker、Embedding/VLM 并发的最佳组合是什么？
6. 饱和时先出现模型限流、队列积压、路径锁、目录竞态、CPU、I/O 还是内存瓶颈？
7. 停止发压后需要多久排空，正常/强制停机是否会丢任务或留下不可恢复状态？

## 2. 测量边界

```text
benchmark worker
  -> Python SDK / CLI HTTP / CLI subprocess
  -> HTTP + auth + router
  -> Resource / Retrieval / Session service
  -> AGFS + QueueFS + VectorDB
  -> Embedding / VLM / rerank provider
  -> task completion and result visibility
```

它是端到端基准，不能仅凭一个慢请求判断 VectorDB 慢。需要再用 Vector/cuVS 微基准和调用 trace
分层。

## 3. 当前并发基线

### 3.1 Benchmark 客户端 profile

源码 `PROFILE_DEFAULTS` 的实际值如下：

| 参数 | smoke | standard | stress | 含义 |
| --- | ---: | ---: | ---: | --- |
| `resource_count` | 6 | 24 | 80 | 预置资源任务数 |
| `session_count` | 6 | 24 | 80 | Session 数 |
| `messages_per_session` | 3 | 6 | 8 | 每 Session 消息数 |
| `resource_concurrency` | 2 | 6 | 16 | 资源提交 worker 数 |
| `search_concurrency` | 2 | 8 | 24 | retrieval 阶段 worker 数 |
| `session_concurrency` | 2 | 8 | 24 | 写消息 worker 数 |
| `commit_concurrency` | 2 | 6 | 16 | Session commit worker 数 |
| `mixed_concurrency` | 4 | 16 | 48 | 混合阶段 worker 数 |
| `phase_seconds` | 8 s | 30 s | 60 s | 单项持续负载阶段时间 |
| `mixed_seconds` | 12 s | 60 s | 180 s | 混合阶段时间 |
| `warmup_seconds` | 1 s | 3 s | 5 s | health warmup 时间 |

所有值都能通过同名命令行参数覆盖。profile 是起点，不是已证明的最佳设置。

### 3.2 Server 源码默认值

| 层 | 默认并发 | 配置/源码含义 |
| --- | ---: | --- |
| Uvicorn worker process | 1 | `server.workers` 或 `--workers` |
| Embedding queue/provider | 10 | `embedding.max_concurrent` |
| Semantic/VLM | 32 | `vlm.max_concurrent` |
| ExternalParse queue | 4 | `queue_workers.external_parse.max_concurrent` |
| AddResource queue | 4 | `queue_workers.add_resource.max_concurrent` |
| vectors-only 文件向量化 | 8/job | `queue_workers.add_resource.file_vectorization_concurrency` |
| SessionCommit queue | 8 | `queue_workers.session_commit.max_concurrent` |
| UserDeletion queue | 1 | 源码固定串行 |
| Task store I/O | 8 | `TaskTracker` 默认 limiter |

每个持久队列有一个独立 worker thread，线程内用 asyncio semaphore 限制 in-flight job。
`SemanticProcessor` 内还会用 `vlm.max_concurrent` 限制 LLM 调用。因此“VLM 32”不表示一定有
32 个 CPU 线程，也不表示上游 endpoint 能承受 32 并发。

多 Uvicorn worker 必须谨慎测试：本地 workspace 有进程级数据目录锁，QueueFS namespace 也有
shared/worker 语义。不能为了提高 HTTP 吞吐直接设成 4 后忽略存储所有权和后台消费者重复问题。

## 4. 参数逐项说明

| 参数 | 默认/来源 | 影响 | 实验时注意 |
| --- | --- | --- | --- |
| `--server-url` | 1935；本机实际 1933 | 目标 Server | 必须显式传 1933，避免测错服务 |
| `--api-key` | env 或测试默认值 | trusted/auth | trusted 可传空；结果不得保存密钥 |
| `--account`,`--user` | default | tenant/owner filter | 多租户实验需单独变化 |
| `--timeout` | 60 s | 单请求/CLI 超时 | 变大只能减少客户端超时，不能提高服务能力 |
| `--adapters` | 三种全开 | 调用路径 | 基线先 `sdk`，再分开对比 |
| `--profile` | standard | 一组规模/并发/时间默认值 | 每个值仍可覆盖 |
| `--resource-count` | profile | 预置异步任务量 | 小于并发时不能测稳态 |
| `--session-count` | profile | Session 数据规模 | 影响 commit task 数和锁分布 |
| `--messages-per-session` | profile | commit 输入长度 | 影响 token、VLM 和存储时间 |
| `--resource-concurrency` | profile | 同时提交资源 worker | 与 AddResource 4、Embedding 10 联动 |
| `--search-concurrency` | profile | find/search worker | 会竞争 VLM/Vector/AGFS |
| `--session-concurrency` | profile | 消息写并发 | 同一 Session 与跨 Session 需分开测 |
| `--commit-concurrency` | profile | commit 提交并发 | accepted 很快，后台才是主要工作 |
| `--mixed-concurrency` | profile | 多操作随机混合 worker | 用于观察 contention，不能替代单项曲线 |
| `--phase-seconds` | profile | 单项测量时长 | 太短时 p99 和稳态无意义 |
| `--mixed-seconds` | profile | 混合持续时间 | standard 至少 60 s，soak 更长 |
| `--warmup-seconds` | profile | health warmup | 不会完整预热模型与索引 |
| `--drain-timeout` | 60 s | 后台任务排空预算 | 应大于已知 add-resource p99；另报真实 drain |
| `--task-poll-interval` | 1 s | task 状态轮询 | 太小会增加 TaskStore I/O 干扰 |
| `--request-window-seconds` | 5 s | 时间窗口聚合 | 用于看吞吐/尾延迟随时间变化 |
| `--find-limit` | 10 | find Top-K | Top-K 必须固定 |
| `--seed` | 42 | 混合操作选择 | A/B 固定；多 seed 验证稳健性 |
| `--clear-before-run` | true | 删除测试前缀历史数据 | 只清理固定边界；共享环境先确认 |
| `--cleanup-at-end` | false | 结果写出后清理 | 调试失败时先保留数据，复查后清理 |
| `--output-dir` | UTC 时间目录 | 原始证据 | 每次独立目录，禁止覆盖 |

## 5. 指标与预期

### 5.1 请求级指标

- health：只测 HTTP/router 基础状态；期望 100% 成功，作为网络抖动下限；
- add_resource/commit_session：这里的低延迟主要是 accepted latency，不等于处理完成；
- add_message：测 Session 持久化和锁；同 Session 冲突与跨 Session 吞吐要拆开；
- find：基础向量/层级检索；
- search：包含意图理解/查询扩展等更复杂链路，可能调用 VLM；
- get_task/wait_processed：task store 和排空观测自身也产生负载。

功能 smoke 期望所有请求成功、所有后台 task completed、最终 pending/in-progress 为 0。若脚本
退出码为 0，但报告中存在失败或 failed task，仍判为未通过。

### 5.2 后台任务指标

| 指标 | 含义 | 期望 |
| --- | --- | --- |
| local task latency | 客户端收到 task id 到观察到终态 | 包含轮询粒度和网络 |
| server task latency | Server task created_at 到 updated_at | 更接近服务端生命周期，但仍是粗粒度 |
| task completed rate | completed/全部 task | 功能 smoke 100% |
| task failed rate | failed/全部 task | 0%；必须按根因归类 |
| drain time | 发压结束到全部终态 | 随负载有界，不应无限增长 |
| max pending/in-progress | 峰值积压 | 找容量点时观察其是否恢复 |

### 5.3 竞争退化

报告中的 retrieval → mixed p95 变化：

```text
delta = (mixed_p95 - retrieval_p95) / retrieval_p95 * 100%
```

它用于回答混合写入是否拖慢检索。建议本地门禁初值为 p95 退化不超过 15%，但前提是两个阶段
都有足够成功样本且没有模型功能错误。失败请求不能从延迟样本中静默删掉后宣称变快。

## 6. 运行步骤

### 6.1 Gate：环境与配置

```bash
cd /data/nvme0/liangjunhao/workspace/openviking/OpenViking-0.4.15

openviking-server --version
ov --version
openviking-server doctor
curl -fsS http://127.0.0.1:1933/health
```

记录脱敏配置中的：Server workers、QueueFS backend/mode、所有 `max_concurrent`、模型名称、
VectorDB backend、workspace、grep/cuvs 参数。Doctor 全 PASS 只说明最小探针通过，不保证具体
benchmark path 使用相同的 `thinking`、prompt 或请求参数。

### 6.2 最小功能 smoke

```bash
python benchmark/custom/session_contention_benchmark.py \
  --server-url http://127.0.0.1:1933 \
  --api-key "" \
  --account default \
  --user default \
  --profile smoke \
  --adapters sdk \
  --drain-timeout 180
```

当前已知 add-resource p95 约 73 s，因此 60 s 默认 drain 不足以判定任务永远不完成。180 s 是
观测预算，不是性能修复。失败时先保留测试数据和日志；确认后再加 `--cleanup-at-end`。

### 6.3 单项基线

脚本 profile 会串行运行各阶段，正式测量前先用覆盖参数把目标并发固定为 1：

```bash
python benchmark/custom/session_contention_benchmark.py \
  --server-url http://127.0.0.1:1933 \
  --api-key "" \
  --profile standard \
  --adapters sdk \
  --resource-concurrency 1 \
  --search-concurrency 1 \
  --session-concurrency 1 \
  --commit-concurrency 1 \
  --mixed-concurrency 1 \
  --phase-seconds 60 \
  --mixed-seconds 60 \
  --drain-timeout 300
```

它给出单并发正确性和延迟下限。资源/commit 的 task 数应足以让队列进入稳态。

### 6.4 分项并发阶梯

不要一次把五类并发都放大。顺序：

1. search：`1,2,4,8,16,24,32`；
2. resource：`1,2,4,6,8,12,16`；
3. Session message：`1,2,4,8,16,24`；
4. commit：`1,2,4,8,12,16`；
5. mixed：`1,2,4,8,16,24,32,48`。

示例：固定其他值，只测 search concurrency 8：

```bash
python benchmark/custom/session_contention_benchmark.py \
  --server-url http://127.0.0.1:1933 \
  --api-key "" \
  --profile standard \
  --adapters sdk \
  --resource-concurrency 1 \
  --search-concurrency 8 \
  --session-concurrency 1 \
  --commit-concurrency 1 \
  --mixed-concurrency 1 \
  --phase-seconds 60 \
  --mixed-seconds 0 \
  --drain-timeout 300 \
  --output-dir benchmark/results/openviking_server_load/search-c8-run1
```

脚本仍会执行准备阶段；分析时只使用目标 scenario。每级至少独立运行 3 次，拐点附近 5 次。

### 6.5 SDK/CLI 分层

```bash
# SDK 与共用 HTTP client 的 CLI
python benchmark/custom/session_contention_benchmark.py \
  --server-url http://127.0.0.1:1933 --api-key "" \
  --profile standard --adapters sdk,cli-http --drain-timeout 300

# 真实 CLI 子进程，必须单独测
python benchmark/custom/session_contention_benchmark.py \
  --server-url http://127.0.0.1:1933 --api-key "" \
  --profile standard --adapters cli-subprocess \
  --ov-bin target/release/ov --drain-timeout 300
```

CLI 二进制与 Server 版本必须记录。`cli-subprocess` 包含每请求进程启动，不能与 SDK 的 Server
内部性能直接比较。

### 6.6 同 Session 与跨 Session 竞争

现有 harness 主要分散到多个 Session。为定位锁问题，应增加/扩展两个场景：

- same-session：N 个 worker 并发写同一个 Session，测预期串行化、失败和公平性；
- sharded-session：N 个 worker 各写不同 Session，测无共享路径下的上限。

两者相减才能判断是全局存储锁还是 Session/path 局部锁。当前 `lock acquire timed out after 0ms`
必须以这两个场景复现，而不是仅提高 timeout。

## 7. Server 内部并发调优矩阵

### 7.1 第一阶段：客户端与 Queue worker

| 实验 | 客户端并发 | AddResource | SessionCommit | Embedding | VLM | 目的 |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| Q0 | 1 | 1 | 1 | 1 | 1 | 串行正确性和下限 |
| Q1 | 4 | 4 | 8 | 10 | 32 | 当前源码默认附近 |
| Q2 | 8 | 2 | 4 | 5 | 8 | 降低上游/锁压力 |
| Q3 | 8 | 4 | 8 | 10 | 16 | 单独降低 VLM |
| Q4 | 16 | 8 | 8 | 16 | 16 | 增加 resource/embedding |
| Q5 | 32 | 8 | 16 | 16 | 32 | 高负载探索 |

矩阵只是建议采样点。每次只改变一列完成单因素曲线后，再跑组合。若模型 endpoint 限制小于
本地 `max_concurrent`，优先把本地值降到上游可承受范围以减少排队和重试。

### 7.2 Uvicorn worker

按 `1 -> 2 -> 4` 测，但每个 worker 必须使用被支持的 QueueFS/storage 部署模式。验收包括：

- 能否正常启动，不绕过 process lock；
- 是否只有预期消费者处理一个持久任务；
- task status 对所有 worker 一致；
- 不出现重复 ack、重复 memory、SQLite busy/lock 和数据损坏；
- HTTP QPS 提升是否抵消跨进程内存和缓存重复。

如果共享本地 workspace 的多 worker 不安全，应采用“一实例一 workspace/collection + 上层分片”
作为独立架构实验，而不是设置 `skip_process_lock=true`。

## 8. 监控与定位

假设 Server PID 已确认：

```bash
pidstat -p <server-pid> -rudw 1
mpstat -P ALL 1
numastat -p <server-pid>
perf stat -p <server-pid> -e task-clock,context-switches,cpu-migrations,page-faults,cycles,instructions,cache-misses
```

另开窗口周期记录 `/api` 暴露的 system/queue 状态。需要至少关联四条时间线：请求窗口、task
状态、Server 日志、系统监控。只看整轮平均 CPU 会掩盖 VLM 等待和短时锁冲突。

### 症状到下一步

| 症状 | 优先检查 |
| --- | --- |
| CPU 低、latency 高 | 模型/远端存储等待、锁、队列、网络重传 |
| 单核满、总 CPU 低 | Python/序列化/单线程 native path；绑核不会自动并行 |
| context switch 暴增 | worker/线程过多、锁竞争 |
| pending 单调增长 | 到达率 > 后台服务率；降低客户端或提高真正瓶颈层能力 |
| accepted 快、completed 慢 | 异步队列/模型/Embedding，而非 HTTP router |
| p50 稳定、p99 激增 | 竞态、限流重试、GC、跨 NUMA、cold rebuild |
| 同 Session 失败、跨 Session 正常 | Session/path lock 语义 |
| 两者都失败 | 全局存储、QueueFS 或 provider 限制 |

## 9. 当前实测基线摘要

2026-08-20 的 `sdk + smoke` 运行目录为：
`benchmark/results/openviking_server_load/20260820T122354Z/`。

| 项目 | 当前值 | 判定 |
| --- | ---: | --- |
| 请求数 / 失败 | 397 / 10 | 未通过 |
| 总成功率 | 97.48% | 低于功能门禁 |
| find p50/p95/p99 | 214.14 / 5538.99 / 5712.14 ms | 长尾明显 |
| search 成功率 | 61.11% | 模型参数兼容失败 |
| search p50/p95/p99 | 245.53 / 7588.62 / 7713.27 ms | 含失败路径，不可作正常基线 |
| add-resource accepted p95 | 83.78 ms | 仅提交延迟 |
| add-resource task p50/p95/max | 56.11 / 73.28 / 77.30 s | 默认 60 s drain 不足 |
| commit accepted p95 | 141.58 ms | 仅提交延迟 |
| SessionCommit task | 9 failed | 未通过 |
| retrieval→mixed find p95 | +8.23% | 样本少，仅作线索 |

失败、根因假设和复现矩阵详见
[已观测问题与优化实验矩阵](05-observed-issues-and-optimization.md)。这些失败不会从后续结果中删除。

## 10. 结果验收清单

- [ ] 完整命令、源码/二进制版本、脱敏配置、数据 seed 已保存；
- [ ] 客户端、HTTP、各队列、Embedding/VLM、Vector/GPU 并发均已记录；
- [ ] 请求 accepted、task completed、searchable 三种延迟分开；
- [ ] 所有失败按根因分类并保留原始日志；
- [ ] 结束后队列归零，未依赖强制退出清理；
- [ ] p95/p99 的请求样本数足够；
- [ ] 并发曲线而非单个并发点用于选择容量；
- [ ] 性能提升没有以 Recall/Accuracy、错误率或成本恶化为代价；
- [ ] NUMA/绑核结果注明 CPU 和内存策略；
- [ ] 至少 5 次独立运行汇总中位数 ± MAD。
