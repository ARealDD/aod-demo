# Design

## Context

见 proposal.md — Why。现有权限见 `demo/scenario-design.md` 4.2 节；配对基准的运行方式见 `demo/scenario/bench/README.md`。相关规格（data-grant）：单元格遮蔽、签名简化（所有 Grant 都覆盖的列不包装）、条件改写回原列（OPT，限 strict 且 leakproof 的运算符）、判别函数 `is_column_authorized`。

## Goals / Non-Goals

**Goals:**

- 演示中出现真正的单元格级权限，有可讲述的业务依据；
- 量化遮蔽带来的各类开销，并能区分“机制本身”与“规划器能否优化”；
- 把实验中发现的 NL2SQL 写法问题（排序时遮蔽行在前）写进文档。

**Non-Goals:**

- 不改内核；条件改写覆盖范围的扩展（如 `LIKE`、`IS NULL`）只记录为发现；
- 新角色的谓词不引用 claim，避免与“claim 谓词失去并行”的效应混在一起（那部分已由上一个变更测过）；
- 不做并发压测。

## Decisions

### D1：三个新角色与 Grant

| 主体（`sub`） | 数据角色 | 表 | Grant | 结果 |
|---|---|---|---|---|
| 星联网优（`v10001`，外包公司） | `dr_netopt` | `usage_event` | `netopt_data`：`SELECT (id, subscription_id, org_id, event_time, event_type, bytes, cell_id) WHERE (event_type = '数据')`<br>`netopt_voice`：`SELECT (id, subscription_id, org_id, event_time, event_type, duration_sec) WHERE (event_type = '语音')` | 短信事件不可见；`bytes`、`cell_id` 只在数据事件上可读，`duration_sec` 只在语音事件上可读；`peer_number`、`owner_employee_id` 始终不可读 |
| 孙婷（`q10001`，投诉质检） | `dr_qa` | `ticket` | `qa_ticket`：`SELECT (id, org_id, category, priority, status)`<br>`qa_complaint`：`SELECT (customer_id, content, opened_at, closed_at) WHERE (category = '服务')` | 全部工单可见；内容、客户与时间只在服务类（投诉）工单上可读 |
| 郑洁（`a10001`，区域稽核） | `dr_audit` | `customer` | `audit_customer`：`SELECT (id, name, city, org_id, value_tier, status)`<br>`audit_customer_phone`：`SELECT (phone) WHERE (status = '在网')` | 电话只在在网客户上可读 |
| | | `bill` | `audit_bill`：`SELECT (id, subscription_id, org_id, period, status)`<br>`audit_bill_o01`、`audit_bill_o02`、`audit_bill_o03`：`SELECT (amount, paid_amount) WHERE (org_id IN (该市 4 个网格))` | 全省账单可见；金额只在江海、海州、临港三市可读（稽核按城市逐个开放） |

业务依据：外包方只拿到与本类业务相关的字段；质检只抽查投诉工单的处理时效；稽核范围按城市逐个开放，金额按城市逐条授权。

令牌：三人作为最终用户令牌提交（与现有人员一致），`identities.txt` 中只含 `sub`、`name`、`roles`。新角色没有 claim 谓词，纳入清单不变。

数据角色由 8 个增至 11 个，Grant 由 46 条增至 56 条。

### D2：令牌并入现有清单

在 `identity/identities.txt` 追加三行，用构建目录中的 `identity_test issue identities.txt .` 重新签发。工具每次生成新的 RSA 密钥，`jwks.json` 与全部令牌都会变化，一并提交。签发方登记的公钥文件路径不变，`permissions.sql` 不需要改签发方部分；已经执行过 `permissions.sql` 的库，服务端在 `kid` 未命中或 `jwks_ttl` 到期时重读新文件。

### D3：问题库 Q13–Q15

| # | 主体 | 演示点 |
|---|---|---|
| Q13 | 星联网优 | 按事件类型计数（短信 0 行）；流量最高的小区；`sum(duration_sec)` 只来自语音事件；对端号码为 NULL |
| Q14 | 孙婷 | 各类工单数与 `is_column_authorized(content)` 为真的数量；“最近 5 条投诉”的两种写法：`ORDER BY opened_at DESC` 返回 5 条时间为 NULL 的非投诉工单，`DESC NULLS LAST` 才是想要的结果 |
| Q15 | 郑洁 | 各城市账单数与金额合计：三市有金额，另外三市金额为 NULL、但账单数照常计入；在网与非在网客户的电话可读比例 |

### D4：遮蔽基准 M1–M6

每项三条查询，结果对照与计时方式沿用 `bench_identity.sh`：

