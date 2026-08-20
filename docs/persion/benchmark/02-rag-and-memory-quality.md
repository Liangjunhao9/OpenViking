# RAG 与长期记忆质量 Benchmark 计划

> 覆盖：`benchmark/RAG`、LoCoMo、LongMemEval、`openviking/eval/ragas` 及 LoCoMo 适配器对照。

## 1. 质量评测的分层

质量问题至少分成四层，不能只看最终 Accuracy：

```text
数据导入正确性
  -> 检索召回与排序
  -> 上下文选择/预算
  -> 回答生成与 Judge
```

最终答错可能来自数据没导入、相关记忆没召回、rerank 丢失、上下文被截断、回答模型或 Judge
波动。每层必须保留中间证据。

## 2. 统一质量实验规则

### 2.1 固定变量

- 数据原始文件 SHA-256、样本顺序、抽样 seed、有效题数；
- Embedding、VLM、rerank、answer model、judge model 的精确名称/endpoint；
- prompt 文件内容或 hash、temperature、max token；
- Top-K、rerank-K、context char/token budget；
- 导入和评测并发、timeout、重试；
- Server workspace 和用户映射；
- 跳过规则，例如 LoCoMo category 5。

### 2.2 并发对质量的影响

并发不是纯性能参数。过高并发可能触发限流/重试、乱序写入、后台任务未完成就开始检索或模型
输出差异。每个 suite 都按以下阶段运行：

1. `import=1, eval=1, judge=1` 做正确性 smoke；
2. 等待所有 task completed，并抽样验证可检索；
3. 评测线程 `1,2,4,8`；
4. Judge 并发 `1,4,8,16,40`，以 endpoint 限制为上限；
5. 比较质量是否保持在重复运行波动内，再选择并发。

## 3. 通用 RAG Benchmark

### 3.1 测量内容

入口：`benchmark/RAG/run.py`。

- `gen`：导入资料、执行检索并生成回答；
- `eval`：F1、Recall、LLM Judge 等；
- `del`：删除数据；
- `all`：组合步骤，包含危险清理。

### 3.2 数据安全

RAG 的 `VikingStoreWrapper.clear()` 会递归删除整个 `viking://resources`。因此：

- 共享/有价值数据的 Server 禁止 `--step all` 和 `--step del`；
- 正式 RAG 使用独立 port、workspace、Vector collection；
- 推荐 `gen` 和 `eval` 分开执行；
- 清理前人工解析目标 workspace 和 URI；
- Server/benchmark 配置中不得提交 API key。

### 3.3 环境与数据

```bash
cd /data/nvme0/liangjunhao/workspace/openviking/OpenViking-0.4.15
python -m pip install -e ".[benchmark]"
python -c 'import langchain_core, langchain_openai, pandas, datasets; print("RAG extras: OK")'

cd benchmark/RAG
python scripts/download_dataset.py
python scripts/run_sampling.py
```

下载脚本没有固定上游 checksum，运行后自行记录：

```bash
find raw_data datasets -type f -print0 | sort -z | xargs -0 sha256sum \
  > ../results/rag_dataset_sha256.txt
```

官方 README 的抽样口径使用 seed 42：

| 数据集 | 文档数 | QA 数 | 主要特点 |
| --- | ---: | ---: | --- |
| FinanceBench | 3 | 12 | 金融文档问答，小样本 |
| LoCoMo | 3 | 80 | 长对话记忆 |
| Qasper | 8 | 60 | 学术论文问答 |
| SyllabusQA | 7 | 90 | 课程大纲问答 |

### 3.4 README 与当前 YAML 的口径差异

| 数据集 | 公开结果表 | 当前 YAML |
| --- | --- | --- |
| LoCoMo | 80 QA、Top-5 | `max_queries: 20`、Top-5 |
| SyllabusQA | 90 QA、Top-5 | `max_queries: 20`、Top-5 |
| Qasper | 60 QA、Top-5 | `max_queries: 10`、Top-5 |
| FinanceBench | 12 QA、Top-5 | `max_queries: null`、Top-10 |

必须产出两个不同名称的结果：

- `as-code`：忠实运行当前 YAML；
- `published-top5`：本地副本设 `max_queries: null`、`retrieval_topk: 5`，复现公开表。

未解决差异时不能写“完全复现官方结果”。

### 3.5 配置和 smoke

复制 YAML 到被忽略的 `benchmark/results/rag_config/`。推荐模型配置只引用环境变量：

