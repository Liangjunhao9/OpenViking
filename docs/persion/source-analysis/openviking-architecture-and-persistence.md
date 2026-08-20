# OpenViking 源码架构与持久化技术分析

> 分析版本：OpenViking 0.4.15  
> 分析范围：Python 核心、Rust RAGFS/CLI、C++ 本地向量引擎、跨语言 SDK 和 Web Studio  
> 参考文档：[官方架构概述](../../zh/concepts/01-architecture.md)

## 1. 结论概览

官方架构文档把 OpenViking 概括为 Client、Service、Retrieve、Session、Parse、
Compressor、Storage 七个逻辑模块。结合 0.4.15 源码，可以进一步拆分为以下实现层：

1. CLI、SDK、Web Studio 和 MCP 等访问入口。
2. FastAPI Server、Router、认证与中间件。
3. Service 业务编排层。
4. Context、Namespace、Directory 等领域模型。
5. Resource Accessor、Parser、TreeBuilder 导入链路。
6. QueueFS、Semantic DAG、Embedding Queue 异步处理链路。
7. IntentAnalyzer、HierarchicalRetriever、Context Assembler 检索链路。
8. Session、Archive、Compressor V3、Memory Updater 记忆链路。
9. VikingFS 统一上下文文件系统门面。
10. Rust RAGFS 内容存储和 C++/远程 VectorDB 索引存储。
11. 加密、隐私、租户隔离、任务、Watch、审计和指标等横切模块。

持久化方面：

- 默认部署实际使用三种持久化技术：本地文件系统、SQLite、LevelDB。
- 把所有正式可选后端去重后，共六类：本地文件系统、S3、SQLite、Redis、
  LevelDB、VikingDB。
- cuVS、Mooncake、元融 DataSystem 属于向量加速或缓存层，不是主数据真源，
  因此单独列出但不计入上述六类。
- RAGFS 源码虽然包含 SQLFS 以及 MySQL/TiDB 接口说明，但 MySQL/TiDB 分支尚未实现，
  OpenViking 主配置也没有接入，不能算当前可用的持久化技术。

## 2. 整体架构

```text
CLI / Python SDK / Go SDK / TS SDK / Web Studio / MCP
                         │
                         ▼
              FastAPI Server / Routers
                         │
                         ▼
                 Service 业务编排层
       ┌──────────┬──────────┬──────────┐
       ▼          ▼          ▼          ▼
   Resource    Retrieve    Session    FS/Relation
   导入解析      检索       记忆提取    文件操作
       │          │          │          │
       └──────────┴─────┬────┴──────────┘
                        ▼
                    VikingFS
            URI、权限、语义、快照统一门面
                  ┌─────┴─────┐
                  ▼           ▼
            RAGFS/AGFS     VectorDB
             内容真源       派生索引
                  │           │
           LocalFS / S3   LevelDB / cuVS
                          HTTP / VikingDB
```

系统的组装入口是
[`OpenVikingService`](../../../openviking/service/core.py)。它负责创建 RAGFS、QueueManager、
VikingDBManager、VikingFS、资源处理器和会话压缩器，然后向各个 Service 注入依赖并管理生命周期。

## 3. 入口与客户端层

| 目录 | 作用 |
|---|---|
| `openviking_cli/` | Server 启动、配置向导、doctor，以及 Python 到 Rust CLI 的包装 |
| `crates/ov_cli/` | `ov` 命令行的 Rust 实现 |
| `sdk/python/` | Python HTTP SDK，包含同步和异步客户端 |
| `sdk/go/` | Go HTTP SDK |
| `sdk/typescript/` | TypeScript/JavaScript HTTP SDK |
| `web-studio/` | React、Vite、TanStack Router 管理控制台 |
| `openviking/server/mcp_endpoint.py` | MCP 协议入口和工具暴露 |

命令行入口定义在 [`pyproject.toml`](../../../pyproject.toml)：

- `ov`、`openviking`：进入 Rust CLI。
- `openviking-server`：启动 FastAPI 服务。
- `vikingbot`：启动建立在 OpenViking 上层的 Agent 应用。

`bot/` 和 VikingBot 属于上层 Agent 应用，不是 OpenViking 数据库内核。

## 4. HTTP Server 传输层

[`openviking/server/app.py`](../../../openviking/server/app.py) 创建 FastAPI 应用并注册 Router。

| Router | 主要能力 |
|---|---|
| `resources.py` | 资源和技能导入、临时上传 |
| `filesystem.py` | `ls`、`tree`、`stat`、`mkdir`、`rm`、`mv` |
| `content.py` | 内容读写、L0、L1、下载、标签、重建索引 |
| `search.py` | `find`、`search`、`recall`、`grep`、`glob` |
| `sessions.py` | 消息、工具结果、归档、提交、记忆提取 |
| `skills.py` | 技能查找、校验、写入和删除 |
| `relations.py` | 上下文关联关系管理 |
| `snapshot.py` | 版本提交、日志、恢复和 diff |
| `pack.py` | OVPack 导入导出、备份恢复 |
| `tasks.py`、`watches.py` | 异步任务和资源监听 |
| `admin.py` | 账户、用户、角色、API Key 和账户配置 |
| `privacy_configs.py` | 用户隐私配置版本管理 |
| `metrics.py`、`observer.py` | 指标和内部运行状态 |
| `system.py` | 健康检查、就绪状态、多后端同步和一致性检查 |

Router 主要负责 HTTP 参数校验、身份认证和响应转换，业务逻辑放在 Service 层，
因此 HTTP Server、CLI 和其他调用方式可以复用同一套业务实现。

## 5. Service 业务层

核心服务由 `OpenVikingService` 统一组装。

