# [CLAUDE.md](http://CLAUDE.md)

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## 项目概览

GenDesk：内部图片生产工具。Tauri 2 桌面应用，单实例、纯本地（SQLite + 本地文件），无服务端。
前端 React 19 + Zustand + Vite（`src/`），后端 Rust（`src-tauri/src/`），二者只经
tauri-specta 生成的类型化 IPC 通信。仅支持 Windows 10/11 x64 与 macOS 12+ Apple Silicon。

三条流水线：**生图**（Agent 经 `gendesk submit` 投单 → 批量生成 → 人工审图 → **按产品、款式、需求归档**；
外部已生成的图经 `gendesk import` 直接进待验收，同一套审图与归档）·
**图生视频 v2v**（验收图 → Agent 经 `gendesk v2v` 改写提示词 → 即梦 CLI 提交 → 轮询落盘 → 交付）·
**审稿后自动化**（可选：自动转实况图、自动导入 Poster）。

**外部入口只有 Agent CLI**：`control.rs` 在 127.0.0.1 随机端口 + 每次启动的令牌上收 `gendesk` 的请求，
连接信息写 `~/GenDesk交接/连接.json`。应用**不监听、不扫描任何目录**，也没有启动补扫。
主成品出口由 `library.rs` 统一管理，按产品、款式、需求组织；不以一次验收或运行批次建成品目录。

**审稿后自动化**（设置页同名分区）：两个开关都默认关闭，打开后**不弹窗、不确认**。
`live_photo.rs` 用内置 Swift 助手 `gendesk-live`（`src-tauri/live-photo/`，build.rs 在 macOS 上编译成
externalBin，素材在 `resources/live-photo/`）把通过的图转成 JPG + MOV。`poster/` 把每次通过登记成
一个批次，按 `(sku, style)` → 已保存绑定 → 20 款名单（含 `2027明星日历` + `姓名款`）解析 Poster 商品 ID，
解析不出整批停在「需处理」；商品内的库位（封面库 / 同名图片类型 / 未分类）按归属的 `posterType` 或需求名
由 `poster::slot` 在交付时解析；开启时 `gendesk submit` 收录前用同一规则检查（`PosterGate`：款式与显式
posterType），对不上转 hold 不生图，`gendesk poster bind / backfill` 绑定与补导历史成品。两项都开时批次等实况配对落盘再连同视频导入（0050）。同一提交 × 款式 × 需求的通过图等这一组审完组成一条 Poster 图文（`import-image-sets` 带图，先预览再落库，0055）；生图与外部成图清单可用显式 `posterBatch` 跨提交组图，最后一份收录与收齐状态同事务（0056）。封面图与组成之后才通过的图照旧散进图片库。只调用 Poster 通用 `export-image-products` /
`import-images` / `import-image-sets` CLI，不写对方 SQLite。见 `docs/Poster图片接入.md`。

## 常用命令

前置：Node ≥ 22 · pnpm 9.15（`packageManager` 已锁）· Rust stable。

| 目的                    | 命令                                                                         |
| --------------------- | -------------------------------------------------------------------------- |
| 启动双端开发                | `pnpm tauri dev`                                                           |
| Agent 投单（CLI 测试）  | `pnpm gendesk submit --manifest <清单.json>` · `pnpm test:cli`；见 `docs/命令行生图接入.md` |
| **全门禁（合并或发布前跑一次）**  | `pnpm check`                                                               |
| 前端类型检查 / 单测 / lint 修复 | `pnpm typecheck` · `pnpm test` · `pnpm lint:fix`                           |
| 架构铁律检查                | `pnpm guardrails`                                                          |
| Rust 测试 / 静态检查        | `cd src-tauri && cargo test` · `cargo clippy --all-targets -- -D warnings` |
| **重新生成 IPC 绑定**       | `cd src-tauri && cargo test --lib export_bindings`                         |
| 压测（dispatcher）        | `cd src-tauri && cargo test --release -- --ignored`                        |
| 安装 pre-commit         | `pnpm dlx lefthook install`                                                |

**跑单个测试**（迭代时别整套跑）：

```bash
cd src-tauri && cargo test --lib refs_insert_list -- --exact --nocapture
```

按模块过滤用子串匹配无需 `--exact`：`cargo test --lib poster::`。
前端：`pnpm vitest run src/routes.test.ts`。

**本机 shell 陷阱**：非交互 shell 里 `cd <repo> && <node/pnpm 命令>` 会被 fnm 的 use-on-cd
钩子打断（`We can't find the necessary environment variables to replace the Node version`），
**报错来自 cd 而非命令本身**。用 `pnpm --dir <repo> <cmd>` 与
`cargo <cmd> --manifest-path <repo>/src-tauri/Cargo.toml` 绕开，别去改 shell 配置。

