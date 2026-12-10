# identity Specification

## Purpose

本能力规定一次请求的身份如何确定：令牌如何提交与校验、受信签发方如何登记、数据角色如何表示、上下文由哪些内容组成、在什么范围内有效，以及如何查看当前上下文。

## Requirements

### Requirement: 最终用户与应用不是库内对象

内核 MUST NOT 为最终用户或应用建立任何库内对象。二者只通过令牌进入上下文，并体现在上下文内容与内容 ID 中。建立上下文 MUST NOT 改变 `pg_roles` 或 `pg_data_roles` 的内容。

#### Scenario: 建立上下文不新增角色

- **GIVEN** 已建立上下文，主体标识为 wang、应用为 crm
- **WHEN** 查询 `pg_roles` 与 `pg_data_roles`
- **THEN** 两者都没有 wang 或 crm 对应的行

#### Scenario: 没有创建最终用户的语句

- **WHEN** 执行 `CREATE END USER wang`
- **THEN** 报语法错误

### Requirement: 数据角色是独立的对象

系统 SHALL 提供 `CREATE DATA ROLE 名称` 与 `DROP DATA ROLE [IF EXISTS] 名称`。数据角色 SHALL 有自己的命名空间，名称在该命名空间内唯一。数据角色 MUST NOT 用于登录、MUST NOT 拥有数据库对象，且与数据库角色之间 MUST NOT 互相授予。系统 SHALL 提供视图 `pg_data_roles` 列出全部数据角色，对所有人可读。数据角色的名称与数据库角色同名时，二者互不影响。

#### Scenario: 与同名的数据库角色互不影响

- **WHEN** 已有数据库角色 analyst，执行 `CREATE DATA ROLE analyst`
- **THEN** 创建成功，`pg_roles` 与 `pg_data_roles` 各有一个 analyst，二者没有关联

#### Scenario: 数据角色不能用于登录

- **GIVEN** 存在数据角色 analyst，且没有同名的数据库角色
- **WHEN** 以连接参数 `user=analyst` 连接本库
- **THEN** 连接失败，提示角色不存在

#### Scenario: 名称重复

- **WHEN** 已有数据角色 analyst 时再次执行 `CREATE DATA ROLE analyst`
- **THEN** 报错提示该数据角色已存在

### Requirement: 受信签发方名单

系统 SHALL 提供登记、修改、删除受信签发方的接口，执行者 MUST 是超级用户。每一项 SHALL 包含：`iss`、公钥地址、`aud`、角色 claim 的 key、用户标识 claim 的 key、纳入上下文的 claim 清单、`max_token_lifetime`（秒）、`jwks_ttl`（秒）、`enforce_exp`、`enforce_aud`。`iss` MUST 唯一；用户标识 claim MUST 在纳入清单中；公钥地址 MUST 是本机绝对路径或 `file://` 形式，`http(s)` 地址 MUST 被拒绝。系统 SHALL 提供视图 `pg_trusted_issuers` 列出名单。名单中没有的 `iss` 签发的令牌一律拒绝。

#### Scenario: 登记并查看

- **WHEN** 超级用户登记签发方 `https://idp.example.com`，`aud` 为 `aod`，角色 claim 为 `roles`，用户标识 claim 为 `sub`，纳入清单为 `sub, department, region`，`max_token_lifetime` 为 3600
- **THEN** `pg_trusted_issuers` 中有一行，各字段与登记一致，`jwks_ttl` 为 300，`enforce_exp` 与 `enforce_aud` 为真

#### Scenario: 公钥地址是 http(s)

- **WHEN** 登记时公钥地址为 `https://idp.example.com/jwks`
- **THEN** 报错，提示地址必须是本机文件，由外部刷新器落地，名单不变

#### Scenario: 过渡模式登记

- **WHEN** 登记时 `enforce_exp` 为假
- **THEN** `pg_trusted_issuers` 中该行的 `enforce_exp` 为假，`enforce_aud` 不变

