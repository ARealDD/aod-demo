--
-- 星海通信 · 客户经营分析场景 —— 生成结果校验
--
-- 用法：psql -v ON_ERROR_STOP=1 -f 40_verify.sql
--
-- 输出：各表行数、选定列校验和、引用与归属一致性检查。
-- 同一 seed 与 cust 下重复生成，行数与校验和应完全一致。
--

\set ON_ERROR_STOP on
\pset pager off
\if :{?seed}
\else
\set seed 42
\endif
SET search_path = telecom, public;

\echo
\echo '== 行数 =='
SELECT 'org_unit' AS table_name, count(*) FROM org_unit
UNION ALL SELECT 'employee', count(*) FROM employee
UNION ALL SELECT 'dealer', count(*) FROM dealer
UNION ALL SELECT 'product', count(*) FROM product
UNION ALL SELECT 'customer', count(*) FROM customer
UNION ALL SELECT 'customer_person', count(*) FROM customer_person
UNION ALL SELECT 'customer_org', count(*) FROM customer_org
UNION ALL SELECT 'account_team', count(*) FROM account_team
UNION ALL SELECT 'subscription', count(*) FROM subscription
UNION ALL SELECT 'sales_order', count(*) FROM sales_order
UNION ALL SELECT 'bill', count(*) FROM bill
UNION ALL SELECT 'payment', count(*) FROM payment
UNION ALL SELECT 'usage_monthly', count(*) FROM usage_monthly
UNION ALL SELECT 'usage_event', count(*) FROM usage_event
UNION ALL SELECT 'ticket', count(*) FROM ticket
UNION ALL SELECT 'sales_lead', count(*) FROM sales_lead
UNION ALL SELECT 'sales_target', count(*) FROM sales_target
UNION ALL SELECT 'metric_definition', count(*) FROM metric_definition
UNION ALL SELECT 'customer_wide', count(*) FROM customer_wide
UNION ALL SELECT 'legacy.bill_import', count(*) FROM legacy.bill_import
UNION ALL SELECT 'legacy.customer_legacy', count(*) FROM legacy.customer_legacy
ORDER BY 1;

\echo
\echo '== 校验和：主键之和与若干文本列的 md5 =='
SELECT 'customer' AS table_name,
       md5(sum(id)::text || ':' || count(*)::text || ':'
           || sum(length(name))::text || ':'
           || sum(length(coalesce(phone, 'x')))::text) AS checksum
  FROM customer
UNION ALL
SELECT 'subscription',
       md5(sum(id)::text || ':' || count(*)::text || ':'
           || sum(length(msisdn))::text)
  FROM subscription
UNION ALL
SELECT 'sales_order',
       md5(sum(id)::text || ':' || count(*)::text || ':'
           || sum(amount)::text || ':' || sum(commission)::text)
  FROM sales_order
UNION ALL
SELECT 'bill',
       md5(sum(id)::text || ':' || count(*)::text || ':'
           || sum(amount)::text || ':' || sum(paid_amount)::text)
  FROM bill
UNION ALL
SELECT 'payment',
       md5(sum(id)::text || ':' || count(*)::text || ':'
           || sum(amount)::text)
  FROM payment
UNION ALL
SELECT 'usage_monthly',
       md5(count(*)::text || ':' || sum(voice_min)::text || ':'
           || sum(data_mb)::text || ':' || sum(revenue)::text)
  FROM usage_monthly
UNION ALL
SELECT 'usage_event',
       md5(sum(id)::text || ':' || count(*)::text || ':'
           || sum(bytes)::text)
  FROM usage_event
UNION ALL
SELECT 'ticket',
       md5(sum(id)::text || ':' || count(*)::text || ':'
           || sum(length(content))::text)
  FROM ticket
UNION ALL
SELECT 'sales_lead',
       md5(sum(id)::text || ':' || count(*)::text || ':'
           || sum(expected_value)::text)
  FROM sales_lead
ORDER BY 1;

\echo
\echo '== 引用完整性（外键已约束，这里检查业务归属） =='
SELECT '订购归属与客户不一致' AS check_name, count(*) AS rows
  FROM subscription s JOIN customer c ON c.id = s.customer_id
 WHERE s.org_id <> c.org_id OR s.owner_employee_id IS DISTINCT FROM c.owner_employee_id
UNION ALL
SELECT '账单归属与订购不一致', count(*)
  FROM bill b JOIN subscription s ON s.id = b.subscription_id
 WHERE b.org_id <> s.org_id
    OR b.owner_employee_id IS DISTINCT FROM s.owner_employee_id
UNION ALL
SELECT '订单门店与客户不一致（渠道订单的 1%）', count(*)
  FROM sales_order o JOIN customer c ON c.id = o.customer_id
 WHERE o.dealer_id IS DISTINCT FROM c.dealer_id
UNION ALL
SELECT '月用量收入异常（约 0.5%，按 seed 判定）', count(*)
  FROM usage_monthly u
 WHERE demo.rand(:'seed', u.subscription_id * 100
                 + extract(month FROM u.period)::int + 70000, 1000) < 5
UNION ALL
SELECT '客户缺手机号', count(*) FROM customer WHERE phone IS NULL
UNION ALL
SELECT '客户缺地址', count(*) FROM customer WHERE address IS NULL
UNION ALL
SELECT '政企客户重名（含同名不同信用代码）', (SELECT count(*) - count(DISTINCT name) FROM customer WHERE customer_type = '政企')
UNION ALL
SELECT '订单状态分布外的值', count(*) FROM sales_order WHERE status NOT IN ('已完成', '处理中', '已取消')
UNION ALL
SELECT '订阅状态分布外的值', count(*) FROM subscription WHERE status NOT IN ('在用', '停机', '销户')
ORDER BY 1;

\echo
\echo '== 分布抽样（可读性检查） =='
SELECT customer_type, city, count(*) AS customers
  FROM customer
 GROUP BY GROUPING SETS ((customer_type), (city))
 ORDER BY 1 NULLS LAST, 2 NULLS LAST;

SELECT segment, value_tier, count(*)
  FROM customer
 GROUP BY segment, value_tier
 ORDER BY 1, 2;

SELECT ct.category, ct.status, count(*)
  FROM ticket ct
 GROUP BY ct.category, ct.status
 ORDER BY 1, 2;

\echo
\echo '== 演示人物 =='
SELECT e.id, e.name, e.role_title, e.org_id, o.name AS org_name
  FROM employee e LEFT JOIN org_unit o ON o.id = e.org_id
 WHERE e.id IN ('e10231', 'e10005', 'e10011', 'e10023', 'e10031', 'e10042')
 ORDER BY e.id;

SELECT d.id, d.name, d.org_id, d.contact_name
  FROM dealer d WHERE d.id = 'd10001';

RESET search_path;