## 架构地图

### 后端（`src-tauri/src/`）

| 模块           | 职责                                                                                                                                                      |
| ------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `lib.rs`     | **命令/事件的唯一登记点**（`specta_builder()`）+ 启动装配。加命令必改这里。                                                                                                      |
| `state.rs`   | `AppState`：DB 池 · 密钥存储 · 数据目录 · 引擎。业务真相的持有者。                                                                                                            |
| `commands/`  | IPC 命令层（薄）：校验入参 → 调 repo/引擎 → 组视图结构体。按域分文件。                                                                                                             |
| `db/`        | `migrations/` forward-only + `repo/` 薄 SQL 封装。**业务规则不在 repo**。                                                                                          |
| `engine/`    | 任务引擎：`dispatcher`(单循环 + per-Key Semaphore) · `status`(7 态机) · `classify`(错误六类) · `progress`(伪进度) · `recovery` · `events`(EventSink 抽象，故引擎可脱离 Tauri 测试)。 |
| `provider/`  | 生图 Provider 抽象；唯一实现 `openai`（`POST {base}/images/edits`）+ `sanitize`(元数据/C2PA 剥离)。                                                                      |
| `control.rs` | Agent CLI 控制通道（协议 2）：`hello` · `intake.submit/confirm/retry/status` · `overview` · `v2v.pending/rewrite` · `library.*`（参考图库）· `poster.*`（归属查询、绑定、补导）。外部唯一入口。 |
| `v2v/`       | 图生视频（状态全在库内）：`dreamina`(即梦 CLI 封装) · `rewrite`(待改写队列与写回) · `runner`(提交/轮询/幽灵判定) · `autofill`(常驻待发队列) · `activity`(执行日志)。 |
| `intake/`    | 工单收录：`mod`(工单.json 结构 + 全量校验 + 参数归一化) · `preflight`(只读预检，供 `validate-intake`) · `ingest`(收录 + 去重 + 移档 + 检查点恢复)。 |
| `library.rs` | 作品目录规则（产品/款式/需求）；`library/maintenance` 是显式离线整理命令。 |
| `ref_library.rs` | 参考图库（0051/0053）：款式 × 分类存图、按分类冷却并沿 `COOLDOWN_LADDER` 降级的随机抽图（`choose_detailed`）、收录时抽图记账（`draw_for_job`）、素材包抽取与导出（`draw_pack`）。 |
| `poster/`    | Poster 自动导入：设置 · 商品解析与绑定 · `slot`(封面/图片类型/未分类库位) · 批次台账 · `client`(Poster CLI) · `storage`(成品引用/兜底副本)。 |
| `live_photo.rs` | 实况图队列：调用内置 `gendesk-live`，配对完成回填 Poster 批次。 |
| `secrets.rs` | API Key 本地加密文件存储（XChaCha20-Poly1305）。                                                                                                                   |
| `files/`     | 数据目录 · 缩略图 · 命名 · 废纸篓文件搬运。`ids/` 号池，`importer/` txt 解析。                                                                                                 |

`purpose.rs` 是受控取值的单点定义，在**命令边界**强制校验而不只靠 UI 给选择器——命令是公开边界，
放进自由字符串就会有三种拼法同时进库。

### 前端（`src/`）

`features/<页面>/` 一页一文件（普遍 600–1900 行，就地展开而非过度拆组件）·
`routes.tsx` 是**路由/侧栏/⌘K/快捷键的单一来源** · `stores/` Zustand 只做事件镜像与 UI 态 ·
`lib/ipc/` 唯一 IPC 出入口 · `styles/globals.css` 唯一 token 来源。

`shortcut: number | null` —— 现用 ⌘1–4、⌘7、⌘8。**不为新页重排既有数字**（会把肌肉记忆一次性作废）；
⌘5、⌘6、⌘9、⌘0 属于已移除的页面，**留空不复用**。

### 一条生图请求的完整链路（改生成相关代码前先读懂这条）