| Service | 主要职责 |
|---|---|
| `FSService` | 文件、目录、L0/L1、grep/glob、移动删除及索引同步 |
| `SearchService` | `find` 和带会话上下文的 `search` |
| `ResourceService` | 资源/技能导入、任务跟踪、异步处理、Watch |
| `SessionService` | 会话、消息、归档、提交、自动提交、记忆提取 |
| `RelationService` | 建立和删除上下文关联 |
| `PackService` | OVPack 导出、导入、备份、恢复 |
| `ResourceMemoryLinkService` | 资源与长期记忆之间的引用维护 |
| `AgentEvolutionService` | 轨迹、经验和结果统计 |
| `DebugService` | 内部调试和状态查看 |

官方架构图没有展开的 `ResourceMemoryLinkService`、`AgentEvolutionService`、Watch、TaskTracker、
隐私服务等，已经是 0.4.15 中实际存在的重要模块。

## 6. Core 领域模型

[`openviking/core/context.py`](../../../openviking/core/context.py) 定义统一上下文模型。

### 6.1 三种上下文

- `RESOURCE`：文档、代码仓、网页、多媒体等知识资源。
- `MEMORY`：从会话中提取的长期记忆。
- `SKILL`：Agent 可调用的技能定义。

### 6.2 三层内容

- L0 / `ABSTRACT`：短摘要，用于快速召回和相关性判断。
- L1 / `OVERVIEW`：结构、核心信息和使用场景。
- L2 / `DETAIL`：完整文件内容。

物理存储中，目录的 L0/L1 分别保存为：

- `.abstract.md`
- `.overview.md`

关联关系保存为 `.relations.json`。保留文件名定义在
[`openviking/storage/internal_names.py`](../../../openviking/storage/internal_names.py)。

### 6.3 URI 和目录空间

当前源码中的主要 URI 空间为：

```text
viking://resources/...                     全局资源
viking://agent/skills/...                  Agent 共享技能
viking://user/{user_id}/resources/...      用户私有资源
viking://user/{user_id}/memories/...       用户长期记忆
viking://user/{user_id}/skills/...         用户技能
viking://user/{user_id}/sessions/...       会话
viking://user/{user_id}/privacy/...        隐私配置
viking://user/{user_id}/peers/...          Peer 记忆
```

URI 规范化、用户/账户隔离和访问判断在
[`openviking/core/namespace.py`](../../../openviking/core/namespace.py)，预置目录结构在
[`openviking/core/directories.py`](../../../openviking/core/directories.py)。

用户记忆目录包括 preferences、entities、events、cases、patterns、tools、skills、
trajectories 和 experiences 等类型。

## 7. 资源导入模块

资源导入的完整调用链为：

```text
Resource API
  → ResourceService
  → AddResource/ExternalParse 持久队列
  → Accessor 获取原始数据
  → ParserRouter 选择解析器
  → Parser 写入临时树
  → TreeBuilder 提交到 RAGFS
  → SemanticQueue
  → 自底向上生成 L0/L1
  → EmbeddingQueue
  → 向量数据库
```

### 7.1 Accessor 数据获取

Accessor 负责把不同来源转换为本地可解析资源。默认注册在
[`openviking/parse/accessors/registry.py`](../../../openviking/parse/accessors/registry.py)：

- Git 仓库。
- Sitemap、RSS、Atom。
- HTTP/HTTPS。
- 飞书文档。
- 本地文件和目录。

Accessor 按优先级判断能否处理输入，避免 HTTP、Git、飞书等来源之间发生错误路由。

### 7.2 Parser 文档解析

解析器注册在 [`openviking/parse/registry.py`](../../../openviking/parse/registry.py)，支持：

- TXT、Markdown、HTML。
- PDF。
- Word、旧版 DOC。
- PowerPoint。
- Excel。
- EPUB。
- ZIP。
- 目录和代码仓库。
- 图片、音频、视频。

[`ParserRouter`](../../../openviking/parse/parser_router.py) 可以根据配置把特定格式路由到外部
Understanding API。目录和代码仓库解析还会继续进行代码结构识别。

### 7.3 ResourceProcessor

[`ResourceProcessor`](../../../openviking/utils/resource_processor.py) 是资源写入流程的核心协调器：

1. 下载或准备资源。
2. Parser 解析并写入临时目录。
3. 提取图片、表格、多媒体信息。
4. 必要时调用 VLM 理解非文本内容。
5. TreeBuilder 将临时树提交到正式 RAGFS 路径。
6. 将语义生成任务交给 SemanticQueue。

将解析结果先放入临时树，再整体提交，可以避免半解析状态直接暴露在正式命名空间中。

### 7.4 语义 DAG 和向量化

[`SemanticProcessor`](../../../openviking/storage/queuefs/semantic_processor.py) 自底向上处理目录：

1. 并发生成文件摘要。
2. 等待子目录处理完成。
3. 收集子文件和子目录摘要。
4. 生成当前目录 `.abstract.md` 和 `.overview.md`。
5. 将 L0、L1、L2 放入 EmbeddingQueue。

它不是简单的同步递归，而是通过
[`SemanticDagExecutor`](../../../openviking/storage/queuefs/semantic_dag.py) 构建事件驱动 DAG。
父目录只有在文件和子目录完成后才生成摘要。

## 8. 持久队列和异步任务

[`QueueManager`](../../../openviking/storage/queuefs/queue_manager.py) 管理以下标准队列：

- `Embedding`
- `Semantic`
- `ExternalParse`
- `AddResource`
- `SessionCommit`
- `UserDeletion`

[`NamedQueue`](../../../openviking/storage/queuefs/named_queue.py) 的处理语义是至少一次投递：

```text
enqueue
  → dequeue，将消息标记为 processing
  → 执行业务 Handler
  → ack，永久删除消息
```

