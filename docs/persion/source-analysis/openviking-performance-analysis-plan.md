# OpenViking 0.4.15 性能分析与 Benchmark 方案

> 本文基于 OpenViking 0.4.15 当前源码整理，目标不是给出一个脱离环境的“性能数字”，而是建立一套
> 能定位函数热点、计算容量、复现实验、保护检索质量并指导优化决策的方法。
>
> 文中的复杂度和公式属于源码模型；标注为“假设”或“示例”的结论不是实测结果。实际性能必须同时
> 记录硬件、模型服务、配置、数据规模、持久化后端和代码版本。
>
> 实际执行先看 [Benchmark 总览与指标词典](../benchmark/README.md)，再按
> [官方 Benchmark 总运行计划](../benchmark/official-benchmark-run-plan.md) 执行。当前真实失败、
> 并发调优和 NUMA/绑核实验见
> [已观测问题与优化矩阵](../benchmark/05-observed-issues-and-optimization.md)。

## 1. 文档要解决的问题

性能工作最终应回答以下问题：

1. 用户看到的时间消耗在哪里：HTTP、Python、Rust/C++、存储，还是外部模型？
2. 导入、检索、Session 写入和 Session commit 的吞吐上限分别是多少？
3. 数据量、向量维度、目录深度、文件数量和会话长度增长时，哪个函数先成为瓶颈？
4. 增加并发后是在提高吞吐，还是只增加队列等待、锁等待、内存和外部 API 限流？
5. 更换本地/S3、SQLite/Redis、native/cuVS/VikingDB 后，延迟、容量、成本和质量如何变化？
6. 一次优化是否牺牲了 Recall、答案正确率、数据一致性、可恢复性或多租户隔离？
7. 线上需要采集哪些指标，才能在用户报慢之前发现问题？

性能不是单一 QPS。本文统一从六个维度评估：

| 维度 | 主要指标 | 说明 |
| --- | --- | --- |
| 延迟 | p50、p95、p99、最大值 | p50 代表常态，p95/p99 反映排队、锁和长尾外部调用 |
| 吞吐 | 请求/秒、文件/秒、向量/秒、token/秒 | 必须注明成功请求还是提交成功、后台完成 |
| 资源 | CPU、RSS、磁盘/网络 I/O、GPU/显存 | 同时观察均值和峰值 |
| 积压 | queue pending/in-progress、等待时间、任务完成时间 | 异步接口的 HTTP 快不等于任务完成快 |
| 成本 | LLM/Embedding/Rerank token、API 调用次数、存储量 | 外部模型可能是性能和费用的共同瓶颈 |
| 质量 | Recall@K、F1、答案准确率、任务成功率 | ANN、截断、缓存和降级都必须有质量护栏 |

## 2. 首先区分四种“完成时间”

OpenViking 大量使用持久化队列，测试时不能只测 HTTP 返回时间。

| 时间 | 定义 | 典型接口 |
| --- | --- | --- |
| 接收延迟 | 请求到 Server 返回 accepted/task_id | `add_resource(wait=false)`、`session.commit()` |
| 前台完成延迟 | 同步请求全部返回 | `find`、`search`、`grep`、`read` |
| 后台完成延迟 | task 从提交到 completed/failed | 资源导入、Session commit |
| 数据可检索延迟 | 提交内容到向量/全文检索真正可见 | 语义生成和 EmbeddingQueue 完成之后 |

因此推荐至少定义三组 SLO：

- 在线读取 SLO：`find/search/read` 的 p95/p99 和成功率。
- 写入接收 SLO：`add_resource/commit` 的 accepted 延迟和成功率。
- 异步就绪 SLO：资源可检索、记忆可检索的端到端 p95，以及队列积压时间。

## 3. 性能分析对象总图

```text
客户端 / CLI
    │
    ▼
HTTP、认证、参数转换
    │
    ├── 资源导入 ──> 解析/下载 ──> RAGFS ──> AddResourceQueue
    │                                      ├── SemanticQueue ──> VLM/LLM
    │                                      └── EmbeddingQueue ──> VectorDB
    │
    ├── find/search ──> Query Planner ──> Embedding ──> 分层向量检索 ──> Rerank
    │                         可选             │           │
    │                                          └──── 外部模型/本地模型
    │
    └── Session ──> messages.jsonl + PathLock
                       │
                       └── commit Phase 1 ──> SessionCommitQueue
                                                │
                                                └── Phase 2：摘要、长期记忆、关系、向量化

持久化底座：RAGFS/Local/S3 + QueueFS(SQLite/Redis) + VectorDB(native/cuVS/远端)
```

分析时把每个阶段归入以下执行资源，不能只看 Python flame graph：

| 执行资源 | 典型工作 | 推荐观测 |
| --- | --- | --- |
| Python event loop | 路由、编排、JSON、过滤、结果装配 | wall time、event-loop lag、任务数 |
| Python thread pool | rerank 同步客户端、部分本地/后端调用 | 活跃线程、排队、GIL/CPU |
| Rust RAGFS | 文件、QueueFS、PathLock、SQLite/Redis 适配 | IOPS、锁等待、队列状态 |
| C++ native index | 量化、flat vector scan、top-k | CPU cycles、cache miss、扫描向量数 |
| GPU/cuVS | brute-force/CAGRA build/search | kernel 时间、显存、Recall@K |
| 外部模型服务 | VLM、Embedding、Query Planner、Rerank | 服务端延迟、token、限流、重试 |
| Local/S3/网络 | 内容、元数据、快照、远端 DB | bytes、请求数、吞吐、首字节、错误重试 |

## 4. 关键调用链和函数级分析

### 4.1 资源导入

主调用链为：

```text
ResourceService.add_resource
  -> _submit_resource_ingestion
  -> _execute_resource_ingestion
  -> ResourceProcessor.process_resource
       -> MediaProcessor.process                 # 获取、解析、切分
       -> TreeBuilder.finalize_from_temp          # 扫描、URI 建树、提交 RAGFS
  -> AddResourceQueue
  -> ResourceProcessor.finish_prepared_resource
       -> Summarizer / SemanticQueue
       -> SemanticDagExecutor                     # 文件摘要和目录摘要 DAG
       -> EmbeddingQueue
       -> TextEmbeddingHandler.on_dequeue
       -> VikingVectorIndexBackend.upsert
```

源码入口：