```yaml
llm:
  model: "<judge-or-answer-model>"
  temperature: 0
  base_url: "<openai-compatible-base>"
  api_key_env_var: "RAG_BENCH_API_KEY"
  api_key: ""
```

先将 `max_queries`、`max_workers`、`ingest_workers` 都设为 1：

```bash
cd benchmark/RAG
python run.py --config ../results/rag_config/locomo_smoke.yaml --step gen
python run.py --config ../results/rag_config/locomo_smoke.yaml --step eval
```

期望生成且可解析：

- `generated_answers.json`：问题、检索上下文、回答；
- `qa_eval_detailed_results.json`：逐题分数和错误；
- `benchmark_metrics_report.json`：总体质量/性能汇总。

### 3.6 正式运行和并发矩阵

```bash
python run.py \
  --config ../results/rag_config/locomo_published_top5.yaml \
  --step gen

python run.py \
  --config ../results/rag_config/locomo_published_top5.yaml \
  --step eval
```

分别测：

| 组 | ingest workers | query workers | 目的 |
| --- | ---: | ---: | --- |
| R0 | 1 | 1 | 正确性和串行质量基线 |
| R1 | 2 | 2 | 低并发吞吐 |
| R2 | 4 | 4 | 中并发 |
| R3 | 8 | 8 | 高并发/限流观察 |
| R4 | 1 | 8 | 隔离查询并发 |
| R5 | 8 | 1 | 隔离导入并发 |

每组必须等导入 task 完成后才开始问题检索，记录导入吞吐、query p50/p95、token、错误和最终质量。

### 3.7 指标解释和官方参考

- F1：回答与参考答案 token overlap 的调和均值；同义正确答案可能得分低；
- Recall：参考答案相关内容被回答/上下文覆盖的程度，以当前实现为准；
- Accuracy 0～4：Judge 评分；`normalized = score/4`；
- token/latency：判断质量提升是否来自更长上下文或更贵模型。

仓库 README 的参考值：

| 数据集 | QA | F1 | Recall | Accuracy 0～4 | 标准化 Accuracy |
| --- | ---: | ---: | ---: | ---: | ---: |
| FinanceBench | 12 | 0.224 | 0.694 | 2.50 | 0.625 |
| LoCoMo | 80 | 0.254 | 0.592 | 2.40 | 0.600 |
| Qasper | 60 | 0.293 | 0.614 | 2.12 | 0.529 |
| SyllabusQA | 90 | 0.344 | 0.675 | 2.54 | 0.636 |

这些是特定数据/模型/配置的官方参考，不是任意环境的硬阈值。FinanceBench 只有 12 题，应报告
逐题结果，不能根据很小的分数变化下结论。

## 4. LoCoMo OpenViking 原生记忆

### 4.1 数据模型和空间

每个 sample 导入到 `viking://user/sample_{idx}/memories`。数据顺序决定 user id，导入和评测
必须使用同一 JSON。图片默认使用 `blip_caption` 文本；`--use-image-url` 是另一套多模态实验，
不能混入默认结果。

### 4.2 导入 smoke

```bash
LOCOMO_DATA=benchmark/RAG/raw_data/Locomo/locomo10.json

python benchmark/locomo/openviking/import_to_ov.py \
  --input "$LOCOMO_DATA" \
  --openviking-url http://127.0.0.1:1940 \
  --sample 0 \
  --question-index 0 \
  --parallel-samples 1 \
  --success-csv benchmark/results/locomo/import_smoke_success.csv \
  --error-log benchmark/results/locomo/import_smoke_errors.log
```

`--force-ingest` 只用于明确的重导实验。默认断点记录可以避免重复导入，但正式 A/B 应使用新的
workspace 或新的命名空间，不能把残留记忆当成本轮产物。

### 4.3 检索/回答 smoke

```bash
python benchmark/locomo/openviking/run_eval.py "$LOCOMO_DATA" \
  --openviking-url http://127.0.0.1:1940 \
  --output benchmark/results/locomo/qa_smoke.csv \
  --sample 0 \
  --question-index 0 \
  --threads 1 \
  --single-search-context-limit 50 \
  --single-search-rerank-limit 10 \
  --single-search-max-context-chars 30000 \
  --debug-print-model-input
```

逐题验证：

- `retrieved_uris_by_iteration` 非空并属于 `sample_0`；
- rerank 后 URI 数量不超过 10，顺序变化可解释；
- `context_uris` 与真正进入 prompt 的内容一致；
- prompt 不超过 30000 字符；
- response、token、time_cost、错误均写入 CSV；
- 相关记忆没有因 task 尚未完成而缺失。

