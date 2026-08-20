# OpenViking 0.4.15 官方 Benchmark 总运行计划

> 当前状态：项目已重新编译、Server 已重启；`ov` 和 `openviking-server` 均为 0.4.15；
> `http://127.0.0.1:1933/health` 正常；Doctor 已全 PASS。
>
> 本计划不要求一次跑完。每个阶段都是独立实验，可在失败后保存现场、分析和优化。

## 1. 从这里开始

完整指标解释、结果规范和所有入口见 [Benchmark 总览](README.md)。专项计划：

- [Server、Session 与并发](01-server-session-and-concurrency.md)
- [RAG 与长期记忆质量](02-rag-and-memory-quality.md)
- [Vector、BM25 与 cuVS](03-vector-bm25-and-cuvs.md)
- [Agent、训练与 SkillsBench](04-agent-training-and-skills.md)
- [已观测问题、优化与 NUMA](05-observed-issues-and-optimization.md)

推荐执行顺序：

| 阶段 | 内容 | 运行时长/成本 | 当前动作 |
| --- | --- | --- | --- |
| Gate | 版本、Doctor、health、配置/数据隔离 | 分钟 | 每轮都做 |
| P0 | custom 单并发/低并发 smoke | 数分钟 | 先复现已知问题 |
| P1 | custom 分项并发曲线 | 每点分钟级 | 功能正确后做 |
| P2 | RAG/LoCoMo smoke 和质量 | 模型成本较高 | 独立 Server |
| P3 | Vector/BM25 | 数据/CPU/I/O 较高 | 与 E2E 分层 |
| P4 | NUMA/绑核 | 每配置重复 5 次 | CPU 瓶颈 workload |
| P5 | cuVS | 需 NVIDIA GPU 环境 | 当前主机不跑 |
| P6 | TAU-2/Agent/Training | 时间/模型成本最高 | 最后运行 |

## 2. 当前已知基线，而不是待隐藏的失败

已完成命令：

```bash
/usr/bin/python3 benchmark/custom/session_contention_benchmark.py \
  --server-url http://127.0.0.1:1933 \
  --api-key "" \
  --account default \
  --user default \
  --profile smoke \
  --adapters sdk \
  --cleanup-at-end
```

结果目录：`benchmark/results/openviking_server_load/20260820T122354Z/`。

| 结果 | 当前值 | 状态 |
| --- | ---: | --- |
| 请求/失败/成功率 | 397 / 10 / 97.48% | 未通过功能门禁 |
| find p50/p95/p99 | 214.14 / 5538.99 / 5712.14 ms | 长尾待分解 |
| search 成功 | 11/18，61.11% | thinking 参数兼容错误 |
| add-resource task p50/p95/max | 56.11 / 73.28 / 77.30 s | 60 s drain 不足 |
| SessionCommit task | 9 failed | thinking/lock |
| 目录创建 | 1 次 EEXIST race | 并发复现项 |
| Session lock | 1 次 `timeout after 0ms` | 锁粒度/等待语义复现项 |

另一轮隔离 Server smoke 被主动中断，目录
`benchmark/results/openviking_server_load/20260820T123011Z/` 为 exit 130 的不完整证据，只用于
shutdown 分析，不参与性能比较。

详细根因线索和复现矩阵见 [已观测问题与优化实验矩阵](05-observed-issues-and-optimization.md)。

## 3. Gate 0：测试数据安全

| Benchmark | 默认写入/清理 | 风险 |
| --- | --- | --- |
| custom | `viking://resources/bench/load_test`、`bench-load-` Session | 边界较明确；仍应使用本地/隔离环境 |
| RAG | `viking://resources` | `all/del` 会递归删除整个 resources，禁止共享 Server |
| LoCoMo | `viking://user/sample_<idx>/memories` | 会长期保留，重复运行可能污染 |
| LongMemEval | `lm_user_*` | 数据量大，必须独立 workspace |
| BM25 | `viking://resources/benchmark/*` 与 `~/.openviking/data/benchmark` | progress/cache 与 workspace 必须成对 |
| Vector/cuVS | run-id collection / data-root | 固定 run-id 时可能复用旧 collection |
| TAU-2 | user/corpus/result/cache | train/test 隔离和 cache identity 必须验证 |

