# Vector Backend、BM25 与 cuVS Benchmark 计划

> 本文从低到高覆盖纯 index、Collection、Vector service facade 和 Server grep；不同层的 QPS
> 不能互相替代。

## 1. 测试层次

| 层 | Benchmark | 包含 | 不包含 |
| --- | --- | --- | --- |
| L0 index | cuVS index | 向量 build/search、host/device copy | record、filter、持久化、HTTP、Embedding |
| L1 collection | cuVS collection | filter、record lookup、mutation、reopen | HTTP、Embedding、rerank、LLM |
| L2 backend facade | vectordb_perf、cuVS service | OV schema、tenant/path filter、async scheduling | HTTP、Embedding、rerank、LLM |
| L3 Server grep | BM25 suite | HTTP/SDK、AGFS、fs/BM25、数据导入 | 回答生成 |
| L4 E2E retrieval | custom/RAG | 完整检索/模型链路 | 无 |

优化必须在对应层验证。例如 cuVS index QPS 提高不代表 Server search QPS同比提高；可能被
Embedding、filter、record lookup 或单查询调度掩盖。

## 2. `benchmark/vectordb_perf`

### 2.1 测量边界和数据模型

它直接调用 `VikingVectorIndexBackend`，使用真实 OpenViking context collection schema、tenant
filter 和 `target_directories`。写入 row 包含：

- `id`、`uri`、`type`、`context_type`；
- dense `vector`；
- `level=2`、`name`、`description/tags/search_tags`、`abstract/content`；
- `account_id=bench_account`、`owner_user_id=bench_user`；
- 时间戳和 `active_count`。

它不经过 Server、AGFS、Embedding、rerank 或 LLM。

### 2.2 profile 默认值

| profile | rows | queries | batch size | query concurrency | Top-K |
| --- | ---: | ---: | ---: | ---: | ---: |
| smoke | 128 | 8 | 32 | 1 | 10 |
| standard | 10,000 | 100 | 500 | 4 | 20 |
| stress | 100,000 | 500 | 1,000 | 8 | 100 |

`--rows`、`--queries`、`--batch-size`、`--concurrency`、`--top-k` 可覆盖。每次只改变一个参数。

### 2.3 workload 和模式

| 参数 | 选择 | 用途 |
| --- | --- | --- |
| `--workload` | `synthetic` | 确定性合成向量，适合 smoke/CI/可重复曲线 |
|  | `dir-vector` | Wiki/Arxiv 真实 corpus、query、ground truth |
| `--mode` | `read-write` | 建 collection、写入、验证、查询 |
|  | `write-only` | 分离写入吞吐和 index build |
|  | `read-only` | 对相同 run-id/collection 反复测读取 |
| `--distance` | `ip/l2/cosine` | 必须与数据 ground truth 一致 |

`read-only` 必须复用相同 config、VectorDB name、run-id、workload、dataset、抽样、distance；否则
可能测到另一个 collection。`--drop-at-end` 不能用于 read-only。

### 2.4 最小本地配置

在被忽略的结果目录创建 `benchmark/results/vectordb_perf/ov.conf`：

```json
{
  "storage": {
    "workspace": "./benchmark/results/vectordb_perf/local_data",
    "vectordb": {
      "backend": "local",
      "name": "vectordb_perf",
      "project": "default",
      "index_name": "default",
      "distance_metric": "cosine"
    }
  }
}
```

当前 ARM 环境直接加载 native 扩展曾出现：
`libtcmalloc.so.4: cannot allocate memory in static TLS block`。已知 smoke 启动方式：

```bash
LD_PRELOAD=/usr/lib64/libtcmalloc.so.4 \
python -m benchmark.vectordb_perf.run \
  --config benchmark/results/vectordb_perf/ov.conf \
  --workload synthetic \
  --profile smoke \
  --output-dir benchmark/results/vectordb_perf/smoke-run1
```

这属于动态链接/静态 TLS 环境问题，不是 Vector 算法结果。必须同时记录有无 preload；不能把
启动失败记成 QPS=0。

### 2.5 分离写入和读取

