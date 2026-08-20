# OpenViking Benchmark 总览、指标词典与验收规范

> 适用版本：OpenViking 0.4.15 当前源码工作区。
>
> 编制日期：2026-08-20。

本文是 `docs/persion/benchmark/` 的总入口。目标不是只给出几条“能跑”的命令，而是把每个
benchmark 测量的系统边界、数据、并发、指标、期望、结果证据和优化方法固定下来。

## 1. 文档导航

| 文档 | 主要内容 |
| --- | --- |
| [官方 Benchmark 总运行计划](official-benchmark-run-plan.md) | 从环境门禁、smoke 到完整复现的推荐顺序和统一归档方法 |
| [Server、Session 与并发性能计划](01-server-session-and-concurrency.md) | `benchmark/custom`、当前并发、请求/后台任务、阶梯压测和容量点 |
| [RAG 与长期记忆质量计划](02-rag-and-memory-quality.md) | RAG、LoCoMo、LongMemEval、RAGAS 和不同记忆适配器 |
| [Vector、BM25 与 cuVS 计划](03-vector-bm25-and-cuvs.md) | Vector backend、grep/BM25、cuVS index/collection/service、legacy stress |
| [Agent、TAU-2、训练与 SkillsBench 计划](04-agent-training-and-skills.md) | LLM/VikingBot TAU-2、训练服务、SkillsBench |
| [已观测问题与优化实验矩阵](05-observed-issues-and-optimization.md) | 本次真实结果、失败复现、并发/超时/锁/模型/NUMA/绑核矩阵 |

源码架构、持久化介质和性能分析方法分别见：

- [源码架构与持久化](../source-analysis/openviking-architecture-and-persistence.md)
- [性能分析计划](../source-analysis/openviking-performance-analysis-plan.md)

## 2. Benchmark 全量清单

### 2.1 仓库内可执行基准

下表中的“作用”是选择 benchmark 的主要依据。同一个性能现象往往需要先用端到端基准确认用户
影响，再用较低层基准定位。例如 Server `search` 很慢，应先运行 Server E2E，再用 Vector/cuVS
判断是否真的是向量索引瓶颈。