### 4.4 Rerank 和 context budget 消融

| 实验 | search limit | rerank limit | context chars | 回答的问题 |
| --- | ---: | ---: | ---: | --- |
| L0 | 10 | 0 | 30000 | 小召回、无 rerank |
| L1 | 50 | 0 | 30000 | 扩大召回的独立收益 |
| L2 | 50 | 10 | 30000 | 官方 README 推荐点 |
| L3 | 100 | 10 | 30000 | 更大候选池是否提升 Recall |
| L4 | 50 | 10 | 10000 | 低成本上下文 |
| L5 | 50 | 10 | 0 | 无字符限制的质量/成本上界 |

每组报告 Accuracy、召回 URI、context chars/tokens、answer/judge token、检索/生成延迟和成本。只看
Accuracy 会掩盖 L5 的成本膨胀。

### 4.5 全量、Judge 和统计

```bash
OUT=benchmark/results/locomo/locomo_search50_rerank10_chars30000.csv

python benchmark/locomo/openviking/run_eval.py "$LOCOMO_DATA" \
  --openviking-url http://127.0.0.1:1940 \
  --output "$OUT" \
  --threads 8 \
  --single-search-context-limit 50 \
  --single-search-rerank-limit 10 \
  --single-search-max-context-chars 30000

python benchmark/locomo/openviking/judge.py \
  --input "$OUT" \
  --token "$LOCOMO_JUDGE_TOKEN" \
  --parallel 1

python benchmark/locomo/openviking/stat_judge_result.py --input "$OUT"
```

Judge 先并发 1 建基线，再扩到 endpoint 可承受值。默认 lenient prompt 与 `--strict-prompt` 是两套
口径，必须分开命名。category 5 adversarial 问题会被 Judge/stat 跳过，Accuracy 分母必须使用
有效题数而不是总行数。

## 5. LongMemEval

### 5.1 特点

每个样本包含多个 haystack Session，user id 为 `lm_user_<id>`。导入量和后台 commit 远大于单题
LoCoMo，更适合检查长期任务排空、重复导入和多类型问题。

### 5.2 导入 smoke 与正式导入

```bash
LONGMEM_DATA=/path/to/longmemeval_s_cleaned.json

python benchmark/longmemeval/openviking/import_to_ov.py \
  --input "$LONGMEM_DATA" \
  --parallel 1 \
  --submit-parallel 1 \
  --wait-mode deferred \
  --success-csv benchmark/results/longmemeval/import_smoke_success.csv \
  --error-log benchmark/results/longmemeval/import_smoke_errors.log
```

正式导入可以逐步提高 `--parallel` 和 `--submit-parallel` 到 README 示例的 16。两者含义不同：
前者控制样本/用户处理并发，后者控制异步提交。记录 task accepted、completed、failed 和整体 drain；
不要只看提交吞吐。

### 5.3 问答与统计

```bash
OUT=benchmark/results/longmemeval/longmemeval_search50_rerank10_chars30000.csv

python benchmark/longmemeval/openviking/run_eval.py "$LONGMEM_DATA" \
  --output "$OUT" \
  --count 1 \
  --threads 1 \
  --timeout 900 \
  --single-search-context-limit 50 \
  --single-search-rerank-limit 10 \
  --single-search-max-context-chars 30000 \
  --debug-print-model-input

python benchmark/longmemeval/openviking/judge.py --input "$OUT" --parallel 1
python benchmark/longmemeval/openviking/stat_judge_result.py --input "$OUT"
```

smoke 通过后移除 `--count 1`，评测线程按 `1,2,4,8`。统计至少包含：总 Accuracy、各 question
type Accuracy、有效/失败/跳过题数、平均 memory token/字符、retrieval/answer/judge 时间。

## 6. LoCoMo 其他适配器

这些入口用于系统对比，依赖和语义不同，必须先做 preflight：

