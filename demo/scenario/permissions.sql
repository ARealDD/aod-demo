--
-- 星海通信 · 客户经营分析场景 —— 权限场景
--
-- 用法：psql -v ON_ERROR_STOP=1 -f permissions.sql
--
-- 演示形态：用 PG 角色承载矩阵中的主体。
--   dr_*          角色组，对应身份模型里的 Data Role；
--   e10xxx / d10001  具体人员与门店账号，是角色组成员。
--
-- 当前内核的谓词只能引用表列与会话函数，因此：
--   * “我名下”用 owner_employee_id = current_user 表达；
--   * 组织子树用显式 org_id 列表表达，一个城市一个 Grant；
--   * 身份模型落地后，这些谓词改为引用令牌 claim，角色数收敛为 8 个。
--
-- 脚本可重复执行：先删除本场景的 Data Grant 与角色，再重建。
--

\set ON_ERROR_STOP on
SET search_path = telecom, public;

-- 清理：只删除本库的 Data Grant。
-- 角色是集群级对象，可能被同一集群里的其他演示库引用，因此不删除、只补建。
SELECT DISTINCT format('DROP DATA GRANT IF EXISTS %I ON %I.%I', d.dgname, n.nspname, c.relname)
  FROM pg_datagrant d
  JOIN pg_class c ON c.oid = d.dgrelid
  JOIN pg_namespace n ON n.oid = c.relnamespace
 WHERE n.nspname IN ('telecom', 'legacy')
\gexec

-- 主体：不存在才创建
SELECT format('CREATE ROLE %I', r)
  FROM (VALUES ('dr_sales'), ('dr_manager'), ('dr_service'), ('dr_finance'),
               ('dr_risk'), ('dr_dealer'), ('dr_analyst'), ('dr_ops_agent')) v(r)
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = v.r)
\gexec

-- 演示人物：不存在才创建，并加入对应角色组
SELECT format('CREATE ROLE %I IN ROLE %I', r, g)
  FROM (VALUES ('e10231', 'dr_sales'),     -- 王建国，江北网格客户经理
               ('e10005', 'dr_manager'),   -- 李国强，江海市区域经理
               ('e10011', 'dr_finance'),   -- 陈敏，省公司财务
               ('e10023', 'dr_service'),   -- 周晓燕，江北网格客服
               ('e10031', 'dr_risk'),      -- 赵磊，省公司风控
               ('e10042', 'dr_analyst'),   -- 林悦，省公司数据分析
               ('d10001', 'dr_dealer')) v(r, g)   -- 周老板，周氏通讯江北店
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = v.r)
\gexec

-- PG 原生 schema 与表权限：Data Grant 不替代 GRANT
GRANT USAGE ON SCHEMA telecom, legacy
TO dr_sales, dr_manager, dr_service, dr_finance, dr_risk, dr_dealer,
   dr_analyst, dr_ops_agent;

GRANT SELECT ON
  customer, customer_person, customer_org, subscription, sales_order,
  bill, payment, usage_monthly, usage_event, ticket, sales_lead,
  sales_target, product, org_unit, employee, dealer, customer_wide
TO dr_sales, dr_manager, dr_service, dr_finance, dr_risk, dr_dealer,
   dr_analyst, dr_ops_agent;

GRANT UPDATE (phone, address) ON customer TO dr_sales;

-- 产品：成本只对区域经理与财务开放
CREATE DATA GRANT product_sales AS SELECT (id, name, category, monthly_fee)
  ON product TO dr_sales;
CREATE DATA GRANT product_mgr AS SELECT (id, name, category, monthly_fee, cost, attrs)
  ON product TO dr_manager;
CREATE DATA GRANT product_fin AS SELECT ON product TO dr_finance;
CREATE DATA GRANT product_dealer AS SELECT (id, name, category, monthly_fee)
  ON product TO dr_dealer;
CREATE DATA GRANT product_analyst AS SELECT (id, name, category, monthly_fee, attrs)
  ON product TO dr_analyst;
CREATE DATA GRANT product_ops AS SELECT (id, category)
  ON product TO dr_ops_agent;
GRANT UPDATE (status, content, closed_at) ON ticket TO dr_service;
GRANT UPDATE (paid_amount, status) ON bill TO dr_finance;
GRANT INSERT ON payment TO dr_finance;
GRANT UPDATE (status, dealer_id) ON sales_order TO dr_dealer;