| 基准与入口 | 实际执行的工作 | 核心作用：主要回答什么问题 | 关键结果 | 不能单独证明什么 |
| --- | --- | --- | --- | --- |
| **Server E2E**<br>`benchmark/custom/session_contention_benchmark.py` | 通过 SDK、复用 HTTP 的 CLI 或 CLI 子进程访问真实 Server；依次执行健康检查、资源提交、Session 写消息、find/search/grep/glob、Session commit、task 轮询和读写混合负载 | 验证从客户端到 HTTP、业务服务、AGFS/VectorDB、后台队列、Embedding/VLM 的整条链路；找到请求并发拐点、写入对检索的干扰、异步任务积压、锁竞争和排空能力；也是最接近用户体感的容量基线 | 请求成功率、错误类型、QPS、p50/p95/p99、accepted/completed 时间、队列峰值、drain、SDK/CLI 差异 | 不能直接断言慢在 Vector、模型或磁盘哪一层；也不衡量真实数据上的问答质量 |
| **通用 RAG**<br>`benchmark/RAG/run.py` | 把 FinanceBench、LoCoMo、Qasper、SyllabusQA 文档导入 OpenViking，执行检索和回答，再用规则及 LLM Judge 评分 | 衡量“资料导入后能否找对内容并回答正确”；比较 Top-K、Embedding、rerank、上下文预算和模型变化对质量、延迟与 token 成本的影响；用于复现仓库公开 RAG 参考表 | Recall、F1、0～4 Judge Accuracy、逐题上下文/回答、生成与评测耗时、token | 不能隔离纯 VectorDB 性能；Judge/回答模型变化时不能把分数差直接视为代码回归；默认清理步骤有删除整个 resources 的风险 |
| **LoCoMo OpenViking 原生记忆**<br>`benchmark/locomo/openviking/` | 将长对话按 sample 导入独立用户记忆空间，对每道题执行 memory search、可选 rerank、上下文组装、回答、Judge 和分类统计 | 专门验证 OpenViking Session/Memory 是否能从长对话中保存并找回人物、事件、时间和跨轮信息；用于研究 search limit、rerank limit、上下文截断、导入并发对长期记忆正确率的影响 | 总体/分类 Accuracy、检索 URI 与迭代轨迹、rerank 前后结果、上下文字符/token、回答耗时和成本 | 不能代表普通文档 RAG；只看最终 Accuracy 不能区分导入、召回、rerank、截断还是回答模型问题 |
| **LoCoMo 多系统对比**<br>`benchmark/locomo/{vikingbot,openclaw,claudecode,hermes,mem0,supermemory}` | 让 VikingBot、OpenClaw、Claude Code、Hermes、mem0、supermemory 等不同 Agent/Memory 路径处理相同或配对的 LoCoMo 问题 | 比较不同记忆产品或 Agent 集成在同一长期记忆任务上的正确率、成本、自动化程度和失败模式；判断 OpenViking 原生检索与完整 Agent 路径的效果差异 | 配对 Accuracy、有效题数、检索/Agent 轨迹、导入和回答成本、端到端成功率 | 各适配器协议、模型和工具链不同，未统一题集/Judge/prompt/成本口径前不能做公平排名 |
| **LongMemEval**<br>`benchmark/longmemeval/openviking/` | 为每个用户导入大量跨 Session haystack，对时间推理、信息更新、多 Session、单 Session、拒答等问题进行检索、回答和 Judge | 验证更长时间跨度、更多 Session 和更大记忆量下的长期记忆能力；定位记忆覆盖不足、旧信息未更新、跨 Session 关联失败和拒答错误；同时压测大批 Session commit 的排空能力 | 总体及 question-type Accuracy、有效/失败题数、memory token/字符、导入 task 完成时间、检索/回答耗时 | 不是纯吞吐 benchmark；高导入并发导致 task 未完成时，低 Accuracy 不能直接归因于检索算法 |
| **Vector backend**<br>`benchmark/vectordb_perf/run.py` | 绕过 HTTP/AGFS/模型，直接通过 `VikingVectorIndexBackend` 写入 OpenViking context schema，执行 count/get、tenant filter、无过滤和目录过滤向量查询；支持 synthetic 和 dir-vector ground truth | 验证本地、Volcengine 或自定义 VectorDB adapter 的写入正确性、目录/租户过滤、写吞吐和检索容量；用 read/write 分离确认瓶颈在 upsert、索引准备还是 query；适合存储后端选型和回归 | records/s、batch latency、查询 QPS、p50/p95、Recall@K、过滤泄漏、prepare/build 时间 | 不包含 HTTP、AGFS、Embedding、rerank、LLM，不能代表 Server `find/search` 的最终 QPS或用户延迟 |
| **grep/BM25 效果与性能**<br>`benchmark/retrieval/grep/vikingdb_bm25/` | Effectiveness 用真实代码仓库并以 fs grep 结果为 ground truth；Performance 生成最多 20 万合成文件，分别测试 fs 和 auto/BM25 的查询延迟、命中数及 reindex | 验证 BM25 grep 是否漏召/误召，并判断大规模文件下从本地 fs 切换到 BM25 是否降低延迟；研究文件量、词频、node limit、reindex 并发和 engine 路由阈值 | Precision、Recall、F1、miss/extra URI、查询 avg/min/max、命中数、fs/auto speedup、reindex 完成率 | Performance 的 `node_limit=256` 结果不是完整 Recall；Effectiveness 小仓库延迟也不能代表 20 万文件容量 |
| **cuVS index 微基准**<br>`benchmark/cuvs/run_index_benchmark.py` | 对同一向量矩阵分别构建 OpenViking native exact、cuVS GPU brute-force exact 和 CAGRA，测首次及预热后的批量搜索 | 隔离比较 CPU flat 与 GPU exact/ANN 的纯向量计算能力；寻找向量数、维度、batch size 下的 CPU/GPU crossover；选择 CAGRA 搜索参数时量化速度与 Recall 取舍 | build time、first/warm p50/p95/p99、QPS、Recall@K、RSS、保留显存增量 | 不包含 filter、record lookup、持久化、HTTP、Embedding；大 batch GPU QPS 不是 OpenViking Server QPS |
| **cuVS Collection**<br>`benchmark/cuvs/run_collection_benchmark.py` | 经 `CollectionAdapter.query()` 测 unfiltered、不同选择率/分布的 filter、首次与缓存查询、批量 upsert、delete、close/reopen 和 lazy rebuild | 验证 cuVS 接入 OpenViking Collection 后，filter bitset/cache、native 自动路由、record 映射、持久化和索引失效/重建是否正确高效；定位“GPU kernel 很快但集成很慢”的问题 | filter 首查/热查延迟、QPS、Recall、filter route、mutation/reopen 时间、内存 | 仍不包含 HTTP、认证、Embedding、rerank；native int8 与 cuVS float 的对比若 dtype 不同，不是等精度/等内存算法对比 |
| **cuVS Service 并发**<br>`benchmark/cuvs/run_service_concurrency_benchmark.py` | 通过 `VikingVectorIndexBackend` 和 `asyncio.to_thread` 同时发起 tenant filter、重复 filter、唯一 filter 和 mutation 后读突发；query vector 已预计算 | 验证 cuVS 到 OpenViking backend facade 的并发调度、GPU in-flight gate、micro-batching、filter cache 和后台 rebuild；找出并发 1～64 的吞吐平台与尾延迟拐点 | 各并发 QPS、p50/p95/p99/max、错误、cached/unique filter 差异、post-mutation burst | 不包含 HTTP和 Embedding；不能用来评价自然语言 search 或回答质量 |
| **TAU-2 LLM 配对评测**<br>`benchmark/tau2/llm/run_full_eval.sh` | 使用上游 TAU-2 环境，对相同 domain/task/seed/repeat 分别运行 no-memory 和 OpenViking trajectory-memory Agent；在首次用户消息和写操作前注入检索记忆 | 判断 OpenViking trajectory memory 是否真正提高 Agent 完成零售/航空工具任务的成功率；分析哪些任务受益、哪些被错误记忆干扰；提供严格配对的 memory uplift 证据 | task reward/success、paired uplift、每 cell 结果、trajectory/corpus identity、tool/infrastructure 失败、token/步骤 | 不是检索 kernel benchmark；未固定 fixture、seed、repeat、TAU-2 revision 或配对失败时不能宣称 memory 提升 |
| **TAU-2 VikingBot**<br>`benchmark/tau2/vikingbot/` | 运行完整 VikingBot AgentLoop；每 epoch 执行 train 和多次 test，把 train trajectory commit 到 OpenViking，下一 epoch 开启 memory tools | 验证真实 VikingBot 工具调用、记忆写入和跨 epoch 学习的端到端效果；比较冷启动 epoch 0 与使用训练记忆后的 epoch；观察多 repeat/多任务并发的稳定性 | train/test reward、8 次 repeat 平均、trajectory 完整率、commit/drain、epoch 差异、Agent/model 错误 | 不能把 epoch 提升自动归因于检索；必须排除模型随机性、test 泄漏、task 未完成和不同工具配置 |
| **TAU-2 训练服务**<br>`benchmark/tau2/train/` | 启动 OpenViking、VikingBot 和 Tau2 rollout service，批量执行 baseline eval、训练 epoch、Session commit、每 epoch/final eval；支持多隔离 slot | 验证 Session train/eval 生产流水线能否在批量 rollout 和高 commit 并发下正确运行；测训练吞吐、任务排空、baseline cache、失败重试和训练前后 reward | rollout/commit 完成率、reward 曲线、并发吞吐、p95、失败/重试、事件 JSONL、cache hit/miss | 默认 200 rollout/commit 并发不是推荐容量；没有 no-memory baseline 或配对 trial 时不能判断训练收益 |
| **SkillsBench**<br>`benchmark/skillsbench/skill_bench_eval.py` | 下载/准备带 instruction、skills 和 tests 的任务，让 Agent 执行，再运行任务自带测试；也可仅重新验证已有结果 | 衡量“给 Agent 提供技能后能否完成可执行任务”，用于比较 skill 版本、提示和模型对真实任务成功率、token 与耗时的影响 | completed/errors、verification pass、test score、input/output token、wall time | 无 tests 的任务会被标记为跳过/通过，不能与真实测试通过混算；不同任务 test score 也不能无权重直接平均 |
| **RAGAS 与 I/O Recorder/Replay**<br>`openviking/eval/ragas/` | RAGAS 对 query/context/answer/ground truth 计算忠实度、答案相关性、上下文精确率/召回率；Recorder 记录 AGFS/VikingFS 操作并重放、统计各 operation 延迟 | RAGAS 用于从“是否有依据、上下文是否有用”角度补充词面 F1；I/O 回放用于在不重复模型调用的情况下复现存储调用、定位 AGFS operation 热点和比较存储实现 | faithfulness、answer relevance、context precision/recall；operation count、total/avg/min/max latency、response 差异 | LLM 型 RAGAS 受 Judge 波动影响；replay 不保留完整生产并发、缓存和模型交互，不能代替 E2E |
| **Legacy Vector stress**<br>`tests/vectordb/benchmark_stress.py` | 对旧 Collection 路径执行并发 insert/search/delete 等开发期压力操作 | 用于兼容旧路径、快速复现历史 VectorDB 并发/稳定性问题，或作为新 harness 结果异常时的交叉检查 | 操作数、平均延迟、错误、连续操作稳定性 | 报告和统计口径不如 `vectordb_perf` 完整，不应作为新的官方性能基线 |

