# Tasks

## 1. 列清单与 Filter

- [x] 1.1 新增列：`ALL COLUMNS EXCEPT` 自动覆盖新列，列举式列清单不覆盖。验证：受限用户读到新列原值 / NULL。
- [x] 1.2 Filter：保留列为 `()` 时所有列遮蔽；只有 Filter 时查询 0 行；Grant 与 Filter 同名报 `already exists`。验证：符合规格场景。

## 2. 与 PG 机制共存

- [x] 2.1 缺少表权限时报 `permission denied`；与 RLS 叠加时两者取且。验证：符合规格场景。
- [x] 2.2 `FOR UPDATE` 只需 SELECT Grant；系统列（ctid）不遮蔽；TRUNCATE 只受表权限控制。验证：加锁查询成功、ctid 非空、TRUNCATE 后 0 行。

## 3. 写路径边界

- [x] 3.1 BEFORE 触发器把谓词列改出范围 → `new row violates data grants`。验证：报错且数据不变。
- [x] 3.2 写语句中的嵌套 SELECT 读到遮蔽值（NULL，不报错）。验证：目标表第二行的 v 变为 NULL。
- [x] 3.3 RETURNING 中的 `is_column_authorized` 按新行求值（更新后不再可读 → 假）。验证：常量结果 `f`。
- [x] 3.4 整行引用（`WHERE dg_w IS NOT NULL`）报不可读列错误。验证：报错。

## 4. 函数身份与集成校验

- [x] 4.1 SECURITY DEFINER 函数按属主计算（2 行），普通函数按调用者计算（1 行）。验证：符合规格场景。
- [x] 4.2 跑 PG 全量回归，期望输出按 LF 规则更新。验证：全部通过。
- [x] 4.3 `openspec validate --all --strict` 通过。验证：无校验错误。

## Workflow follow-up

- 全量回归通过后提交、`/opsx:archive` 归档，归档后再提交。