```
gendesk submit（打包 + 写 READY）→ control: intake.submit → intake::plan（全量校验）→ ingest::apply
  → commit_preview（提示词落库，带 item_name/sku/style/purpose）+ 参考图入库
  → engine::create_batch_from_specs（同事务：已配好对的任务 + batch_refs + 归档）
  → Scheduler 循环取 q 态 → per-Key Semaphore 限并发 → provider.generate(multipart)
  → 落盘 results/ + 缩略图 → 状态迁移 rev（待验收）
  → EventSink 推 task://status-changed · task://progress · batch://summary（250ms 节流）
  → stores/engine 镜像 → 任务页/导航徽章
  → accept_tasks：发 UID → 按内容归属拷进成品目录 → 写作品及归属快照 → 内部作品记录
    → （开关打开时）实况队列 + Poster 批次，审稿结束即后台导入

生成页手动建批走 `commands::batches::create_batch` → `engine::create_batch`
（挂靠模型：参考图 × 挂靠组的全部提示词），与上面那条共用同一段建批尾巴。
```

## 架构铁律（均有机器检查）

1. **业务真相只在 Rust**：任务状态、编号发放、文件操作、DB 读写全部经 Rust 命令；
   前端不持有可变业务状态。
2. **单写者事务**：所有状态迁移由调度器串行提交；配合 single-instance 禁双开。
3. **前端只经 `src/lib/ipc/` 出入** → guardrails 检查 `invoke(`/`listen(` 仅限该目录。
4. **事件驱动不轮询**，250ms 节流。唯一例外是即梦 CLI（它没有任何推送机制，见下文）。
5. **token 只从 `globals.css` 取** → guardrails 检查 `oklch(` 仅限该文件；
   `classnames.test.ts` 另检查**用到的 class / `var(--x)` 必须真的存在**、
   **定义了的 class 必须有人用**、**不写 Tailwind 工具类**（本仓库全用自定义类）。

## IPC 约定

外部 Agent 只用 `scripts/gendesk.mjs`（安装为 `~/.local/bin/gendesk`），不直接读写 SQLite 或交接目录。完整外部契约只维护在 `docs/命令行生图接入.md`；CLI / 应用 0.38.0，控制协议 2，工单 version=1。CLI 打包工单到 `~/GenDesk交接/生图/收件/<jobId>/`、最后写 READY，再经控制通道 `intake.submit` 请求收录；**收录在这次调用里完成**并返回台账行（done / hold / error）。hold 由 Agent 在用户同意后 `gendesk confirm`，失败用 `gendesk retry`（0048 检查点只补缺失步骤）。应用未运行时 CLI 以 `open -g -a … --args --background` 后台启动。`validate` 经应用二进制 `validate-intake` 只读入口复用 Rust 解析/参数/归属/图片解码，不启动 AppState 或打开数据库。CLI 测试用假控制通道，`GENDESK_LAUNCH=0` 关掉自动启动。

工单条目支持 `ref` 单图或 `refs` 有序多图（二选一，上限 16）。主商品仍是首图；Rust 将整组 ID 写入任务 `params_json.referenceImageIds` 本地字段并登记全部 `batch_refs`，调度器严格恢复整组附件顺序。单图 multipart 沿用 `image`，多图使用有序 `image[]`；图片不会因多附件拆成多任务。CLI 只认协议 2，不再逐项检查能力位。

- `src/lib/ipc/bindings.ts` 由 **tauri-specta 自动生成，禁手改**。改动命令/事件后须在
  `lib.rs` 的 `specta_builder()` 登记 → `cargo test --lib export_bindings` 重新生成 →
  **先 `git add` 再跑 `pnpm check`**（门禁第 8 步用 `git diff --exit-code` 校验同步）。
- 前端只 import `@/lib/ipc`，不直接用 Tauri API 做业务调用。
- 载荷字段 camelCase 由 specta 序列化配置统一保证，不手写 TS 类型。

## 错误处理与视觉

- 统一 `thiserror`（`error.rs`）经 IPC 序列化给前端。业务错误六类：
  Timeout / RateLimited / ContentPolicy / Auth / Interrupted / Other（`engine/classify.rs`；
  Interrupted 是引擎内部态，不来自 provider）。
- **非测试代码禁 `unwrap` / `expect` / `panic`**（Cargo `[lints.clippy]` deny），
  另有 `unsafe_code = "forbid"`。测试内须以带说明注释的 `#[allow(...)]` 局部放开。
- 前端错误经 `reportFrontendError` → `log_frontend_error` 汇入 tracing；guardrails 禁 `console.log`。
- **打包应用没有终端**：启动期致命错误必须弹原生对话框（rfd；初始化失败走带「检查更新」的
  `startup_rescue`，窗口都建不起来时走 `fatal_dialog`），否则表现只是「双击图标 dock 弹一下就没了」。
- **7 态 → 5 视觉组**：`q`=灰 · `run`+`retry`=蓝(spinner) · `fail`=红 · `rev`(待验收)=琥珀 ·
  `pass`=绿 / `rej`=灰。（枚举与 0001 的 CHECK 都是 7 个，早期文档里的「八态」是笔误。）