`tests/benchmark/` 主要测试 benchmark harness 自身能否正确生成事件、聚合结果和处理错误；它验证
的是“尺子是否可用”，不是 OpenViking 产品性能。

#### 2.1.1 按问题选择 Benchmark

| 想回答的问题 | 首选基准 | 需要配合的基准 |
| --- | --- | --- |
| 用户调用 Server 为什么慢或失败？ | Server E2E | Vector backend、cuVS、I/O recorder 和系统监控用于分层 |
| 增加并发是否真的提高吞吐？ | Server E2E 分项并发曲线 | cuVS service、TAU-2 train 等对应子系统并发曲线 |
| 新资源提交很快，为什么很久才可检索？ | Server E2E 的 accepted/completed/searchable | Queue trace、Embedding/VLM provider 和 I/O recorder |
| 更换 VectorDB 后是否更快且不漏数据？ | Vector backend | RAG/LoCoMo 做最终质量回归，Server E2E 检查集成开销 |
| GPU/cuVS 值不值得使用？ | cuVS index 找计算 crossover | cuVS collection 查 filter/lifecycle，cuVS service 查并发，最后 Server E2E |
| BM25 是否比 fs grep 更快且结果一致？ | grep/BM25 effectiveness + performance | Server E2E 的 mixed grep 观察真实竞争 |
| 普通知识库问答是否正确？ | 通用 RAG | RAGAS 分解上下文和答案质量，Server E2E 给容量基线 |
| 长对话或多 Session 记忆是否有效？ | LoCoMo / LongMemEval | Server E2E 检查 Session commit 和排空 |
| 记忆能否帮助 Agent 完成工具任务？ | TAU-2 LLM 配对 | VikingBot 验证完整 Agent，Train pipeline 验证批量训练 |
| Skill 是否让 Agent 真正完成任务？ | SkillsBench | TAU-2 衡量特定交互式工具环境，不替代 task 自带 tests |
| 是模型慢还是存储慢？ | Server E2E 先确认现象 | Vector/cuVS 与 I/O replay 隔离存储；provider trace 隔离模型 |

