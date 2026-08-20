# Agent、TAU-2、训练与 SkillsBench Benchmark 计划

> 这类 benchmark 衡量 Agent 是否完成环境任务，不等同于 RAG 文本相似度。主要指标是任务
> reward/success、配对 uplift、失败类型、步骤/成本和训练前后变化。

## 1. 三条 TAU-2 链路的区别

| 链路 | 入口 | Agent/Memory 边界 | 用途 |
| --- | --- | --- | --- |
| TAU-2 LLM | `benchmark/tau2/llm/run_full_eval.sh` | 上游 TAU-2 Agent + OpenViking trajectory memory adapter | 严格 no-memory/memory 配对证据 |
| VikingBot Runner | `benchmark/tau2/vikingbot/run_full_test.sh` | 完整 VikingBot AgentLoop、train trajectory commit | 测 epoch 记忆学习效果 |
| Train/Eval pipeline | `benchmark/tau2/train/restart_vikingbot_train_eval.sh` | 服务化批量 rollout、Session train/eval | 测训练流水线、并发和稳定性 |

不能把三条链路的 reward 横向合并。它们的 Agent、tool policy、memory 注入点、数据 split、并发和
重复协议不同。

## 2. Agent 指标词典

| 指标 | 含义 | 报告要求 |
| --- | --- | --- |
| reward | TAU-2 环境/validator 给出的任务得分 | 写明 domain、split、task、trial |
| task success | 达到成功条件的任务比例 | 同时报告 `success/valid` |
| average reward | 多 task/trial reward 平均 | 另给中位数、分布和失败数 |
| paired uplift | 同 task/seed/repeat 的 memory - no-memory | 必须配对，不能只比两个总体均值 |
| trajectory completion | Agent 是否正常结束并生成完整轨迹 | 区分 task 失败与 infrastructure 失败 |
| tool errors | 无效参数、权限、环境、超时 | 单独错误分类 |
| max-iteration rate | 达到最大步数仍未完成的比例 | 可能是策略循环而非服务故障 |
| tokens/steps/time | 单任务模型成本和墙钟时间 | 与 reward 同时报告 |
| memory hit/use | 是否召回/注入 memory、在哪一步使用 | “已检索”不等于影响决策 |
| training leakage | test 信息是否进入训练 corpus | 必须为 0 |

功能期望不是所有 TAU-2 task 都成功，而是：计划/配置正确、每个有效 task 有可解释 reward、
infrastructure error 为 0、配对集合一致且没有 train/test 泄漏。

## 3. TAU-2 LLM 严格配对评测

### 3.1 证据协议

当前默认协议 `fixed_first_user_full8`：

- retail + airline；
- 每个 cell 重复 8 次；
- no-memory 与 memory 使用相同 seeds；
- confirmation-aware user simulator；
- 两个 domain 使用固定 first-user fixture；
- 后续 simulator turn 保持实时。

当前 memory 策略为 `template_indexed_trajectory_top4_prewrite_top2`：首次 user turn 注入 trajectory
Top-4，在 write-like tool call 前再检索 Top-2，并使用通用 memory scope prompt。当前 README 明确
排除了若干诊断性 ablation，不应把它们冒充现有证据。

### 3.2 外部依赖与固定 fixture

```bash
benchmark/tau2/llm/scripts/setup_tau2_repo.sh \
  --ref refs/pull/297/head
source benchmark/tau2/llm/.env.tau2
```

也可显式设置 `TAU2_REPO`、`TAU2_CLI`。Doubao 等 OpenAI-compatible endpoint 需为 LiteLLM 配置
对应环境变量；密钥不得进入配置结果。

严格复现需要：

```bash
export TAU2_RETAIL_FIXED_FIRST_USER_FILE=/path/to/retail_fixture.json
export TAU2_AIRLINE_FIXED_FIRST_USER_FILE=/path/to/airline_fixture.json
```