```bash
# 只写：固定 run-id
LD_PRELOAD=/usr/lib64/libtcmalloc.so.4 \
python -m benchmark.vectordb_perf.run \
  --config benchmark/results/vectordb_perf/ov.conf \
  --workload synthetic --profile standard \
  --run-id vector-standard-001 --mode write-only

# 只读：复用同一 run-id
LD_PRELOAD=/usr/lib64/libtcmalloc.so.4 \
python -m benchmark.vectordb_perf.run \
  --config benchmark/results/vectordb_perf/ov.conf \
  --workload synthetic --profile standard \
  --run-id vector-standard-001 --mode read-only \
  --output-dir benchmark/results/vectordb_perf/vector-standard-001-read1
```

写入阶段报告 setup、upsert batch、records/s、prepare/rebuild；读取阶段报告 count/get、无过滤和
目录过滤 query。

### 2.6 并发和批量矩阵

先固定 100K records、Top-K=10：

| 维度 | 值 | 目的 |
| --- | --- | --- |
| ingest batch size | 1, 32, 128, 500, 1000, 2000 | 合并持久化、请求上限和内存权衡 |
| query concurrency | 1, 2, 4, 8, 16, 32, 64 | 找成功 QPS平台和 p95 拐点 |
| Top-K | 1, 5, 10, 20, 50, 100 | 结果复制/filter/排序成本 |
| records | 128, 10K, 100K, 1M | 构建/查询复杂度和容量 |
| dim | 128, 768, 1024 | embedding 维度缩放 |
| filter | none/path narrow/path wide | filter routing 与候选量 |

远端 adapter 可能将一次 `upsert_many` 再拆成多个请求，因此 batch size 不等于网络请求批大小。
bulk ingest maintenance scope 会合并调度 Auto background rebuild，但不是事务，退出也不保证 GPU
snapshot 已 ready；正式 search 前必须检查 prepare 阶段成功。

### 2.7 真实 dir-vector 数据

公开全量规模：

| dataset | corpus vectors | queries | dim |
| --- | ---: | ---: | ---: |
| wiki | 1,941,679 | 456 | 1024 |
| arxiv | 2,763,543 | 1,000 | 1024 |
| all | 4,705,222 | 1,456 | 1024 |

数据需从 `dir-vector-dataset` 手动下载，runner 不自动下载。Wiki 公开 query metadata 没有目录
constraint；`--dir-vector-query-scope derived_gt_lca_v1` 使用 ground truth 的目录 LCA，只是诊断
口径，不能声明官方 Directory Recall。

```bash
LD_PRELOAD=/usr/lib64/libtcmalloc.so.4 \
python -m benchmark.vectordb_perf.run \
  --config benchmark/results/vectordb_perf/ov.conf \
  --workload dir-vector \
  --dataset wiki \
  --dataset-root benchmark/data/dir-vector-dataset-files \
  --dir-vector-query-scope derived_gt_lca_v1 \
  --profile smoke
```

### 2.8 输出和期望

| 文件 | 用途 |
| --- | --- |
| `summary_zh.md` | 人工摘要 |
| `run_summary.json` | workload、quality、phase summary |
| `events.jsonl` | 每个 operation 原始延迟/错误 |
| `phase_summary.csv` | 各阶段吞吐和延迟 |
| `environment.json` | CPU/内存/GPU/cgroup |
| `run_config.json` | 本轮参数 |

功能期望：count 等于 inserted、get 正确、filtered query 不泄漏目标目录外 row、ground truth 口径
可用、无错误。性能没有仓库统一阈值，应以 5 次基线中位数±MAD 建本机门禁。Recall@K 必须与
QPS、p95 同时报告。

## 3. VikingDB BM25 grep

### 3.1 Effectiveness

使用 fs engine 作为 ground truth，比较当前 grep engine 的文件 URI 集合：

```bash
cd benchmark/retrieval/grep/vikingdb_bm25/effectiveness

python3 step1_add_resource.py \
  --source ~/.openviking/data/benchmark/OpenViking-main
```

第一次：在 `ov.conf` 配置 `"grep": {"engine": "fs"}`，重启 Server，生成缓存：