规则：正式 benchmark 使用独立 port/workspace/collection/user；禁止在生产或共享资料 Server 运行
删除步骤；失败后先保存日志、queue/task 和目录树；密钥不进入结果、文档或提交。

## 4. Gate 1：每轮环境快照

```bash
cd /data/nvme0/liangjunhao/workspace/openviking/OpenViking-0.4.15

date --iso-8601=seconds
command -v python ov openviking-server
python --version
ov --version
openviking-server --version
openviking-server doctor
curl -fsS http://127.0.0.1:1933/health

lscpu
numactl --hardware
free -h
df -hT
```

当前期望：CLI/Server 0.4.15、health HTTP 200、Doctor 的 Config/Python/Native/AGFS/Auth/Embedding/
VLM/Disk 全 PASS。失败时停止扩大负载，但把环境失败写入实验记录。

另保存脱敏配置摘要：Server workers、AGFS/QueueFS/VectorDB、Embedding/VLM/rerank model、所有
Queue/provider 并发、grep/cuvs 参数、数据和 prompt checksum。

## 5. Gate 2：结果目录模板

```bash
mkdir -p benchmark/results/manual/<experiment-id>/{environment,config,raw,monitor,logs,analysis}
```

每个目录包含实验目的和唯一变量、脱敏命令、环境、脱敏配置、原始结果、系统监控、Server 日志和
汇总分析。不得覆盖上一轮。

## 6. P0：custom 功能复现

默认 add-resource p95 已超过 60 s，因此先把排空观察预算设为 180 s，同时保持 smoke 原始并发：

```bash
python benchmark/custom/session_contention_benchmark.py \
  --server-url http://127.0.0.1:1933 \
  --api-key "" \
  --account default \
  --user default \
  --profile smoke \
  --adapters sdk \
  --drain-timeout 180 \
  --output-dir benchmark/results/openviking_server_load/repro-smoke-001
```

暂不加 `--cleanup-at-end`，先检查失败现场。180 s 只避免观察过早停止，不会修复 56～77 s 的任务
延迟。

本轮实际参数：resources=6、Sessions=6、messages/Session=3；resource/search/session/commit 并发均
为 2；mixed=4；phase=8 s、mixed=12 s、warmup=1 s。

验收：请求/task 失败为 0；search/find/grep/glob 有成功样本；异步 task 全 completed；队列最终
归零；资源可检索；日志无模型/锁/目录/持久化错误；报告可解析。

若仍出现 thinking/EEXIST/0ms lock，本轮已经成功复现问题。保留结果并转入最小复现，不要立即用
standard/stress 覆盖现场。

## 7. P1：custom 性能与并发

### 7.1 单并发基线

```bash
python benchmark/custom/session_contention_benchmark.py \
  --server-url http://127.0.0.1:1933 --api-key "" \
  --profile standard --adapters sdk \
  --resource-concurrency 1 \
  --search-concurrency 1 \
  --session-concurrency 1 \
  --commit-concurrency 1 \
  --mixed-concurrency 1 \
  --phase-seconds 60 --mixed-seconds 60 \
  --drain-timeout 300
```

### 7.2 并发阶梯

分别而不是同时调整：

- search：1,2,4,8,16,24,32；
- resource：1,2,4,6,8,12,16；
- Session message：1,2,4,8,16,24；
- commit：1,2,4,8,12,16；
- mixed：1,2,4,8,16,24,32,48。

当前 Server 默认：Uvicorn worker 1；Embedding 10；VLM/Semantic 32；ExternalParse 4；
AddResource 4；SessionCommit 8；vectors-only 文件并发 8/job。客户端和这些值必须同时写入结果。

每点至少 3 次，拐点附近 5 次。选择成功 QPS 接近平台但 p95 尚未陡升、任务可排空的安全并发，
不是最高数值。

### 7.3 adapter 分层

