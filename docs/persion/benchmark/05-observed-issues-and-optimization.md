# 已观测问题、并发优化与 NUMA/绑核实验矩阵

> 本文把 2026-08-20 的真实测试失败当作可复现的工程基线。状态分为“观测事实”“源码线索”
> 和“待验证假设”，避免将一次现象直接写成确定根因。

## 1. 当前环境事实

### 1.1 软件和服务

| 项目 | 当前事实 |
| --- | --- |
| 源码/Server | OpenViking 0.4.15，本项目重新编译后启动 |
| Python | `/usr/bin/python3`，Python 3.11.6；用户级安装项目依赖 |
| CLI | `~/.local/bin/ov`，0.4.15 |
| Server entry | `~/.local/bin/openviking-server`，0.4.15 |
| Server | `http://127.0.0.1:1933`，health HTTP 200，trusted |
| 配置 | `~/.openviking/ov.conf`，不要复制密钥到结果/文档 |
| Embedding | Volcengine `doubao-embedding-vision`，1024D；Doctor probe PASS |
| VLM | Volcengine `glm-latest`，Doctor probe PASS |
| Doctor 依赖 | 最初因 SOCKS 缺 `socksio` 失败；安装 `httpx[socks]` 后全 PASS |

Doctor PASS 只验证通用探针。它没有覆盖所有 session memory/search 路径上的 per-call thinking 参数。

### 1.2 CPU/NUMA

| 项目 | 当前值 |
| --- | --- |
| Architecture | AArch64 / HiSilicon |
| Logical CPUs | 192（0～191） |
| Sockets | 2 |
| Cores/socket | 48 |
| Threads/core | 2 |
| NUMA nodes | 4 |
| node 0 | CPU 0～47，约 126 GiB |
| node 1 | CPU 48～95，约 125 GiB |
| node 2 | CPU 96～143，约 125 GiB |
| node 3 | CPU 144～191，约 126 GiB |
| 近距离 | 0↔1 距离 12；2↔3 距离 12 |
| 远距离 | 两组之间距离 35～40 |
| 频率 | 1.2～2.2 GHz；boost disabled |

从距离矩阵推断 node 0/1 和 node 2/3 分别更可能属于同一 socket 的近端组合；正式归档仍应保存
`lscpu -e=CPU,NODE,SOCKET,CORE`，不要仅凭编号假定物理拓扑。

当前工具可用：`numactl`、`taskset`、`perf`、`mpstat`、`pidstat`、`sar`。当前 shell 未检测到
`nvidia-smi`/`turbostat`；GPU benchmark 应换到目标 GPU 环境。

## 2. 已完成的官方 custom smoke

### 2.1 复现命令

```bash
cd /data/nvme0/liangjunhao/workspace/openviking/OpenViking-0.4.15

/usr/bin/python3 benchmark/custom/session_contention_benchmark.py \
  --server-url http://127.0.0.1:1933 \
  --api-key "" \
  --account default \
  --user default \
  --profile smoke \
  --adapters sdk \
  --cleanup-at-end
```

结果：`benchmark/results/openviking_server_load/20260820T122354Z/`。

smoke 当时的客户端并发不是未知值：resource=2、search=2、Session message=2、commit=2、mixed=4；
资源 6 个、Session 6 个、每 Session 3 条消息；drain timeout 使用默认 60 s。

### 2.2 核心结果

| 指标 | 结果 | 解释 |
| --- | ---: | --- |
| 总请求 | 397 | 包含大量 task 轮询，不是 397 个业务 query |
| 失败 | 10 | 不能视为通过 |
| 成功率 | 97.48% | 功能 smoke 目标为 100% |
| health p95 | 2.37 ms | HTTP/router 基础链路正常 |
| find overall p50 | 214.14 ms | 典型延迟 |
| find overall p95/p99 | 5538.99 / 5712.14 ms | 严重长尾 |
| find retrieval→mixed p95 | 5047.91→5463.16 ms | +8.23%，样本少，只作线索 |
| search success | 11/18，61.11% | 模型参数不兼容主导失败 |
| search p95/p99 | 7588.62 / 7713.27 ms | 混合成功/失败路径，不是正常性能基线 |
| add_resource request success | 11/12，91.67% | 1 个目录竞态错误 |
| add_resource accepted p95 | 83.78 ms | 只表示提交请求返回 |
| add_resource completed | 11 task | 其余成功提交最终完成 |
| add_resource task p50/p95/max | 56.11 / 73.28 / 77.30 s | 超过默认 60 s drain |
| add_message success | 24/25，96% | 1 个 lock timeout |
| commit accepted | 12/12，100% | accepted 不代表成功处理 |
| SessionCommit task | 9 failed | 8 个模型参数，1 个 lock |