如果进程在 dequeue 和 ack 之间崩溃，消息不会丢失。下次启动时 RecoverStale 会把旧的
processing 消息恢复为 pending。Embedding 使用确定性 ID，重复执行时会变成 upsert，降低至少一次
投递带来的重复数据风险。

TaskTracker 的任务状态也不是纯内存状态，而是通过
[`PersistentTaskStore`](../../../openviking/service/task_store.py) 写入 RAGFS 的账户/用户级系统目录。

## 9. 检索模块

### 9.1 `find` 与 `search`

[`VikingFS._semantic`](../../../openviking/storage/viking_fs/_semantic.py) 实现两种语义检索：

- `find`：直接对原始查询做语义检索，不分析会话上下文，调用链更短。
- `search`：读取当前 Session 摘要和近期消息，通过 `IntentAnalyzer` 生成多个类型化查询，
  然后并发检索。

`IntentAnalyzer` 会组合：

- 历史会话压缩摘要。
- 最近消息。
- 当前问题。
- 指定目标目录的 L0 摘要。

由此生成 Resource、Memory、Skill 类型的查询计划。

### 9.2 HierarchicalRetriever

[`HierarchicalRetriever`](../../../openviking/retrieve/hierarchical_retriever.py) 有两种模式：

- Quick：直接进行全局向量搜索，适合没有 Rerank 的配置或图片搜索。
- Thinking：先从 L0/L1 找到相关目录，再逐层向下递归。

Thinking 模式的关键过程：

1. 查询只做一次 Dense/Sparse Embedding。
2. 全局检索 L0/L1，找到候选目录。
3. 对目录候选执行可选 Rerank。
4. 使用优先队列按分数展开目录。
5. 并发检索目录的直接子节点。
6. 融合父目录与子节点相关度。
7. L0/L1 可以继续向下展开，L2 是终止节点。
8. Top-K 多轮不再变化时提前收敛。
9. 最终可融合 `active_count`、更新时间等热度信息。

分数传播公式为：

```text
子节点最终分数 = α × 子节点相关度 + (1 - α) × 父目录相关度
```

所有向量查询都通过绑定 `RequestContext` 的 Proxy 执行，以实施 account/user 隔离。

### 9.3 Context Assembler

源码中还包含官方基础架构图未体现的
[`context_assembler`](../../../openviking/retrieve/context_assembler/pipeline.py)。

它负责把检索结果转换为适合直接注入 Agent Prompt 的上下文：

- 按 event、entity、preference、resource、skill 分类配额。
- 跨轮 URI 去重和冷却。
- 控制总 Token 和单项 Token 上限。
- 决定每项只返回 URI、L0、L1 还是完整内容。
- 可选执行 LLM Rewrite/Digest。
- 支持 chat、coding 等用途预设。

因此检索链路实际上可以分成两层：

```text
召回与排序 → Token 预算与上下文装配
```

## 10. Session 和记忆模块

Session 的核心对象是 [`Session`](../../../openviking/session/session.py)。它持久化：

- 当前消息 JSONL。
- Session 元数据。
- 历史 Archive。
- 大型工具结果。
- 使用记录。
- 工作记忆 L0/L1。
- 记忆提取结果和 memory diff。

### 10.1 两阶段 Commit

当前实现不是简单的“压缩后写文件”，而是可恢复的两阶段提交：

```text
Phase 1：同步、加锁
消息快照
  → 切分归档消息/保留消息
  → 写 archive/messages.jsonl
  → 写恢复标记
  → 写入 SessionCommit 持久队列
  → 更新当前消息和 Session 元数据
  → 返回 task_id

Phase 2：后台、可恢复
读取 Archive
  ├─ 生成工作记忆 .abstract.md / .overview.md
  └─ Schema 驱动的长期记忆提取
       → Patch/Replace/Sum/Immutable 合并
       → 写入 Memory 文件
       → 更新关联
       → 进入 EmbeddingQueue
```

Phase 1 通过 RAGFS PathLock 防止不同 Worker 同时提交同一 Session。原始归档和队列消息会在
清理当前消息之前持久化，避免提交过程中丢失对话。

Phase 2 由 `SessionCommit` 持久队列驱动。工作记忆摘要和长期记忆提取可以并行执行，
成功步骤会把处理过的 Message ID 写回 Archive 元数据。某一步失败后再次执行时，可以跳过已经
成功的步骤。

### 10.2 Compressor V3

[`SessionCompressorV3`](../../../openviking/session/compressor_v3.py) 实际负责：

- 加载 YAML MemoryType Schema。
- 启动 LLM/ReAct 提取循环。
- 查找已有记忆，决定新增、更新、删除和关联。
- 根据字段配置执行 Patch、Replace、Sum、Immutable 合并。
- 隔离 self memory、peer memory 和允许的记忆类型。
- 写入 memory diff。
- 可选提取 cases、trajectories、experiences 和 skills。

[`ExtractLoop`](../../../openviking/session/memory/extract_loop.py) 可以在正式输出 Memory Operation 前，
先通过 `ls`、`read`、`search` 等工具检查已有记忆，降低重复创建记忆文件的概率。

因此官方文档中的 Compressor 更准确的名字是“记忆提取与合并编排器”，而不只是文本压缩器。

## 11. 模型适配层

`openviking/models/` 将模型能力分为三类：

| 模型类型 | 作用 |
|---|---|
| Embedder | 为查询和上下文生成 Dense、Sparse 或 Hybrid 向量 |
| Reranker | 对向量召回候选做第二阶段精排 |
| VLM/LLM | 多媒体理解、L0/L1 生成、意图分析、工作记忆和长期记忆提取 |