#### Scenario: 用户标识不在纳入清单

- **WHEN** 登记时用户标识 claim 为 `sub`，纳入清单为 `department, region`
- **THEN** 报错，说明用户标识 claim 必须在纳入清单中，名单不变

#### Scenario: iss 重复

- **WHEN** 已登记 `https://idp.example.com` 后再次登记同一个 `iss`
- **THEN** 报错，名单不变

#### Scenario: 非超级用户登记

- **WHEN** 非超级用户调用登记接口
- **THEN** 报错，名单不变

#### Scenario: 删除签发方后其令牌被拒绝

- **GIVEN** 签发方 A 已登记，并且已经为它缓存过公钥
- **WHEN** 删除签发方 A 后提交由 A 签发的令牌
- **THEN** 拒绝；A 的公钥不再从缓存中取用

### Requirement: 令牌只经协议提交

令牌 SHALL 只通过驱动协议的专用消息提交，共两种：连接级消息携带访问令牌与粘连的最终用户令牌，二者至少有一个；事务级消息携带一个最终用户令牌，只对下一个事务有效。连接级消息不带访问令牌时，已固定的应用凭证不变；不带任何令牌时，SHALL 清除粘连的最终用户令牌。系统 MUST NOT 提供任何通过 SQL 建立、修改上下文的方式。

#### Scenario: 用 SQL 设置令牌

- **WHEN** 执行 `SET identity_token = '...'`
- **THEN** 报错 `unrecognized configuration parameter`，不需要的参数名不会成为可设置的参数

#### Scenario: 没有对应的 SQL 函数

- **WHEN** 执行 `SELECT pg_set_identity('...')`
- **THEN** 报错函数不存在

#### Scenario: 提交两个令牌

- **GIVEN** 签发方已登记
- **WHEN** 驱动在连接上提交一个访问令牌与一个最终用户令牌，随后执行查询
- **THEN** 该查询所在的事务有上下文，`pg_context_info()` 返回一行

#### Scenario: 清除令牌

- **GIVEN** 连接上只提交过粘连的最终用户令牌
- **WHEN** 提交空的连接级消息，再执行查询
- **THEN** 新事务没有上下文，`pg_context_info()` 返回零行

### Requirement: 应用凭证固定在连接上
连接上首次提交的访问令牌 SHALL 确定该连接的应用：签发方与应用标识（访问令牌的 `client_id`，没有时取用户标识 claim）。之后提交的访问令牌签发方与应用标识都相同时 SHALL 作为续期接受；任一不同时 SHALL 按连接级失败处理。应用凭证 MUST NOT 从连接上移除，连接结束时随之结束。

#### Scenario: 同一应用续期
- **GIVEN** 连接上的应用凭证 `client_id` 为 crm
- **WHEN** 提交同一签发方、`client_id` 为 crm 的新访问令牌
- **THEN** 接受，后续事务按新令牌的有效期执行

#### Scenario: 换成另一个应用
- **GIVEN** 连接上的应用凭证 `client_id` 为 crm
- **WHEN** 提交 `client_id` 为 report 的访问令牌
- **THEN** 报错，连接结束

#### Scenario: 不带访问令牌的连接级消息
- **GIVEN** 连接上已有应用凭证
- **WHEN** 提交只含最终用户令牌的连接级消息
- **THEN** 应用凭证不变，粘连的最终用户令牌被替换

### Requirement: 事务级用户令牌
系统 SHALL 接受为下一个事务提交最终用户令牌的事务级消息。校验成功时 MUST NOT 产生任何应答，驱动 SHALL 可以把它与事务的第一条语句一起发出；令牌在下一个事务开始时生效，事务结束时清除。提交空的事务级消息 SHALL 表示下一个事务不带事务级令牌，并清除失败状态。

#### Scenario: 与语句同一次往返
- **GIVEN** 连接上有应用凭证
- **WHEN** 驱动连续发出事务级令牌与一条查询，中间不等待应答
- **THEN** 查询按"应用 + 该用户"的上下文执行，客户端只收到查询的应答