```bash
python3 step2_quality.py --keywords grep reindex SyncHTTPClient
```

第二次：配置 `"grep": {"engine": "auto", "switch_to_remote_threshold": 0}`，重启，再跑相同命令。
如数据或 fs 实现变化，显式 `--regenerate-ground-truth`，并保存 ground-truth cache hash。

指标：

- Precision：BM25 返回 URI 中真实 fs match 的比例；
- Recall：fs match 中被 BM25 找回的比例；
- F1：两者调和平均；
- no-match query：预期两个 engine 都返回空，防止误召；
- latency：effectiveness 的辅助指标，正式性能使用下一套。

期望功能门禁：理想为 Precision/Recall/F1=1；若 engine 语义/`node_limit` 导致差异，逐 query
列出 miss/extra URI，不能只看平均值。

### 3.2 20 万文件 Performance

默认 200 个目录 × 1000 文件，seed 42，注入 15 个目标词：

| 注入概率 | 每词期望命中（20 万文件） |
| ---: | ---: |
| 1% | 约 2,000 |
| 0.1% | 约 200 |
| 0.05% | 约 100 |
| 0.01% | 约 20 |

生成与导入：

```bash
cd benchmark/retrieval/grep/vikingdb_bm25/performance
python3 step0_prepare_data.py --num-dirs 200 --seed 42
python3 step1_add_resource.py
```

step1 使用 `vectors_only`，跳过 VLM 语义处理，且通过进度文件断点续传。progress 文件与 Server
workspace 必须成对归档；换 workspace 时旧 progress 不能继续用。

可选 reindex，源码默认 16 个并发任务、5 s 轮询：

```bash
python3 step2_reindex.py --concurrency 1
python3 step2_reindex.py --concurrency 2
python3 step2_reindex.py --concurrency 4
python3 step2_reindex.py --concurrency 8
python3 step2_reindex.py --concurrency 16
```

当前实现注释曾写“限制 2”，实际常量和命令默认是 16；以运行参数为准，并把这个文档/源码差异
保留为可优化项。过高并发可能产生树锁冲突，必须报告 completed/failed、总耗时、峰值队列和锁错。

性能查询固定 warmup=1、每词 runs=3、`node_limit=256`：

```bash
# fs 配置并重启后
python3 step3_benchmark.py --engine-label fs

# auto/BM25 配置并重启后
python3 step3_benchmark.py \
  --engine-label auto \
  --compare step3_result_fs.json
```

“期望命中数”来自随机注入概率，不等于 `node_limit=256` 下的返回数。高频词真实匹配约 2000，
API 最多探索/返回受限，因此不能据此计算完整 Recall。Effectiveness 套件负责质量，Performance
套件负责固定 node limit 下的 latency 和返回规模。

应新增/扩展的矩阵：文件数 `10K,50K,100K,200K,500K`；`node_limit 64,128,256,512,1024`；
query 并发 `1,2,4,8,16,32`；fs/auto；冷/热 cache。现有 step3 是串行 3 次，若要并发需扩展
harness，不能用多个 shell 混跑后丢失统一时间线。

## 4. cuVS index

### 4.1 环境 Gate

cuVS 需要带 NVIDIA GPU/CUDA/cuVS/CuPy 的开发镜像。当前 192 CPU 的 ARM NUMA 主机没有检测到
`nvidia-smi` 命令，因此不能把此主机的失败当成 cuVS 性能。应在目标 GPU 节点记录：GPU 型号、
驱动、CUDA runtime、cuVS/CuPy 版本、MIG、功耗/时钟和共享负载。

### 4.2 smoke 和独立重复

```bash
python benchmark/cuvs/run_index_benchmark.py \
  --vector-count 10000 \
  --dimension 128 \
  --query-count 100 \
  --k 10 \
  --query-batch-size 1 \
  --backends native,cuvs_brute_force,cuvs_cagra \
  --output benchmark/results/cuvs/index-run1.json
```

大 batch 使用 `--search-repetitions` 增加计时样本，但它不能替代独立进程。至少运行 5 个进程：