### 2.2 哪些结果可以互相比较

只有同时满足以下条件的结果才可以直接做 A/B：

1. 同一源码 commit、依赖锁文件和构建方式；
2. 同一数据文件及 SHA-256、相同抽样 seed 和 query 顺序；
3. 同一模型名称、endpoint、prompt、temperature、Top-K 和 token 限制；
4. 同一 Server/worker/queue/客户端并发和 timeout；
5. 同一 CPU/NUMA/GPU/存储规格及资源隔离方式；
6. 同一冷/热启动口径；
7. 没有把客户端进程启动、模型排队或后台任务时间从一边删除、另一边保留。

条件不一致时仍可作为工程观察，但结果标题必须写成“不同环境对照”，不能写成性能回归。

## 3. 三类“期望指标”

仓库并没有为所有 benchmark 提供官方硬阈值。本文用三种标签防止伪造“官方目标”：

| 标签 | 含义 | 用法 |
| --- | --- | --- |
| 官方参考值 | 仓库 README/结果文件公开过的特定环境数值 | 仅在完全相同口径下尝试复现 |
| 功能门禁 | 任何环境都应满足的正确性条件 | smoke 应无未解释错误、任务最终完成、结果可解析 |
| 项目建议门禁 | 为本项目建立的本地回归阈值 | 基线稳定后固定，例如 p95 回退不超过 15% |