- **原始**（`mN_raw.sql`）：表属主执行同一条 SQL，不遮蔽。结果与带令牌不同，只用来看“受保护与否”的总差；
- **手写等价**（`mN_hand.sql`）：表属主自己写出行过滤与 `CASE`，结果与带令牌相同。拿它与带令牌比，能区分“遮蔽机制本身的开销”与“内核改写带来的计划差异”；
- **带令牌**（`mN_token.sql`）：以新角色的令牌执行同一条 SQL。

| 编号 | 角色 | 测什么 | 查询 |
|---|---|---|---|
| M1a | `dr_netopt` | 只有行过滤 | `SELECT count(*) FROM usage_event` |
| M1b | `dr_netopt` | 1 个遮蔽列 | `SELECT sum(bytes) FROM usage_event` |
| M1c | `dr_netopt` | 3 个遮蔽列 | `SELECT sum(bytes), sum(duration_sec), count(cell_id) FROM usage_event` |
| M2a / M2b / M2c | `dr_audit` | 遮蔽条件由 1 / 3 / 6 条 Grant 的谓词 OR 组成 | `SELECT sum(amount) FROM bill` |
| M3a | `dr_audit` | 非 leakproof：`LIKE` 前缀 | `SELECT count(*) FROM customer WHERE phone LIKE '138001%'` |
| M3b | `dr_audit` | 非 leakproof：`IS NULL` | `SELECT count(*) FROM customer WHERE phone IS NULL` |
| M4a | `dr_audit` | leakproof：等值 | `SELECT count(*) FROM customer WHERE phone = '<一个存在的号码>'` |
| M4b | `dr_qa` | leakproof：范围 | `SELECT count(*) FROM ticket WHERE opened_at >= '2025-11-25'` |
| M5 | `dr_qa` | 排序取前 N | `SELECT id, opened_at FROM ticket ORDER BY opened_at DESC NULLS LAST LIMIT 10` |
| M6a | `dr_qa` | 判别函数在 WHERE | `SELECT count(*) FROM ticket WHERE is_column_authorized(content)` |
| M6b | `dr_qa` | 判别函数在 SELECT | `SELECT count(*) FILTER (WHERE a) FROM (SELECT is_column_authorized(content) AS a FROM ticket) t` |

M5 的原始一侧写 `ORDER BY opened_at DESC LIMIT 10`（能走 `ticket_opened_idx` 反向扫描），与带令牌一侧必须写的 `NULLS LAST` 不同，这正是要展示的代价。

M6 的“原始”一侧没有判别函数可用（无上下文时恒为真），用 `WHERE true` 代替，只作参照。

### D5：M2 的谓词条数通过临时增减 Grant 实现

`dr_audit` 在 `bill` 上的永久配置是 3 条城市 Grant。M2a（1 条）、M2c（6 条）由脚本以表属主身份临时删除或增加城市 Grant，测完恢复为 3 条：

- 每个变体可以带一个 `mN_pre.sql`，在测量前以表属主执行；
- 脚本结束时（包括中途失败）执行 `masking_post.sql`，恢复永久配置；
- Grant 变化会让缓存计划在下次使用时重新改写，不需要额外处理。

每个变体的“手写等价”写出对应条数的 `CASE WHEN org_id IN (…) OR … THEN amount END`。

**备选（否决）**：为 1、3、6 条各建一个永久角色。否决理由：在演示里增加三个只为基准存在、没有业务含义的角色。

### D6：运行脚本扩展为两套

`bench_identity.sh` 增加第三个参数，选择套件：`pairs`（现有 P1–P6，默认）或 `masking`（M1–M6）。配对与令牌主体的对应表按套件区分；`masking` 套件输出三列耗时（原始 / 手写等价 / 带令牌）与两个比值（带令牌 / 原始、带令牌 / 手写等价），结果一致性核对的是“手写等价”与“带令牌”。M1、M2 默认重复 30 次，其余 10 次，可以用参数覆盖。

## Risks / Trade-offs

- [重新签发后旧令牌全部失效] → 只影响演示；提交时三个身份文件一起更新，README 写明。
- [M2 中途失败时稽核的 Grant 处于临时状态] → `trap` 保证执行 `masking_post.sql`；`permissions.sql` 重跑也能恢复。
- [单元格级 CPU 开销小，测量波动大] → M1、M2 重复 30 次；报告平均值与标准差，差异小于一个标准差时写“测不出差异”，不做过度解读。
- [`dr_audit` 的城市金额 Grant 使用常量列表，与身份模型推荐的 claim 写法不同] → 这是有意的：本变更要隔离遮蔽开销；文档说明这是为了测量，claim 写法见区域经理。