ALTER TABLE customer        SET (data_grants_only = on);
ALTER TABLE customer_person SET (data_grants_only = on);
ALTER TABLE customer_org    SET (data_grants_only = on);
ALTER TABLE subscription    SET (data_grants_only = on);
ALTER TABLE sales_order     SET (data_grants_only = on);
ALTER TABLE bill            SET (data_grants_only = on);
ALTER TABLE payment         SET (data_grants_only = on);
ALTER TABLE usage_monthly   SET (data_grants_only = on);
ALTER TABLE usage_event     SET (data_grants_only = on);
ALTER TABLE ticket          SET (data_grants_only = on);
ALTER TABLE sales_lead      SET (data_grants_only = on);
ALTER TABLE sales_target    SET (data_grants_only = on);
ALTER TABLE customer_wide   SET (data_grants_only = on);
ALTER TABLE product         SET (data_grants_only = on);

--
-- 客户经理：本人名下客户；身份证、信用分、成本、佣金不可读
--
CREATE DATA GRANT sales_customer AS
  SELECT (id, name, phone, address, city, org_id, owner_employee_id,
          segment, value_tier, status),
  UPDATE (phone, address)
  ON customer WHERE (owner_employee_id = current_user::text)
  TO dr_sales;

CREATE DATA GRANT sales_subscription AS
  SELECT (id, customer_id, product_id, msisdn, status, activated_at, arrears)
  ON subscription WHERE (owner_employee_id = current_user::text)
  TO dr_sales;

CREATE DATA GRANT sales_order_g AS
  SELECT (id, customer_id, product_id, order_type, status, amount, created_at)
  ON sales_order WHERE (owner_employee_id = current_user::text)
  TO dr_sales;

CREATE DATA GRANT sales_bill AS
  SELECT (id, subscription_id, period, amount, paid_amount, status)
  ON bill WHERE (owner_employee_id = current_user::text)
  TO dr_sales;

CREATE DATA GRANT sales_usage AS
  SELECT (subscription_id, period, voice_min, data_mb)
  ON usage_monthly WHERE (owner_employee_id = current_user::text)
  TO dr_sales;

CREATE DATA GRANT sales_lead_g AS
  SELECT (id, customer_id, stage, expected_value, created_at)
  ON sales_lead WHERE (owner_employee_id = current_user::text)
  TO dr_sales;

CREATE DATA GRANT sales_target_g AS
  SELECT (org_id, employee_id, period, target_amount)
  ON sales_target WHERE (employee_id = current_user::text)
  TO dr_sales;

CREATE DATA GRANT sales_ticket AS
  SELECT (id, customer_id, category, status, opened_at)
  ON ticket WHERE (org_id = 'O-0101')
  TO dr_sales;

--
-- 区域经理：江海市（地市 + 4 个网格）；看不到身份证与成本
-- 身份模型落地后，这里改成一条件 org_id = ANY(claim.org_path)
--
CREATE DATA GRANT mgr_customer AS
  SELECT (id, name, phone, address, city, org_id, segment, value_tier, status)
  ON customer
 WHERE (org_id IN ('O-01', 'O-0101', 'O-0102', 'O-0103', 'O-0104'))
  TO dr_manager;

CREATE DATA GRANT mgr_bill AS
  SELECT (id, subscription_id, org_id, period, amount, paid_amount, status)
  ON bill
 WHERE (org_id IN ('O-01', 'O-0101', 'O-0102', 'O-0103', 'O-0104'))
  TO dr_manager;

CREATE DATA GRANT mgr_payment AS
  SELECT (id, bill_id, org_id, amount, method, paid_at)
  ON payment
 WHERE (org_id IN ('O-01', 'O-0101', 'O-0102', 'O-0103', 'O-0104'))
  TO dr_manager;

CREATE DATA GRANT mgr_order AS
  SELECT (id, customer_id, product_id, order_type, status, org_id,
          amount, discount, commission, created_at)
  ON sales_order
 WHERE (org_id IN ('O-01', 'O-0101', 'O-0102', 'O-0103', 'O-0104'))
  TO dr_manager;

CREATE DATA GRANT mgr_usage AS
  SELECT (subscription_id, org_id, period, voice_min, data_mb, revenue)
  ON usage_monthly
 WHERE (org_id IN ('O-01', 'O-0101', 'O-0102', 'O-0103', 'O-0104'))
  TO dr_manager;

CREATE DATA GRANT mgr_target AS
  SELECT (org_id, employee_id, period, target_amount)
  ON sales_target
 WHERE (org_id IN ('O-01', 'O-0101', 'O-0102', 'O-0103', 'O-0104'))
  TO dr_manager;

CREATE DATA GRANT mgr_ticket AS
  SELECT (id, customer_id, org_id, category, priority, status, opened_at)
  ON ticket
 WHERE (org_id IN ('O-01', 'O-0101', 'O-0102', 'O-0103', 'O-0104'))
  TO dr_manager;