## 领域词汇

望文生义会出错的那些。

**生图** — **条目(item)**：工单 v2 的交付单位，**一个条目 = 一条提示词 = 一个任务 = 一张图
= 一个文件名主干**；`items[].name` 即身份 · **挂靠**：生成页那条路径上「每张参考图指定一个
提示词组」，任务数 = Σ(参考图 × 其挂靠组提示词数)，非笛卡尔积；工单侧则是**条目级**配对
（`engine::TaskSpec`），一条词配一张图，没有可展开的乘法 · **归档(archived\_at)**：只决定
生成页选择器是否默认列出，**与删除无关** ·
**批次退休**：任务全落 pass/rej 且无本批结果滞留废纸篓时物理删批次与本批提示词（提示词是
消耗品），故下游必须先存快照（`accepted_works` 的 `prompt_code`/`group_name`/`item_name`/
`uid`/`sku_code`/`style`/`purpose`），编号**不回收** ·
**临时分组(is\_temp)**：导入 txt 产生，任一提示词首次验收通过则整组转正式 ·
**临时上传(ephemeral)**：生成页上传的参考图，仍是 ref\_images 行但选择器与去重基准都不含它
（`list_ref_images(include_ephemeral)` 单点控制）；工单收录的参考图不是临时的 · **用途(purpose)**：工单里**整单级**
声明，跟着提示词落到 `prompts.purpose` → `accepted_works.purpose`（0045 起不再走
`tag_bindings`），是筛选默认值**不是门禁**；库内写中文标签、跨程序写短码 `i2v`，互转只在
`purpose::code_of` 与 `intake::normalize_purpose` 这一对里 · **号池**：编号递增发放回收优先，
与业务写同事务 · **UID**：验收通过那一刻发的 4 位 `[a-z0-9]`，全局唯一、**不回收**，
台账 `issued_names` 只增不删且不设外键（作品删了、文件早交付出去了，台账仍要答得出
「这个号发过」）；交付文件名 = `YYYY-MM-DD_内容名称_稳定身份.扩展名`，原语义名由 skill 给并存档，最终路径按 `library.rs` 规范化，稳定身份防覆盖 ·
**废纸篓**：暂存不物理删，**可还原回原位**（作品是唯一「删除即真删行」的实体，故
`trash_items.payload_json` 存整行快照，还原连 id 一起写回）· **伪进度**：生图 API 无真实进度。

**v2v** — **clip**：一张验收图的**一次**视频尝试，七态与 `tasks.status` 同构，`UNIQUE(work_id)`
故重跑是就地 `attempt+1` 不新增行 · **改写往返**：Agent `gendesk v2v pending` 取按组的条目
（`W{work_id}` + 缩略图 + 可变部分），写好后 `gendesk v2v rewrite --file` 写回，`id` 原样回传 ·
**skill 边界**：只改写提示词，**不调 dreamina** ·
**幽灵单**：即梦给了 submit\_id 但 `queue_idx` 与 `credit_count` 双双缺席、从未计费——与超时
**处置相反**（超时「已扣费 → 继续等待」，幽灵「没扣费 → 直接重跑」），结论由 Rust 下发
（`clip_looks_phantom`），前端不得手抄判据 · **本地队列 vs 即梦队列**：两个位次**绝不混成一个
数字**（本地第 3 vs 即梦第 4485），且本地位次**按通道各排各的** · **通道(channel)**：一个
`model_version` = 即梦一条独立的队（`dreamina_matrix_queue_name`）。条目的通道 =
`COALESCE(自带型号, 设置默认)`，单点 `runner::channel_of` 与 `repo::CHANNEL_OF`，两边分叉就会
数着 A 通道的空位往 B 发单；简写单点 `dreamina::short_label` 随 `ModelInfo.label` 下发，
前端不自己 `replace(/^seedance/)` · **封面**：clip 自己的文件副本，绝不指向
`accepted_works.thumb_path`（清废纸篓会物理删 file\_paths）· **交付**：验收通过即**拷贝**（不移动）
成片到 `成品/生成视频/产品/款式/需求/`，拷贝失败**不回滚验收**，故 `undelivered` 是合法状态兼侧栏徽章。