```bash
python benchmark/cuvs/summarize_index_runs.py \
  benchmark/results/cuvs/index-run{1,2,3,4,5}.json \
  --output benchmark/results/cuvs/index-summary.json
```

关键参数：vectors、dimension、queries、K、cosine/l2、backend、batch size、warmup batches、
search repetitions、seed、CAGRA build/search 参数、dtype。任何一项不同都不能合并。

### 4.3 指标

- build time：不同 backend 接口输入不同，只表示集成构建成本，不是纯 kernel 公平对比；
- first search：包含 CUDA context/lazy load 等冷启动；
- warm p50/p95/p99 与 QPS：预热后的查询能力；
- Recall@K：相对于第一个 exact backend；CAGRA 的性能必须绑定 recall；
- RSS 和 GPU delta：build 前后保留量，不是瞬时峰值；
- raw batch samples：用于检查长尾和重复波动。

## 5. cuVS collection 与 service concurrency

### 5.1 Collection

```bash
python benchmark/cuvs/run_collection_benchmark.py \
  --backends native,cuvs_brute_force \
  --vector-count 100000 \
  --dimension 768 \
  --query-count 50 \
  --k 10 \
  --warmup-queries 3 \
  --ingest-batch-size 256 \
  --filter-cache-size 16 \
  --auto-filter-native-threshold 2000 \
  --auto-path-filter-native-threshold 200 \
  --output benchmark/results/cuvs/collection-run1.json
```

覆盖 unfiltered、uniform/clustered filter、首查/缓存、upsert/delete、close/reopen。重点不是只有
GPU search，还包括 Python filter、native bitmap bridge、record normalization 和持久化。

### 5.2 Service facade 并发

```bash
python benchmark/cuvs/run_service_concurrency_benchmark.py \
  --vector-count 100000 \
  --dimension 768 \
  --query-count 64 \
  --concurrency 1,4,16,32,64 \
  --cached-request-count 200 \
  --unique-request-count 32 \
  --data-root benchmark/results/cuvs/service-data \
  --output benchmark/results/cuvs/service-run1.json
```

它通过 `VikingVectorIndexBackend` 和 `asyncio.to_thread`，query vector 已预计算。报告 repeated
tenant filter、cached 10% filter、每请求新 filter、mutation 后 read burst。仍不含 HTTP、auth、
Embedding、rerank。

cuVS 当前配置默认：每 index GPU search in-flight=1、filter cache=16；可选 micro-batching 最多 8、
等待 1 ms；auto filter native threshold=2000、path threshold=200；background rebuild debounce=500 ms。
需要测试：

| 变量 | 值 |
| --- | --- |
| request concurrency | 1,4,8,16,32,64 |
| GPU in-flight | 1；无 microbatch时再探索 2,4，但先确认硬件收益 |
| microbatch | off；size 2,4,8 × wait 0,0.25,0.5,1 ms |
| filter cache | 0,4,16,64 |
| scalar native threshold | 0,500,1000,2000,5000 |
| path native threshold | 0,50,100,200,500 |
| rebuild | sync / background，debounce 0,100,500,1000 ms |

每组同时报告 first、warm、cached/unique、post-mutation、Recall、QPS、p99、GPU/RSS。microbatch QPS
提升若以 batch wait 导致单请求 p99 增加，必须明确取舍。

## 6. 仓库已知 cuVS 历史 Benchmark

完整原始说明见 `benchmark/cuvs/PRELIMINARY_RESULTS.md`。以下只记录主要公共结果；它们来自
NVIDIA H20、cuVS 26.06、CuPy 14.1.1、CUDA 12.9、GloVe 1,183,514×100D、10,000 queries、
K=10，5 个独立进程的中位数±MAD，而且是 micro-batching 之前的历史 revision。

### 6.1 GloVe batch=1 warm

| backend | Recall@10 | p50 ms/query | p95 | QPS |
| --- | ---: | ---: | ---: | ---: |
| native exact | 1.0000±0 | 40.209±0.071 | 40.798±0.043 | 24.7±0.1 |
| cuVS GPU exact | 1.0000±0 | 0.796±0.005 | 0.815±0.005 | 1,254.5±7.1 |
| CAGRA itopk 512 | 0.9633±0.0003 | 1.730±0.016 | 1.995±0.008 | 562.8±1.7 |
| CAGRA itopk 2048 | 0.9944±0.0002 | 1.797±0.019 | 2.036±0.006 | 549.0±0.9 |