脚本进程退出码为 0，但报告有失败，因此“命令成功”与“benchmark 通过”必须分开。

### 2.3 原始证据文件

| 文件 | 用途 |
| --- | --- |
| `run_config.json` | 当时所有参数 |
| `request_events.jsonl` | 精确异常 message、请求延迟 |
| `task_events.jsonl` | task id、类型、状态、local/server 时间 |
| `request_windows.csv` | 5 s 窗口的吞吐/长尾 |
| `request_summary.csv` | operation 聚合 |
| `task_summary.csv` | 后台任务聚合 |
| `errors.csv` | 错误 taxonomy 计数 |
| `summary_zh.md` / `run_summary.json` | 人工/机器汇总 |

后续重跑不得覆盖该目录。

## 3. 问题 I：`thinking.type disabled` 模型兼容

### 3.1 观测事实

search 和 SessionCommit/资源 memory-link 路径返回上游错误：

```text
thinking.type disabled is not supported by this model
```

- 请求级 search 共 7 次 `InvalidArgumentError`；
- 后台 SessionCommit 至少 8 次由同一问题失败；
- 资源任务虽 completed，仍出现 memory-link 相关 warning；
- 把隔离 Server 主配置 `vlm.thinking=true` 后，直接最小 VLM probe 成功；
- 但 Session/resource 后台路径仍发送 disabled。

### 3.2 源码线索

- `VLMConfig.thinking` 默认 false；
- Volcengine backend 会依据 effective thinking 发送 enabled/disabled body；
- 通用 LLM wrapper 在调用参数为 `None` 时才继承全局配置；
- `openviking/session/memory/extract_loop.py` 的 `thinking` 参数默认是 false，并保存为 bool；
- 多个底层接口也以 `thinking: bool=False` 为默认。

因此当前最强假设是：某些 memory/extract/search path 显式或通过默认值传 `False`，覆盖了全局
`vlm.thinking=true`。这是源码级配置传播/三态语义问题，不是简单“把 ov.conf 改成 true”就能修复。

### 3.3 最小复现矩阵

| Case | 全局 config | 调用 thinking | 路径 | 期望 |
| --- | --- | --- | --- | --- |
| T0 | false | None | direct VLM | 确认 glm-latest 是否拒绝 disabled |
| T1 | true | None | direct VLM | 已观测成功 |
| T2 | true | true | direct VLM | 应成功，验证显式值 |
| T3 | true | path default | Session extract | 当前仍 disabled，需单测复现 |
| T4 | true | path default | resource memory link | 当前 warning，需单测复现 |
| T5 | true | path default | search | 验证 query planning path |
| T6 | provider/model 支持 disabled | false | 所有路径 | 区分 provider 兼容与传播 bug |

每个 case 捕获脱敏后的请求 body（至少 thinking 字段）、调用栈、模型 endpoint、结果和 token/latency。

### 3.4 优化/修复候选及验收

候选方向：

1. 把内部 per-call `thinking` 从 `bool=False` 改为 `Optional[bool]=None`，由配置继承；
2. 仅在用户显式指定时发送 provider thinking body；
3. provider capability 表决定是否允许 `disabled`；
4. 对 extract/search 明确选择 true/false，并在 config/trace 暴露 effective value；
5. Doctor 增加与 Session/search 相同路径的 capability probe。

验收不是错误消失即可：所有 T0～T6 行为符合设计，search/Session/resource smoke 100% 成功，
thinking 开关下质量、token、p95 和成本都有对比。