**intake** — **工单**：一个目录 = 一次投单，`工单.json` + `prompts/{name}.txt` +
`refs/` + **最后写的 READY.txt**（没有它 `intake.submit` 拒收，CLI 可能还没写完）·
**正文里零元信息**：旧格式的组头键只在该组第一条正文之前生效，而正文是长叙事，
「比例：3:4 的竖构图」这种开头会被当元信息吃掉且不报错——新格式把元信息全放进 JSON，
这个风险从结构上消失 · **挂靠不猜**：每条必填 `ref` 或有序 `refs`（二选一，1～16 张），且必须真的存在 ·
**一一对应**：`prompts/` 与 `items` 多一个少一个都拒单（少跑一张图是不报错的失败）·
**version 必须为 1**：不认识的版本按 1 读会得到「看起来成功了的错误结果」，而这条链路每错
一次都花钱 · **一份工单 = 一个 run**：参数下沉到 `tasks.params_json`（0045），不再决定切分；
读取单点 `dispatcher::task_params`，任务级优先、批次级兜底 ·
**job\_id 去重**：收录恰好一次，磁盘标记不可靠而重复收录 = 重复花钱；记账与空检查点同事务、在**动手之前**，阶段进度与对应写入同事务；恢复保留原行和身份 ·
**外部成图导入（`mode=import`）**：整单级，每条 `result` 指向包内 `results/` 的成图；与生图单共用 plan/检查点/建批，只在建批事务里把任务直接置 `rev`（成图事务外先落草稿位置，经 `openai::deliver` 同口径处理），调度器只取已提交的 q 态故不会调接口。指纹只在导入单多 `mode`/`results` 两项，生图单内容身份不变。不受张数阈值限制，Poster 检查照旧；参考图不许按分类随机抽。旧应用不认 mode 会当生图单，故 CLI 先查 `external-results` 能力与预检回显 `mode` ·
**阈值(默认 100 张)**：超了转 `hold` **什么都不导入**，由 Agent 向用户说明后 `gendesk confirm`；开启 Poster 自动导入时款式对不上商品、或显式 posterType 对不上 Poster 图片类型同样转 `hold`（读不到 Poster 不拦），确认同时放行两项 ·
**归一化只改拼法不改取值**（`jpg→jpeg` 是拼法；边长非 16 倍数是取值 → **拒单**，
静默改值正是「我明明写了 9:16 却不生效」的成因）· **写路径只有一条**：提示词走
`commands::prompts::{build_preview_from_parsed, commit_preview}`，参考图走
`commands::refs::ingest_one`，与手动导入同一套前缀分配/用途判定/缩略图口径 ·
**失败回执必须写明已导入到哪一步**（这串动作没有一步能整体回滚，谎称「没有导入任何东西」
会让人点重试拿到第二份提示词）· 投单 skill 装在用户级 `~/.claude/skills/`（仓库内
`.claude/skills/gendesk-intake/` 是源，改完要同步过去）；字段表只链接主规范，不在 skill 副本里重复维护。

**参考图库（0051）** — 图片文件仍是一行 `ref_images`（任务外键父表），`ref_library_images` 只加款式、分类、启停、移出与最近使用；收录直接复用那一行不复制文件，**图库导入映射原图不拷贝（0054 `ref_images.linked`）**：`file_path` 是用户自己的文件，应用只读——不移动、不删除、不在它旁边写东西（缩略图与上传副本一律写数据目录，`repair_orientation` 同理）；删旧副本只经 `drop_library_copy` 且路径必须在 `refs/library/` 内，从数据目录导入直接拒；旧副本在用户重新导入原图时 `relink` 改指向并删副本。导入是并发准备 + 按输入顺序逐张写库（编号顺序影响同条件抽图，不能乱）。生成页选择器（`list_active`）把它们排除。工单 `ref`/`refs` 的对象项是图库引用，`intake::RefSlot` 区分包内文件与图库位置，`PlannedItem.ref_paths` 只含包内文件。抽图发生在导入提示词**之前**、与检查点同事务记账（`ref_library_usage`），检查点 `library` 存抽中结果，重试原样沿用；内容指纹对纯文件单与旧版逐字节相同。移出只置 `deleted_at`，排队任务仍可能用着文件。冷却不够时按阶梯降级（0053 起台账记实际冷却天数），原文件丢失的图自动屏蔽。素材包导出即记账（台账 job_id = packId），导出的是上传副本口径的文件。

**作品目录（用户 2026-11-05）** — 通用工具，不绑定日历或任何产品项目。统一根目录可配置；成品按 `成品/生成图片或生成视频/产品/款式/需求/`，缺少产品或款式省略层级，同需求跨生成、验收、尝试持续归并。日期只进文件名，运行批次只在内部台账。任务 params_json.organization → 作品 organization_json → 视频独立 organization_json，父图删除不丢视频归属。新工单可用顶层或条目 organization；旧工单不从图片名猜归属。图片通过时从用户草稿移到内部恢复快照，外部只有一份成品，Poster 直接引用。已有文件只经显式离线维护命令备份、预演、重绑后整理。见 `docs/作品目录整理.md`。

