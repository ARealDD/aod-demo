# Design

## Context

见 proposal.md — Why。现有实现把登记、删除都放在 `commands/datagrant.c` 的 SQL 函数里：操作清单是一段文本，由文件内的 `parse_privilege_list` 解析；谓词也是文本，用 `raw_parser` 加 `transformWhereClause` 分析。依赖登记、删除、对象描述已经完整（上一变更）。`pg_datagrant` 的唯一索引是 `(dgrelid, dgname, dgcmd)`。

## Goals / Non-Goals

**Goals:**
- 语法是唯一入口；三个函数删除。
- 一条语句多个被授予者；`OR REPLACE` 整体替换；`DROP … IF EXISTS`。
- `pg_data_grants` 视图；`psql \d+` 展示。

**Non-Goals:**
- Oracle 的 `WHEN … GRANTED ON`（跨表）、`START TIME / END TIME`、独立系统权限、`SET USE DATA GRANTS ONLY`：规格没有这些能力，继续用 `data_grants_only` 表选项。
- 名称的 schema 限定：名称按表内唯一，语法只接受一个标识符。
- `pg_dump` 导出。

## Decisions

### D1：语法形态与 Oracle 一致

```sql
CREATE [OR REPLACE] DATA GRANT <名称> AS <权限清单> ON <表> [WHERE (<谓词>)] TO <被授予者>[, …]
CREATE [OR REPLACE] DATA GRANT FILTER <名称> AS SELECT [ (<保留列>) ] ON <表> [WHERE (<谓词>)] TO <被授予者>[, …]
DROP DATA GRANT [IF EXISTS] <名称> ON <表>
```

`WHERE` 在 `TO` 之前，与 Oracle 相同；谓词必须括在圆括号中，因为不加括号时 `interval '1' DAY TO HOUR` 这类写法会和后面的 `TO` 产生语法歧义。`DATA` 是 unretained 关键字 `DATA_P`（`kwlist.h:121`），可以直接用；`FILTER` 关键字按实现时 `kwlist.h` 的分类处理，若冲突则在语法里用位置区分（`GRANT FILTER name` 只可能是 Filter 语句）。权限清单沿用现有写法：`SELECT (a, b)`、`ALL COLUMNS EXCEPT`、多操作逗号分隔。Filter 的保留列通过 `SELECT [ (列) ]` 给出：不写为全部列，`()` 为一列不保留。

### D2：语法是唯一入口

删除 `pg_create_data_grant`、`pg_create_data_filter`、`pg_drop_data_grant`（`pg_proc.dat` 中 9296–9298 与 `system_functions.sql` 的声明）。滞留的 OID 不影响其余函数。`is_column_authorized`、`pg_datagrant_unreadable` 保留。原 C 函数改名并改为接收语法树传入的结构：权限清单在校验后转成现有 `DataGrantPriv`，谓词从语法树中的表达式而非文本分析。

### D3：多个被授予者

唯一索引改为 `(dgrelid, dgname, dgcmd, dgrole)`，一条语句按（被授予者 × 操作）插入行，共享名称、谓词。依赖的锚点仍是整条语句插入的第一行；其余行对锚点 `DEPENDENCY_INTERNAL`，于是 CASCADE、`OR REPLACE` 与 `DROP` 都是整名删除；每个被授予者单独登记共享依赖（PUBLIC 除外）。代价是改索引，需要 initdb。

**备选（否决）**：不支持多个被授予者，`TO` 只收一个。与 Oracle 常用写法不一致，后续仍要返工。

### D4：OR REPLACE 整体替换

同表同名已存在时：先按名称把旧行作为一组 `performMultipleDeletions`（连带依赖），再按新定义插入；整个过程在同一事务内，失败整体回滚。不存在时等同 `CREATE`。不同表上的同名 Grant 不受影响。

### D5：解析与分派

`parsenodes.h` 新增 `CreateDataGrantStmt`、`DropDataGrantStmt` 与权限清单节点 `DataGrantPrivSpec`（`priv_name`、`cols`、`except`），节点拷贝、比较、输出、读取由 `gen_node_support.pl` 生成；`gram.y` 增加对应产生式；`utility.c` 增加分派、命令标签与日志级别。命令层复用现有函数中的表解析、属主检查、列校验与依赖登记，谓词改用 `transformWhereClause` 分析语法树里的表达式。

### D6：查看

系统视图 `pg_data_grants`，每个（名称、被授予者、操作）一行：`schemaname`、`tablename`、`grantname`、`kind`（GRANT/FILTER）、`grantee`（角色名或 PUBLIC）、`cmd`、`cols`（`text[]`，列清单；Grant 不写列清单时为 NULL）、`except`（列清单是否为排除式）、`predicate`（`pg_get_expr` 还原，NULL 表示恒真）。所有人可读，与 `pg_policies` 一致。

`psql \d+` 在 Policies 段之后追加一段，每个（名称、被授予者）一行，例如：

```
Data grants:
    "east_only" AS SELECT (ALL COLUMNS EXCEPT ssn), UPDATE (note) TO public WHERE (region = 'east')
    FILTER "no_note" AS SELECT (id, region) TO sales_wang WHERE (id <> 3)
```

目录查询失败时静默跳过，与其他可选目录查询的处理一致，以免旧服务器上 `\d+` 报错。

## Risks / Trade-offs

- [关键字冲突（`FILTER`、`DATA`）] → `DATA` 已是 unreserved；实现时核对 `FILTER` 的分类，必要时调整语法位置或用 `ColId` 兼容。
- [唯一索引变化需要 initdb，清空演示库] → 演示环境可重建；HANDOVER 已说明 `rebuild --initdb` 是常规操作。
- [删除函数是 BREAKING，回归测试大量使用] → 测试随变更全面改写；规格同步改写。
- [psql 连到不含该视图的服务器] → 查询失败时跳过该段。
- [依赖锚点从"第一条操作行"变为"整条语句第一行"] → 语义不变（整名删除），增加多被授予者的共享依赖。

## Migration Plan

重新编译并 `rebuild --initdb`；已有函数登记的授权不保留。之后用 DDL 重建。
