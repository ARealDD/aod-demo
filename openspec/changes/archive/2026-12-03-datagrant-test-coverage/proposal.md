# Proposal

## Why

HANDOVER 第 7 节第 4 项列出的行为都曾手工验证过，但大部分在回归测试里没有专门用例。其中"删除角色后 Grant 残留"已被依赖管理变更取代（`DROP ROLE` 被阻止，`DROP OWNED` 删除），不再适用；其余各项在规格里有对应场景，测试缺少覆盖，日后改动容易无声破坏。

本变更只补测试，不改变任何行为，也不需要改规格。

## What Changes

- 新增回归用例，覆盖：新增列（`ALL COLUMNS EXCEPT` 与列举式两种列清单）、Filter 保留列为空数组、只有 Filter 时无权限、Grant 与 Filter 同名报错、缺少 PG 表权限、与 RLS 叠加、`FOR UPDATE`、系统列不遮蔽、BEFORE 触发器把谓词列改出范围、写语句中嵌套 SELECT 读到 NULL、RETURNING 中的 `is_column_authorized`、整行引用报错、TRUNCATE 不受约束、SECURITY DEFINER 与普通函数内的身份。
- 期望输出随之更新。

## Capabilities

### New Capabilities

（无）

### Modified Capabilities

（无，测试专用变更）

## Impact

- 测试：`src/test/regress/sql/datagrant.sql` 与期望输出。
