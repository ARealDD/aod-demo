# Tasks

## 1. 系统表与登记接口

- [x] 1.1 `pg_datagrant.dgrole` 改为指向 `pg_datarole`（`BKI_LOOKUP`），更新注释与索引；提升 catversion，`pg.sh rebuild --initdb`。验证：`\d pg_datagrant` 正常；`pg_data_grants` 视图可查；initdb 通过。
- [x] 1.2 `pg_create_data_grant` 与 `CREATE DATA GRANT` 的被授予者改为在数据角色命名空间解析；数据库角色名、`PUBLIC` 报错。验证：授给数据角色成功；授给同名/异名 PG 角色与 `PUBLIC` 各报一条明确的错误，表和已有 Grant 不受影响。
- [x] 1.3 `pg_data_grants` 视图的被授予者列显示数据角色名。验证：视图输出与登记一致。
- [x] 1.4 `pg_trusted_issuer` 新增可空列 `app_claim`；`pg_create_trusted_issuer`、`pg_alter_trusted_issuer` 增加参数；`pg_trusted_issuers` 视图列出该列。验证：登记、修改、查看一致；为空时表示不校验。

## 2. 谓词读取 claim

- [x] 2.1 实现 `claim_text(key)` 与 `claim_json(key)`：只读生效令牌中纳入清单的 claim；无上下文、key 不在清单或 claim 不存在时返回 NULL；标记 `STABLE`、`PARALLEL UNSAFE`；对所有人可执行。验证：需求"谓词读取上下文 claim"的四个场景逐条通过。
- [x] 2.2 在 `pg_proc.dat` 登记两个函数并分配 OID；确认默认权限为 PUBLIC EXECUTE。验证：`\df claim_text` 正常；普通用户可调用。
- [x] 2.3 谓词中引用 claim 函数时，依赖记录包含函数 OID；函数删除受阻的行为与普通谓词一致。验证：登记含 claim 的谓词后 `pg_depend` 有对应记录。

## 3. 判定接入

- [x] 3.1 判定身份改为上下文的已启用角色集：`GetDataGrantsForUser` 按数据角色 OID 集合匹配，不再用 `has_privs_of_role`；无上下文时集合为空。验证：需求"判定身份"的四个场景。
- [x] 3.2 受管表判断：数据库强制开关打开时所有业务表受管；关闭时只有带 `data_grants_only` 的表受管。验证：需求"启用开关""数据库级强制开关"的场景。
- [x] 3.3 受管表且上下文存在时，跳过执行器的表与列 ACL 检查；未受管表、无上下文的连接保持原样。验证：需求"与 PG 表权限和 RLS 共存"的场景。
- [x] 3.4 受管表且上下文存在时，不生成 RLS 策略。验证：RLS 与 Data Grant 叠加时只有 Data Grant 生效。
- [x] 3.5 视图：上下文存在时按上下文改写，跳过视图本身的 SELECT 权限；`SECURITY DEFINER` 函数体内的查询同样按上下文，函数的 EXECUTE 权限仍按账号。验证：需求"经视图访问时的身份""函数内部的查询"的场景。
- [x] 3.6 属主豁免：上下文存在时，受管表上的表属主不再豁免。验证：需求"豁免"的"属主在上下文内"场景。
- [x] 3.7 系统对象例外：`pg_catalog`、`information_schema` 的关系与 `pg_catalog` 的函数始终可读可执行，不受开关影响。验证：需求"系统对象的例外"的场景。
- [x] 3.8 无上下文的受管表：读取返回 0 行，写入按"没有对应 Grant"报错，账号 ACL 仍作为外层检查。验证：对应场景。

## 4. 计划缓存

- [x] 4.1 `CachedPlanSource` 记录建立计划时的内容 ID（无上下文记 NULL）；`RevalidateCachedPlan` 发现不同时重新解析与规划。验证：同一预备语句在两个不同角色集的上下文下执行，第二次结果对应第二个角色集。
- [x] 4.2 覆盖 `PREPARE`/`EXECUTE` 与 PL/pgSQL 的缓存计划。验证：两种路径各有用例。
- [x] 4.3 内容 ID 相同、角色相同的重复执行复用计划。验证：连续执行同一语句，计划缓存命中（可观察 `pg_prepared_statements` 或调试输出）。

## 5. 两个令牌的一致性

- [x] 5.1 两个令牌都存在且签发方配置了 `app_claim` 时，校验最终用户令牌的该 claim 为字符串且等于访问令牌的 `client_id`；缺失或不相等时拒绝并结束连接。验证：需求"两个令牌的一致性"的四个场景。
- [x] 5.2 未配置 `app_claim` 时不做校验。验证：对应场景。

## 6. 超级用户

- [x] 6.1 `set_identity_tokens` 拒绝超级用户，按 FATAL 处理。验证：需求"超级用户不能建立上下文"的场景；超级用户不带令牌的维护会话照常。

## 7. 数据库强制开关

- [x] 7.1 新增数据库级参数 `data_grants_mandatory`（布尔，默认关，只有超级用户能改），用 `ALTER DATABASE … SET` 生效；判定路径读取当前值。验证：开关切换后同一查询的结果按规格变化；普通用户设置时报错。
- [x] 7.2 开关不改变系统对象的可用性。验证：开关打开且上下文角色集为空时，系统目录仍可读。

## 8. 规格、文档与迁移