#### Scenario: 不同事务使用不同用户
- **GIVEN** 连接上有应用凭证
- **WHEN** 第一个事务前提交用户 A 的事务级令牌，第二个事务前提交用户 B 的事务级令牌
- **THEN** 两个事务的主体分别为 A 和 B

#### Scenario: 不再提交时只有应用身份
- **GIVEN** 连接上只有应用凭证，上一个事务带了事务级令牌
- **WHEN** 不提交事务级令牌，执行下一个事务
- **THEN** 该事务的上下文只有应用身份

#### Scenario: 重复提交同一张令牌
- **WHEN** 在多个事务前提交同一张有效的事务级令牌
- **THEN** 每个事务都按该令牌建立上下文，结果与首次提交相同

### Requirement: 身份扩展的能力协商
驱动使用身份令牌时 SHALL 在启动包中声明身份协议扩展。支持本扩展的服务端 SHALL 接受该声明；不支持的服务端会在协议协商中把它报告为未识别，驱动 SHALL 据此报错并结束连接，MUST NOT 在没有身份的情况下继续使用该连接。

#### Scenario: 服务端支持
- **WHEN** 驱动带着身份扩展声明与令牌连接到本服务端
- **THEN** 连接建立，令牌生效

#### Scenario: 服务端不支持
- **GIVEN** 服务端不认识身份扩展声明
- **WHEN** 驱动带着令牌连接
- **THEN** 驱动报错说明服务端不支持身份令牌，连接不可用

#### Scenario: 不使用令牌的连接
- **WHEN** 驱动不带任何令牌连接
- **THEN** 启动包中不含身份扩展声明，行为与原生 PostgreSQL 相同

### Requirement: 令牌校验

每个令牌 SHALL 校验下列各项，任一项不满足即拒绝：签名；`iss` 在受信签发方名单中；当前时间早于 `exp`；存在 `iat`；`exp - iat` 不超过该签发方的 `max_token_lifetime`；令牌带 `nbf` 时，当前时间不早于 `nbf` 减 60 秒。访问令牌 SHALL 还校验 `aud` 含名单中该项的 `aud`（字符串或字符串数组）。签发方的 `enforce_exp` 为假时，缺少 `exp` SHALL 记警告并放行；`enforce_aud` 为假时，访问令牌缺少 `aud` SHALL 记警告并放行。签名、`iss`、claim 类型格式 MUST NOT 因过渡模式放宽。

#### Scenario: 签名不匹配

- **WHEN** 提交用其他密钥签发、其余字段都正确的令牌
- **THEN** 拒绝

#### Scenario: iss 不在名单中

- **WHEN** 提交 `iss` 未登记的令牌
- **THEN** 拒绝

#### Scenario: 已过期

- **WHEN** 提交 `exp` 早于当前时间的令牌
- **THEN** 拒绝

#### Scenario: 缺少 exp

- **WHEN** 在 `enforce_exp` 为真的签发方下提交没有 `exp` 的令牌
- **THEN** 拒绝

#### Scenario: 过渡模式下缺少 exp

- **WHEN** 在 `enforce_exp` 为假的签发方下提交没有 `exp` 的令牌
- **THEN** 记警告并放行

#### Scenario: 缺少 iat

- **WHEN** 提交没有 `iat` 的令牌
- **THEN** 拒绝

#### Scenario: 有效期超过上限

- **GIVEN** `max_token_lifetime` 为 3600
- **WHEN** 提交 `exp - iat` 为 7200 的令牌
- **THEN** 拒绝

#### Scenario: nbf 在未来

- **WHEN** 提交 `nbf` 比当前时间晚 120 秒的令牌
- **THEN** 拒绝

#### Scenario: nbf 在容差内

- **WHEN** 提交 `nbf` 比当前时间晚 10 秒的令牌
- **THEN** 接受