## 高代价陷阱（改代码前必读）

实测得出、代价不对称、且从代码结构上看不出来的事实。

**生图参数** — 进 multipart 的生成参数（`provider::GenParams`）：`aspect_ratio` / `size` /
`output_format` / `quality`，外加恒定 `n=1`。新任务默认 `quality=high`；旧任务快照缺少此键仍沿用旧语义。**画幅两个字段都要发**：实测单发 `aspectRatio: "9:16"` 回来
整批是 1024×1024 正方形，单发 `size: "1080x1920"` 则整批 400（边长非 16 倍数）；配套值单点
`provider::RATIO_SIZES`（同时满足「正好是该比例」与「两边都是 16 的倍数」）。**回来的像素不由
我们定**（发 `1088*1920` 上游给 941×1672），这些值是**比例的载体**不是交付分辨率。
**一条提示词 = 一个任务 = 一张图**，不是发 `n=k`（一次响应里 k 张只有一张能落进当前任务，
其余照样计费）。抽卡（同一条词跑 k 次）已下线，`tasks.draw_index` / `batches.draws` 是不读不写的废弃列。

**并发认领** — 三处窗口，代价都是钱。`claim_ready`（ready → run + 检查 `rows_affected`）
必须在提交**之前**，`UNIQUE(work_id)` 拦不住双提交（自始至终只有一行，第二次只是覆盖
submit\_id）。`mark_running` 带 `AND status = ?` 谓词并返回是否认领成功，0 行不 spawn worker；
谓词用调用方读到的**状态原文**而非写死 `'q'`（重试任务走 `retry → run`）。
单 Key 并发上限单点 `db::repo::api_keys::MAX_CONCURRENCY`，写入侧与引擎 Semaphore 容量
都必须引用它（分叉过一次，症状是设置页与 DB 都显示 50、只有真正跑的信号量是 10）。
人工恢复失败任务会重置本轮 `retry_count` 与 Key 失败退避，并且只解除**自动熔断**造成的暂停；
用户手工暂停绝不越过。并发失败按波次合并冷却，不能把同一波 250 个 5xx 算成 250 轮指数退避。
冷却结束先只放 1 条半开探针；成功才恢复全并发，失败则重新冷却，禁止整批重试同时回放。

**额度** — 提交成功即写 submit\_id 并置 run；顺序反了会留下认不出主人的孤儿，而恢复只能退回
重提 = 花两份钱。中断恢复**只**动无 submit\_id 的条目；回执异常也照收，判死统一交给轮询。
即梦并发上限是**逐模型通道**的，**不是账户级**（v0.24.0 那条「账户级」结论是从单通道样本上
做的过度归纳，已被推翻：撞墙那批 9 条全走 `seedance2.0fast`）。反证三条，都来自真实回体：
`query_result` 的 `queue_info.debug_info.dreamina_matrix_queue_name` 逐通道不同
（2.0fast/2.0mini/1.5pro/2.0\_vip 各一条队）· 2026-07-27 五条不同通道同时提交**全部**被收下并
计费 · 同日 18 条 `_vip` 单 90 秒内全部收下出片。故 `count_in_flight_on` / `free_slots` /
`drain_queue` / autofill **一律按通道算**，认错通道的代价是一条通道排满就把别的通道全锁死
（实测把 6 条 2.0mini 卡在了 78 条 2.0fast 后面）。单通道实测上限 2.0fast = 1，超出回
`ret=1310 ExceedConcurrencyLimit` —— 那**不是失败**（一分钱没扣），走 `requeue_after_reject`
放回本地队首且 `attempt` 退回去；`OBSERVED`（通道 → 上限）进程内自收敛**不落库**。
VIP 同规格**贵 5.5 倍**（8 vs 44
额度）且只买到不排队，故默认模型必须显式，判定单点 `dreamina::is_vip`。常驻队列 autofill 四道
闸都是机制：默认关 · 模型必须非 VIP（保存那一刻就拒）· 日额度按**提交**时刻切窗（用出片时刻
切的话，补单器能在任何一条出片之前把一天额度提交光）· 余额兜底。