Embedder 支持 OpenAI、Volcengine、VikingDB、Cohere、Jina、Voyage、Gemini、DashScope、
MiniMax、LiteLLM 和本地模型等适配器。Rerank 和 VLM 也通过统一配置接口选择具体 Provider。

模型层不是持久化层，但它决定了向量空间、摘要质量和记忆提取质量。更换 Embedding 模型或维度后，
需要重建已有向量索引。

## 12. VikingFS 与 RAGFS

### 12.1 VikingFS

[`VikingFS`](../../../openviking/storage/viking_fs/__init__.py) 是领域门面，由多个 Mixin 组成：

- `_AccessMixin`：URI 映射、身份权限。
- `_OpsMixin`：文件系统操作。
- `_SyncMixin`：多后端同步。
- `_GrepMixin`：grep/glob。
- `_SemanticMixin`：L0/L1、检索和关联。
- `_SnapshotMixin`：Git-like 快照。
- `_VectorMixin`：向量同步。

VikingFS 本身不是物理存储引擎，而是把 RAGFS 和 VectorDB 组合成统一的上下文文件系统。

### 12.2 RAGFS

官方部分文档仍称底层为 AGFS。当前源码已经使用 Rust RAGFS，并通过 PyO3 在 Python 进程内运行，
不再需要单独的 AGFS HTTP 服务。入口说明见 [`crates/ragfs/src/lib.rs`](../../../crates/ragfs/src/lib.rs)。

RAGFS 提供：

- LocalFS、S3FS、MemFS。
- QueueFS。
- PathLock。
- 文件级加密。
- Primary/Backup 多写。
- 同步日志和失败重试。
- Git-like 快照、恢复和 diff。
- 可选缓存。

多写模式下，Primary 是权威写入目标，Backup 用于副本、迁移或读加速。内部通过
`.redirect.json` 和 `.sync_log.json` 维护重定向和同步进度。

### 12.3 加密

RAGFS 加密层使用分层密钥：

- Root Key。
- 通过 HKDF-SHA256 按账户派生 Account Key。
- 随机 File Key 和 IV。
- 文件密钥包装和内容加密均使用 AES-256-GCM。

相关 Rust 实现在 [`crates/ragfs/src/crypto/`](../../../crates/ragfs/src/crypto/)，Python 配置和兼容实现位于
[`openviking/crypto/`](../../../openviking/crypto/)。

## 13. VectorDB

向量适配器工厂
[`openviking/storage/vectordb_adapters/factory.py`](../../../openviking/storage/vectordb_adapters/factory.py)
支持五个内置模式：

- `local`
- `cuvs`
- `http`
- `volcengine`
- `vikingdb`

此外还支持通过完整 Python class path 加载自定义 Adapter。

### 13.1 本地向量引擎

本地 VectorDB 由 Python 门面和 C++ Native Engine 组成：

- LevelDB 保存集合记录和字段数据。
- Flat/Hybrid Dense Vector 索引。
- Sparse Vector 检索。
- 标量 Bitmap/Path 索引和过滤。
- 元数据和索引状态文件。

LevelDB 1.23 在 [`src/CMakeLists.txt`](../../../src/CMakeLists.txt) 中直接编译，持久 KV 写入在
[`src/store/persist_store.cpp`](../../../src/store/persist_store.cpp)。写操作启用了同步提交。

### 13.2 cuVS 模式

`cuvs` 模式继续使用本地集合和持久记录，只把 Dense Vector 搜索交给 NVIDIA cuVS GPU 索引。
因此 cuVS 是搜索加速器，不是新的数据真源。GPU 索引可以根据底层持久记录重建。

### 13.3 HTTP、Volcengine 和私有 VikingDB

- `http`：连接通用远程 VectorDB HTTP 服务，实际持久化方式由远端决定。
- `volcengine`：连接火山引擎托管 VikingDB。
- `vikingdb`：连接预先创建的私有部署 VikingDB 集合。

### 13.4 对“向量库不存内容”的修正

官方文档说向量库只保存 URI、向量和元数据。对本地后端基本成立；但当前源码在 VikingDB 后端中
会额外保存最多 1 MiB 的 `content` 副本，用于服务端全文 grep。相关控制位于
[`openviking/storage/vectordb_adapters/base.py`](../../../openviking/storage/vectordb_adapters/base.py)。

更准确的表述是：

- RAGFS 始终是内容真源。
- VectorDB 是可重建的派生索引。
- 部分 VikingDB 后端保存截断的全文索引副本，但不能代替原文件。

## 14. 持久化技术清单

### 14.1 默认使用的三种技术

默认配置等价于：

```text
storage.agfs.backend       = local
storage.agfs.queuefs       = sqlite
storage.vectordb.backend   = local
```

因此默认部署使用：

1. 本地文件系统：内容、Session、Memory、Skill、任务、隐私配置和快照。
2. SQLite：QueueFS 持久任务队列。
3. LevelDB：本地 VectorDB 的记录和派生索引数据。

### 14.2 全部可选技术：六类

计数原则：只统计已经接入正式配置、能够跨进程保存数据的独立底层技术；同一种技术在多个模块中
重复使用只计一次，协议、缓存和导出格式不重复计数。

| 技术 | 使用位置 | 是否数据真源 | 开源状态 |
|---|---|---:|---|
| 本地文件系统 | RAGFS LocalFS、Git 快照、任务文件 | 是 | 文件系统取决于 OS；RAGFS 实现为 Apache-2.0 |
| S3 兼容对象存储 | 内容 Primary/Backup、Git 快照 | 是 | RAGFS S3 Adapter 开源；实际服务取决于 AWS S3 或所选兼容产品 |
| SQLite | QueueFS、OAuth、审计、外部会话导入游标 | 控制状态 | 是，Public Domain |
| Redis | QueueFS 或 RAGFS Cache | 队列时是；缓存时不是 | 取决于 Redis 版本和许可证 |
| LevelDB 1.23 | 本地 VectorDB 持久 KV Store | 派生索引 | 是，BSD-3-Clause |
| VikingDB | 火山引擎托管或私有部署向量库 | 派生索引 | OpenViking Adapter 开源；VikingDB 服务端源码不在本仓库 |

