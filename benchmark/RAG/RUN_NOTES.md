# RAG Benchmark 运行注意事项

> 适用版本：OpenViking 0.4.15，benchmark/RAG 目录。

## 1. 前置条件

### 1.1 OpenViking Server 必须运行

```bash
# 检查 Server 状态
curl -s http://localhost:1933/health
# 期望返回：{"status":"ok","healthy":true,...}

# 如果未运行，启动：
openviking-server
```

### 1.2 SDK 连接配置

benchmark 通过 HTTP SDK 连接 Server，需要设置环境变量：

```bash
export OPENVIKING_URL=http://localhost:1933
```

Server 的 `~/.openviking/ov.conf` 中 `auth_mode` 为 `trusted` 时，无需额外认证。

### 1.3 超时设置（重要）

SDK 默认 HTTP 超时为 **60 秒**。文档 ingestion（embedding + L0/L1/L2 分层处理）通常超过 60 秒，**必须加大超时**，否则会报 `httpx.ReadTimeout`：

```bash
export OPENVIKING_TIMEOUT=300    # 5 分钟，文档多时可调到 600
```

### 1.4 模型配置

涉及两个配置文件，职责不同：

| 配置文件 | 控制什么 | 关键字段 |
| --- | --- | --- |
| `~/.openviking/ov.conf` | Embedding 模型、VLM 模型 | `embedding.dense.model`、`vlm.model` |
| `benchmark/RAG/config/locomo_config.yaml` | LLM 生成与 Judge 评测模型 | `llm.model`、`llm.api_key` |

- **Embedding**：由 Server 的 `ov.conf` 决定，benchmark config 里不配置。当前使用 `doubao-embedding-vision`（1024 维）。
- **VLM**：由 Server 的 `ov.conf` 决定。处理图片/表格时触发。LoCoMo 是纯文本数据，**不触发 VLM**。FinanceBench 含 PDF，会触发。
- **LLM**：由 benchmark config 决定，用于生成回答和 LLM-as-Judge 评分。

三个模型的 API key 可能不同，确认每个 key 都有效。一个 key 失效会导致整个 benchmark 失败。

### 1.5 数据集准备

```bash
cd benchmark/RAG

# 下载原始数据集（首次运行）
python scripts/download_dataset.py --dataset Locomo

# 采样（可选，默认使用完整数据集）
python scripts/sample_dataset.py --dataset Locomo --num-docs 5

# 确认数据集文件存在
ls datasets/Locomo/locomo10.json
```

## 2. 运行命令

### 2.1 完整运行（推荐）

```bash
cd /data/nvme0/liangjunhao/workspace/openviking/OpenViking-0.4.15/benchmark/RAG \
  && export OPENVIKING_URL=http://localhost:1933 \
  && export OPENVIKING_TIMEOUT=300 \
  && python run.py --config config/locomo_config.yaml
```

执行步骤：ingestion → generation → evaluation → deletion。

### 2.2 分步运行

```bash
# 仅 ingestion + generation（生成回答）
python run.py --config config/locomo_config.yaml --step gen

# 仅 evaluation（需要先完成 gen）
python run.py --config config/locomo_config.yaml --step eval

# 仅 deletion（清理 Server 中的资源）
python run.py --config config/locomo_config.yaml --step del
```

### 2.3 切换数据集

```bash
python run.py --config config/locomo_config.yaml
python run.py --config config/syllabusqa_config.yaml
python run.py --config config/qasper_config.yaml
python run.py --config config/financebench_config.yaml
```

## 3. 输出文件

运行结束后，结果保存在 `Output/{dataset_name}/experiment_test_top_{retrieval_topk}/` 下：

| 文件 | 内容 |
| --- | --- |
| `benchmark_metrics_report.json` | 汇总指标报告（8 个指标） |
| `generated_answers.json` | 逐题生成结果（含检索 URI、回答、时延、token） |
| `qa_eval_detailed_results.json` | 逐题评测结果（含 F1、Accuracy、Judge 推理） |
| `benchmark.log` | 运行日志 |
| `docs/` | 预处理后的文档（如果 skip_ingestion=false） |

### 3.1 benchmark_metrics_report.json 包含的指标

```json
{
    "Insertion Efficiency (Total Dataset)": {
        "Total Insertion Time (s)": ...,
        "Total Input Tokens": ...,
        "Total Output Tokens": ...,
        "Total Embedding Tokens": ...
    },
    "Query Efficiency (Average Per Query)": {
        "Average Retrieval Time (s)": ...,
        "Average LLM Generation Time (s)": ...,
        "Average User Request Latency (s)": ...,
        "Max User Request Latency (s)": ...,
        "Average Input Tokens": ...,
        "Average Output Tokens": ...
    },
    "Performance Metrics": {
        "Average F1 Score": ...,
        "Average Recall": ...,
        "Average Accuracy (Hit 0-4)": ...,
        "Average Accuracy (normalization)": ...
    },
    "Deletion Efficiency (Total Dataset)": {
        "Total Deletion Time (s)": ...,
        "Total Input Tokens": 0,
        "Total Output Tokens": 0
    }
}
```

### 3.2 generated_answers.json 逐题字段

```json
{
    "_global_index": 0,
    "question": "...",
    "retrieval": {
        "latency_sec": 0.28,
        "uris": ["viking://resources/..."]
    },
    "llm": {
        "final_answer": "...",
        "generation_latency_sec": 11.3
    },
    "user_latency_sec": 12.5,
    "token_usage": {
        "total_input_tokens": 2643,
        "llm_output_tokens": 85
    },
    "metrics": {"Recall": 1.0}
}
```