没有 fixture 时，先按官方 README 跑一次 bootstrap，再用
`build_fixed_first_user_fixture.py --require-full-split` 生成。bootstrap 结果不是正式基线。

### 3.3 只生成计划

先验证展开后的 domain、task、strategy、repeat、seed 和输出：

```bash
python benchmark/tau2/llm/scripts/run_eval.py \
  --config benchmark/tau2/llm/config/no_memory.yaml \
  --plan-only

python benchmark/tau2/llm/scripts/run_eval.py \
  --config benchmark/tau2/llm/config/template_indexed_trajectory.yaml \
  --plan-only
```

期望：baseline 用 `no_memory.yaml`；`baseline.yaml` 只是共享 defaults，不是证据 cell。

### 3.4 smoke

```bash
# no-memory
benchmark/tau2/llm/run_full_eval.sh \
  --config benchmark/tau2/llm/config/no_memory.yaml \
  --domain retail \
  --strategy-id no_memory \
  --num-tasks 1 \
  --repeat-count 1 \
  --strict-preflight \
  --execute

# memory，使用干净 OpenViking service
benchmark/tau2/llm/run_full_eval.sh \
  --config benchmark/tau2/llm/config/template_indexed_trajectory.yaml \
  --domain retail \
  --strategy-id template_indexed_trajectory_top4_prewrite_top2 \
  --num-tasks 1 \
  --train-num-tasks 1 \
  --repeat-count 1 \
  --strict-preflight \
  --execute
```

memory smoke 还要检查：训练 Session task completed、生成 trajectory 文件、corpus manifest、检索
类型为 `trajectories`、Top-4/Top-2 注入位置正确。仅改变 `search_uri` 不能证明使用了 trajectory
template。

### 3.5 full8 正式配对

```bash
benchmark/tau2/llm/run_full_eval.sh \
  --config benchmark/tau2/llm/config/no_memory.yaml \
  --run-id no_memory_full8 \
  --strict-preflight \
  --execute

benchmark/tau2/llm/run_full_eval.sh \
  --config benchmark/tau2/llm/config/template_indexed_trajectory.yaml \
  --run-id template_indexed_trajectory_full8 \
  --strict-preflight \
  --execute
```

主要输出：`scoreboard.json`、`cell_results/`、`memory_cells/`、`memory_corpora/`。只有同一 domain、
task、seed、repeat 都完成的 no-memory/memory pair 才计入 uplift。失败 pair 保留但不进入配对分数，
同时单独报告失败率，防止 survivor bias。

### 3.6 并发与 corpus 准备

不同 `domain + corpus_id` 可按 `benchmark.corpus_prepare_concurrency` 并行；一个 corpus 内 Session
commit 默认保持串行以维持写语义。调优顺序：

1. corpus prepare 1，TAU-2 cell 1；
2. 不改内部 commit 串行，仅 corpus prepare `1,2,4`；
3. eval cell `1,2,4,8`；
4. 观察模型限流、Server Queue、task drain、reward 是否改变；
5. 只有明确证明 Session 分片安全后才探索 corpus 内 commit 并发。

## 4. VikingBot × TAU-2

### 4.1 环境和用户隔离

VikingBot 环境要求 Python `>=3.12,<3.14`，不能默认复用当前 Server 的 Python 3.11：

```bash
source benchmark/tau2/vikingbot/setup_env.sh
# 如需完全重建：source benchmark/tau2/vikingbot/setup_env.sh --reinstall

openviking-server --config "${OPENVIKING_CONFIG_FILE}" --with-bot
```

为每个 benchmark identity 生成隔离配置：

```bash
python benchmark/tau2/vikingbot/scripts/provision_openviking_user.py \
  --account default \
  --user tau2_airline_v0 \
  --base-config "${OPENVIKING_CONFIG_FILE}" \
  --out benchmark/tau2/vikingbot/.generated/tau2_airline_v0.ov.conf
```

### 4.2 一轮完整 pipeline