#### Scenario: 访问令牌的 aud 不符

- **WHEN** 提交 `aud` 与名单中该项不同的访问令牌
- **THEN** 拒绝

#### Scenario: 访问令牌的 aud 是数组

- **WHEN** 提交 `aud` 为包含本库 `aud` 的数组的访问令牌
- **THEN** 接受

#### Scenario: 访问令牌没有 aud

- **WHEN** 在 `enforce_aud` 为真的签发方下提交没有 `aud` 的访问令牌
- **THEN** 拒绝

#### Scenario: 过渡模式下访问令牌没有 aud

- **WHEN** 在 `enforce_aud` 为假的签发方下提交没有 `aud` 的访问令牌
- **THEN** 记警告并放行

#### Scenario: 最终用户令牌的 aud 不参与校验

- **WHEN** 提交访问令牌与 `aud` 不是本库的最终用户令牌，其余各项都正确
- **THEN** 接受，建立上下文

### Requirement: 公钥的获取与缓存

系统 SHALL 按令牌的 `kid` 从缓存中取公钥。缓存没有该 `kid` 时，SHALL 立即重读该签发方的本地公钥文件；缓存的有效期为该签发方的 `jwks_ttl`，自最近一次成功读取起算，过期后下一次使用前 SHALL 重读。同一签发方在 1 秒内已读取过时 MUST NOT 再次读取，以那次读取的结果作答。公钥文件 MUST 由运行数据库服务的操作系统账号（或 root）拥有、MUST NOT 全局可写、大小 MUST NOT 超过 1 MB，否则按获取失败处理。获取失败，或获取到的公钥集合仍不含该 `kid` 时，SHALL 拒绝该令牌；获取失败之后，缓存的公钥 MUST NOT 继续用于接受新提交的令牌。

#### Scenario: 命中缓存

- **WHEN** 提交 `kid` 与已缓存公钥一致的令牌
- **THEN** 接受

#### Scenario: 未命中时重新获取成功

- **GIVEN** 缓存中没有 `kid` 为 k2 的公钥，公钥文件返回包含 k2 的集合
- **WHEN** 提交 `kid` 为 k2 的令牌
- **THEN** 重新获取后接受

#### Scenario: 重新获取失败

- **GIVEN** 公钥文件无法读取
- **WHEN** 提交 `kid` 不在缓存中的令牌
- **THEN** 拒绝；随后提交 `kid` 在旧缓存中的令牌同样拒绝，直到重新获取成功

#### Scenario: 超过有效期后重读

- **GIVEN** 公钥文件已被替换，`jwks_ttl` 已过
- **WHEN** 提交替换后文件中的 `kid` 的令牌
- **THEN** 重读文件后接受，无需先发生未命中

#### Scenario: 长期不变的公钥文件

- **GIVEN** 公钥文件的修改时间早于 `jwks_ttl`，内容不变
- **WHEN** 在同一秒内先后校验两个由该文件中的键签发的令牌
- **THEN** 两个令牌都接受

#### Scenario: 文件权限不符

- **GIVEN** 公钥文件全局可写
- **WHEN** 提交需要读取该文件的令牌
- **THEN** 拒绝

#### Scenario: 文件过大

- **GIVEN** 公钥文件超过 1 MB
- **WHEN** 提交需要读取该文件的令牌
- **THEN** 拒绝

### Requirement: 生效令牌与已启用角色集

请求带有最终用户令牌时，生效令牌 SHALL 为最终用户令牌；只有访问令牌时，生效令牌 SHALL 为访问令牌。已启用角色集 SHALL 为访问令牌与最终用户令牌各自映射出的数据角色集合的并集。角色 claim 的值 MUST 为字符串数组；claim 缺失、数组为空，或数组中存在不对应已存在数据角色的名称时，SHALL 拒绝该令牌。

#### Scenario: 角色取并集