- [`ResourceService._execute_resource_ingestion`](../../../openviking/service/resource_service.py#L1153)
  决定本地解析、Understanding API、锁交接和 AddResourceQueue 路径。
- [`ResourceProcessor.process_resource`](../../../openviking/utils/resource_processor.py#L158)
  将处理拆成 parse、finalize、source commit，并记录阶段 telemetry。
- [`ResourceProcessor.finish_prepared_resource`](../../../openviking/utils/resource_processor.py#L469)
  决定完整语义化、仅向量化、父目录刷新和删除旧向量。
- [`SemanticDagExecutor`](../../../openviking/storage/queuefs/semantic_dag.py#L139)
  以文件和目录为 DAG 节点调度；子节点完成后才能生成父目录 overview。
- [`SemanticProcessor._generate_overview`](../../../openviking/storage/queuefs/semantic_processor.py#L1085)
  目录过大时会拆成多个并发 partial overview，再追加一次 merge 调用。
- [`TextEmbeddingHandler.on_dequeue`](../../../openviking/storage/collection_schemas.py#L577)
  对每个队列消息调用 Embedding，再 partial upsert 到 VectorDB。

#### 导入必须单独计时的阶段

| 阶段 | 主要输入变量 | 可能瓶颈 | 要测的指标 |
| --- | --- | --- | --- |
| fetch/prepare | 文件字节、URL 数、网络带宽 | 下载、远端限流、临时文件 | bytes/s、p95、失败/重试 |
| parse | 格式、页数、媒体数量、代码文件数 | CPU、第三方解析器、VLM | 文件/s、页/s、CPU、模型调用 |
| finalize | 文件数、目录数、路径深度 | RAGFS IOPS、S3 请求、PathLock | 节点/s、请求数、锁等待 |
| semantic | 文件数 `F`、目录数 `D`、树高 `H` | VLM token、并发、DAG 关键路径 | 调用数、token、p95、DAG pending |
| embedding | 可索引节点数 `V`、文本长度、维度 `d` | provider 限流、batch 形态 | 向量/s、token/s、重试、队列等待 |
| vector upsert | `V`、batch、索引类型 | LevelDB、重建、GPU admission | rows/s、build 时间、RSS/显存 |

#### 语义生成的计算模型

设：

- `F`：需要生成文件摘要的文件数；
- `D`：需要生成 overview 的目录数；
- `E_j`：目录 `j` 的文件摘要和子目录摘要条目数；
- `B`：`semantic.overview_batch_size`；
- `C_sem`：语义节点/LLM 并发上限；
- `H`：目录树高度。

不考虑缓存、增量复用和媒体特殊路径时，LLM 调用总量可近似为：

```text
Calls_semantic
  ≈ Calls_file_summary
  + Σ Calls_overview(j)

Calls_overview(j) =
  1                              输入未超预算
  ceil(E_j / B) + 1              分批 partial + 最终 merge
```

总工作量主要随 `F + D` 增长，但墙钟时间不会简单除以并发数。父目录依赖子目录，关键路径至少受
树高 `H`、每层最慢模型请求、模型侧限流和 RAGFS 写入影响。源码中的 DAG scheduler 和 LLM
semaphore 见 [`semantic_dag.py`](../../../openviking/storage/queuefs/semantic_dag.py#L72)。

值得验证的源码假设：

- 宽而浅的目录树能更充分利用并发；深链式目录会被依赖关键路径限制。
- 超过 overview prompt 预算后，调用数会在阈值处阶跃上升，而不是平滑增长。
- `max_concurrent_semantic` 高于模型 provider 可承受并发时，只会增加限流、重试和长尾。
- 当前 EmbeddingQueue 是逐消息调用 `embed_compat` 和 `upsert`；导入端的“文件并发”不等于
  provider 获得了真正的批量请求。

### 4.2 `find` 与 `search` 检索

两条 API 不应混在一个延迟分布中：

```text
find
  -> query embedding
  -> HierarchicalRetriever.retrieve
  -> quick 或 thinking

search(session=None / intent disabled)
  -> 与 find 接近，但走 search 结果聚合

search(session + intent enabled)
  -> 读取 session context
  -> Query Planner / IntentAnalyzer
  -> 生成 Q 个 TypedQuery
  -> Q 条 retrieve 并发执行
  -> 聚合 memory/resource/skill
```

源码入口：

- [`SearchService.search/find`](../../../openviking/service/search_service.py#L80)；
- [`VikingFS.find`](../../../openviking/storage/viking_fs/_semantic.py#L206)；
- [`VikingFS.search`](../../../openviking/storage/viking_fs/_semantic.py#L302)；
- [`IntentAnalyzer.analyze`](../../../openviking/retrieve/intent_analyzer.py#L55)；
- [`HierarchicalRetriever.retrieve`](../../../openviking/retrieve/hierarchical_retriever.py#L99)。

#### quick 模式

没有可用 reranker 时默认走 quick；图像查询也强制 quick。它执行一次 query embedding 和一次
tenant-aware vector search，源码见
[`HierarchicalRetriever.retrieve`](../../../openviking/retrieve/hierarchical_retriever.py#L147)。

```text
T_find_quick
  ≈ T_http + T_auth + T_embed_query + T_vector_one_scan
  + T_record_convert + T_response
```

#### thinking 模式

配置了 reranker 时默认走 thinking：先全局检索 L0/L1，rerank 目录候选，再逐层搜索子节点。

```text
VectorSearchCalls ≈ 1 + VisitedDirectories
RerankCalls       ≈ 1 + ExpandedDirectoryResultSets
```

实际调用量受目录树、阈值、top-k 收敛和目标目录影响：

- 全局候选至少取 `max(limit, 10)`；
- 每个目录的 child search 至少取 `max(2 * limit, 20)`；
- 一轮最多并行搜索 4 个父目录；
- top-k 不变或候选池不增长连续 3 轮后停止；
- L2 文件是叶子，只有 L0/L1 继续入队。

这些常量和循环分别见
[`hierarchical_retriever.py`](../../../openviking/retrieve/hierarchical_retriever.py#L53) 和
[`_recursive_search`](../../../openviking/retrieve/hierarchical_retriever.py#L394)。需要特别注意：
同一轮的 child vector search 使用 `asyncio.gather` 并行，但返回后对各父目录结果的 rerank 在
当前 `for` 循环中逐个 `await`。因此远端 rerank 可能成为宽目录 thinking 检索的串行长尾。

#### 带 Session 的 `search`

`SearchService.search` 先调用 `session.get_context_for_search`，IntentAnalyzer 再调用 query
planner，生成的 `Q` 个 TypedQuery 通过 `asyncio.gather` 并发检索：

```text
T_search_session
  ≈ T_session_context
  + T_target_abstract
  + T_intent_llm
  + max(T_retrieve_1 ... T_retrieve_Q)
  + T_aggregate
```

并发减少的是墙钟时间，不减少总资源：

```text
EmbeddingCalls = Q
Vector/RerankCalls = Σ calls(query_i)
```

所以每次测试必须记录 `search.typed_queries_count`。只看 search QPS 而不看 `Q`，会把 query
planner 输出变化误判为 vector backend 性能变化。

### 4.3 本地 native flat vector search

native C++ 实现会编码一次 query，然后扫描全部记录或 filter bitmap 中的候选，为每个候选计算
score，并维护大小为 `k` 的优先队列。实现见
[`bruteforce.h::search_knn`](../../../src/index/detail/vector/common/bruteforce.h#L184)。

设：

- `N`：collection 总向量数；
- `s`：过滤后候选比例，`0 < s <= 1`；
- `N_eff = sN`：实际候选数；
- `d`：dense 维度；
- `z`：参与计算的 sparse 非零项开销；
- `k`：top-k。

一次查询的时间复杂度近似为：

```text
T_vector = O(N_eff * (d + z + log k)) + T_filter_bitmap + T_record_lookup
```

这带来几个直接结论：

- 数据量和维度是 flat search 的一阶变量；`k` 通常是次要变量。
- 选择性高的过滤能显著降低扫描量，但 filter bitmap 构造、缓存和 path scope 编译仍有成本。
- `limit=10` 改为 `20` 通常不会像 `N` 或 `d` 翻倍那样显著，但 thinking 模式会同时改变每层
  child candidate 数量，端到端影响可能更大。
- Python 侧只看到一次 backend 调用时，CPU 热点可能已经在 C++ 循环里，必须使用 native profiler。

#### 向量容量下界

只计算 dense 数组、不含 Python 对象、ID、scalar、bitmap、LevelDB、delta 和 allocator：

```text
M_float32 = 4 * N * d bytes
M_float16 = 2 * N * d bytes
M_int8    = 1 * N * d bytes + scale/metadata
```

示例：`N=1,000,000`、`d=1024` 时，原始 float32 dense 约 `3.815 GiB`，float16 约
`1.907 GiB`，int8 数组约 `0.954 GiB`。这只是向量数组下界，不是进程 RSS 或磁盘规划值。

当前 cuVS benchmark 文档说明：index-only 对比中的 native 未显式配置量化，使用 float32；正常
collection/service 路径中的 native 使用默认 per-vector-scale int8。与此同时，持久化 record
仍保存完整字段和向量，因此不能用 `N*d` 的 int8 数组估算整个 VectorDB 磁盘占用。详细说明见
[`benchmark/cuvs/README.md`](../../../benchmark/cuvs/README.md)。

### 4.4 Session 消息写入与 commit

#### `add_message`

Session append 为保证多 worker 正确性，会：

1. 获取整个 session tree 的 PathLock；
2. 重新读取权威 `messages.jsonl` 和 `.meta.json`；
3. append 新 JSONL；
4. 更新 `.meta.json`；
5. 释放锁。

实现见
[`Session._append_messages_authoritatively`](../../../openviking/session/session.py#L1226)。因此单个
session 的写入天然串行化；每次 append 还要读取已有消息，解析和读取成本随活跃消息数 `M` 增长。

```text
T_add_message
  ≈ T_lock_wait + T_read_and_parse(M) + T_append(batch) + T_meta_write
```

要分开测试：

- 多个并发请求写同一个 session：测锁竞争和线性化成本；
- 每个请求写不同 session：测全局 RAGFS/SQLite/S3 吞吐；
- 短 session 与长 session：测 reload 随 `M` 的增长；
- local 与 S3：某些后端的 append 可能转化成读改写，必须实测网络请求和 bytes。

#### commit Phase 1

Phase 1 在 PathLock 内重新加载消息、执行 retention 规划、写 archive raw、入
SessionCommitQueue、重写保留消息和元数据，最后发布 ready marker，见
[`Session.commit_async`](../../../openviking/session/session.py#L1781)。

```text
T_commit_accept
  ≈ T_lock_wait + T_reload(M) + T_retention(M)
  + T_archive_write(A) + T_queue_enqueue
  + T_retained_root_rewrite(R) + T_meta_and_markers
```

其中 `A` 是归档消息字节数，`R` 是保留消息字节数。Phase 1 的目标是可恢复，而不是只追求最少
写入；优化不能破坏 archive raw 先于 live history 删除的顺序。

#### commit Phase 2

SessionCommitQueue 后台执行 Phase 2。archive summary 和长期记忆提取会并发运行，成功步骤会
把 message id 写入 archive meta，失败重启时避免重复应用。实现见
[`Session._run_memory_extraction`](../../../openviking/session/session.py#L2344)。

```text
T_commit_ready
  = T_commit_accept + T_queue_wait
  + max(T_working_memory_summary, T_long_term_memory)
  + T_relations + T_active_count + T_embedding_queue_wait
```

长期记忆内部还可能生成多种 memory、session skill、关系和向量。因此必须同时记录：

- archive 消息数和 token；
- 启用的 memory policy/types；
- LLM 调用、token 和重试；
- `SessionCommit`、`Semantic`、`Embedding` 三条队列的等待；
- task completed 与“新记忆可检索”之间的差值。

### 4.5 QueueFS 与并发上限

QueueManager 当前包含 `Embedding`、`Semantic`、`ExternalParse`、`AddResource`、
`SessionCommit` 和 `UserDeletion`，见
[`queue_manager.py`](../../../openviking/storage/queuefs/queue_manager.py#L73)。初始化器默认上限为：

| 队列 | 初始化器默认并发 | 备注 |
| --- | ---: | --- |
| Embedding | 10 | 模型 provider 和 VectorDB 共同限制 |
| Semantic | 32 | 同时作为语义节点/LLM 并发参数 |
| ExternalParse | 4 | 外部 Understanding/解析 |
| AddResource | 4 | 可由 queue worker 配置覆盖 |
| SessionCommit | 8 | Phase 2 任务可能很重 |
| UserDeletion | 1 | 源码固定串行 |

资源 worker 还包含默认 `file_vectorization_concurrency=8`，见
[`queue_worker_config.py`](../../../openviking_cli/utils/config/queue_worker_config.py#L20)。这些数字只是
默认配置，不是安全吞吐保证。多层并发相乘后，实际对模型/存储发出的压力可能远高于单一参数：

```text
潜在模型并发
  ≠ 只看一个 max_concurrent
  ≈ 活跃资源任务 * 每任务 DAG 并发
    + 活跃 Session Phase 2 的模型调用
    + 在线 query planner / embedding / rerank
```

每条队列按排队系统分析。设到达率 `λ`、单 worker 平均服务时间 `S`、并发 worker 数 `c`：

```text
理论服务能力 μ ≈ c / S
利用率 ρ = λS / c
```

`ρ` 接近 1 时，平均处理时间可能看似稳定，但排队 p95/p99 会快速恶化。容量规划不应以 100%
理论能力作为稳态目标，建议先以 `ρ <= 0.7` 作为实验起点，再根据方差和 SLO 调整。

Little's Law 可用于核对观测是否一致：

```text
L = λW
```

`L` 是系统平均任务数，`W` 是平均逗留时间。若 pending 长期增长，说明到达率已经超过可持续
完成率，增加 HTTP worker 并不能解决问题。

## 5. 函数级性能清单

下面的清单适合直接转成 profiling 任务。

| 函数/模块 | 工作量变量 | 主要风险 | 首选测量方法 |
| --- | --- | --- | --- |
| `MediaProcessor.process` | bytes、页、媒体、文件格式 | 第三方解析/VLM、临时文件 | 分格式 microbench + CPU/I/O/profile |
| `TreeBuilder.finalize_from_temp` | 文件/目录数、深度 | 大量 RAGFS 元数据操作 | operation count、IO recorder、wall time |
| `SemanticDagExecutor.run` | `F,D,H`、LLM 并发 | DAG 关键路径、限流 | 节点 pending/in-progress、token、trace |
| `_generate_single_file_summary` | 文本/图片长度 | 模型延迟、截断 | token 分桶 p50/p95 |
| `_generate_overview` | 目录 entries、prompt chars | batch 阈值阶跃 | 调用数与 `ceil(E/B)+1` 核对 |
| `TextEmbeddingHandler.on_dequeue` | 文本长度、维度 | 逐消息 API、重试、upsert | provider latency + queue wait + upsert |
| `VikingVectorIndexBackend.upsert(_many)` | rows、batch、index | 持久化和 rebuild | rows/s、fsync、RSS/VRAM |
| `HierarchicalRetriever.retrieve` | `Q,N,d,tree,limit` | 调用放大 | typed query、vector/rerank calls、visited dirs |
| `_recursive_search` | 目录宽深、阈值 | 多轮扫描、串行 rerank | 每轮 fan-out、收敛轮数、scanned |
| C++ `search_knn` | `N_eff,d,k` | CPU/内存带宽 | `perf`、cycles/query、cache miss |
| `IntentAnalyzer.analyze` | session/token、provider | 固定外部 RTT、Q 放大 | planner p95、token、typed query count |
| `Session._append_messages_authoritatively` | live messages `M` | PathLock、reload | 同 session contention、锁等待 |
| `Session.commit_async` | `M,A,R` | 锁内多次写和 queue enqueue | Phase 1 breakdown、bytes、lock hold |
| `_run_memory_extraction` | archive token、memory policy | 多模型调用、重试、下游队列 | task stage、token、ready latency |
| RAGFS `read/write/append/tree` | bytes、nodes、backend | local/S3 差异 | IO recorder/replay、请求与 bytes |
| Queue SQLite/Redis | enqueue rate、payload、workers | 单库争用/网络/恢复 | enqueue/dequeue p95、backlog、DB I/O |

## 6. 端到端延迟和成本模型

### 6.1 通用分解

```text
T_total = T_queue_wait + T_service

T_service = T_cpu_python + T_cpu_native + T_storage
          + T_network + T_external_model + T_serial_dependency
```

并行分支应使用 `max()`，串行阶段使用求和。模型中不要把所有阶段简单相加，也不要把所有 async
调用都认为能完全重叠。

### 6.2 吞吐上限

包含多级串行服务中心时，稳定吞吐受最窄瓶颈限制：

```text
X_max ≈ min(c_i / S_i)
```

例如某外部 LLM 平均一次 2 秒、允许并发 4，理论上最多约 2 calls/s；若以 `ρ<=0.7` 起步，
建议稳态到达率先控制在 1.4 calls/s。该示例只展示计算方法，不代表 OpenViking 实测值。

### 6.3 外部模型调用成本

```text
Cost_llm = Σ(input_tokens_i * price_in_i + output_tokens_i * price_out_i)
Cost_embedding = Σ(tokens_i * price_embed_i)
Cost_rerank = Σ(documents_i, tokens_i 或 provider 计价单位)
```

性能报告至少同时展示：每个成功资源、每次 search、每次 commit 的调用数和 token。只优化延迟而
使 query planner 生成更多 TypedQuery，可能造成吞吐和成本退化。

### 6.4 存储容量

完整容量至少包含：

```text
Capacity_total
  = source/raw content
  + L0 abstract/L1 overview/sidecar
  + session live + archives + tool results + memory diff
  + vector records + dense/sparse/scalar/full-text indexes
  + QueueFS payload/WAL
  + snapshots/delta/reindex temporary copies
  + encryption/compression/allocator/filesystem overhead
```

不同介质保存的具体数据模型见
[`openviking-architecture-and-persistence.md`](./openviking-architecture-and-persistence.md#143-各持久化介质保存的数据模型)。

## 7. 工作负载模型：先固定输入，再谈性能

每次测试保存一份 workload manifest，至少包括：

| 类别 | 参数 |
| --- | --- |
| 资源 | 文件数、总字节、格式分布、平均/最大文件、目录宽度/深度、增量修改率 |
| 语义 | 文件/目录节点数、prompt chars/token、batch threshold、缓存/已有 sidecar |
| 向量 | `N`、`d`、dense/sparse/hybrid、平均 sparse nnz、distance、index/quant/dtype |
| 查询 | find/search 比例、session 比例、limit、filter 选择性、目录 scope、文本长度 |
| Session | session 数、同 session 并发、消息数、token、tool output、commit 频率、policy |
| 队列 | 到达率、burst 长度、worker 并发、重试/限流注入 |
| 持久化 | local/S3、SQLite/Redis、native/cuVS/VikingDB、加密、快照策略 |
| 环境 | commit、配置 hash、CPU/RAM/GPU、磁盘、网络、Python/Rust/CUDA/driver、模型 |

建议准备四套数据，而不是用一套数据回答所有问题：

1. 小型确定性 smoke：验证脚本和指标。
2. 生产分布抽样：回答真实 p95 和成本。
3. 规模扫描 synthetic：控制 `N/d/F/D/H/M`，建立增长曲线。
4. 病理数据：超宽目录、深目录、超长 Session、高重复并发、低选择性 filter、大 tool output。

## 8. 分析方法

### 8.1 正确的实验顺序

1. 定义用户场景、SLO 和质量底线。
2. 固定版本、配置、硬件、模型和数据 manifest。
3. 跑 smoke，确认结果、清理、指标和任务 drain 正常。
4. 预热后跑至少 5 个独立进程/独立轮次，不用一次进程内重复代替独立运行。
5. 记录 median、MAD、p50/p95/p99、错误率和资源峰值。
6. 用 trace/metrics 做阶段分解，再对热点做函数/native profile。
7. 一次只改变一个主变量，形成 scaling curve，而不是只比较两个点。
8. 优化后同时回归性能、Recall/答案质量、恢复和一致性。

### 8.2 冷热口径

至少分别报告：

- cold process：新进程、索引首次加载；
- cold data：尽可能排除 page cache；
- first query：包含 lazy build/filter mask/连接初始化；
- warm steady-state：预热后的稳定查询；
- post-mutation：写入后第一次读；
- restart first query：重启恢复后的第一次读。

cuVS benchmark 已经显式区分 build、first-search、warm、mutation 和 restart；其他实验也应沿用
同一口径。

### 8.3 Profiling 工具矩阵

以下为推荐工具，不代表仓库默认安装了全部工具：

| 问题 | 工具/方法 | 输出 |
| --- | --- | --- |
| Python 函数 CPU | `cProfile`、`py-spy record`、Scalene | cumulative/self time、flame graph |
| async 等待 | OpenViking telemetry、asyncio slow callback、分阶段 timer | wall time、等待/执行分离 |
| Python 内存 | `tracemalloc`、Scalene、RSS sampling | 分配热点、峰值、泄漏趋势 |
| C++ native index | Linux `perf record/stat`、FlameGraph | cycles、instructions、cache miss |
| Rust RAGFS | `perf` 或 `cargo flamegraph` | QueueFS/PathLock/存储热点 |
| 磁盘/网络 | `pidstat -d`、`iostat -x`、`sar -n`、S3 请求统计 | IOPS、await、bytes、连接 |
| GPU/cuVS | `nvidia-smi dmon`、Nsight Systems/Compute | kernel、utilization、显存、传输 |
| 外部模型 | provider request id + metrics + token usage | latency、429、retry、token/cost |

函数 profile 必须与 wall-clock trace 配合。若请求 95% 时间在等待远端模型，Python CPU flame graph
中“最热”的 JSON 函数也未必值得优化。

### 8.4 建议补充的函数级测量点

当前 telemetry 已覆盖部分 stage，后续如需加 instrumentation，优先补“边界”而非任意内部函数：

- queue enqueue、dequeue、第一次处理、最终完成四个时间戳；
- PathLock acquire wait、hold duration、冲突路径类型；
- RAGFS 每类 operation 的 calls、bytes、latency；
- vector query 的 candidates before filter、`N_eff`、scanned、returned；
- thinking 每轮 visited dirs、child searches、rerank documents、convergence reason；
- semantic DAG 的文件/目录/partial/merge 调用数和 critical-path depth；
- embedding 的 batch 实际大小、文本 token、provider wait 和 VectorDB upsert；
- Session Phase 1 的 reload/archive/rewrite/queue/marker 分项。

避免把 URI、query、user 等高基数字段直接放入 Prometheus label；这些应进入 trace/log 或抽样明细。

## 9. 当前已有可观测能力

仓库的 metrics collector 已经提供以下可直接利用的低基数指标族：

| Collector | 已有指标重点 | 源码 |
| --- | --- | --- |
| HTTP | requests、duration、inflight | [`http.py`](../../../openviking/metrics/collectors/http.py) |
| Queue | pending、in_progress、processed、errors | [`queue.py`](../../../openviking/metrics/collectors/queue.py) |
| Resource | stage count/duration、wait duration | [`resource.py`](../../../openviking/metrics/collectors/resource.py) |
| Retrieval | requests、results、zero-result、latency、rerank/fallback | [`retrieval.py`](../../../openviking/metrics/collectors/retrieval.py) |
| Embedding | calls/requests、latency、errors、tokens | [`embedding.py`](../../../openviking/metrics/collectors/embedding.py) |
| Rerank/VLM | call duration、token、model/provider | [`rerank.py`](../../../openviking/metrics/collectors/rerank.py)、[`vlm.py`](../../../openviking/metrics/collectors/vlm.py) |
| Lock | active、waiting、stale | [`lock.py`](../../../openviking/metrics/collectors/lock.py) |
| Task | pending、running、completed、failed、cancelled | [`task_tracker.py`](../../../openviking/metrics/collectors/task_tracker.py) |
| VectorDB | collection health、vector count | [`vikingdb.py`](../../../openviking/metrics/collectors/vikingdb.py) |
| Cache | hits、misses | [`cache.py`](../../../openviking/metrics/collectors/cache.py) |
| Model usage | calls、tokens、usage available | [`model_usage.py`](../../../openviking/metrics/collectors/model_usage.py) |
| Encryption | operation duration、bytes、KDF/key cache | [`encryption.py`](../../../openviking/metrics/collectors/encryption.py) |

Telemetry bridge 还能导出 operation duration、vector searches/scored/passed/returned/scanned、semantic
nodes、memory extracted 和 resource stages，见
[`telemetry_bridge.py`](../../../openviking/metrics/collectors/telemetry_bridge.py)。

建议先用已有指标建立 dashboard，再补上节缺口。首版 dashboard 至少包含：

- HTTP p95/p99、inflight、错误率；
- 六条队列 pending/in-progress/完成速率/错误速率；
- task 从 created 到 terminal 的年龄分布；
- embedding/VLM/rerank p95、错误/限流、token rate；
- retrieval latency、zero result、rerank fallback、vector searches per request；
- PathLock waiting、RAGFS/S3/磁盘 I/O；
- CPU/RSS/GPU/显存；
- 每个异步任务的“accepted 到可检索”延迟。

## 10. 仓库现有 Benchmark 资产

### 10.1 性能与容量 Benchmark

| Benchmark | 测量边界 | 主要指标 | 不包含/不能证明 |
| --- | --- | --- | --- |
| [`benchmark/custom`](../../../benchmark/custom/README.md) | 真实 Server，SDK/CLI HTTP/CLI 子进程，混合负载 | QPS、成功率、p50/p95/p99/max、task 积压 | 不能隔离单个 vector kernel；生成数据不代表生产分布 |
| [`benchmark/vectordb_perf`](../../../benchmark/vectordb_perf/README.md) | `VikingVectorIndexBackend` + OV schema/tenant/path filter | ingest、QPS、avg/p95、Recall@K、环境 | 不含 HTTP、AGFS、Embedding、Rerank、LLM |
| [`benchmark/cuvs/run_index_benchmark.py`](../../../benchmark/cuvs/run_index_benchmark.py) | native/cuVS 纯 index | build、first/warm p50/p95/p99、QPS、Recall、RSS/VRAM | 不含 record lookup、filter adapter、HTTP、模型 |
| [`benchmark/cuvs/run_collection_benchmark.py`](../../../benchmark/cuvs/run_collection_benchmark.py) | Collection adapter、filter、lookup、mutation/restart | filter selectivity、first/warm、lifecycle、Recall、内存 | 不含 embedding/HTTP |
| [`benchmark/cuvs/run_service_concurrency_benchmark.py`](../../../benchmark/cuvs/run_service_concurrency_benchmark.py) | backend service facade + `asyncio.to_thread` | concurrency、p50/p95/p99、QPS、error、post-mutation | query vector 预计算，不含 HTTP/Embedding/Rerank |
| [`grep/BM25 suite`](../../../benchmark/retrieval/grep/vikingdb_bm25/README_CN.md) | 真实 Server 的 grep 效果，以及 fs/auto engine 性能对比 | Precision/Recall/F1、avg/min/max、match count、speedup | 性能 step 每项仅 3 次，无 percentile/QPS/资源采样 |
| [`IO recorder/replay`](../../../openviking/eval/ragas/play_recorder.py) | 录制并回放 FS/VikingDB operation | operation count、原始/回放 latency、speedup、响应比对 | 回放时序和并发不必然等同生产 |
| [`tests/vectordb/benchmark_stress.py`](../../../tests/vectordb/benchmark_stress.py) | 老的 Collection 并发 insert/search/delete stress | OPS、平均 latency、错误 | 非标准报告、不是端到端、需人工控制 |
| [`test_collection_large_scale.py`](../../../tests/vectordb/test_collection_large_scale.py) | 大规模 Collection 场景/连续操作 | batch/search/aggregation 和稳定性 | 更接近测试脚本，不是严谨统计 harness |

#### Server 混合负载 Benchmark

入口：

```bash
python benchmark/custom/session_contention_benchmark.py \
  --server-url http://127.0.0.1:1933 \
  --api-key "" \
  --profile smoke \
  --adapters sdk
```

它依次运行 warmup、add_resources、session_messages、retrieval、session_commit 和 mixed，覆盖
`find/search/grep/glob/add_message/commit/task poll`。三档默认规模来自
[`session_contention_benchmark.py`](../../../benchmark/custom/session_contention_benchmark.py#L33)：

| Profile | resource/session/messages | resource/search/session/commit 并发 | mixed 并发 | 单阶段/mixed |
| --- | --- | --- | ---: | --- |
| smoke | 6 / 6 / 3 | 2 / 2 / 2 / 2 | 4 | 8s / 12s |
| standard | 24 / 24 / 6 | 6 / 8 / 8 / 6 | 16 | 30s / 60s |
| stress | 80 / 80 / 8 | 16 / 24 / 24 / 16 | 48 | 60s / 180s |

输出包括 `summary_zh.md`、run summary、逐请求/任务 JSONL、按接口和时间窗口 CSV、adapter 对比和
错误 Top。只测 Server 时优先 `sdk` 或 `cli-http`；`cli-subprocess` 包含每请求启动 `ov` 进程的
成本，应作为用户 CLI 体验单独报告。

#### Vector backend Benchmark

入口：

```bash
LD_PRELOAD=/usr/lib64/libtcmalloc.so.4 \
python -m benchmark.vectordb_perf.run \
  --config ./ov.conf \
  --workload synthetic \
  --profile smoke
```

它使用真实 OV context schema，经 `upsert_many` 和 `search_in_tenant`，支持 synthetic 与
dir-vector 数据、read-write/write-only/read-only。默认 profile 见
[`run.py`](../../../benchmark/vectordb_perf/run.py#L50)：

| Profile | rows | queries | dim | batch | concurrency | top-k | filter selectivity |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| smoke | 128 | 8 | 32 | 32 | 1 | 10 | 25% |
| standard | 10,000 | 100 | 1,024 | 500 | 4 | 20 | 5% |
| stress | 100,000 | 500 | 1,024 | 1,000 | 8 | 100 | 1% |

`dir-vector --full` 用公开真实 corpus/query/ground truth。Wiki 的
`derived_gt_lca_v1` 使用 ground truth 推导目录范围，只适合作为诊断 workload，不能宣称为数据集
官方 Directory Recall。

#### cuVS 三层 Benchmark

cuVS 已按三个层次拆分，这是后续新增 backend benchmark 应沿用的设计：

1. L1 index：比较 native、cuVS brute-force、CAGRA 和 dtype；
2. L2 collection：加入 scalar/path filter、record lookup、mutation、restart 和 lazy build；
3. L3 service facade：加入 tenant filter、thread scheduling、并发和 post-mutation burst。

设计方案见
[`openviking-cuvs-benchmark-plan.md`](../../../docs/design/openviking-cuvs-benchmark-plan.md)，使用说明见
[`benchmark/cuvs/README.md`](../../../benchmark/cuvs/README.md)。独立进程运行后，仓库提供三个
summarizer 计算 median 和 MAD。已有
[`PRELIMINARY_RESULTS.md`](../../../benchmark/cuvs/PRELIMINARY_RESULTS.md) 只能作为特定软硬件和
参数下的工程检查点，引用时必须保留其中的限制，不能当作通用产品性能承诺。

#### Grep fs/auto 对比

完整套件分为两部分：`effectiveness` 用真实代码仓，以 fs engine 为 ground truth 计算
Precision/Recall/F1；`performance` 默认生成 200 个目录、每目录 1,000 个文件，共 20 万个合成
文件，并以 `vectors_only` 导入。性能部分的 `step3_benchmark.py` 对 0.01% 到 1% 的不同词频，
以及 no-match case，固定 `node_limit=256`，每个词 warmup 1 次、测量 3 次。运行前需要切换
`ov.conf` 并重启 Server：

```bash
python benchmark/retrieval/grep/vikingdb_bm25/performance/step3_benchmark.py \
  --engine-label fs

python benchmark/retrieval/grep/vikingdb_bm25/performance/step3_benchmark.py \
  --engine-label auto \
  --compare step3_result_fs.json
```

该脚本适合功能与数量一致性检查、粗略 engine 对比。正式性能结论应扩展为独立轮次、p95/p99、
固定 corpus manifest、CPU/I/O 和并发扫描。

#### I/O 录制与回放

`openviking.eval.ragas` 下的 recorder/analyzer/playback 能按 FS/VikingDB operation 统计 latency，并
用另一份配置回放同一批记录：

```bash
uv run python -m openviking.eval.ragas.analyze_records \
  --record_file ./records/io.jsonl

uv run python -m openviking.eval.ragas.play_recorder \
  --record_file ./records/io.jsonl \
  --config_file ./ov-remote.conf \
  --output playback.json
```

它非常适合 local/S3、native/远端 VectorDB 的 operation-level A/B；若要代表生产，还需保留真实
到达间隔、并发依赖、缓存状态和 payload 分布。

### 10.2 质量和任务效果 Benchmark

这些不是纯性能压测，但它们是性能优化不可缺少的 guardrail：

| Benchmark | 回答的问题 | 主要指标/用途 |
| --- | --- | --- |
| [`benchmark/RAG`](../../../benchmark/RAG/README_zh.md) | 通用 RAG 检索和回答质量 | Recall、F1、Accuracy；LoCoMo/Qasper/FinanceBench/SyllabusQA |
| [`grep/BM25 effectiveness`](../../../benchmark/retrieval/grep/vikingdb_bm25/README_CN.md) | grep engine 是否漏掉真实代码匹配 | 以 fs ground truth 计算 Precision/Recall/F1 |
| [`benchmark/locomo/openviking`](../../../benchmark/locomo/openviking/README.md) | 长期对话记忆检索与问答 | memory retrieval、rerank 后 QA、judge 结果 |
| [`benchmark/longmemeval/openviking`](../../../benchmark/longmemeval/openviking/README.md) | 多 Session、时间推理、更新/拒答 | overall/type accuracy、memory token/chars |
| [`benchmark/tau2/llm`](../../../benchmark/tau2/llm/README.md) | memory 对 agent tool task 的贡献 | 任务成功/scoreboard；不隔离向量性能 |
| [`benchmark/tau2/vikingbot`](../../../benchmark/tau2/vikingbot/README.md) | VikingBot 在 TAU-2 场景的端到端表现 | agent loop、memory、工具任务效果 |
| [`benchmark/tau2/train`](../../../benchmark/tau2/train/README.md) | session policy train/eval pipeline | 策略训练/评测结果和运行流程 |
| [`benchmark/skillsbench`](../../../benchmark/skillsbench/skill_bench_eval.py) | OpenClaw 使用技能完成任务的能力 | task completion/evaluator output |

`benchmark/locomo` 当前适配器清单如下：

| 目录 | 对象/方式 |
| --- | --- |
| [`claudecode`](../../../benchmark/locomo/claudecode/README.md) | Claude Code memory paths |
| [`hermes`](../../../benchmark/locomo/hermes/README.md) | Hermes 与 OpenViking 导入/评测流程 |
| [`mem0`](../../../benchmark/locomo/mem0/README.md) | mem0 memory retrieval 对比 |
| [`openclaw`](../../../benchmark/locomo/openclaw) | OpenClaw agent 路径 |
| [`openviking`](../../../benchmark/locomo/openviking/README.md) | OpenViking 原生导入、检索、回答和 judge |
| [`supermemory`](../../../benchmark/locomo/supermemory/README.md) | Supermemory retrieval 对比 |
| [`vikingbot`](../../../benchmark/locomo/vikingbot) | VikingBot agent 路径 |

这些适配器用于相同/相近数据上的系统比较。比较时必须对齐数据版本、导入方式、身份隔离、模型、
rerank、context budget 和 judge；否则结果不能归因于 OpenViking 存储或检索算法。

### 10.3 现有 Benchmark 的覆盖缺口

| 缺口 | 为什么重要 | 建议新增 |
| --- | --- | --- |
| Parser/格式 microbench | PDF、Office、代码、图片、音视频成本差异大 | 按格式、bytes/pages/files 的 parse-only harness |
| Semantic DAG scaling | 当前无 `F/D/H/batch` 可控曲线 | fake deterministic model + real model 两套 |
| Embedding batching/限流 | 逐消息队列路径可能限制吞吐 | token bucket、batch、429/retry、provider matrix |
| 同一 Session 锁竞争 | 混合压测主要不能隔离热点 session | same-session vs many-session contention |
| Queue saturation/recovery | HTTP accepted 隐藏 backlog | 固定到达率、burst、重启、poison item、drain |
| RAGFS backend matrix | local/S3 的 operation 成本不同 | recorder/replay + end-to-end local/S3 A/B |
| thinking 检索放大 | vector backend benchmark 不含目录递归/rerank | 可控宽深目录、visited dirs、rerank calls |
| 长稳/资源泄漏 | 短 benchmark 看不到增长 | 6h/24h soak，RSS/fd/thread/queue slope |
| 性能-质量-成本联合报告 | 单看 QPS 会鼓励错误优化 | latency/QPS + Recall/accuracy + token/cost |

## 11. 建议执行的实验矩阵

### 11.1 基线：真实 Server

先运行现有 custom benchmark：

1. `smoke + sdk` 验证环境；
2. `standard + sdk` 连续 5 个独立轮次；
3. `standard + sdk,cli-http` 比较 client wrapper；
4. 单独 `cli-subprocess` 测 CLI 用户体验；
5. `stress + sdk` 观察拐点和 drain，不把超载结果当稳态吞吐。

每轮同步抓取 `/metrics`、进程 RSS/CPU/I/O、模型 provider 指标和配置快照。先找出哪一阶段从
retrieval 到 mixed 的 p95 退化最大，再进入 microbench。

### 11.2 检索 scaling

固定数据分布，扫描：

- `N`: 10K、100K、1M、目标生产规模；
- `d`: 128、768、1024 或实际模型维度；
- filter selectivity: 100%、10%、1%、0.1%；
- concurrency: 1、4、16、32、64；
- path tree: 浅宽、平衡、深链；
- mode: quick、thinking；
- session intent: off/on，固定 planner 输出 `Q=1/3/5`；
- backend: native、cuVS exact/CAGRA、远端 backend。

报告曲线：p95 vs `N`、QPS vs concurrency、p95/QPS vs filter selectivity、QPS vs Recall、
vector/rerank calls per request vs tree depth。

### 11.3 导入 scaling

扫描：

- 单大文件与大量小文件；
- PDF/Markdown/代码仓库/图片等格式；
- `F/D/H` 目录结构；
- semantic/embedding/add-resource worker 并发；
- model fake/local/remote；
- local/S3；
- full ingest、vectors-only、incremental update。

输出：accepted latency、parse/finalize/semantic/embed/upsert 分项、ready latency、文件/s、token/文件、
队列峰值和 drain 时间。

### 11.4 Session scaling

用二维矩阵区分并发和历史长度：

| 变量 | 建议点 |
| --- | --- |
| live messages `M` | 10、100、1K、目标上限 |
| 同 session writer | 1、2、8、32 |
| 不同 session writer | 1、8、32、128 |
| message/tool bytes | 小文本、长文本、大 tool output |
| commit archive token | 1K、10K、50K、策略上限 |
| memory policy | working only、long-term、all、disabled |
| storage | local、S3 |

分别报告 add_message 的 lock wait/hold、Phase 1 accepted、Phase 2 task ready、memory searchable，以及
归档后 live history 变短是否使 append 延迟恢复。

### 11.5 稳态、突发和恢复

- 恒定负载：每个队列 `ρ≈0.3/0.5/0.7/0.9`；
- burst：5 至 10 倍到达率持续 1/5/30 分钟；
- 模型 429/timeout/永久错误；
- Server 在 Phase 1/Phase 2/embedding 处理中重启；
- VectorDB dirty/rebuild 和重启首查；
- SQLite/Redis、S3 短暂不可用后恢复。

验收不仅看“最终没丢”，还看恢复时间、重复处理、失败任务可解释性和 backlog 是否能回落到零。

## 12. 容量规划表

建议为目标环境维护以下输入和计算列：

| 输入 | 符号/计算 | 用途 |
| --- | --- | --- |
| 日新增资源 | `R_day` | 导入到达率和存储增长 |
| 每资源平均索引节点 | `V_r` | 日新增向量 `R_day * V_r` |
| 向量维度 | `d` | dense 内存/磁盘下界 |
| 保留天数 | `D_ret` | 总向量和 raw content 容量 |
| 峰值 find/search QPS | `Q_peak` | 在线检索容量 |
| 平均 typed query | `Q_typed` | embedding/vector/rerank 放大 |
| thinking visited dirs | `D_visit` | vector call 放大 |
| 每日 session commit | `C_day` | Phase 2 队列到达率 |
| 每 commit token | `T_commit` | LLM 时间和成本 |
| 模型平均服务时间/并发 | `S_i/c_i` | 每级理论完成率 |
| 生产增长系数 | `g` | 6/12 个月容量预测 |

核心估算：

```text
N_vectors ≈ R_day * V_r * D_ret * duplication_factor

QueryVectorCalls/s
  ≈ Q_find
  + Q_search_without_intent
  + Q_search_with_intent * Q_typed

ThinkingVectorSearchCalls/s
  ≈ QueryVectorCalls/s * (1 + D_visit)

DailyEmbeddingTokens
  ≈ Σ indexable_node_tokens + query_tokens

RequiredQueueWorkers_i
  >= ceil(λ_peak_i * S_p95_i / target_utilization)
```

最后一式用 p95 服务时间会偏保守，适合初始规划；正式方案应使用实测分布做离散事件或排队仿真。

容量报告要给出：稳态、峰值、单节点故障后的降级容量、30% 以上余量，以及索引 rebuild/快照期间的
临时双份空间。

## 13. 源码层面的优先验证假设

以下是从实现推导出的高价值假设，按优先级排序；它们不是未经测试即可下结论的缺陷：

1. 小/中向量规模下，query planner、Embedding 和 Rerank 的外部 RTT 可能比 native scan 更大。
2. 大 `N*d` 下，native flat scan 会转为 CPU/内存带宽瓶颈，filter selectivity 决定实际扫描量。
3. thinking 模式的真实成本由 visited directories 和 rerank calls 决定，不只由 top-k 决定。
4. 大目录跨过 overview batch threshold 后，语义 LLM 调用数和 ready latency会阶跃上升。
5. `max_concurrent_semantic=32`、embedding=10、SessionCommit=8 的组合可能使共享模型 provider
   超载；最佳值通常低于各自独立压测最优值。
6. 热点 Session 的 PathLock 和每次 reload 会使 add_message 延迟随活跃历史与同 session 并发增长。
7. Session Phase 1 前台延迟可能受 archive/retained root 多次写入影响，S3 下会比 local 更明显。
8. 向量持久化 record、native index、cuVS device copy 和 rebuild 临时状态可能同时存在，RSS/VRAM/
   磁盘不能只按一份 dense 数组计算。
9. HTTP accepted latency 可能保持稳定，但模型错误重试会使 queue wait 和数据可检索延迟持续增长。

## 14. 优化决策规则

测量后按瓶颈类型选方案：

| 证据 | 优先方向 | 不应首先做的事 |
| --- | --- | --- |
| 外部模型占比最高 | prompt/token、调用合并、模型/缓存、provider 并发 | 微调 Python 小函数 |
| queue wait 高、service time 稳定 | 限流、worker/资源扩容、背压、优先级 | 只增加 HTTP worker |
| lock wait 高 | 缩短锁内工作、分片/热点隔离、批量 append | 盲目提高同路径并发 |
| C++ scan cycles 高 | filter、量化、ANN/cuVS、数据分片 | 只优化响应 JSON |
| RAGFS/S3 requests 高 | 合并操作、批量、缓存、布局 | 隐藏超时或无限重试 |
| RSS/VRAM 在 mutation 后跳升 | rebuild/delta/副本策略、admission | 仅提高容器 limit |
| p99 高但 p50 正常 | 锁、GC、cold path、重试、provider tail | 用平均值宣称优化成功 |
| ANN QPS 提升但 Recall 下降 | 固定 Recall bucket 调参 | 只发布最高 QPS |

任何优化都应满足：

```text
性能收益显著且可重复
+ 质量不低于预设护栏
+ 错误率和恢复能力不退化
+ 成本、内存和复杂度可接受
```

## 15. 建议落地阶段

### 阶段 0：基线定义

- 确定 3 至 5 个关键用户场景和 SLO；
- 固定 production-like 数据、模型和配置 manifest；
- 明确 cold/warm、accepted/ready、quality/cost 口径。

交付物：`workload.json`、`environment.json`、SLO 表。

### 阶段 1：已有 Benchmark 基线

- 跑 custom smoke/standard；
- 跑 vectordb_perf standard 和目标规模；
- 按需跑 cuVS/grep；
- 跑 LoCoMo/LongMemEval/RAG 中与优化相关的 quality guardrail。

交付物：原始 JSONL/CSV、summary、metrics snapshot，不只保留截图。

### 阶段 2：阶段分解与函数 Profiling

- 从 p95 最大阶段选 1 至 2 条调用链；
- 用 telemetry 分解 wall time；
- 对 Python、Rust/C++、GPU、I/O 分别 profile；
- 验证第 13 节假设。

交付物：flame graph、trace、I/O 明细、调用放大和容量模型。

### 阶段 3：实现与 A/B

- 一次实现一个主要变量；
- 用相同 seed/manifest 跑 5 个独立轮次；
- 报 median/MAD、p95/p99、资源、成本和质量；
- 运行恢复/一致性回归。

### 阶段 4：容量和上线护栏

- 给出当前安全容量和 6/12 个月预测；
- 配置 dashboard、alert、限流和 backlog 阈值；
- 保留可重复 benchmark 命令和结果 artifact；
- 定义代码/配置/模型升级后的回归门槛。

## 16. 单次实验记录模板

```markdown
# 实验：<名称>

## 问题与假设

- 问题：
- 假设：
- 期望机制：

## 固定条件

- Git/版本：
- 配置 hash：
- CPU/RAM/GPU/磁盘/网络：
- Python/Rust/CUDA/driver：
- 模型/provider/region：
- 数据 manifest/seed：
- cold/warm 定义：

## 唯一主变量

- 基线：
- 候选：

## 指标和门槛

- p50/p95/p99/QPS/error：
- CPU/RSS/IO/GPU/VRAM：
- queue/lock/model token：
- Recall/accuracy/task success：

## 结果

- 5 次独立运行原始文件：
- median/MAD：
- scaling curve：

## 结论

- 假设是否成立：
- 适用范围：
- 风险/回滚条件：
- 下一步：
```

## 17. 推荐的第一轮执行清单

如果现在就开始性能支撑工作，建议按以下最小闭环执行：

1. 保存当前 `ov.conf` 脱敏副本、代码版本和硬件信息。
2. 跑 `custom smoke --adapters sdk`，验证 Server、指标和 task drain。
3. 连续跑 5 次 `custom standard --adapters sdk`，找退化最大的场景。
4. 跑 `vectordb_perf standard`，判断 vector backend 是否已是主要瓶颈。
5. 对 100K/1M 目标规模扫描 `N/d/filter/concurrency`，建立 vector 曲线。
6. 单独做热点 Session：同 session 与多 session、`M=10/100/1000`。
7. 单独做 semantic DAG：浅宽/深链和 overview batch 阈值两侧。
8. 为最慢链路采集一次 Python + native/I/O + 模型 trace。
9. 形成一个候选优化，用相同 workload A/B。
10. 用 RAG/LoCoMo/LongMemEval 中相关集合验证质量不退化。

完成这套闭环后，项目会得到的不是一个容易过期的 QPS 数字，而是一组可复现的增长曲线、瓶颈证据、
容量边界和回归门槛，能够持续支撑后续架构和性能决策。