```bash
bash benchmark/tau2/vikingbot/run_full_test.sh \
  --domain airline \
  --epoch 0 \
  --test-repeats 1 \
  --concurrency 1 \
  --result-dir result-smoke \
  --config benchmark/tau2/vikingbot/.generated/tau2_airline_v0.ov.conf
```

smoke 后再改为 `--test-repeats 8`。脚本每 epoch 会：

- 运行 1 个 train repeat；
- 同时启动 N 个独立 test repeat；
- 每个 repeat 内以 `--concurrency` 限制 task；
- 计算 train/test reward；
- 将 train trajectory commit 为下一 epoch memory。

总潜在并发不是 `--concurrency`，而近似 `(1 + test_repeats) × concurrency`，还叠加 Server/VLM
并发。README 的分步示例 concurrency=5、test repeats=8，可能同时产生约 45 个 task worker；应从
`repeat=1, concurrency=1` 开始阶梯提升。

### 4.3 epoch 语义和已知脚本问题

- epoch 0 不保留默认 memory tools，是 cold/no-memory 口径；
- epoch >0 启用 `--keep-default-tools`，使用前一轮记忆；
- epoch >0 commit 可只提交 wrong trajectory；
- train 轨迹进入 memory，test 轨迹不能训练；
- `run_airline_2epochs.sh` 当前在 epoch 间固定 `sleep 9000` 秒。

固定 sleep 不是可靠 task 完成判断，也是性能优化点。应改用 task/queue drain 条件，并分别记录：
实际完成时间、9000 s 预算、超时任务和可检索时间。正式计划不要为了省事直接等 2.5 小时。

### 4.4 并发矩阵

| test repeats | per-repeat concurrency | 近似 task worker | 目的 |
| ---: | ---: | ---: | --- |
| 1 | 1 | 2 | 功能 smoke |
| 2 | 1 | 3 | repeat 并发 |
| 4 | 1 | 5 | repeat 扩展 |
| 8 | 1 | 9 | full repeat，串行 task |
| 8 | 2 | 18 | 中并发 |
| 8 | 5 | 45 | README 示例附近，高负载 |

报告每组的完整 trajectory 比例、infrastructure error、reward、task latency、token、队列 drain。
reward 下降时先区分模型随机性和 timeout/限流。

## 5. TAU-2 Train/Eval Pipeline

### 5.1 推荐入口和 smoke

入口会重启 OpenViking/VikingBot/Tau2 rollout service、等待 health，再运行 batch：

```bash
bash benchmark/tau2/train/restart_vikingbot_train_eval.sh \
  --epochs 0 \
  --eval-index 24 \
  --trials 1
```

单任务训练 smoke：

```bash
bash benchmark/tau2/train/restart_vikingbot_train_eval.sh \
  --epochs 1 \
  --train-index 14 \
  --eval-split train \
  --eval-index 14 \
  --trials 1 \
  --train-trials 1 \
  --skip-final-eval
```

默认无自定义参数时会使用 `--commit-concurrency 200 --epochs 2 --trials 8 --train-trials 1
--skip-final-eval`，不是 smoke。wrapper 的 rollout concurrency 默认也是 200；不应在新环境直接用。

### 5.2 重要参数

| 参数 | 默认/包装器 | 作用 |
| --- | ---: | --- |
| `epochs` | 1 / restart 2 | 0 为 eval-only |
| `concurrency` | wrapper 200 | 同时 rollout 上限 |
| `commit-concurrency` | wrapper 200 | Session commit 提交上限 |
| `trials` | 8 | 每个 eval case 重复次数 |
| `train-trials` | 1 | 每 epoch 每 train case 次数 |
| `max-iterations` | 30 | 单 rollout 最大步骤 |
| `eval-each-epoch` | wrapper on | 每 epoch 后评测 |
| `skip/force baseline` | off | baseline cache 语义 |
| `reuse-train-rollout-cache` | off | 仅 epoch 0/no-memory train cache |
| `slot` | 0 | 独立端口/config/result 空间 |