SQLite 不只用于 QueueFS：

- [`openviking/server/oauth/storage.py`](../../../openviking/server/oauth/storage.py) 保存 OAuth Client、
  Authorization Code、Access Token 和 Refresh Token 状态。
- [`openviking/observability/usage_audit/`](../../../openviking/observability/usage_audit/) 保存请求审计和用量统计。
- [`openviking/ingest/cursor_store.py`](../../../openviking/ingest/cursor_store.py) 保存外部 Agent 会话导入游标和幂等状态。

这些都属于同一种 SQLite 技术，因此总数中只计算一次。

Redis 的许可证随版本变化，不能笼统地标记为始终开源：

- Redis 7.2 及以前主要使用 BSD-3-Clause。
- Redis 7.4 系列使用 RSALv2/SSPLv1，通常被归类为 source-available，而不是 OSI 开源。
- Redis 8 增加了 AGPLv3 许可选项。

实际部署时应核对所使用 Redis 版本的官方许可证。

### 14.3 各持久化介质保存的数据模型

这里的“模型”指持久化的数据对象、表结构和索引记录，不是 LLM、Embedding、VLM 的模型权重。
OpenViking 不会把这些机器学习模型的权重保存到下列业务存储中；模型名称、Provider 和用量只会作为
配置、索引兼容性元数据或审计维度出现。

从恢复职责看，六类介质可以归成三层：

1. **内容层**：LocalFS 或 S3，保存用户真正提交的内容以及业务状态。
2. **控制层**：SQLite 或 Redis，保存队列、OAuth、审计和导入游标等运行状态。
3. **检索层**：LevelDB 或 VikingDB，保存统一 Context 的可重建检索投影。

#### 14.3.1 数据对象放置矩阵

| 数据对象 | LocalFS / S3 | SQLite | Redis | LevelDB | VikingDB |
|---|---:|---:|---:|---:|---:|
| Resource 原文件、解析产物、目录树 | 主副本 | — | 可选读取缓存 | 不保存原文件 | 不保存原文件 |
| L0 `.abstract.md`、L1 `.overview.md` | 保存文件 | — | 可选读取缓存 | 保存检索投影 | 保存检索投影和全文副本 |
| L2 文本、图片、音视频、二进制 | 主副本 | — | 可选读取缓存 | 只保存向量和元数据 | 文本可保存截断副本，其他仍只保存索引 |
| Memory 文件、Skill 定义 | 主副本 | — | 可选读取缓存 | 保存检索投影 | 保存检索投影和可选全文副本 |
| `.relations.json` 关系边 | 主副本 | — | 可选读取缓存 | 不建立向量记录 | 不建立向量记录 |
| Session 当前消息、归档、工具输出 | 主副本 | — | 可选读取缓存 | 不保存 | 不保存 |
| 异步业务任务状态 `TaskRecord` | 主副本 | — | — | — | — |
| QueueFS 队列和消息 | — | 可选主存储 | 可选主存储 | — | — |
| OAuth Client、Code、Token | — | 主存储 | — | — | — |
| Usage/Audit 小时聚合和请求明细 | — | 主存储 | — | — | — |
| 外部会话导入 Cursor/幂等状态 | — | 主存储 | — | — | — |
| API Key、Account/User、运行时设置 | 主副本 | — | — | — | — |
| Watch、Privacy 版本 | 主副本 | — | — | — | — |
| Git-like Blob/Tree/Commit/Ref/Index | 版本副本 | — | — | — | — |

“主副本”表示恢复业务数据时不能忽略；“检索投影”表示能够通过扫描内容层重新生成。L0/L1 本身是
LLM 生成的派生内容，但一旦写入 RAGFS，它们就是当前检索树所使用的持久文件。

#### 14.3.2 LocalFS 与 S3：相同逻辑模型的两种物理实现

LocalFS 和 S3 在 OpenViking 中承载同一套 RAGFS 逻辑命名空间，差别主要是字节最终落在本地文件
还是对象存储。S3 作为 Primary 时是主副本，作为 Multi-Write Backup 时是复制副本。它们保存的对象
包括：

1. **Context 内容树**

   - `resource`：原始文档、代码、文本、图片、音视频、二进制文件以及 Parser 生成的目录结构。
   - `memory`：preferences、entities、events、cases、patterns、tools、skill 使用经验、trajectories、
     experiences 等长期记忆文件。
   - `skill`：用户级和 Agent 级 Skill 定义及其资源文件。
   - 目录的 L0 摘要 `.abstract.md`、L1 概览 `.overview.md`、L2 详细文件。
   - 目录间关系边 `.relations.json`。该文件被明确排除在向量化之外。

   统一领域对象 [`Context`](../../../openviking/core/context.py) 包含 URI、父 URI、是否叶子节点、
   `context_type`、`category`、时间、访问计数、关联 URI、租户和所有者等字段；但内容层不是把整个
   `Context` 简单存成一张表，而是用文件树、文件正文、Sidecar 和底层文件元数据共同表达它。