- **GIVEN** 数据角色 op_agent 与 analyst 已存在
- **WHEN** 访问令牌的角色 claim 为 `["op_agent"]`，最终用户令牌的角色 claim 为 `["analyst"]`
- **THEN** 已启用角色集为 op_agent 与 analyst

#### Scenario: 只有访问令牌

- **GIVEN** 数据角色 op_agent 已存在
- **WHEN** 只提交角色 claim 为 `["op_agent"]` 的访问令牌
- **THEN** 生效令牌为访问令牌，已启用角色集为 op_agent

#### Scenario: 角色为空

- **WHEN** 令牌没有角色 claim，或数组为空
- **THEN** 拒绝，不建立上下文

#### Scenario: 角色名不存在

- **WHEN** 令牌的角色 claim 含未登记为数据角色的名称
- **THEN** 拒绝整份令牌

### Requirement: 上下文内容

上下文内容 SHALL 由下列各项组成：访问令牌的 `iss` 与 `client_id`；生效令牌的 `iss` 与用户标识 claim 的值；已启用角色集；生效令牌中纳入清单的 claim。请求不带访问令牌时，`iss` 与 `client_id` 一项 SHALL 为空。claim MUST 只包含该签发方纳入清单中的 key；生效令牌中没有的 claim 不在上下文中，不补默认值。

#### Scenario: 两个令牌的上下文内容

- **GIVEN** 访问令牌 `iss` 为 `https://idp.example.com`、`client_id` 为 crm，最终用户令牌的用户标识为 wang，角色为 analyst，纳入清单中的 `region` 为 east
- **THEN** 上下文内容包含 `https://idp.example.com`、crm、wang、analyst、`region = east`

#### Scenario: 只有访问令牌

- **WHEN** 只提交访问令牌
- **THEN** 上下文内容中应用一项为空，主体为访问令牌的用户标识 claim 的值

#### Scenario: token 中的 claim 不在清单中

- **GIVEN** 纳入清单为 `sub, region`
- **WHEN** 生效令牌中还有 `email`
- **THEN** 上下文内容不含 `email`

### Requirement: 内容 ID

内容 ID SHALL 由规范化后的上下文内容唯一确定：相同的上下文内容得到相同的内容 ID，不同的上下文内容得到不同的内容 ID。规范化 SHALL 对角色集排序、对 claim 按 key 排序（嵌套对象同样按 key 排序）；`exp`、`iat`、`jti` 不参与计算。内容 ID MUST 与服务进程、启动时间无关。

#### Scenario: claim 顺序不影响内容 ID

- **WHEN** 两份令牌的 claim 相同、但 JSON 中的书写顺序不同
- **THEN** 建立的两个上下文的内容 ID 相同

#### Scenario: 角色不同则内容 ID 不同

- **WHEN** 两份令牌只有角色集不同
- **THEN** 内容 ID 不同

#### Scenario: 重启后内容 ID 不变

- **GIVEN** 某个上下文内容已经得到过内容 ID
- **WHEN** 重启服务后以相同内容建立上下文
- **THEN** 得到相同的内容 ID

### Requirement: 上下文内容只追加

上下文内容 SHALL 在建立上下文时写入，只追加、不修改；同一内容 ID 已有记录时 MUST NOT 重复写入。系统 MUST NOT 提供删除上下文内容的接口。原始令牌 MUST NOT 保存在库内。

#### Scenario: 重复内容只追加不合并

- **WHEN** 同一上下文内容在两个事务中先后建立
- **THEN** `pg_context_info()` 在两次中返回相同的内容 ID；内容表中该 ID 的记录不被改写，也不增加

### Requirement: 上下文按事务绑定

上下文 SHALL 在事务开始时建立，由应用凭证与该事务的最终用户令牌组成：有事务级令牌时用它，否则用粘连令牌；在 `COMMIT` 或 `ROLLBACK` 时结束，事务级令牌随之清除。同一事务内上下文 MUST NOT 改变；事务块内提交任一种令牌 SHALL 报错。`DISCARD ALL` SHALL 清除粘连与事务级的最终用户令牌，应用凭证保留。