## 4. 常见问题

### 4.1 httpx.ReadTimeout

**原因**：Server ingestion 处理超过 SDK 默认 60 秒超时。

**解决**：
```bash
export OPENVIKING_TIMEOUT=300
```

### 4.2 LLM 401 AuthenticationError

**原因**：benchmark config 里的 `llm.api_key` 无效或格式不正确。

**解决**：检查 `config/locomo_config.yaml` 里的 `api_key` 字段，确保是有效的 ARK API key。

### 4.3 UnauthenticatedError（SDK 连接 Server）

**原因**：SDK 未正确配置 Server 地址或 API key。

**解决**：
```bash
# 确认环境变量
export OPENVIKING_URL=http://localhost:1933

# 确认 ovcli.conf 存在且 api_key 匹配 ov.conf 中的 root_api_key
cat ~/.openviking/ovcli.conf
```

### 4.4 Total Embedding Tokens 为 0

**原因**：0.4.15 改用 HTTP SDK 后，Server 的 telemetry 返回可能不包含 embedding token 统计。这不影响 benchmark 功能，仅统计值为 0。

### 4.5 PermissionDeniedError（Deletion 阶段失败）

**原因**：`vector_store.py` 的 `clear()` 方法调用 `self.client.rm("viking://resources", recursive=True)` 试图删除命名空间根目录，Server 拒绝删除命名空间根节点。

**错误信息**：
```
PermissionDeniedError: Deleting a namespace root requires root access; use a concrete content path instead.
```

**影响**：generation 和 evaluation 已正常完成，输出文件已生成。仅 deletion 阶段失败，导致 `benchmark_metrics_report.json` 中缺少 `Deletion Efficiency` section。

**临时解决**：运行完成后手动清理 Server 资源：
```bash
export OPENVIKING_URL=http://localhost:1933

# 查看已有资源
ov ls viking://resources/

# 删除具体子路径（不能用 viking://resources 根路径）
ov rm -r viking://resources/Locomo_processed_docs
```

**根本修复**：`vector_store.py` 的 `clear()` 方法需要改为枚举子路径后逐个删除，或删除已知的具体路径（如 `viking://resources/{dataset_name}_processed_docs`），而不是直接删除 `viking://resources` 根节点。

### 4.6 ingestion 残留资源

如果运行中途失败（如超时），Server 里可能残留已导入的资源。下次运行前需清理：

```bash
export OPENVIKING_URL=http://localhost:1933

# 查看已有资源
ov ls viking://resources/

# 删除具体子路径（注意：不能用 ov rm -r viking://resources，Server 会拒绝删除命名空间根）
ov rm -r viking://resources/Locomo_processed_docs

# 如果有多个子目录，逐个删除
# ov rm -r viking://resources/<每个子目录名>
```

同时清理本地残留：

```bash
rm -rf benchmark/RAG/Output/Locomo/experiment_test_top_5/*
rm -rf benchmark/RAG/ov_storage/*
```

## 5. 配置参数说明

### 5.1 config/*.yaml 关键参数

| 参数 | 说明 | 默认值 |
| --- | --- | --- |
| `dataset_name` | 数据集名称 | Locomo |
| `execution.max_workers` | 生成阶段并发线程数 | 8 |
| `execution.ingest_workers` | 导入阶段并发数 | 8 |
| `execution.retrieval_topk` | 检索返回 top-K | 5 |
| `execution.max_queries` | 最大查询数（null=全部） | 20 |
| `execution.skip_ingestion` | 跳过导入（复用已有索引） | false |
| `execution.ingest_mode` | 导入模式：`directory` 或 `per_file` | directory |
| `execution.retrieval_instruction` | 检索指令前缀（空=原始 query） | "" |

### 5.2 skip_ingestion 使用场景

如果 Server 里已有导入好的数据，可以跳过导入阶段：

```yaml
execution:
  skip_ingestion: true
```

注意：`skip_ingestion: true` 时不会重新导入文档，直接用 Server 现有数据检索。适合调试检索/生成阶段，避免重复等待 ingestion。

## 6. VLM 配置说明

VLM（Vision Language Model）用于文档导入时理解图片和表格。

- **LoCoMo**：纯文本对话数据，**不触发 VLM**，VLM 配置不影响运行。
- **FinanceBench**：含 PDF 文档（图表/表格），**会触发 VLM**，必须配置支持图像的模型。

火山引擎推荐的 VLM 模型：`doubao-seed-2-0-code-preview-260215` 或 `doubao-seed-evolving`。

配置位置：`~/.openviking/ov.conf` 的 `vlm.model` 字段。

## 7. 运行前检查清单

```bash
# 1. Server 运行中
curl -s http://localhost:1933/health | grep -o '"healthy":[a-z]*'

# 2. 环境变量已设置
echo $OPENVIKING_URL        # 应为 http://localhost:1933
echo $OPENVIKING_TIMEOUT    # 应为 300 或更大

# 3. 数据集文件存在
ls benchmark/RAG/datasets/Locomo/locomo10.json

# 4. LLM API key 有效
grep api_key benchmark/RAG/config/locomo_config.yaml

# 5. Server 里无残留资源
export OPENVIKING_URL=http://localhost:1933
ov ls viking://resources/

# 6. 本地 Output 和 ov_storage 已清理
ls benchmark/RAG/Output/Locomo/experiment_test_top_5/ 2>/dev/null
ls benchmark/RAG/ov_storage/ 2>/dev/null
```