## 4. 问题 II：目录创建 `file exists (os error 17)`

### 4.1 观测事实

resource 并发为 2 时，6 个初始 add-resource 中 1 个返回 `UnavailableError`：

```text
failed to create directory: file exists (os error 17)
```

这提示“检查不存在 → 创建”可能不是原子的，或并发任务共享父目录初始化。

### 4.2 复现矩阵

| Case | resource concurrency | 目标父目录 | 文件名 | 次数 |
| --- | ---: | --- | --- | ---: |
| D0 | 1 | 新目录 | 唯一 | 100 |
| D1 | 2 | 新目录 | 唯一 | 100 |
| D2 | 4/8/16 | 新目录 | 唯一 | 各 100 |
| D3 | 2/8 | 已预建父目录 | 唯一 | 各 100 |
| D4 | 2/8 | 新目录 | 相同文件名 | 各 100 |
| D5 | 2/8 | 不同父目录 | 唯一 | 各 100 |

区分父目录初始化竞态、同名写语义和全局存储问题。每轮用全新测试前缀，不清理失败现场直到
记录实际目录树和 queue task。

### 4.3 期望与修复方向

- 并发创建相同父目录应幂等：已存在目录视为成功，除非类型冲突；
- 同名文件行为必须明确为 conflict、upsert 或 idempotent，不应包装成 unavailable；
- 并发唯一文件不应失败；
- 修复后在并发 1～16 均 0 race error，且没有重复/缺失文件。

可审查原子 mkdir、EEXIST 映射、父路径锁粒度和 create-if-not-exists API。

## 5. 问题 III：`lock acquire timed out after 0ms`

### 5.1 观测事实

1 个 add_message/后台 Session path 返回：

```text
lock acquire timed out after 0ms
```

`0ms` 暗示 try-lock/默认 timeout 语义，可能把短暂预期竞争直接转成用户可见失败。

### 5.2 分离锁范围

| Case | 并发 | Session/路径分布 | 目的 |
| --- | ---: | --- | --- |
| L0 | 1 | 单 Session | 正确性下限 |
| L1 | 2,4,8,16 | 同一 Session | 测局部串行化、公平性 |
| L2 | 2,4,8,16 | 每 worker 不同 Session | 测全局锁/目录锁 |
| L3 | 2,4,8 | 同用户不同 Session | user scope 冲突 |
| L4 | 2,4,8 | 不同用户 | tenant/global 冲突 |
| L5 | 2,4,8 | message + commit 同 Session | 生命周期竞争 |
| L6 | 2,4,8 | message + resource 不同路径 | 跨服务竞争 |

记录锁名/路径、持有/等待时间、owner、timeout、重试、最终顺序。没有锁 trace 时至少从 request id、
Session id、task id 和时间戳关联。

### 5.3 优化候选

- 给合理的有界等待而非 0ms，并区分 contention/retryable 与 unavailable；
- 同 Session 在服务层排队/串行，跨 Session 保持并行；
- 缩短锁内 I/O/模型调用，禁止持锁等待远端 VLM；
- 拆分全局/用户/Session/路径锁；
- 指数退避加 jitter，但保持最大整体 deadline；
- 暴露 lock wait/hold histogram 和 conflict count。

验收同时要求无数据丢失、消息顺序正确、跨 Session QPS 提升、same-session p99 有界。仅提高 timeout
但让 p99 长时间阻塞不算完成优化。

## 6. 问题 IV：60 s drain/read timeout

### 6.1 观测事实

add-resource task p50 已约 56 s、p95 73 s、max 77 s，因此默认 `--drain-timeout 60` 产生 1 次
`wait_processed ReadTimeout`，但 11 个成功 task 最终都 completed。

### 6.2 分解时间

需要为每个 task 记录：

```text
submit accepted
  -> queue wait
  -> parse
  -> semantic/VLM
  -> embedding
  -> vector/persistence
  -> memory link
  -> completed
  -> searchable
```

当前 local/server task timestamp 只能得到粗总时间，无法知道 56～77 s 在哪个阶段。应加入阶段
trace、模型 request id 和 queue wait。