#### Scenario: 事务结束即结束

- **GIVEN** 连接上已提交令牌
- **WHEN** 执行 `BEGIN` 后查询 `pg_context_info()`，再执行 `COMMIT` 后查询
- **THEN** 第一次返回一行，第二次返回零行；再开始事务时又有一行

#### Scenario: 会话重置清除用户令牌

- **GIVEN** 连接上已提交应用凭证与粘连的最终用户令牌
- **WHEN** 执行 `DISCARD ALL`，再开始事务
- **THEN** 该事务的上下文只有应用身份，没有最终用户

#### Scenario: 会话重置清除令牌

- **GIVEN** 连接上只提交过粘连的最终用户令牌
- **WHEN** 执行 `DISCARD ALL`，再开始事务
- **THEN** 该事务没有上下文

#### Scenario: 事务内再次提交

- **WHEN** 在事务内提交新的令牌
- **THEN** 报错，当前事务的上下文不变

#### Scenario: 事务级令牌只管一个事务

- **GIVEN** 连接上有应用凭证，粘连的最终用户令牌属于用户 A
- **WHEN** 提交属于用户 B 的事务级令牌，执行一个事务，再执行下一个事务
- **THEN** 第一个事务的主体为 B，第二个事务的主体为 A

### Requirement: 令牌过期

上下文的有效期 MUST NOT 超过所携带令牌中最早的 `exp`。当前时间到达该时刻后，系统 MUST NOT 再按该上下文执行语句：下一条语句 SHALL 报错。事务开始时已到达该时刻的，整个事务 SHALL 报错并不建立上下文。系统 MUST NOT 在上述情形下按没有上下文的方式执行。应用凭证 SHALL 可以在连接上续期（见"应用凭证固定在连接上"）。

#### Scenario: 事务开始时已过期

- **GIVEN** 连接上的令牌在两次事务之间到期
- **WHEN** 开始新事务并执行查询
- **THEN** 报错说明令牌已过期，不返回业务数据

#### Scenario: 事务中途到达最早的有效期

- **GIVEN** 访问令牌的 `exp` 早于最终用户令牌，且事务开始时尚未到达
- **WHEN** 在事务内先执行一条语句，等待访问令牌到期后再执行下一条
- **THEN** 第二条语句报错，第一条的结果不受影响

#### Scenario: 续期后继续使用

- **GIVEN** 连接上的应用凭证即将到期
- **WHEN** 在两个事务之间提交同一应用的新访问令牌，再执行查询
- **THEN** 查询按新的有效期执行，连接不需要重建

### Requirement: 令牌校验失败不降级

连接级消息中的令牌校验失败时，系统 SHALL 报错并结束连接。事务级令牌校验失败时，连接 SHALL 保留并进入失败状态：除 `COMMIT`、`ROLLBACK` 与 `DISCARD ALL` 外，此后的语句（包括 `BEGIN`）一律以该原因报错，直到提交新的事务级令牌、提交空的事务级令牌或执行 `DISCARD ALL`。任一情形下系统 MUST NOT 按没有上下文、或只有应用身份的方式继续执行。

#### Scenario: 提交无效令牌

- **WHEN** 在连接级消息中提交签名不匹配的令牌
- **THEN** 报错并断开连接

#### Scenario: 事务级令牌无效

- **GIVEN** 连接上有有效的应用凭证
- **WHEN** 提交签名不匹配的事务级令牌，随后依次执行 `BEGIN`、一条查询
- **THEN** 两条语句都报错说明事务级用户令牌被拒绝，连接保持；查询没有以应用身份执行

#### Scenario: 失败后恢复

- **GIVEN** 连接处于事务级令牌失败状态
- **WHEN** 提交有效的事务级令牌后执行查询
- **THEN** 查询按新令牌建立的上下文执行

#### Scenario: 会话重置清除失败状态