**轮询（铁律 4 的唯一例外）** — 实跑确认即梦 CLI 无任何推送机制（`--poll=N` 只是把轮询搬进
子进程，进程被杀即丢）。**`list_task` 读的是本机缓存，不是服务端**：它查
`~/.dreamina_cli/tasks.db` 的 `aigc_task` 表，而那里的 `gen_status` **只有对该 submit\_id 单独跑过
`query_result` 才会写回**（实测 5 条任务在本机表里 `querying` 挂了 26 小时，逐条查完当场变
`success`，`update_time` 恰好停在查询那一刻）。所以推进状态机的是**逐条 `query_result`**，
受 `POSITION_QUERY_BUDGET`（8）限制 —— 成本是 O(min(n,8)) 个网络进程，`list_task` 翻页不走网络
可忽略；早期注释里那句「O(1)、与在跑条数脱钩」**是错的**。预算之外的条目靠 `SWEEP_CURSOR`
**轮转起点**才轮得到（固定从 id 最小那条开始的话，前 8 条一直排队就把第 9 条起永久饿死，
而那些条目已经扣过费）。有本地候补时走 60s 补位档，并优先查询每条候补通道的前方任务；
队列条数只决定“有没有候补”，100/200 条不会放大请求。无候补时含 VIP 300s / 全非 VIP 600s。
`list_task` 缺两样东西各自决定一段代码：无 `videos[].path`（出片仍要单发 `query_result --download_dir`）· 无 `queue_info`（故幽灵判定拆宽判据 `phantom_suspect` / 权威回体
`is_phantom`，**确认查询失败就这一轮不判**——问不出话 ≠ 判死）。未知 `gen_status` 判 Running
而非 Failed（判死会把已扣费正在跑的任务标死）。计费证据一律 `COALESCE` 写回，**只增不抹**。

**图片网格（验收页 / 废纸篓）** — 两页共用 `_shared/justified.ts`（齐行排版）与
`_shared/timeline.ts`（日 → 任务簇分段）。三条实测得出的约束：
**① 齐行修饰必须排在基类之后**。`.rjimg{aspect-ratio:auto}` 写在 `.rcimg{aspect-ratio:1}`
前面时后者赢（同为单类选择器，靠顺序定胜负），而这个盒子高度定死、宽度 auto ——
浏览器按 1:1 **从高度反推宽度**，得到一个与卡片宽度无关的方图（卡片 82px、图 147px），
一行七张各超一截，症状就是「图糊在一起还压到隔壁」。故 `.rjimg` 另把 `width:100%`
显式写死，宽度一旦确定 `aspect-ratio` 就不再参与计算。
**② 虚拟化的 `estimateSize` 必须是真值，且不许挂 `measureElement`**。逐行
`getBoundingClientRect` 是滚动时的强制同步布局（那就是卡顿），而它回来之前按估值摆位
—— 旧估值卡片行少算 8px、分组头少算 10px，于是相邻两行**真的叠在一起**。
所以 `.rmeta`/`.rclhead`/`.rvday`/`.trblk` 一律**定高**，TS 侧的常量与 CSS 是一对，
改一处必须改另一处。
**③ 容器宽度只能取 `contentRect.width`**（ResizeObserver），不能拿 `clientWidth` 兜底
—— 后者含左右内边距，每行会宽出一个 padding，最后一张被挤出边界。

**EXIF 方向（2026-11 实测）** — 手机竖拍照片的像素是横存的（iPhone 8064×6048 + Orientation=6），`image` 与 `jpeg-decoder` 只给原始像素。摆正只在 `files::decode::decode_scaled` 一处做，尺寸统一取 `display_dimensions`（已交换宽高）；带方向的参考图**必须**另出摆正的上传副本（`InspectedImage::needs_upload_copy`），因为副本不带 EXIF、而上游不保证认原文件的 EXIF——修复前横躺的副本被直接发去生图。原文件不改（`content_hash` 口径依赖它）。存量用 `gendesk library fix-orientation` 显式补，预览缓存靠 `PREVIEW_REVISION` 换键。

**事务粒度** — `accept_tasks` 明确**不做单事务**（与直觉相反）：拷贝无法回滚，第 150 张失败会把
前 149 条作品记录回滚掉而文件已在成品目录里；现在的顺序（先整批拷完、任一张失败就一行库都
不写）反而更接近原子。

**迁移** — `src-tauri/migrations/` **forward-only，发布后不可改**（`db/repo/mod.rs` 里「重放
0019 搬运语句」那条测试正建立在这个前提上）。废弃列一律**保留不读不写**。默认留在事务内，
只有必须 `PRAGMA foreign_keys=OFF` 的表重建才用 `-- no-transaction`。改动建议先在**真实库副本**
上跑 `foreign_key_check` + `integrity_check`。`tag_bindings` 是无外键的多态表，删分组时必须手动
清（分组 id 被复用时旧绑定会把用途安到无关的组头上）。