2. **Session 模型**

   - `messages.jsonl`：当前仍在活动窗口内的 `Message` 序列。
   - `.meta.json`：[`SessionMeta`](../../../openviking/session/session.py)，包括消息数、提交次数、
     已提取记忆计数、LLM/Embedding Token 用量、保留窗口、Memory Policy、Auto Commit Policy 等。
   - `history/archive_NNN/messages.jsonl`：被提交和压缩的历史消息。
   - Archive 下的 `.abstract.md`、`.overview.md` 和 `.meta.json`：归档摘要、七段式 Working Memory
     以及阶段/覆盖范围/Token 等元数据。
   - `memory_diff.json`：本次提交对 Memory/Skill 的写入、更新或删除结果。
   - `tool-results/<id>/output.txt` 与 `metadata.json`：从消息中外置的大型工具原始输出、摘要、
     SHA-256、MIME 类型和消息关联信息。

3. **账户、认证与设置模型**

   - `/local/_system/accounts.json`：Account 清单和创建时间。
   - `/local/<account>/_system/users.json`：User、Role、API Key 明文或 Argon2id Hash、Key Prefix。
   - `/local/<account>/_system/setting.json`：账户级热更新覆盖项；当前模型主要是
     `agent_evolution.enabled`，同时维护备份文件。
   - `viking://user/<user>/settings/user_config.json`：用户的 Resource/Skill 默认写入目标等配置。

4. **服务控制对象**

   - `/local/<account>/_system/tasks/<user>/<task_id>.json`：异步任务 `TaskRecord`，字段为
     `task_id`、`task_type`、`status`、时间、`resource_id`、租户、`meta`、`stage`、`result`、`error`。
   - `viking://resources/.watch_tasks.json`：WatchTask 列表和更新时间；单个 WatchTask 保存源路径、
     目标 URI、刷新间隔、处理模式、索引/摘要开关、认证状态、调度时间、Owner 和执行 Role，并使用
     `.bak`、`.tmp` 文件完成恢复和原子替换。
   - `viking://user/<user>/privacy/<category>/<target>/`：`.meta.json`、`current.json` 和
     `history/version_NNN.json`；保存当前版本、版本历史、敏感值字典、操作者、变更原因和 Label。

5. **Git-like Snapshot 模型**

   LocalFS 或 S3 还可保存内容寻址的 Blob、Tree、Commit 对象，`refs/heads/*`、`refs/tags/*`，以及
   每个 Branch 的提交加速 Index。它们是内容的版本副本，不是第七种底层存储技术。

#### 14.3.3 SQLite：四套相互独立的控制模型

SQLite 在源码中不是一个共享的“大数据库”，而是由不同模块分别创建数据库文件和表。

**A. QueueFS**

Rust QueueFS 后端在 [`backend.rs`](../../../crates/ragfs/src/plugins/queuefs/backend.rs) 中定义两张表：

| 表 | 保存内容 |
|---|---|
| `queue_metadata` | `queue_name`、创建时间、最后更新时间 |
| `queue_messages` | 自增行 ID、Queue 名、Message UUID、JSON `data`、业务时间戳、`pending/processing` 状态、开始处理时间、创建时间 |

`data` 不是统一业务实体，而是不同队列消息的 JSON Envelope。标准 Queue 包括 `Embedding`、
`Semantic`、`ExternalParse`、`AddResource`、`SessionCommit` 和 `UserDeletion`，主要负载分别是：

- `EmbeddingMsg`：待向量化文本/多模态输入和 Context 元数据。
- `SemanticMsg`：待生成 L0/L1 的 URI、Context 类型、递归范围、变更集合和租户信息。
- `AddResourceMsg`：资源导入任务、源路径、目标 URI、解析和 Watch 参数。
- `SessionCommitMsg`：Session、Archive、Memory Policy、Usage URI 和事件 Tag。
- `UserDeletion`：用户删除任务及 Owner 信息。

消息采用 at-least-once 语义；`processing_started_at` 用于进程重启后的陈旧任务恢复。

**B. OAuth**

[`OAuthStore`](../../../openviking/server/oauth/storage.py) 保存五类安全状态：

| 表 | 保存内容 |
|---|---|
| `oauth_clients` | 动态注册 Client、Secret Hash、Redirect URI、Grant/Response Type、Scope |
| `oauth_codes` | Authorization Code Hash、PKCE Challenge、Client/用户/Role、Scope、过期和一次性消费状态 |
| `oauth_pending_authorizations` | 待确认授权、Display Code、State、验证后的身份与 API Key Fingerprint |
| `oauth_access_tokens` | Access Token Hash、身份、权限范围、过期和撤销状态 |
| `oauth_refresh_tokens` | Refresh Token Hash、身份、权限范围、过期、消费和替代链 |

这里保存的是 Hash 和状态，不保存 OAuth Token 明文。

**C. Usage/Audit**

[`usage_audit/schema.py`](../../../openviking/observability/usage_audit/schema.py) 保存：

- `usage_token_hourly`：按账户、用户、UTC 日期/小时、来源、Token 类型、Provider、模型名聚合 Token。
- `usage_retrieval_hourly`：按操作和状态聚合请求数、结果数。
- `usage_context_write_bucket`：按写操作聚合次数。
- `request_audit`：Request ID、Route、API 类型、HTTP 状态、耗时和时间。
- `_schema_meta`：本地审计库 Schema 版本。

这里出现的 `model_name` 只是用量维度，并不保存模型权重。

**D. Ingest Cursor**

[`CursorStore`](../../../openviking/ingest/cursor_store.py) 的 `ingest_cursor` 表按
`(harness, native_session_id)` 保存外部 Agent 会话的读取位置、对应 OpenViking Session、Locator、
累计追加数、待提交 Token、`needs_commit`、写入前 Pending Intent、基线消息数和最后提交时间，用于
增量导入、去重和崩溃恢复。

#### 14.3.4 Redis：QueueFS 状态或非权威 Cache

Redis 有两个完全不同的角色：