| 适配器 | 入口/模式 | 比较时必须说明 |
| --- | --- | --- |
| VikingBot | `benchmark/locomo/vikingbot/run_full_eval.sh` | 完整 Agent 与原生 search 的边界不同 |
| OpenClaw | `benchmark/locomo/openclaw/run_full_eval.sh` | import、Agent 回答、judge 的版本/模型 |
| ClaudeCode | `run_prompted.sh`、`run_sdk_iso.sh`、`run_sdk_noiso.sh`、`run_e2e.sh` | prompted/SDK/E2E、隔离与否是不同协议 |
| Hermes | `run_full_eval.sh --suite native|e2e|preingest` | native、端到端、预导入不可混合 |
| mem0 | `ingest.py`、`eval.py` | 外部 API、user mapping、版本和费用 |
| supermemory | `ingest.py`、`eval.py` | container mapping、外部服务版本和费用 |

推荐流程：

1. 对每个适配器只跑 sample 0/question 0；
2. 保存它真正使用的检索上下文和回答 prompt；
3. 固定相同有效题集合和 Judge；
4. 分别报告 ingest 时间/费用、eval 时间/费用和 Accuracy；
5. 再进行全量配对比较。

LoCoMo 常见统计口径会排除 category 5，因此应同时保存原始题数、非 adversarial 题数和最终有效
Judge 行数。README 中出现的约 1986 全部 QA 和约 1540 非 adversarial 口径不能互换。

## 7. RAGAS 与 I/O 录制/回放

`openviking/eval/ragas` 默认支持：

- faithfulness；
- answer relevance；
- context precision；
- context recall。

运行配置环境变量包括：

| 变量 | 默认 | 含义 |
| --- | ---: | --- |
| `RAGAS_MAX_WORKERS` | 16 | 评测并发 |
| `RAGAS_BATCH_SIZE` | 10 | 批大小 |
| `RAGAS_TIMEOUT` | 180 s | 单批/调用超时 |
| `RAGAS_MAX_RETRIES` | 3 | 最大重试 |
| `RAGAS_LLM_API_*` | 无 | Judge LLM endpoint/模型/密钥 |

先以 worker 1、batch 1 做 smoke，再测 `1,2,4,8,16`。质量应稳定，吞吐随并发增加直到 endpoint
饱和；错误/重试/token 成本必须同时记录。

Recorder/playback 的作用是把 AGFS/VikingFS 操作与延迟保存后重放，用于：

- 在不重复模型调用时定位 I/O；
- 比较相同调用序列下不同存储实现；
- 分解各 operation count、total/avg/min/max latency；
- 复现偶发路径/锁问题。

回放不是完整 E2E：它不能代表当前模型、实时队列和并发交互。结果标题必须带 `replay`。

## 8. 质量回归判定

### 8.1 功能门禁

- 导入任务 100% 到达终态，无未解释 failed；
- 每题都保存 query、ground truth、检索 URI、上下文、answer、judge 或明确错误；
- 不跨 user/sample 泄漏记忆；
- 有效题分母、跳过/失败数准确；
- Judge 输出可解析，重试不会重复计分；
- 同配置可断点续跑且不重复写入。

### 8.2 性能/质量联合门禁

建立 5 次基线后建议：

- Accuracy/Recall/F1 不低于 paired bootstrap 置信区间下界；
- p95 不回退超过 15%，成功吞吐不下降超过 10%；
- token/query 和 cost/query 的增长必须有对应质量收益；
- 提高并发不能改变有效题集合或增加未判题；
- rerank/Top-K 优化必须同时给质量、延迟、token 三维结果。

### 8.3 失败分析表

| 现象 | 检查 |
| --- | --- |
| 检索 URI 为空 | 导入 task、user mapping、路径、Embedding/index |
| Recall 好但 Accuracy 低 | 上下文组装、截断、answer prompt/model |
| Recall 随并发下降 | task 未排空、限流/重试、写入乱序 |
| Judge 波动大 | temperature、Judge 模型版本、prompt、并发限流 |
| token 暴增但质量不升 | Top-K/context budget 过大、重复内容 |
| rerank 变差 | candidate pool、rerank model、截断或 URI 映射 |
| 重跑显著变好 | 缓存、残留记忆、首次索引/模型连接；检查隔离 |

## 9. 归档清单

- [ ] 原始数据与抽样数据 SHA-256；
- [ ] `as-code` 与 `published-top5` 分开；
- [ ] 完整的模型、prompt、Top-K、context 和 Judge 口径；
- [ ] import/eval/judge 各自并发和 timeout；
- [ ] accepted、completed、searchable 后才开始评测；
- [ ] 逐题中间证据和失败均保留；
- [ ] Accuracy 分子/分母、跳过规则明确；
- [ ] 质量、延迟、token、成本一起报告；
- [ ] 至少 5 次或配对重复，不只取最好一次。