推荐先做 5 次独立运行，用中位数形成 `baseline-v1`，再启用如下本地回归门禁：

- 正确性：确定性功能步骤 100% 成功；性能负载成功率至少 99.9%，且不允许数据损坏类错误；
- 性能：主要操作 p95 不劣化超过 15%，p99 不劣化超过 20%，QPS 不下降超过 10%；
- 稳定性：5 次独立运行的 QPS/主要 p95 的变异系数宜小于 10%；
- 后台任务：测试结束后 pending/in-progress 为 0，失败任务为 0，drain 不超出已建立的基线预算；
- 质量：不低于基线的重复运行置信区间下界；小样本同时报告原始分子/分母；
- 资源：RSS/GPU/磁盘不能持续单调增长，运行结束应释放或能解释保留的缓存。

这些是建议初值，不是 OpenViking 官方 SLO。模型 API 和远端数据库的抖动大时，应先分离外部
耗时，再设阈值。

## 4. 通用指标词典

### 4.1 正确性和可用性

| 指标 | 定义 | 如何解释 |
| --- | --- | --- |
| requests | 实际发出的请求数 | 样本太少时 p95/p99 没统计意义 |
| successes / failures | 成功/失败请求数 | 必须按异常类型、HTTP 状态和阶段拆分 |
| success rate | `successes / requests` | “提交成功”不等于后台处理成功 |
| accepted | Server 接收并返回 task id | 只代表进入异步链路 |
| completed | 后台 task 到达 completed | 表示处理结束，但还需验证可检索性 |
| searchable | 新数据可被目标 query 找到 | 端到端数据可见时间的最终门禁 |
| pending / in-progress | 排队与处理中任务数 | 持续上升表示到达率超过服务率 |
| drain time | 停止发压后清空任务所需时间 | 衡量积压恢复能力 |
| error taxonomy | 按 model/timeout/lock/race/auth/storage 分类 | 比单一失败总数更能指导优化 |

### 4.2 延迟与吞吐

| 指标 | 定义 | 注意事项 |
| --- | --- | --- |
| latency | 单次操作从调用到返回的墙钟时间 | 明确包含/排除哪些层 |
| mean/avg | 延迟算术平均 | 易被极慢请求拉高，不能单独使用 |
| p50 | 50% 请求不超过此值 | 典型用户体验 |
| p90/p95 | 90%/95% 请求不超过此值 | 常用容量和回归指标 |
| p99/max | 尾部与最差样本 | 需要足够请求数；max 易受偶发噪声影响 |
| QPS | 完成请求数/测量阶段秒数 | 应同时给成功 QPS 和总 QPS |
| throughput | 单位时间处理的 records/files/tokens/bytes | 说明对象和单位，如 records/s |
| service time | 真正执行时间 | 不含或少含排队 |
| queue time | 到达至开始执行的等待 | `wall - service` 可近似，但需 trace 才准确 |
| first/cold latency | 首次调用/重建后的延迟 | 包含加载、编译、连接、GPU context 等 |
| warm latency | 预热后稳定状态延迟 | 不能替代冷启动报告 |
| slowdown | `(新值-基线)/基线` | 对延迟越低越好；对 QPS 应使用下降比例 |