first batch=1 约为 native `85.7±9.6 ms`、GPU exact `104.0±2.9 ms`，说明 warm GPU 优势不能
替代 cold-start 结论。

### 6.2 batch=128 capacity

| backend | Recall@10 | QPS |
| --- | ---: | ---: |
| GPU exact | 1.0000 | 35,495±34 |
| CAGRA itopk 512 | 0.9628±0.0004 | 43,595±280 |
| CAGRA itopk 2048 | 0.9943±0.0002 | 21,711±79 |

这是 index capacity，不是当前 Server throughput。

### 6.3 1024D warm crossover 和显存

| vectors | native p50 | GPU exact p50 | speedup |
| ---: | ---: | ---: | ---: |
| 1K | 0.159 ms | 0.247 ms | 0.64× |
| 2K | 0.285 ms | 0.250 ms | 1.14× |
| 10K | 1.234 ms | 0.252 ms | 4.90× |
| 100K | 28.443 ms | 0.376 ms | 75.7× |
| 1M | 306.730 ms | 1.708 ms | 179.6× |

1024D float32 GPU retained-build delta 约 100K=`392 MiB`、1M=`3.9 GiB`；不含约 327 MiB CUDA
context，也不是峰值。历史 warm crossover 位于 1K～2K，但它高度依赖硬件和实现，不能直接变成
生产自动路由阈值。

### 6.4 已知 filter 优化线索

历史 100K×768D collection 中，未缓存 cuVS filter 每次 Python 全表扫描/重建 mask，p50 约
104～106 ms；增加 GPU bitset cache 后重复 filter p50 降至约 0.95～1.09 ms，但首个新 filter
仍约 119～141 ms。后续 native bitmap bridge 和 auto routing 将窄 filter 路由到 native。

这组结果说明：

- filter selectivity、是否重复和 first/warm 必须分开；
- cache 提升不能代表高基数唯一 filter；
- mutation 会使 cache/index 失效，必须测 post-mutation burst；
- native int8 与 cuVS float32 的 Recall/内存语义不同，不是等 dtype 对照。

## 7. NUMA 对 CPU Vector/BM25 的专项

当前机器 4 个 NUMA 节点，每节点 48 CPU。对 native Vector/BM25 使用：

1. 默认 OS 调度；
2. `numactl --cpunodebind=0 --membind=0` 单节点本地内存；
3. `--cpunodebind=0 --interleave=0,1,2,3` CPU 单节点、内存交错；
4. `--cpunodebind=0,1 --membind=0,1` 同 socket 双节点；
5. `--cpunodebind=0,2 --membind=0,2` 跨 socket 对照；
6. 多实例按 node 分片，各自本地内存。

固定 dataset、线程/并发后比较 build、first/warm、p95/p99、QPS、内存带宽、cache miss、CPU
migration、`numastat -p` 的 `Numa_Miss/Other_Node`。Vector 数据必须在绑定策略下重新分配/加载；
只在加载后给进程绑核，页已落在其他节点，会得到误导结果。详细方案见
[已观测问题与优化实验矩阵](05-observed-issues-and-optimization.md)。

## 8. 统一验收

- [ ] 层次 L0～L4 标题明确，未把微基准 QPS 当 Server QPS；
- [ ] build、first、warm、steady state 分开；
- [ ] QPS 与 p50/p95/p99、错误率、Recall@K 同时报告；
- [ ] filtered query 无目录/tenant 泄漏；
- [ ] batch/concurrency/Top-K/dim/records/dtype/distance 固定；
- [ ] 至少 5 个独立进程，以 median±MAD 汇总；
- [ ] GPU memory 标明 retained delta 还是 peak；
- [ ] BM25 effectiveness 与 performance 不混用；
- [ ] NUMA 实验在数据分配前绑定 CPU/内存；
- [ ] collection/mutation 后 cache invalidation 和 reopen 正确。