**启动升级保护（`db/upgrade.rs`，0052）** — 应用靠应用内更新分发到多台电脑，`db::connect` 是唯一入口：
有待应用迁移时先 `VACUUM INTO` 快照到 `database-backups/`（`YYYY-MM-DD_HHMMSS_升级前_迁移A到B.db`，
滚动留 5 份；备份失败就不升级）→ 逐条迁移（各自事务，失败的那条整体撤销）。库里有本应用不认识的迁移
（旧版本打开新库）时看 `schema_meta.reader_floor`：不高于本应用内嵌的最新迁移就忽略那些迁移照常打开，
否则拒绝。**迁移默认只做加法**（新表、带默认值的新列、新索引）；删表、删列、改名、重建表或改变已有列
含义的迁移必须在同一文件里 `UPDATE schema_meta SET value = MAX(value, <本迁移号>) WHERE key='reader_floor'`，
`breaking_migrations_raise_the_reader_floor` 测试会拦下认得出的结构性破坏，语义变化要自己判断。
启动失败的对话框（`lib.rs::startup_rescue`）带「检查更新」：绕过前端直接查更新源、下载安装并重启，
所以升级脚本有问题的那一版也能靠下一个修复版自救。0.37.0 及更早的版本没有这套判断，打开 0052 之后的库
仍会拒绝。

**dev 与打包应用共用同一个 `app_data_dir`**，而 `sqlx::migrate!` 在**编译期**内嵌迁移。`pnpm tauri dev`
会把真实库迁到最新版；要不动真实库，调试构建设 `GENDESK_DATA_DIR=<绝对路径>`。排查看日志里「数据库已就绪」
那行的 `embedded`（即 `latest_embedded_migration()`）而非 `CARGO_PKG_VERSION`。**另一条通往「dock 弹一下
就没了」的路径**：single-instance 插件在已有实例时静默 exit(0)——区分方法是看日志有没有当次的
`logging initialized`（单实例踢出发生在日志初始化之前，一个字都不留；迁移失败则必留一条 ERROR）。

## 门禁与协作

`pnpm check` 9 步（guardrails · Biome ci · tsc strict · vitest · vite build · cargo fmt ·
clippy -D warnings · cargo test 含 bindings 同步 · cargo check），与
`.github/workflows/check.yml` 互为镜像；`lefthook.yml` 是它的秒级子集，装了 pre-commit
时只做快速检查。迭代时跑受影响测试，合并或发布前在后台跑一次全门禁。CI 另有覆盖率闸门（纯逻辑 ≥ 85% 行，命令层/控制通道/外部进程封装经
`--ignore-filename-regex` 排除）与每周 `cargo audit`。

sqlx 用运行时校验查询（`query`/`query_as`），SQL 由针对临时库的 `cargo test` 集成测试覆盖
（比仅编译期检查更强），故未接入 `cargo sqlx prepare --check`。

前端测试只覆盖**派生逻辑与机械规则**（`routes.test.ts` · `stores/settings.test.ts` ·
`features/_shared/justified.ts` · `features/_shared/timeline.ts` · `features/v2v/model.ts` ·
`features/trash/model.ts` · `styles/classnames.test.ts`）——
业务真相在 Rust，测试也在 Rust，别为了补前端覆盖率去测 UI 壳。

- **快速迭代，不走 PR**：一个任务一个分支，`pnpm check` 全绿后直接在本地合入 main
  （`git switch main && git merge --no-ff <分支>`）并推送，然后删分支。main 不设保护。
  发版用 `pnpm release <X.Y.Z>`（Mac 本机打包，Windows 在 GitHub 并行打包，见 README）。
- **审查按需**：引擎、数据层、迁移这类改动，合入前建议另开**全新上下文**会话跑 `/code-review`
  （同一上下文自审会继承同样盲点）；其余改动不强制。
- **测试完整性规则**：**禁止**为让 CI 变绿而修改/删除/放宽既有测试断言。确需改动（例如某条
  断言的前提被实测推翻）须在测试注释与提交信息里写明理由。
- 发版流程与更新签名密钥见 README.md。

参考物：`docs/prototype/*.dc.html`（像素基准）· `docs/prototype/Design-Tokens.md` ·
`docs/V2-backlog.md`（含**交付前人工收尾清单**）· `docs/命令行生图接入.md` ·
`docs/提示词skill标准产出规范.md` · `docs/Poster图片接入.md`。

**版本演进史不在本文件里**，去 `git log`（提交信息与代码注释保留了实测数据与取舍理由；
早期 UX 条目编号可用 `git log --grep=E30b` 定位）。本文件只记**当前仍然成立的约束**。