1. **作为 QueueFS 后端**：与 SQLite 保存相同的逻辑 Queue 和 Message，但映射为 Redis 数据结构。

   - `...:names` Set：Queue 注册表。
   - `<queue>:meta` Hash：`created_at`、`last_updated`。
   - `<queue>:pending` List：等待消费的 Message ID，保持 FIFO。
   - `<queue>:processing` Sorted Set：处理中 Message ID、Worker Instance 和开始时间。
   - `<queue>:msg:<id>` String：序列化的完整消息负载。
   - `...:instance:<id>:alive` String + TTL：Worker 心跳，用于回收失联 Worker 的 Processing 消息。

2. **作为 RAGFS Cache Provider**：缓存文件字节、`stat`/目录遍历等读取结果和一致性 Generation。
   这些 Cache 对象可随时失效或清空，不承载业务真源。

如果 Redis 用于 QueueFS，跨重启是否真正保留还取决于 Redis 服务端是否启用了 RDB/AOF；OpenViking
只定义 Queue 数据模型和处理语义，不能替代 Redis 自身的持久化配置。

#### 14.3.5 LevelDB：本地 Context 检索投影

本地 VectorDB 的 [`PersistStore`](../../../src/store/persist_store.cpp) 用 LevelDB 保存带表前缀的 KV：

| 前缀表 | Value 模型 | 作用 |
|---|---|---|
| `C` Candidate | `label`、Dense Vector、Sparse Term/Value、JSON Scalar Fields、TTL | 当前有效的检索记录 |
| `D` Delta | UPSERT/DELETE、新旧 Fields、Dense/Sparse 数据 | 增量维护和崩溃恢复 |
| `T` TTL | 到期纳秒时间到 Candidate Label 的映射 | 到期清理 |

Candidate 的 JSON Fields 来自统一 `context` Collection Schema，包含 `id`、`uri`、`type`、
`context_type`、时间、`active_count`、`level`、`name`、`description`、`tags`、`search_tags`、
`abstract`、`account_id`、`owner_user_id`；Dense/Sparse Vector 单独编码在 Candidate 中。

本地 Adapter 会主动丢弃 `content` 字段，因此 LevelDB **不保存 Resource/Memory/Skill 的完整正文**。
Collection Schema、Index Schema 和 Native Vector/Scalar Index Snapshot 则保存为 LevelDB 同目录下的
`collection_meta.json`、`index_meta.json`、`manager_meta.json` 及二进制索引文件；严格说这些是本地
VectorDB 的配套文件，不全是 LevelDB KV 本身。

#### 14.3.6 VikingDB：远程 Context 检索投影和有限全文副本

托管 `volcengine` 和私有 `vikingdb` Adapter 使用同一套 `context` Collection：

- 主键与定位：`id`、`uri`。
- 类型与层级：`type`、`context_type`、`level`。
- Dense/Hybrid 检索：`vector`、`sparse_vector`。
- 排序和过滤：`created_at`、`updated_at`、`active_count`、`name`、`tags`、`search_tags`、
  `account_id`、`owner_user_id`。
- 展示和文本检索：`description`、`abstract`、`content`。

VikingDB Adapter 是当前唯一把 `content` 写进 VectorDB 的内置实现，单字段按 UTF-8 最多保留
1 MiB，并在 `content` 上配置全文索引。对于文本叶子节点，它读取 RAGFS 原文生成该副本；对于其他
记录，则使用 Embedding Message 或 Abstract。它仍不保存图片/音视频/二进制原件，也不保存 Session、
OAuth 或 Queue 状态，所以不能替代 LocalFS/S3 内容层。

#### 14.3.7 默认部署的实际落盘关系

默认 `workspace` 目录虽然物理上都在同一块本地磁盘，但逻辑上分属三套存储：

```text
workspace/
├── viking/                  # RAGFS LocalFS：Resource、Memory、Skill、Session、业务 JSON
├── _system/queue/queue.db   # SQLite QueueFS
└── vectordb/context/        # LevelDB Candidate/Delta/TTL + Native Index 文件
```

因此“默认用了三种技术”和“文件都在一个 workspace 目录下”并不矛盾；前者按存储引擎计数，后者按
物理部署位置观察。

### 14.4 不计入六类主持久化技术的组件

| 组件 | 作用 | 是否主数据真源 | 开源状态 |
|---|---|---:|---|
| cuVS | GPU Dense Vector 检索加速 | 否 | Apache-2.0 |
| Mooncake | RAGFS 分布式缓存 | 否 | Apache-2.0 |
| 元融 DataSystem | RAGFS 分布式缓存 | 否 | Apache-2.0 |
| Memory Cache/MemFS | 测试和临时缓存 | 否 | OpenViking/RAGFS 源码的一部分 |
| HTTP Vector Backend | 访问远程向量服务的协议 Adapter | 不确定 | 取决于远端服务 |
| OVPack | ZIP 形式的导出、迁移、备份包 | 离线副本 | OpenViking 源码的一部分 |
| Git-like Snapshot | 版本、diff、restore | 版本副本 | 最终仍保存到 LocalFS 或 S3 |

RAGFS 源码中还存在 SQLFS 插件，并写有 SQLite/MySQL/TiDB 接口说明。但 MySQL/TiDB 分支当前直接
返回 `not yet implemented`，而 `ov.conf` 的主内容后端只接受 `local`、`s3`、`memory`，所以没有把
MySQL/TiDB 列入当前支持清单。

## 15. 缓存层

RAGFS 可选 Cache Provider 定义为：

- `memory`
- `redis`
- `mooncake`
- `yuanrong`

缓存层位于 RAGFS 和物理内容后端之间，主要减少重复远程读取和目录遍历成本。缓存丢失不应导致
权威数据丢失，因此不能把它与 Primary/Backup 内容后端混为一谈。

## 16. 快照、备份与一致性

OpenViking 同时提供三种不同层次的数据保护机制：