p99 至少需要数百到上千样本才有较好意义。smoke 的 p99 只用于暴露极慢请求，不应作为容量
结论。

### 4.3 检索与回答质量

| 指标 | 定义 | 适用场景 |
| --- | --- | --- |
| Precision | 返回结果中相关项比例 `TP/(TP+FP)` | grep/BM25、标注检索集 |
| Recall | 全部相关项中被找回比例 `TP/(TP+FN)` | RAG、grep/BM25 |
| Recall@K | Top-K 中召回的 ground-truth 比例 | Vector/cuVS；K 必须相同 |
| F1 | Precision 与 Recall 的调和平均 | 同时惩罚漏召与误召 |
| nDCG@K | 考虑相关等级与排序位置的折损累计增益 | 仅在有分级 relevance 时使用 |
| Accuracy | 回答正确题数/有效题数 | 必须报告跳过题和分母 |
| Judge score | LLM Judge 给出的等级或正确性 | 固定 judge model、prompt、temperature |
| faithfulness | 回答是否能由上下文支持 | RAGAS |
| answer relevance | 回答对问题的相关程度 | RAGAS |
| context precision | 检索上下文中有用内容的排序/占比 | RAGAS |
| context recall | ground truth 所需信息被上下文覆盖程度 | RAGAS |
| reward/task success | Agent 是否完成环境定义任务 | TAU-2；不是文本相似度 |
| uplift | `(memory - no_memory)` 的配对差值 | 相同 task/seed/repeat 才有效 |

### 4.4 资源、成本和稳定性

| 指标 | 说明 |
| --- | --- |
| CPU utilization | 总 CPU 与每核利用率；注意 100% 可能只是一个逻辑核满载 |
| run queue/load | 可运行任务数；长期超过分配 CPU 数说明 CPU 排队 |
| context switches | 自愿/非自愿上下文切换；高并发下暴增可能说明过度线程化 |
| RSS/PSS | 进程驻留/按共享页分摊内存；比较峰值和稳定后值 |
| major/minor faults | 磁盘换页/页表映射；major fault 会造成严重长尾 |
| disk IOPS/bandwidth/await | 存储操作量、吞吐和请求等待时间 |
| network throughput/retransmit | 模型/远端 VectorDB 访问量和重传 |
| GPU memory delta | build 前后保留显存差；不一定是瞬时峰值 |
| GPU utilization | kernel/复制阶段利用率；低利用率可能是批量太小或 host 瓶颈 |
| tokens/request | prompt、completion token；同时影响成本和延迟 |
| cost/query | 模型 token、外部 API、GPU/CPU 时间的折算成本 |
| MAD | `median(|xi-median(x)|)`，稳健波动指标 |
| CV | `stddev/mean`，跨次运行相对波动；均值接近 0 时不适用 |

## 5. 统一实验方法

### 5.1 每次运行前记录

```bash
date --iso-8601=seconds
uname -a
lscpu
numactl --hardware
free -h
df -hT
python --version
openviking-server --version
ov --version
openviking-server doctor
```

另行保存但不要公开密钥：源码 revision、构建命令、配置文件脱敏副本、模型 endpoint、模型名、
数据 SHA-256、Server PID/启动命令、CPU/NUMA/cgroup、GPU/驱动和远端服务规格。

### 5.2 变量控制