--
-- 客服：本网格工单；金额、信用分、身份证不可读
--
CREATE DATA GRANT service_ticket AS
  SELECT (id, customer_id, category, priority, status, content, opened_at, closed_at),
  UPDATE (status, content, closed_at)
  ON ticket WHERE (org_id = 'O-0101')
  TO dr_service;

CREATE DATA GRANT service_customer AS
  SELECT (id, name, phone, address, city, status)
  ON customer WHERE (org_id = 'O-0101')
  TO dr_service;

--
-- 财务：全省账单与缴费；客户联系方式不可读
--
CREATE DATA GRANT fin_customer AS
  SELECT (id, name, city, org_id, value_tier, status)
  ON customer TO dr_finance;

CREATE DATA GRANT fin_bill AS
  SELECT, UPDATE (paid_amount, status)
  ON bill TO dr_finance;

CREATE DATA GRANT fin_payment AS
  SELECT, INSERT (bill_id, org_id, amount, method, account_no, paid_at)
  ON payment TO dr_finance;

CREATE DATA GRANT fin_order AS
  SELECT (id, customer_id, org_id, order_type, status, amount, discount,
          commission, created_at)
  ON sales_order TO dr_finance;

CREATE DATA GRANT fin_ticket AS
  SELECT (id, customer_id, category, status, opened_at)
  ON ticket TO dr_finance;

--
-- 风控：全省信用分、欠费与账龄；联系方式不可读
--
CREATE DATA GRANT risk_customer AS
  SELECT (id, name, city, org_id, value_tier, credit_score, status)
  ON customer TO dr_risk;

CREATE DATA GRANT risk_subscription AS
  SELECT (id, customer_id, org_id, status, activated_at, credit_limit, arrears)
  ON subscription TO dr_risk;

CREATE DATA GRANT risk_bill AS
  SELECT (id, subscription_id, org_id, period, amount, paid_amount, status, due_date)
  ON bill TO dr_risk;

CREATE DATA GRANT risk_usage AS
  SELECT (subscription_id, org_id, period, voice_min, data_mb)
  ON usage_monthly TO dr_risk;

CREATE DATA GRANT risk_ticket AS
  SELECT (id, customer_id, category, status, content, opened_at)
  ON ticket TO dr_risk;

--
-- 渠道：本店订单与佣金
--
CREATE DATA GRANT dealer_customer AS
  SELECT (id, name, phone, city, status)
  ON customer WHERE (dealer_id = current_user::text)
  TO dr_dealer;

CREATE DATA GRANT dealer_order AS
  SELECT (id, customer_id, product_id, order_type, status, org_id, dealer_id,
          amount, discount, commission, created_at),
  UPDATE (status, dealer_id)
  ON sales_order WHERE (dealer_id = current_user::text)
  TO dr_dealer;

CREATE DATA GRANT dealer_subscription AS
  SELECT (id, customer_id, product_id, msisdn, status)
  ON subscription WHERE (dealer_id = current_user::text)
  TO dr_dealer;

--
-- 分析师：只有维度与聚合口径，客户标识全部遮蔽
--
CREATE DATA GRANT analyst_customer AS
  SELECT (id, city, org_id, segment, value_tier, status)
  ON customer TO dr_analyst;

CREATE DATA GRANT analyst_subscription AS
  SELECT (id, product_id, org_id, status)
  ON subscription TO dr_analyst;

CREATE DATA GRANT analyst_bill AS
  SELECT (id, subscription_id, org_id, period, amount)
  ON bill TO dr_analyst;

CREATE DATA GRANT analyst_usage AS
  SELECT (subscription_id, org_id, period, voice_min, data_mb, revenue)
  ON usage_monthly TO dr_analyst;

CREATE DATA GRANT analyst_ticket AS
  SELECT (id, category, priority, status, opened_at)
  ON ticket TO dr_analyst;

CREATE DATA GRANT analyst_order AS
  SELECT (id, product_id, order_type, status, org_id, amount, created_at)
  ON sales_order TO dr_analyst;

CREATE DATA GRANT analyst_org AS
  SELECT (customer_id, industry, scale)
  ON customer_org TO dr_analyst;

--
-- 运营 agent：只做监控与聚合，不看客户明细
--
CREATE DATA GRANT ops_usage AS
  SELECT (subscription_id, org_id, period, voice_min, data_mb)
  ON usage_monthly TO dr_ops_agent;

CREATE DATA GRANT ops_ticket AS
  SELECT (id, org_id, category, priority, status, opened_at)
  ON ticket TO dr_ops_agent;

CREATE DATA GRANT ops_subscription AS
  SELECT (id, org_id, status)
  ON subscription TO dr_ops_agent;

RESET search_path;
