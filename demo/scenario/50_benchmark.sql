--
-- 星海通信 · 客户经营分析场景 —— 基准查询
--
-- 用法：psql -v ON_ERROR_STOP=1 -f 50_benchmark.sql
--      （先执行 20_generate.sql 与 30_legacy.sql）
--
-- 每条查询执行两次并输出计划与耗时，第一次用于观察计划形态，
-- 第二次用于观察缓存后的稳定耗时。关注点写在每条查询上方。
--

\set ON_ERROR_STOP on
\pset pager off
\timing on
SET search_path = telecom, public;

\echo
\echo '== B1 人行级范围扫描：本人名下的月用量（owner_employee_id） =='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT period, sum(data_mb) AS data_mb, sum(voice_min) AS voice_min
  FROM usage_monthly
 WHERE owner_employee_id = 'e10231'
 GROUP BY period
 ORDER BY period;

\echo
\echo '== B2 按组织子树聚合账单：江海市全年回款 =='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT period, sum(amount) AS amount, sum(paid_amount) AS paid
  FROM bill
 WHERE org_id IN ('O-01', 'O-0101', 'O-0102', 'O-0103', 'O-0104')
 GROUP BY period
 ORDER BY period;

\echo
\echo '== B3 三表关联：客户 — 账单 — 用量 =='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT c.segment, count(DISTINCT c.id) AS customers,
       round(avg(b.amount), 2) AS avg_bill
  FROM customer c
  JOIN subscription s ON s.customer_id = c.id
  JOIN bill b ON b.subscription_id = s.id
 WHERE c.org_id = 'O-0101'
 GROUP BY c.segment
 ORDER BY 1;

\echo
\echo '== B4 长文本：工单内容包含“断网” =='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT count(*)
  FROM ticket
 WHERE content LIKE '%断网%';

\echo
\echo '== B5 无 GIN 的 jsonb 过滤：渠道为门店的客户数 =='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT count(*)
  FROM customer
 WHERE profile ->> 'channel' = '门店';

\echo
\echo '== B6 无 GIN 的数组过滤：标签包含 VIP =='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT count(*)
  FROM customer
 WHERE tags @> ARRAY['VIP'];

\echo
\echo '== B7 旧系统文本日期：2025 年 3 月的账单 =='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT count(*), sum(replace(amount_text, ',', '')::numeric)
  FROM legacy.bill_import
 WHERE to_date(bill_date_text, 'YYYY/MM/DD') >= date '2025-03-01'
   AND to_date(bill_date_text, 'YYYY/MM/DD') <  date '2025-04-01';

\echo
\echo '== B8 宽表：SELECT * 与列裁剪 =='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT * FROM customer_wide WHERE org_id = 'O-0101';

EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT customer_id, name, arpu FROM customer_wide WHERE org_id = 'O-0101';

\echo
\echo '== B9 分组聚合：各套餐 ARPU 与用量 =='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT p.category,
       count(DISTINCT s.id) AS subscriptions,
       round(sum(u.revenue) / count(DISTINCT s.id), 2) AS arpu,
       round(avg(u.data_mb), 0) AS avg_data_mb
  FROM product p
  JOIN subscription s ON s.product_id = p.id
  JOIN usage_monthly u ON u.subscription_id = s.id
 GROUP BY p.category
 ORDER BY 1;

\echo
\echo '== 并发说明 =='
\echo '并发观察建议用 pgbench 或 20 个并发 psql 会话：'
\echo '  * 不同令牌 / 不同角色并发执行 B1、B3；'
\echo '  * 观察上下文键控的计划缓存命中与每 agent 配额；'
\echo '  * 对比开启与关闭 Data Grant 时的扫描行数。'

\timing off
RESET search_path;