### 6.3 并发/timeout矩阵

| resource client | AddResource worker | VLM | Embedding | drain budget |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 1 | 1 | 1 | 180 s |
| 2 | 1 | 1 | 1 | 180 s |
| 2 | 2 | 2 | 2 | 180 s |
| 4 | 2 | 4 | 4 | 300 s |
| 4 | 4 | 8 | 8 | 300 s |
| 8 | 4 | 8 | 10 | 300 s |

timeout 是观测预算，不是优化变量；服务能力用 completed/s、queue wait、service time、p95 和
searchable time 评估。若增加 worker 只让上游排队/限流，安全并发应更低。

## 7. 问题 V：强制停止和不完整第二轮

### 7.1 观测事实

隔离 Server 1940 的第二次 smoke 应用户要求被中断，结果目录：
`benchmark/results/openviking_server_load/20260820T123011Z/`。它是 exit 130 的不完整运行，不能与
完整基线比较。

停止期间观察到：

- `cannot schedule new futures after shutdown`；
- QueueManager worker 在等待时间内未退出；
- semantic re-enqueue/ack 在关闭阶段失败；
- in-flight 工作被取消/线程仍在退出。

这次异常退出本身是 shutdown/恢复 benchmark 的输入，不应删除。

### 7.2 停机/恢复矩阵

| Case | 停止时机 | 信号 | 验证 |
| --- | --- | --- | --- |
| S0 | 队列空 | SIGTERM | 干净退出时间 |
| S1 | add-resource parse | SIGTERM | drain/ack/recover |
| S2 | VLM/Embedding await | SIGTERM | future 生命周期 |
| S3 | SessionCommit | SIGTERM | Session 原子性/重复 memory |
| S4 | vector/persistence | SIGTERM | index/store 一致性 |
| S5 | 同上 | SIGKILL | 下次 startup stale recovery |
| S6 | 负载停止后 | 正常 API/信号 | 完整 drain 后退出 |

重启后检查：pending/in-progress、stale recovery、重复处理、task 终态、数据可检索、Session message
和 memory 数量。期望 SIGTERM 有界退出且不在 executor shutdown 后提交新 work；SIGKILL 后持久队列
能够一次且仅一次或按明确 at-least-once 语义恢复。

## 8. 三层并发模型与调优顺序

### 8.1 客户端层

- custom 的 resource/search/session/commit/mixed worker；
- RAG 的 ingest/query/judge worker；
- TAU-2 的 repeats × per-repeat concurrency；
- Vector query concurrency。

### 8.2 Server/后台层

- Uvicorn worker=1；
- Queue：Embedding 10、Semantic/VLM 32、ExternalParse 4、AddResource 4、SessionCommit 8；
- vectors-only 每 job 文件并发 8；
- task store I/O 8；
- parser/process pool、native/vector/GPU gate。

### 8.3 外部依赖层

- VLM/Embedding provider 限流、连接池和 token throughput；
- 远端 VectorDB/Redis/对象存储连接池；
- 磁盘、网络和 GPU capacity。

调优顺序：先外部可承受上限，再 Server queue，再客户端。客户端 48 并发、VLM 32、provider 8
并发时，多出的请求只是在本地/远端排队，并不会产生 48 倍吞吐。

## 9. 完整并发实验矩阵

### 9.1 单因素阶段

| 实验族 | 固定 | 改变 | 观察 |
| --- | --- | --- | --- |
| C-client | Server defaults | 客户端 1,2,4,8,16,32,48 | QPS/p95/queue/error |
| C-add | client 8，其余默认 | AddResource 1,2,4,8,16 | task throughput/目录 race |
| C-commit | client 8 | SessionCommit 1,2,4,8,16 | lock、VLM、drain |
| C-embed | vector workload固定 | Embedding 1,2,4,8,10,16 | provider限流、records/s |
| C-vlm | semantic workload固定 | VLM 1,2,4,8,16,32 | token/s、错误、p99 |
| C-http | queue/client安全值 | Uvicorn 1,2,4 | HTTP QPS、存储多进程安全 |

每个点 60～180 s，拐点附近 5 次。质量/Recall/数据一致性门禁在每点都执行。