- **GIVEN** 连接处于事务级令牌失败状态
- **WHEN** 执行 `DISCARD ALL` 后执行查询
- **THEN** 查询按应用身份执行，不再报错

### Requirement: 查看当前上下文

系统 SHALL 提供 `pg_context_info()`，上下文存在时返回一行：内容 ID、签发方、主体标识、已启用角色集、纳入上下文的 claim（jsonb）。没有上下文时 SHALL 返回零行。该函数对所有用户可执行，返回值 MUST NOT 包含原始令牌。

#### Scenario: 查看上下文

- **GIVEN** 上下文已建立，生效令牌的签发方为 `https://idp.example.com`，主体为 wang，角色为 analyst，`region` 为 east
- **WHEN** 执行 `SELECT * FROM pg_context_info()`
- **THEN** 返回一行，签发方为 `https://idp.example.com`，主体为 wang，角色集为 `{analyst}`，claim 中含 `"region": "east"`

#### Scenario: 没有上下文

- **WHEN** 在未提交令牌的连接上执行 `SELECT * FROM pg_context_info()`
- **THEN** 返回零行

### Requirement: 上下文决定授权判定
上下文存在时，Data Grant 的判定 SHALL 只依据上下文中的已启用角色集与 claim；受管表的判定 MUST NOT 再参考连接账号、`session_user`、`current_user` 或数据库角色之间的成员关系。上下文不存在时，角色集为空，Data Grant 不命中。

哪些表受管、账号的表权限与 RLS 是否跳过，由 `data-grant` 规格的"启用开关""数据库级强制开关""与 PG 表权限和 RLS 共存"规定。系统目录与系统函数始终按原有权限运行。

#### Scenario: 同一个账号的两种形态
- **GIVEN** 同一个连接账号分别在不带令牌与带令牌的连接上执行同一条查询，受管表上有该连接账号对应的 Grant
- **WHEN** 两次查询的上下文角色集不同
- **THEN** 第一次返回 0 行（没有角色集），第二次按上下文的 Grant 返回

#### Scenario: 上下文不改变系统对象
- **GIVEN** 上下文中的角色集没有任何 Grant
- **WHEN** 查询 `pg_class`
- **THEN** 正常返回

### Requirement: 两个令牌的一致性
请求同时携带访问令牌与最终用户令牌，且签发方配置了应用标识 claim 时，最终用户令牌中该 claim 的值 MUST 是字符串，并等于访问令牌的 `client_id`；任一侧缺失或不相等时，SHALL 拒绝该最终用户令牌：在连接级消息中按连接级失败处理，在事务级消息中按事务级失败处理。签发方未配置应用标识 claim 时，系统 MUST NOT 做这项校验。

应用标识 claim 的 key 由每个签发方单独配置，登记与修改接口 SHALL 接受该参数，`pg_trusted_issuers` 视图 SHALL 列出它。

#### Scenario: 应用标识一致
- **GIVEN** 签发方配置的应用标识 claim 为 `azp`；访问令牌的 `client_id` 为 crm，最终用户令牌的 `azp` 为 crm
- **WHEN** 提交两个令牌
- **THEN** 建立上下文

#### Scenario: 应用标识不一致
- **GIVEN** 访问令牌的 `client_id` 为 crm，最终用户令牌的 `azp` 为 crm2
- **WHEN** 在连接级消息中提交两个令牌
- **THEN** 拒绝，连接结束

#### Scenario: 最终用户令牌缺少应用标识
- **GIVEN** 访问令牌的 `client_id` 为 crm，最终用户令牌没有 `azp`
- **WHEN** 在连接级消息中提交两个令牌
- **THEN** 拒绝，连接结束

#### Scenario: 事务级令牌的应用标识不一致
- **GIVEN** 连接上的应用凭证 `client_id` 为 crm
- **WHEN** 提交 `azp` 为 crm2 的事务级令牌后执行查询
- **THEN** 查询报错，连接保留并处于失败状态

