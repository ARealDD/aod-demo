# Tasks

## 1. 系统表与接口

- [x] 1.1 `pg_trusted_issuer` 增加 `jwks_ttl`（`int4`，默认 300）、`enforce_exp`、`enforce_aud`（`bool`，默认真）；`catversion` 递增。
- [x] 1.2 `pg_create_trusted_issuer`、`pg_alter_trusted_issuer` 增加三个参数（追加在末尾），`pg_trusted_issuers` 视图增加三列。验证：`trusted_issuer` 回归按新签名调整。
- [x] 1.3 登记时拒绝 `http(s)` 公钥地址，报错提示由外部刷新器落地。验证：对应场景。

## 2. 取键与缓存

- [x] 2.1 缓存记录改为按签发方保存：键集、文件 `mtime`、读取时刻。超过 `jwks_ttl` 时在下次使用前重读；`mtime` 未变只更新读取时刻（D2）。
- [x] 2.2 `kid` 未命中立即重读；1 秒负缓存内不重复重读。
- [x] 2.3 文件读取前检查：大小不超过 1 MB、属主为服务账号、非全局可写；不满足按获取失败处理（D1）。
- [x] 2.4 读取失败清空该签发方缓存并拒绝新令牌（E20）。验证：TAP 用例覆盖失败与恢复。

## 3. 校验

- [x] 3.1 令牌带 `nbf` 时校验，允许 60 秒偏差（D5）。验证：超出容差拒绝、容差内接受。
- [x] 3.2 访问令牌的 `aud` 接受字符串或字符串数组。
- [x] 3.3 `enforce_exp` 为假时缺少 `exp` 记 WARNING 并放行；`enforce_aud` 为假时缺少 `aud` 记 WARNING 并放行；值不符仍拒绝（D3）。
- [x] 3.4 取键成功、失败与过渡模式放行写服务端日志，不含令牌。

## 4. 测试

- [x] 4.1 `test_identity` 增加：有效期到期重读、文件替换后生效、负缓存、文件权限与大小检查、失败后拒绝与恢复、`nbf`、`aud` 数组、两个过渡开关。
- [x] 4.2 `datagrant`、`context_guard`、`trusted_issuer` 回归按新函数签名调整；全量回归与 TAP 通过。
- [x] 4.3 `openspec validate identity-key-source --strict` 通过。

## 5. 规格与文档

- [ ] 5.1 归档时同步 `identity` 规格：更新"受信签发方名单""令牌校验""公钥的获取与缓存"，删除已知限制中关于 `http(s)` 不支持、缓存无有效期两条，补上"外部刷新器是运维依赖"。
- [x] 5.2 运维说明：刷新器的写法（临时文件 + rename）、建议频率、文件权限；可放进 `demo/` 旁的说明或在 README 增加一节。

## Open Questions

- `pg_issuer_key_status()`（当前后端的缓存状态）是否纳入本变更。

## Workflow follow-up

- 实现、全量回归通过后提交并归档。