手动 rollout service 的默认值同样很高：native thread workers 128、rollout thread workers 200、
max rollout concurrency 200。应按 `1,2,4,8,16,32,64,128,200` 做阶梯，而不是只测 200。

### 5.3 二维并发实验

先固定单 task/trial：

| rollout concurrency | commit concurrency | 目的 |
| ---: | ---: | --- |
| 1 | 1 | 串行正确性 |
| 4 | 1 | 隔离 rollout |
| 8 | 1 | rollout 拐点 |
| 16 | 1 | rollout 压力 |
| 4 | 4 | 平衡低并发 |
| 8 | 4 | 减少 commit 峰值 |
| 8 | 8 | 同级并发 |
| 16 | 8 | 中高负载 |
| 32 | 16 | 压力探索 |
| 200 | 200 | 仅在前面安全且资源足够时验证 wrapper 默认 |

每组测 rollout completed/s、commit accepted/completed/searchable、reward、p95、失败、重试、Server
Queue、模型限流、线程数/context switch/RSS。commit=200 可能只提高提交速度而造成长时间积压。

### 5.4 cache 与基线

baseline cache 只在 dataset/domain/eval indices/trials/rollout options 完全相同才可复用。报告必须
写 cache hit/miss。`--force-baseline-recompute` 会引入额外模型调用；`--skip-baseline-eval` 则无法
计算严格训练 uplift。两者不是性能优化参数，而是证据协议选择。

## 6. SkillsBench

### 6.1 作用

`benchmark/skillsbench/skill_bench_eval.py` 下载/准备 task，运行带 skills 的 Agent，然后执行任务
自带测试验证。输出包括 completed/errors、verification/test score、input/output tokens 和结果目录。

### 6.2 运行

```bash
python benchmark/skillsbench/skill_bench_eval.py prepare

# 单任务或前 1 个 task smoke
python benchmark/skillsbench/skill_bench_eval.py run \
  --count 1 \
  --ov-config-path ~/.openviking/ov.conf

# 指定 task
python benchmark/skillsbench/skill_bench_eval.py run \
  --task <task-name> \
  --ov-config-path ~/.openviking/ov.conf

# 已有工作目录只重跑验证
python benchmark/skillsbench/skill_bench_eval.py run --verify-only
```

可用 `--start/--end` 分片全量任务。不同分片必须使用同一数据 revision，结果合并时按唯一 task id
去重。

当前源码 `main()` 有 `args.command == "list"` 分支，但没有创建 `list` subparser；这是 harness
可用性问题，应记录并补测试，当前不要把 `list` 当作已支持命令。

### 6.3 指标和期望

- completed/total：Agent 流程是否产出结果；
- errors：基础设施/Agent 错误，必须分类；
- verification pass：task test 是否通过；
- test score：task 自定义分值，不能跨不同 task 简单平均而不说明权重；
- input/output tokens、wall time：成本和效率；
- no-tests task：源码会标为 verified/pass，但应单独计数，不能与真正测试通过混为一谈。

正式对比应使用同一 task 集，对 baseline（无 skill/旧 skill）和 candidate 做 paired pass delta，同时
检查 token/time 成本。

## 7. Agent 统一验收

- [ ] 上游 TAU-2 revision、fixture、domain、split、task、seed、repeat 已固定；
- [ ] train/test corpus 严格隔离，无 held-out reward 泄漏；
- [ ] no-memory/memory 只比较完整配对 cell；
- [ ] task failure 与 infrastructure failure 分开；
- [ ] reward 同时报告分子/分母、分布、trial；
- [ ] trajectory、tool call、memory retrieval/injection 证据齐全；
- [ ] 并发写成总 fan-out，不只写单层 `--concurrency`；
- [ ] commit 从 accepted 等到 completed/searchable；
- [ ] 训练提升同时报告 token、步骤、耗时和错误率；
- [ ] cache reuse、skip baseline、skip final 等协议变化写入结果标题；
- [ ] 至少 8 trials 或当前协议要求的重复数，不只发布最好一次。