#### Scenario: 未配置时不校验
- **GIVEN** 签发方没有配置应用标识 claim
- **WHEN** 提交两个 `client_id` 不同的令牌
- **THEN** 接受，按正常规则建立上下文

### Requirement: claim 对谓词的可见范围
Data Grant 谓词可读取的 claim SHALL 只来自生效令牌，并且只包含该签发方纳入清单中的 key。生效令牌中没有的 claim MUST NOT 补默认值；访问令牌的 claim 在请求带有最终用户令牌时 MUST NOT 对谓词可见。原始令牌 MUST NOT 通过任何接口暴露。

#### Scenario: 只读生效令牌
- **GIVEN** 访问令牌有 claim `tier = gold`，最终用户令牌有 `region = east`，纳入清单为 `sub, region`
- **WHEN** 在上下文内读取 claim
- **THEN** 只能读到 `region`，`tier` 返回 NULL

#### Scenario: 只读纳入清单
- **GIVEN** 生效令牌有 `email`，纳入清单为 `sub, region`
- **WHEN** 在上下文内读取 claim
- **THEN** `email` 返回 NULL

### Requirement: 超级用户不能建立上下文
建立上下文的连接账号 MUST NOT 是超级用户。超级用户提交任一种令牌消息时，系统 SHALL 报错并结束连接。超级用户的维护会话不携带上下文，按原有权限运行。

#### Scenario: 超级用户提交令牌
- **WHEN** 超级用户在连接上提交任一有效的令牌组合
- **THEN** 报错，连接结束

#### Scenario: 超级用户提交事务级令牌
- **WHEN** 超级用户提交有效的事务级令牌
- **THEN** 报错，连接结束

## 已知限制

以下是身份模型当前实现的限制，不属于行为承诺。

- 验签只支持 RS256 与 ES256；令牌头中的 `alg` 为其他值时拒绝。
- 公钥只读本地文件，`http(s)` 地址在登记时拒绝（临时方案，后续可能在内核中支持）。轮换依赖外部刷新器按时原子替换文件；刷新器停止工作时，轮换不再生效。
- 公钥缓存在各后端进程内，不跨会话共享；没有查看缓存状态的接口。
- Windows 上不检查公钥文件的属主，只检查大小与是否全局可写。
- 名称解析不随上下文冻结（E19.5）：上下文内禁止 DDL、`search_path` 固定之后，只有其他会话并发的 DDL 会改变语句之间的解析结果。
- 不建连的外部数据包装器（`file_fdw` 等）在上下文内未限制；`dblink`、`postgres_fdw` 等经服务端连接接口的扩展已被拒绝。
- 签发方未配置应用标识 claim 时，不校验两个令牌是否属于同一个应用。
- 没有请求记录与审计外送；`pg_context` 只追加，内容行会持续累积，目前没有清理策略。
- 连接级令牌只能在连接空闲且不在事务块内时提交。libpq 在本地拒绝，事务与令牌保持原样；不经 libpq 的驱动会收到服务端错误，事务随即进入中止状态。两种驱动的效果不同。
- 事务级令牌被拒的原因出现在下一条语句上，而不是提交令牌的调用上。
- 验签缓存期间（最长到令牌的 `exp`），撤销不会生效；需要撤销登记（C7）提供失效入口。
- 应用凭证一旦固定无法从连接上移除，只能断开重建；共用登录账号的不同应用不能共用连接。
- 能力协商只覆盖启动时带令牌的连接；连接建立后才提交令牌的驱动连到不支持的服务端时，服务端以协议错误断开连接。
- `J`、`U` 消息与启动选项 `_pq_.identity` 是本分支的协议扩展，其他驱动需要自行实现；服务端接受的消息体上限为 `PQ_LARGE_MESSAGE_LIMIT`。
- 受信签发方的修改与删除不会通知其他已缓存公钥的后端；各后端在下一次令牌提交时按新配置判定。
- 内容表不保存原始令牌，但按纳入清单保存 claim 原文，其中可能有个人数据。