```bash
python benchmark/custom/session_contention_benchmark.py \
  --server-url http://127.0.0.1:1933 --api-key "" \
  --profile standard --adapters sdk,cli-http --drain-timeout 300

python benchmark/custom/session_contention_benchmark.py \
  --server-url http://127.0.0.1:1933 --api-key "" \
  --profile standard --adapters cli-subprocess \
  --ov-bin target/release/ov --drain-timeout 300
```

CLI subprocess 包含进程启动，必须单独报告。建议项目门禁在 5 次基线稳定后设为：成功率≥99.9%，
主要 p95 回退≤15%，p99≤20%，成功 QPS 下降≤10%，drain 有界；它们不是官方硬 SLO。

## 8. P2：RAG 与 Memory smoke

### 8.1 独立 Server

复制主配置到被忽略的结果目录，修改 host=127.0.0.1、port=1940、独立 workspace 和 VectorDB
collection。复制可能带入密钥，文件不得提交或打印。

```bash
openviking-server \
  --config benchmark/results/rag_server/ov.conf \
  --host 127.0.0.1 \
  --port 1940
```

### 8.2 RAG 单题

```bash
cd benchmark/RAG
python scripts/prepare_dataset.py --dataset Locomo --num-docs 1

python run.py --config ../results/rag_config/locomo_smoke.yaml --step gen
python run.py --config ../results/rag_config/locomo_smoke.yaml --step eval
```

smoke YAML 设 `max_queries=1,max_workers=1,ingest_workers=1`。禁止在共享 Server 用 `all/del`。

### 8.3 LoCoMo 单题

```bash
LOCOMO_DATA=benchmark/RAG/raw_data/Locomo/locomo10.json

python benchmark/locomo/openviking/import_to_ov.py \
  --input "$LOCOMO_DATA" \
  --openviking-url http://127.0.0.1:1940 \
  --sample 0 --question-index 0 --parallel-samples 1 \
  --success-csv benchmark/results/locomo/import_smoke_success.csv \
  --error-log benchmark/results/locomo/import_smoke_errors.log

python benchmark/locomo/openviking/run_eval.py "$LOCOMO_DATA" \
  --openviking-url http://127.0.0.1:1940 \
  --output benchmark/results/locomo/qa_smoke.csv \
  --sample 0 --question-index 0 --threads 1 \
  --single-search-context-limit 50 \
  --single-search-rerank-limit 10 \
  --single-search-max-context-chars 30000 \
  --debug-print-model-input
```

确认 retrieval URI、rerank、context、prompt/token/time 和 task 完成后再扩全量。RAG 官方参考、
YAML 口径差异、LongMemEval 与其他适配器见 [质量专项](02-rag-and-memory-quality.md)。

## 9. P3：Vector 和 BM25

### 9.1 Vector smoke

```bash
LD_PRELOAD=/usr/lib64/libtcmalloc.so.4 \
python -m benchmark.vectordb_perf.run \
  --config benchmark/results/vectordb_perf/ov.conf \
  --workload synthetic \
  --profile smoke \
  --output-dir benchmark/results/vectordb_perf/smoke-001
```

当前 ARM 环境需要 preload 是已知加载问题，不应误报为 Vector 性能。smoke 期望 count/get/filter/
search 正确，无 tenant/path 泄漏，Recall 可计算。

### 9.2 BM25

```bash
cd benchmark/retrieval/grep/vikingdb_bm25/performance
python3 step0_prepare_data.py --num-dirs 200 --seed 42
python3 step1_add_resource.py
python3 step2_reindex.py --concurrency 1
```

reindex 并发按 1,2,4,8,16 测；源码默认实际是 16。随后分别重启 fs/auto engine，运行
`step3_benchmark.py`。效果测试必须另用 effectiveness/fs ground truth，不能从 performance 的
`node_limit=256` 推导完整 Recall。

## 10. P4：NUMA/绑核

当前主机 4 个 NUMA node：0=CPU 0～47、1=48～95、2=96～143、3=144～191。0/1 和 2/3
更近，跨组距离高。