一次实验只改变一个主变量。例如测客户端并发时，先固定 Server worker、队列并发、模型配置、
数据和绑核；测 NUMA 时固定请求并发。组合实验放在第二阶段，否则无法归因。

推荐顺序：

1. 单请求功能 smoke；
2. 单并发性能基线；
3. 并发阶梯找到饱和点；
4. 在饱和点附近重复 5 次；
5. CPU/NUMA/worker/queue 单因素实验；
6. 只对有收益的因素做二阶组合；
7. 质量回归和长时间 soak。

### 5.3 冷、热与稳态

- 冷运行：新进程、新 workspace/collection，记录初始化、首次模型连接和索引构建；
- 热运行：同进程、数据和索引已就绪，先 warmup 后计时；
- 稳态：负载足够长，队列、吞吐和资源曲线不再明显漂移；
- soak：持续 30 分钟到数小时，检查泄漏、重试风暴、队列增长和周期性抖动。

三者应分开报告，不能取热运行数字代表启动体验。

### 5.4 并发阶梯与容量点

通用并发阶梯建议为 `1,2,4,8,16,32,64`，但每一层先满足：

- 错误率不突破门禁；
- pending 能在本阶段后排空；
- p95/p99 没有失控；
- 上游模型和存储没有限流；
- CPU/内存/FD/端口/GPU 没耗尽。

“最大并发”不是最优并发。推荐容量点是成功 QPS 已接近平台、但 p95 尚未陡升、队列能够及时
排空的最高一级。记录：

- 饱和并发：QPS 增长开始明显低于并发增长的点；
- 拐点：p95/p99 或 queue time 开始陡升的点；
- 安全并发：拐点前留 20%～30% 余量的设置。

### 5.5 重复、统计和比较

- smoke 只跑 1 次；正式结果至少 5 个独立进程；高噪声模型质量建议 8 次或配对 bootstrap；
- 报告中位数 ± MAD，并保留原始样本；
- 质量 A/B 对同一 query/task 做 paired comparison；
- 小样本 Accuracy 同时写 `正确数/有效题数`；
- 不删除失败样本；重试前后分别计数；
- 不只发布最好一次。

## 6. 统一结果目录与清单

建议目录：

```text
benchmark/results/<suite>/<date>/<experiment-id>/
├── README.md                 # 本次目的、唯一变量和结论
├── command.txt               # 脱敏后的完整命令
├── environment/              # lscpu、numactl、版本、cgroup、GPU、存储
├── config/                   # 脱敏配置和数据 checksum
├── raw/                      # benchmark 原始 JSON/CSV/JSONL
├── monitor/                  # pidstat/mpstat/perf/iostat/numastat
├── logs/                     # Server/Client 日志，先脱敏
└── analysis/                 # 汇总、图表和统计脚本输出
```

每次结果必须回答：

1. 测了哪一层，明确排除了哪一层？
2. 数据、模型、源码和配置是什么？
3. 当前客户端/Server/队列/模型/存储并发各是多少？
4. 冷还是热，预热和正式计时多长？
5. 成功率、错误类型、p50/p95/p99、QPS、任务完成/drain 是多少？
6. 质量与成本是否随性能调整而变化？
7. 资源瓶颈在 CPU、NUMA、内存、I/O、GPU、模型还是锁？
8. 结果是否达到官方参考、功能门禁或项目建议门禁？
9. 下一次只改变什么变量，为什么？

## 7. 停止条件

以下情况应停止扩大负载并保留现场：

- 数据目录/锁/文件系统出现一致性或竞态错误；
- 错误率持续升高或模型/数据库明确限流；
- pending/in-progress 无法排空；
- swap、OOM、FD 耗尽或磁盘接近写满；
- p99 已失控而成功 QPS不再增长；
- 强制停止后 worker 无法退出或仍写入；
- 数据集、模型或参数口径无法确认。

停止本身不是失败处理的终点。应保存命令、配置、原始结果、队列状态和日志，把问题加入
[已观测问题与优化实验矩阵](05-observed-issues-and-optimization.md)。