### 9.2 二阶组合阶段

只选择单因素中三个安全档位：low、knee、high，做客户端×后台队列；VLM×Embedding；
Session message×commit；Uvicorn×QueueFS mode。用 factorial/响应面分析交互，不需要暴力穷举所有值。

### 9.3 输出容量结论

最终写三组配置，而非一个“最大并发”：

- latency-first：低 p99、低队列；
- balanced：拐点前安全容量；
- throughput-first：允许更高尾延迟但错误/积压仍有界。

每组写客户端/HTTP/所有 queue/provider 并发和 SLO。

## 10. NUMA 与绑核是否可优化

结论：可以，而且当前 4 NUMA 节点、跨组距离 35～40 的机器值得测；但收益取决于 workload。
OpenViking 端到端大量时间可能等待远端模型，纯 Server 绑核收益可能小；native Vector、BM25、
解析、序列化和本地持久化更可能受益。

### 10.1 先记录拓扑

```bash
lscpu
lscpu -e=CPU,NODE,SOCKET,CORE,ONLINE,MAXMHZ,MINMHZ
numactl --hardware

for dev in /sys/class/net/*; do
  printf '%s ' "$(basename "$dev")"
  cat "$dev/device/numa_node" 2>/dev/null || echo n/a
done

for dev in /sys/class/block/*; do
  printf '%s ' "$(basename "$dev")"
  cat "$dev/device/numa_node" 2>/dev/null || echo n/a
done
```

GPU 节点再记录 `nvidia-smi topo -m`。Server 访问的 NIC/NVMe/GPU 所在 NUMA 节点会影响最佳绑定。

### 10.2 CPU 选择规则

当前 `Thread(s) per core=2`，逻辑 CPU 编号是否为同胞关系必须用：

```bash
for cpu in 0 1 47 48 95 96 143 144 191; do
  printf 'cpu=%s siblings=' "$cpu"
  cat "/sys/devices/system/cpu/cpu${cpu}/topology/thread_siblings_list"
done
```

先使用每物理核一个 hardware thread，再探索 SMT sibling。不要仅按 `0-23` 假定是 24 个不同
物理核。

### 10.3 绑定策略

以 Server 为例，先在数据首次加载/创建前启动：

```bash
# N0：不绑定，OS 默认
openviking-server --config benchmark/results/numa/base/ov.conf

# N1：CPU 和内存都在 node 0
numactl --cpunodebind=0 --membind=0 \
  openviking-server --config benchmark/results/numa/node0/ov.conf

# N2：同一近端 node 组 0+1
numactl --cpunodebind=0,1 --membind=0,1 \
  openviking-server --config benchmark/results/numa/nodes01/ov.conf

# N3：跨远端组 0+2，对照远端代价
numactl --cpunodebind=0,2 --membind=0,2 \
  openviking-server --config benchmark/results/numa/nodes02/ov.conf

# N4：CPU node 0、内存四节点交错
numactl --cpunodebind=0 --interleave=all \
  openviking-server --config benchmark/results/numa/interleave/ov.conf
```

每个配置必须使用独立或正确复制的 workspace，防止 process lock 和冷/热缓存交叉。不能用
`skip_process_lock` 让多个进程同时打开同一本地数据来省空间。

`taskset -c` 只绑定 CPU，不控制 memory placement；适合在明确 first-touch 之后做补充对照，但正式
NUMA 实验优先用 `numactl` 同时控制 CPU 和内存。

### 10.4 线程/worker 分配策略

| 策略 | 描述 | 适用假设 |
| --- | --- | --- |
| 单实例单节点 | Server + queue threads 都在一个 node | 工作集可放入 128 GiB，减少 remote access |
| 单实例同 socket 双节点 | node 0+1 或 2+3 | 需要更多 core/内存但避免远 socket |
| 单实例全节点 interleave | 页分散四 node | 流式大工作集/内存带宽可能受益，latency 可能变差 |
| 多实例节点分片 | 每 node 一个实例、独立 workspace/tenant | 可水平分片且上层路由支持 |
| 前端/后台分核 | HTTP 和 queue worker 分 CPU set | 降低相互抢占，但单进程线程难精确按角色绑定 |