```bash
# 默认
openviking-server --config benchmark/results/numa/base/ov.conf

# 单 node CPU + local memory
numactl --cpunodebind=0 --membind=0 \
  openviking-server --config benchmark/results/numa/node0/ov.conf

# 近端双 node
numactl --cpunodebind=0,1 --membind=0,1 \
  openviking-server --config benchmark/results/numa/nodes01/ov.conf

# 远端双 node 对照
numactl --cpunodebind=0,2 --membind=0,2 \
  openviking-server --config benchmark/results/numa/nodes02/ov.conf

# 全内存交错
numactl --cpunodebind=0 --interleave=all \
  openviking-server --config benchmark/results/numa/interleave/ov.conf
```

应在数据首次加载前绑定，每配置使用独立 workspace。优先测 native Vector、BM25，再测 custom
search/mixed。每组固定请求/Queue 并发，5 次独立运行，同时记录 numastat、pidstat、mpstat、perf。

## 11. P5：cuVS

当前主机未检测到 `nvidia-smi`，转到 NVIDIA GPU/cuVS 环境：

```bash
python benchmark/cuvs/run_index_benchmark.py \
  --vector-count 10000 --dimension 128 --query-count 100 \
  --k 10 --query-batch-size 1 \
  --backends native,cuvs_brute_force,cuvs_cagra
```

再运行 collection/service concurrency 和 5 进程 summarizer。仓库 H20/GloVe 历史结果见
[Vector、BM25 与 cuVS 计划](03-vector-bm25-and-cuvs.md)，只能作特定硬件参考。

## 12. P6：TAU-2/Agent

先 `--plan-only`，再单 task/repeat：

```bash
python benchmark/tau2/llm/scripts/run_eval.py \
  --config benchmark/tau2/llm/config/no_memory.yaml \
  --plan-only

benchmark/tau2/llm/run_full_eval.sh \
  --config benchmark/tau2/llm/config/no_memory.yaml \
  --domain retail --strategy-id no_memory \
  --num-tasks 1 --repeat-count 1 \
  --strict-preflight --execute
```

严格证据使用 retail+airline、fixed-first-user、8 repeats、相同 seed 的 no-memory/memory pair。
VikingBot/Train 默认可能展开到很高总并发，必须从 1 开始。详细命令和 SkillsBench 见
[Agent 专项](04-agent-training-and-skills.md)。

## 13. 统一监控

```bash
pidstat -p <server-pid> -rudw 1
mpstat -P ALL 1
numastat -p <server-pid>
perf stat -p <server-pid> \
  -e task-clock,context-switches,cpu-migrations,page-faults,cycles,instructions,cache-misses
```

至少关联：请求事件、task 生命周期、Server 日志、Queue 状态、系统监控、模型 provider 日志。CPU
低也可能有模型、I/O、锁或 queue wait 瓶颈。

## 14. 每次运行的判定模板

```markdown
# <experiment-id>

- 目的/唯一变量：
- suite 与测量边界：
- 源码/二进制/依赖：
- 数据与 SHA-256：
- 模型/prompt/Top-K：
- 客户端并发：
- Server/Queue/Provider 并发：
- CPU/NUMA/GPU/存储：
- cold/warm、warmup、duration、repeats：

## 结果
- success/error taxonomy：
- p50/p95/p99/max：
- success QPS/throughput：
- accepted/completed/searchable/drain：
- Recall/F1/Accuracy/reward：
- token/cost/resources：

## 判定
- 官方参考/功能门禁/项目建议门禁：
- 是否可比较：
- 根因证据：
- 下一轮只改变的变量：
```

## 15. 总验收清单

- [ ] 没有在共享数据 Server 执行危险清理；
- [ ] 版本、配置、数据、模型和硬件口径已保存；
- [ ] 每一层并发都写明，不只写“并发 N”；
- [ ] accepted、completed、searchable 分开；
- [ ] 错误和被中断运行没有被删除；
- [ ] 性能、质量、成本和资源同时报告；
- [ ] cold/warm、first/steady state 分开；
- [ ] 5 次独立运行，使用中位数±MAD；
- [ ] NUMA 绑定包含 CPU 和 memory policy；
- [ ] p95/p99 的样本量足够；
- [ ] 没有把历史 H20/cuVS 或 RAG 数值当作本机硬阈值；
- [ ] 结果目录可复查且不含密钥；
- [ ] 下一轮实验只有一个主要变量。
