# Proposal

## Why

C1（`identity-context`）只建好了身份底座：令牌进得来、验得准、上下文建得起来。授权判定仍然完全按数据库角色进行，上下文里的数据角色集只被记录和展示。需求文档 `identity-model-requirements.md` 的 E4、E5、E10、E12、E14、E18 以及 G1 都还没有落地。

本变更把授权判定接到上下文上：Data Grant 改授给数据角色，判定只依据上下文里的角色集和 claim；同时引入一个数据库级的强制开关，让部署可以选择"所有业务表只认 Data Grant"，或者"只有打了标签的表只认上下文"。这是身份模型从"记录"变成"生效"的一步。

## What Changes

- **被授予者换成数据角色**。Data Grant 只能授给数据角色，登记时按 `pg_datarole` 解析名称；`PUBLIC` 不再支持。存量 Grant 清空，在数据角色上重新登记。
- **判定身份换成上下文**。有上下文时，按已启用角色集匹配 Grant；`session_user`、`current_user`、角色成员关系都不再参与。没有上下文时没有角色集，Data Grant 不生效。
- **两级开关，正交**：
  - 数据库级强制开关。打开后，所有业务表只认 Data Grant；关闭时，Data Grant 只作用于带 `data_grants_only` 标签的表。
  - `data_grants_only` 标签。带此标签的表只按上下文判定，账号的 `GRANT`、RLS 不再生效。
- **账号权限不再叠加**。受管表上，上下文存在时跳过账号的表权限与 RLS 检查；系统目录与系统函数例外（E18）。非表对象（函数、序列、类型等）仍按账号权限，划入兼容层专题，在已知限制中注明。
- **谓词可以读 claim**。新增 `claim_text(key)` 与 `claim_json(key)`，只读生效令牌中已纳入上下文的 claim，缺失时为 NULL。谓词的其他约束不变（无子查询、无 volatile 函数）。
- **计划缓存按内容 ID 失效**。同一 SQL 文本在不同上下文下不共用执行计划。这一条原本排在 C3，但它是本变更的正确性前提：换令牌不改变 `GetUserId()`，现有的 `dependsOnRole` 失效逻辑不会触发。
- **两个令牌的一致性（G1）**。受信签发方新增可选的应用 claim key；配置后，带两个令牌的请求要求最终用户令牌的该 claim 等于访问令牌的 `client_id`。
- **超级用户不能建立上下文**（E13 的前半条）。

## Capabilities

### New Capabilities

（无。）

### Modified Capabilities

- `data-grant`：被授予者、判定身份、开关与标签的语义、与 PG 权限和 RLS 的关系、视图与函数中的身份、计划缓存、谓词可读 claim、系统对象例外。
- `identity`：上下文与授权的关系由"不改变判定"改为"决定判定"；令牌一致性校验；claim 对谓词的可见范围；超级用户限制。

## Impact

- 系统表：`pg_datagrant.dgrole` 改指向 `pg_datarole`；`pg_trusted_issuer` 新增应用 claim；需要 initdb。存量 Grant 随系统表重建清空。
- 判定路径：`rewriteDataGrant.c`、`datagrant.c`、执行器权限检查、`plancache.c`。
- 语法与函数：`CREATE DATA GRANT … TO` 的被授予者解析；`pg_create_data_grant`；`pg_create_trusted_issuer` 参数；新增 `claim_text`、`claim_json`。
- 开关：新增数据库级参数，用 `ALTER DATABASE … SET` 配置。
- 测试：`datagrant` 回归测试要按数据角色与令牌重写；TAP 测试补 claim、开关、ACL 跳过、计划缓存的用例；演示脚本同步。
- 行为改变：`data_grants_only` 从"对受限用户附加约束"改为"只认上下文"；无上下文的连接在这类表上读不到数据。这是有意的破坏性变更，规格同步修改。