OpenViking 当前 QueueManager 是同一进程内多个 thread，`numactl` 会给全进程共同 affinity。若要把
HTTP 与每类 queue 精确分核，需要 thread-level affinity/独立 worker process 设计；不能仅靠启动
命令实现。可以先用 `ps -L -p <pid> -o pid,tid,psr,comm` 观察，再决定是否值得代码改造。

### 10.5 NUMA 实验矩阵

固定 Server 并发在单因素实验找到的 low/knee 两档：

| ID | CPU nodes | memory policy | 实例 | 目的 |
| --- | --- | --- | ---: | --- |
| N0 | all | default | 1 | OS 基线 |
| N1 | 0 | bind 0 | 1 | 单节点 local |
| N2 | 1 | bind 1 | 1 | 排除 node 0 当前内存压力 |
| N3 | 0,1 | bind 0,1 | 1 | 同 socket/近端扩展 |
| N4 | 0,2 | bind 0,2 | 1 | 跨 socket对照 |
| N5 | 0 | interleave all | 1 | 内存带宽/远端代价 |
| N6 | all | interleave all | 1 | 全机带宽 |
| N7 | 0/1/2/3 | 各自 bind | 4 | 多实例分片 |

分别跑：CPU native vector、BM25 20 万文件、custom search-only、resource parse、mixed。远端 VLM
占主导的 search 可能对 NUMA 不敏感，仍要据数据判断。

### 10.6 NUMA 指标

```bash
pidstat -p <pid> -rudw 1
mpstat -P ALL 1
watch -n 1 numastat -p <pid>
perf stat -p <pid> \
  -e task-clock,context-switches,cpu-migrations,page-faults,cycles,instructions,cache-references,cache-misses
```

需要关注：

- `Numa_Hit`、`Numa_Miss`、`Numa_Foreign`、`Other_Node`；
- CPU migrations 和 involuntary context switches；
- cycles/instruction、cache miss；
- QPS、p95/p99、queue time；
- 每 node 内存余量，避免 node-local OOM 而全机仍有空闲；
- NIC/NVMe/GPU 是否与绑定节点近端。

`perf` 的部分硬件事件可能因权限或 ARM PMU 名称不可用，失败时保存 `perf list` 和可用软件事件，
不要使用 `sudo` 绕过环境而不记录。

### 10.7 NUMA 判定

建议只有同时满足才采用绑定：

- 5 次中位成功 QPS 提升至少约 5%，或 p95/p99 降低至少约 10%；
- 错误率和质量不变；
- MAD 没变大，收益不是单次噪声；
- remote allocation/migration 指标与性能变化方向一致；
- node-local 内存有至少 20%～30% 容量余量；
- 绑定没有阻塞其他同机 workload。

如果默认调度与绑定差异小，应保持默认，减少运维复杂度。负结果同样要记录。

## 11. 建议的优化学习顺序

1. 修复/明确 thinking 三态传播，使功能 smoke 可通过；
2. 为目录创建和路径锁添加最小并发复现与 trace；
3. 将 accepted/completed/searchable 和 queue stage 时间打通；
4. 客户端单因素并发曲线，找到 knee；
5. Queue/VLM/Embedding 并发曲线；
6. 同 Session/跨 Session 锁粒度；
7. 正常/异常停机与恢复；
8. CPU native Vector/BM25 的 NUMA/绑核；
9. E2E custom 在 balanced 配置做 NUMA验证；
10. 质量 RAG/LoCoMo 回归，确保性能优化没有损害效果。

## 12. 每个问题的完成定义

一个问题只有在以下证据齐全后才标记完成：

- 可在干净 workspace 用最小命令稳定复现；
- 有精确失败阶段、输入、并发和根因 trace；
- 有修复前至少 5 次的发生率/性能基线；
- 有单元/并发回归测试；
- 修复后相同矩阵 0 未解释失败；
- p95/p99/QPS/资源/质量没有不可接受回退；
- 正常及异常停止后数据/队列一致；
- 文档记录适用范围和仍未解决的限制。