- [x] 8.1 把增量同步进主规格 `data-grant` 与 `identity`，更新两边的"已知限制"：非表对象仍按账号权限、外键与物化视图刷新维持现状、未校验 key 的谓词静默为 NULL。
- [x] 8.2 迁移说明：`data_grants_only` 语义变化、存量 Grant 清空后按数据角色重建、强制开关默认关闭。
- [x] 8.3 演示脚本与场景数据改为数据角色 + 令牌形态。

## 9. 测试

- [x] 9.1 重写 `datagrant` 回归测试中依赖 PG 角色被授予者的部分：没有上下文的连接上，受管表返回 0 行；DDL、依赖、视图等不依赖令牌的部分保持回归覆盖。
- [x] 9.2 扩展 `src/test/modules/test_identity`（或新增一个 TAP 模块）：claim 函数、开关、ACL 与 RLS 跳过、视图与函数、计划缓存、G1、超级用户拒绝。
- [x] 9.3 跑全量回归，确认除了有意的行为变化外零差异；期望输出按 LF 规则更新。
- [x] 9.4 `openspec validate identity-authorization --strict` 通过。

## 10. 实现中追加

- [x] 10.1 豁免按上下文区分：有上下文时不豁免（修复属主为超级用户的 `SECURITY DEFINER` 函数在上下文内绕过 Data Grant）；无上下文时超级用户与属主豁免（属主豁免暂定，见 design.md D11）。验证：三种情形手工核对。
- [x] 10.2 `exp`、`iat`、`jti` 即使列入纳入清单也不进入上下文内容（C1 遗留缺陷）。验证：列入后 `pg_context_info().claims` 不含这三项，`claim_text('exp')` 为 NULL。
- [x] 10.3 计划缓存跟踪 `data_grants_mandatory` 的取值；受管表无论当前是否豁免都标记依赖角色。验证：代码审查；用例并入 9.2。

- [x] 10.4 libpq 在异步建连（`PQconnectStartParams` + `PQconnectPoll`，psql 的 `\c` 走这条路）时也提交令牌：新增连接状态 `CONNECTION_IDENTITY`，在就绪前发送 `J` 并以非阻塞方式等待应答；原先只在同步路径 `pqConnectDBComplete` 中发送，`\c` 重连后没有上下文。验证：TAP "\connect with identity_token establishes a context"。
- [x] 10.5 超级用户检查移入建立上下文的事务内。原先在事务外调用 `superuser()`，缓存失效时读目录触发断言（`relcache.c`，进程异常退出）。验证：TAP 计划缓存用例不再崩溃。
- [x] 10.6 计划缓存在每次重新改写时更新记录的内容 ID（原先只在首次记录，A→B→A 切换时复用了 B 下的改写结果）。内容 ID 存放在查询树的内存上下文中，随查询树释放。验证：TAP "prepared statements and PL/pgSQL plans follow the identity context"。
- [x] 10.7 回归测试改用固定测试令牌（`src/test/regress/data/datagrant_{jwks,tokens}.json`，由 `identity_test regress` 生成，到期约在 2090 年）和登录角色 `regress_dg_app`。该角色由 pg_regress 的 `--create-role` 创建（Windows 临时实例用 SSPI，只放行这里声明的角色）。原计划缓存一段移到 TAP。

- [x] 10.8 并行 worker 的表权限检查跟随 leader 的上下文：`FixedParallelState` 增加“有上下文”标志。原先 worker 在启动时按账号重新检查表权限，引用不到上下文，演示中财务的并行查询报 permission denied。验证：TAP "parallel workers follow the context when checking privileges"（`debug_parallel_query = on`）。
- [x] 10.9 演示场景改为身份模型形态：8 个数据角色、登录账号 `telecom_app`、演示 IdP 与令牌（`demo/scenario/identity/`，由新增的 `identity_test issue` 按清单签发），谓词改用 claim；`60_scenarios.sql` 用令牌连接执行，新增 Q0（查看上下文）与 Q12（运营 agent）。验证：S 档重建后 Q0–Q12 与脚本中写的期望一致，`permissions.sql` 可重复执行。

## 验证记录（实现阶段）

- 手工验证（5434 实例，`app` 普通账号 + 令牌）：数据角色授权、claim 谓词、ACL 与 RLS 跳过、视图与属主切换按上下文、系统对象可读、数据库开关、G1、超级用户拒绝。
- 过程中修了两处：数据角色没有登记到 `objectaddress.c` 的 `ObjectProperty`（记录依赖时报 `unrecognized class ID`）；视图在规划阶段单独检查 ACL（`planner.c`），且豁免判断曾被视图属主带偏，改为按会话判断。
- TAP `test_identity` 65 项全部通过（已改用普通账号建立上下文）。
- 回归：`datagrant` 改写后，原有遮蔽、写路径、过滤器等用例结果逐行不变；有意的变化为两种视图一致、`SECURITY DEFINER` 按上下文、RLS 不叠加、上下文内不查表权限、无上下文账号读不到行。`rules`、`oidjoins`、`trusted_issuer` 期望输出按新目录更新。全量回归 234/234 通过。
- TAP `test_identity` 68 项全部通过（新增计划缓存与 `\c` 用例）。

## Workflow follow-up

- 全量回归通过后提交、归档。
- C3（执行面护栏：`SET ROLE`、DDL、`WITH HOLD`、`search_path`、新建连接）另立变更。