| 机制 | 作用 |
|---|---|
| RAGFS Multi-Write | 把在线写入同步或异步复制到 Backup |
| Git-like Snapshot | 对指定路径创建可查询、可 diff、可 restore 的版本 |
| OVPack | 生成用于迁移、导入导出和离线备份的压缩包 |

它们不是三种新的底层存储引擎：Multi-Write 和 Snapshot 最终仍使用 LocalFS/S3，OVPack 最终是文件。

VectorDB 与内容存储之间采用派生索引一致性模型：

- 新增内容通过 SemanticQueue 和 EmbeddingQueue 增量写入索引。
- 删除资源时按 URI/PathScope 删除对应向量记录。
- 移动资源时更新 URI，并刷新受影响目录的语义摘要。
- Embedding 模型配置变化时检查向量空间兼容性，必要时要求重建索引。
- RAGFS 内容是最终权威来源，VectorDB 可以重新生成。

## 17. 横切模块

### 17.1 多租户和权限

`RequestContext` 携带 account、user、role 和 actor peer 信息。Namespace 层负责 URI 可见性，
VectorDB Proxy 在每次向量查询时加入租户过滤，避免只在 HTTP 层做权限控制。

### 17.2 隐私配置

`openviking/privacy/` 提供：

- 用户级敏感配置版本管理。
- Skill 内容中的秘密提取。
- 将敏感值替换为占位符后再持久化。
- 授权读取时恢复真实值。

### 17.3 Watch 和 URI 变更协调

`openviking/resource/` 负责 Git、飞书等外部资源的定时刷新。`UriMutationCoordinator` 协调 Watch、
资源删除、移动和重建索引，避免外部刷新与人工修改同时发生。

### 17.4 Ingest

`openviking/ingest/` 从 Claude Code、Codex、Cursor、OpenCode、OpenClaw、Hermes 等 Agent 的本地
会话存储中读取增量消息，并写入 OpenViking Session。SQLite CursorStore 保证增量位置、待提交状态
和崩溃恢复。

### 17.5 观测性

- `openviking/metrics/`：指标采集和 `/metrics` 输出。
- `openviking/telemetry/`：单次操作阶段、耗时、等待队列和模型调用状态。
- `openviking/observability/`：HTTP 中间件、日志 Trace 关联、Usage/Audit。
- `openviking/usage_reporter/`：上下文和 Skill 使用结果反馈。

## 18. 源码与官方架构图的主要差异

| 官方描述 | 0.4.15 源码中的实际情况 |
|---|---|
| AGFS 内容存储 | 已重写为 Rust RAGFS，并通过 Python Binding 进程内运行 |
| Service 包含基础七个服务 | 新增资源记忆关联、Agent Evolution、Watch、Task、Privacy 等服务 |
| 向量库支持 local/http/volcengine | 当前还支持 cuVS、私有 VikingDB 和自定义 Adapter |
| 向量库不存文件内容 | VikingDB 模式会保存最多 1 MiB 全文副本用于服务端 grep，但仍不是内容真源 |
| Compressor 是压缩和去重 | 实际包含工作记忆、Schema 提取、ReAct、Patch Merge、Peer 隔离和经验学习 |
| 添加资源后生成语义索引 | 当前由持久 AddResource、Semantic、Embedding 多级队列驱动，可在重启后恢复 |
| 检索返回相关上下文 | 当前还包含 Token Budget、分类配额、跨轮去重和 Rewrite 的 Context Assembler |

## 19. 开源范围

项目许可证声明见 [`pyproject.toml`](../../../pyproject.toml) 和根目录
[`LICENSE`](../../../LICENSE)：

- OpenViking Python/C++ 主体：AGPL-3.0。
- RAGFS Rust 实现：Apache-2.0，见
  [`crates/ragfs/Cargo.toml`](../../../crates/ragfs/Cargo.toml)。
- Rust CLI、TypeScript SDK：Apache-2.0。
- LevelDB：BSD-3-Clause。
- SQLite：Public Domain。
- cuVS、Mooncake、元融 DataSystem：Apache-2.0。
- Redis：取决于版本。
- VikingDB Adapter：属于 OpenViking 开源代码；VikingDB 服务端不在本仓库开源范围内。

第三方项目的官方许可信息：

- [SQLite Copyright](https://www.sqlite.org/copyright.html)
- [Redis Licenses](https://redis.io/legal/licenses/)
- [LevelDB](https://github.com/google/leveldb)
- [NVIDIA cuVS](https://github.com/rapidsai/cuvs)
- [Mooncake](https://github.com/kvcache-ai/Mooncake)
- [openYuanRong DataSystem](https://github.com/openyuanrong/datasystem)

## 20. 最终定位

从源码实现看，OpenViking 不是简单地在向量数据库上包装一层文件 API，而是由以下几部分组成的
上下文数据库：

```text
RAGFS
  = 权威内容、会话、记忆、技能、任务和隐私状态

QueueFS
  = 可恢复的资源导入、语义生成、向量化和会话提交任务

VectorDB
  = 可重建的 Dense/Sparse/Scalar/FullText 检索索引

Session + Compressor V3
  = 从对话到工作记忆、长期记忆和 Agent 经验的转换系统

Context Assembler
  = 从检索结果到可注入 Agent Prompt 上下文的预算和装配系统

Snapshot / Multi-Write / OVPack
  = 在线副本、版本管理、迁移和灾备能力
```

这比“AGFS + 向量库”的双层架构图更接近 OpenViking 0.4.15 的完整实现。

进一步的函数级热点、复杂度模型、容量计算、Profiling 方法和仓库现有 Benchmark 清单，见
[`OpenViking 0.4.15 性能分析与 Benchmark 方案`](./openviking-performance-analysis-plan.md)。
