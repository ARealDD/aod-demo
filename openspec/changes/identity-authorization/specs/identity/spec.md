# Spec Delta

## Purpose

本增量把上下文与授权的关系从"只记录"改为"参与判定"，补上两个令牌之间的一致性校验和 claim 对谓词的可见范围，并限制超级用户建立上下文。

## REMOVED Requirements

### Requirement: 上下文不改变授权判定

## ADDED Requirements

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
请求同时携带访问令牌与最终用户令牌，且签发方配置了应用标识 claim 时，最终用户令牌中该 claim 的值 MUST 是字符串，并等于访问令牌的 `client_id`；任一侧缺失或不相等时，SHALL 拒绝该请求。签发方未配置应用标识 claim 时，系统 MUST NOT 做这项校验。

应用标识 claim 的 key 由每个签发方单独配置，登记与修改接口 SHALL 接受该参数，`pg_trusted_issuers` 视图 SHALL 列出它。

#### Scenario: 应用标识一致
- **GIVEN** 签发方配置的应用标识 claim 为 `azp`；访问令牌的 `client_id` 为 crm，最终用户令牌的 `azp` 为 crm
- **WHEN** 提交两个令牌
- **THEN** 建立上下文

#### Scenario: 应用标识不一致
- **GIVEN** 访问令牌的 `client_id` 为 crm，最终用户令牌的 `azp` 为 crm2
- **WHEN** 提交两个令牌
- **THEN** 拒绝，连接结束

#### Scenario: 最终用户令牌缺少应用标识
- **GIVEN** 访问令牌的 `client_id` 为 crm，最终用户令牌没有 `azp`
- **WHEN** 提交两个令牌
- **THEN** 拒绝，连接结束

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
建立上下文的连接账号 MUST NOT 是超级用户。超级用户提交令牌时，系统 SHALL 按令牌校验失败处理并结束连接。超级用户的维护会话不携带上下文，按原有权限运行。

#### Scenario: 超级用户提交令牌
- **WHEN** 超级用户在连接上提交任一有效的令牌组合
- **THEN** 报错，连接结束
