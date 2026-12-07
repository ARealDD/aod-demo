--
-- 星海通信 · 客户经营分析场景 —— 旧系统与数据质量
--
-- 用法：psql -v ON_ERROR_STOP=1 -v cust=105000 -v seed=42 -f 30_legacy.sql
--
-- 这部分有意保留“不理想但真实”的结构：
--   * legacy.bill_import 全部为 text，日期、金额格式不统一，无主键、无索引；
--   * legacy.customer_legacy 用 PG 的 GRANT + RLS 授权，作为 Data Grant 的对照；
--   * 少量客户与订单的归属信息不一致，用于演示数据质量与写后置条件。
--

\set ON_ERROR_STOP on
\if :{?seed}
\else
\set seed 42
\endif
\if :{?cust}
\else
\set cust 105000
\endif

SET search_path = demo, telecom, public;
SET synchronous_commit = off;

--
-- 旧系统账单导入：金额带千分位、日期用斜杠、状态用缩写
--
INSERT INTO legacy.bill_import
    (bill_no, customer_name, amount_text, bill_date_text, status_text, raw_line)
SELECT
  'LB' || lpad(g::text, 9, '0'),
  c.name,
  to_char((demo.rand(:'seed', g + 100000, 200000) + 3000) / 100.0, 'FM999,999,990.00'),
  to_char(date '2025-01-01' + demo.rand(:'seed', g + 101000, 330), 'FMYYYY/FMMM/FMDD'),
  (ARRAY['已缴','Y','未缴','N','部分'])[1 + demo.rand(:'seed', g + 102000, 5)],
  'LB' || lpad(g::text, 9, '0') || '|' || c.name || '|'
    || demo.rand(:'seed', g + 103000, 99999)::text
FROM generate_series(1, :cust * 6) g
CROSS JOIN LATERAL (
  SELECT name FROM telecom.customer WHERE id = 1 + (g - 1) % :cust
) c;

--
-- 旧系统客户表：文本字段、代码字段，用 PG 的 GRANT 与 RLS 授权
--
INSERT INTO legacy.customer_legacy
    (cust_no, cust_name, phone_text, address_text, owner_code, org_code, created_text)
SELECT
  'C' || lpad(c.id::text, 8, '0'),
  c.name,
  coalesce(c.phone, ''),
  coalesce(c.address, ''),
  coalesce(c.owner_employee_id, ''),
  c.org_id,
  to_char(c.created_at, 'YYYY-MM-DD')
FROM telecom.customer c;

ALTER TABLE legacy.customer_legacy ENABLE ROW LEVEL SECURITY;
CREATE POLICY customer_legacy_own ON legacy.customer_legacy
  FOR SELECT USING (owner_code = current_user);
CREATE POLICY customer_legacy_write ON legacy.customer_legacy
  FOR UPDATE USING (owner_code = current_user) WITH CHECK (owner_code = current_user);

--
-- 数据质量：约 1% 的订单归属门店与客户归属不一致
--
UPDATE telecom.sales_order so
   SET dealer_id = 'd' || (10000 + 1 + demo.rand(:'seed', so.id + 104000, 120))::text
 WHERE so.dealer_id IS NOT NULL
   AND demo.rand(:'seed', so.id + 105000, 1000) < 10;

--
-- 数据质量：约 1% 的政企客户与已有客户同名但信用代码不同（登记重名）
--
UPDATE telecom.customer c
   SET name = (SELECT c2.name
                 FROM telecom.customer c2
                WHERE c2.customer_type = '政企' AND c2.id <> c.id
                ORDER BY c2.id
                LIMIT 1 OFFSET (c.id % 50))
 WHERE c.customer_type = '政企'
   AND demo.rand(:'seed', c.id + 106000, 100) < 1;

RESET search_path;
