--
-- 星海通信 · 客户经营分析场景 —— 权限场景
--
-- 用法：psql -v ON_ERROR_STOP=1 -v scenario_dir=<本目录的绝对路径> -f permissions.sql
--      run.sh / run.ps1 会自动传入 scenario_dir。
--
-- 主体按身份模型组织：
--   dr_*          数据角色（Data Role），Data Grant 只授给它们；
--   人员与门店     不是库内对象，以令牌进入上下文（identity/identities.txt）；
--   telecom_app   登录账号，只负责连接和提交令牌，本身不带业务权限。
--
-- 谓词读取上下文中的 claim：
--   * “我名下”“本店”：owner_employee_id / dealer_id = claim_text('sub')；
--   * 网格：org_id = claim_text('org_id')；
--   * 区域经理的组织子树：claim_json('org_path') ? org_id。
--
-- 受管表（data_grants_only）在上下文内只按 Data Grant 判定，账号的
-- GRANT 与 RLS 不再生效；没有上下文的普通连接在这些表上读不到数据。
--
-- 脚本可重复执行：先删除本场景的 Data Grant，再重建。
--

\set ON_ERROR_STOP on
\if :{?scenario_dir}
\else
  \warn 'permissions.sql 需要 -v scenario_dir=<本目录的绝对路径>，用于登记公钥文件'
  \quit
\endif
SET search_path = telecom, public;

-- 清理：只删除本库的 Data Grant。
SELECT DISTINCT format('DROP DATA GRANT IF EXISTS %I ON %I.%I', d.dgname, n.nspname, c.relname)
  FROM pg_datagrant d
  JOIN pg_class c ON c.oid = d.dgrelid
  JOIN pg_namespace n ON n.oid = c.relnamespace
 WHERE n.nspname IN ('telecom', 'legacy')
\gexec

-- 受信签发方：演示用的本地 IdP，公钥在 identity/jwks.json
\set demo_jwks 'file://' :scenario_dir '/identity/jwks.json'
SELECT count(pg_drop_trusted_issuer(iss)) AS dropped
  FROM pg_trusted_issuers WHERE iss = 'https://idp.telecom.example'
\gset
SELECT pg_create_trusted_issuer('https://idp.telecom.example', :'demo_jwks',
       'telecom', 'roles', 'sub', 2000000000,
       ARRAY['sub', 'name', 'org_id', 'org_path'], NULL, 300, true, true)
       AS created
\gset

-- 数据角色：不存在才创建（数据角色属于本库）
SELECT format('CREATE DATA ROLE %I', r)
  FROM (VALUES ('dr_sales'), ('dr_manager'), ('dr_service'), ('dr_finance'),
               ('dr_risk'), ('dr_dealer'), ('dr_analyst'), ('dr_ops_agent'),
               ('dr_netopt'), ('dr_qa'), ('dr_audit')) v(r)
 WHERE NOT EXISTS (SELECT 1 FROM pg_data_roles WHERE drname = v.r)
\gexec

-- 登录账号：集群级对象，不存在才创建
SELECT 'CREATE ROLE telecom_app LOGIN'
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'telecom_app')
\gexec
ALTER ROLE telecom_app SET search_path = telecom, public;

-- PG 原生权限只用于未受管的对象：schema 与维度表
GRANT USAGE ON SCHEMA telecom, legacy TO telecom_app;
GRANT SELECT ON org_unit, employee, dealer TO telecom_app;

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

--
-- 客户经理：本人名下客户；身份证、信用分、成本、佣金不可读
--
CREATE DATA GRANT sales_customer AS
  SELECT (id, name, phone, address, city, org_id, owner_employee_id,
          segment, value_tier, status),
  UPDATE (phone, address)
  ON customer WHERE (owner_employee_id = claim_text('sub'))
  TO dr_sales;

CREATE DATA GRANT sales_subscription AS
  SELECT (id, customer_id, product_id, msisdn, status, activated_at, arrears)
  ON subscription WHERE (owner_employee_id = claim_text('sub'))
  TO dr_sales;

CREATE DATA GRANT sales_order_g AS
  SELECT (id, customer_id, product_id, order_type, status, amount, created_at)
  ON sales_order WHERE (owner_employee_id = claim_text('sub'))
  TO dr_sales;

CREATE DATA GRANT sales_bill AS
  SELECT (id, subscription_id, period, amount, paid_amount, status)
  ON bill WHERE (owner_employee_id = claim_text('sub'))
  TO dr_sales;

CREATE DATA GRANT sales_usage AS
  SELECT (subscription_id, period, voice_min, data_mb)
  ON usage_monthly WHERE (owner_employee_id = claim_text('sub'))
  TO dr_sales;

CREATE DATA GRANT sales_lead_g AS
  SELECT (id, customer_id, stage, expected_value, created_at)
  ON sales_lead WHERE (owner_employee_id = claim_text('sub'))
  TO dr_sales;

CREATE DATA GRANT sales_target_g AS
  SELECT (org_id, employee_id, period, target_amount)
  ON sales_target WHERE (employee_id = claim_text('sub'))
  TO dr_sales;

CREATE DATA GRANT sales_ticket AS
  SELECT (id, customer_id, category, status, opened_at)
  ON ticket WHERE (org_id = claim_text('org_id'))
  TO dr_sales;

--
-- 区域经理：令牌中 org_path 列出的组织子树；看不到身份证与成本
--
CREATE DATA GRANT mgr_customer AS
  SELECT (id, name, phone, address, city, org_id, segment, value_tier, status)
  ON customer
 WHERE (claim_json('org_path') ? org_id)
  TO dr_manager;

CREATE DATA GRANT mgr_bill AS
  SELECT (id, subscription_id, org_id, period, amount, paid_amount, status)
  ON bill
 WHERE (claim_json('org_path') ? org_id)
  TO dr_manager;

CREATE DATA GRANT mgr_payment AS
  SELECT (id, bill_id, org_id, amount, method, paid_at)
  ON payment
 WHERE (claim_json('org_path') ? org_id)
  TO dr_manager;

CREATE DATA GRANT mgr_order AS
  SELECT (id, customer_id, product_id, order_type, status, org_id,
          amount, discount, commission, created_at)
  ON sales_order
 WHERE (claim_json('org_path') ? org_id)
  TO dr_manager;

CREATE DATA GRANT mgr_usage AS
  SELECT (subscription_id, org_id, period, voice_min, data_mb, revenue)
  ON usage_monthly
 WHERE (claim_json('org_path') ? org_id)
  TO dr_manager;

CREATE DATA GRANT mgr_target AS
  SELECT (org_id, employee_id, period, target_amount)
  ON sales_target
 WHERE (claim_json('org_path') ? org_id)
  TO dr_manager;

CREATE DATA GRANT mgr_ticket AS
  SELECT (id, customer_id, org_id, category, priority, status, opened_at)
  ON ticket
 WHERE (claim_json('org_path') ? org_id)
  TO dr_manager;

--
-- 客服：本网格工单；金额、信用分、身份证不可读
--
CREATE DATA GRANT service_ticket AS
  SELECT (id, customer_id, category, priority, status, content, opened_at, closed_at),
  UPDATE (status, content, closed_at)
  ON ticket WHERE (org_id = claim_text('org_id'))
  TO dr_service;

CREATE DATA GRANT service_customer AS
  SELECT (id, name, phone, address, city, status)
  ON customer WHERE (org_id = claim_text('org_id'))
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
  ON customer WHERE (dealer_id = claim_text('sub'))
  TO dr_dealer;

CREATE DATA GRANT dealer_order AS
  SELECT (id, customer_id, product_id, order_type, status, org_id, dealer_id,
          amount, discount, commission, created_at),
  UPDATE (status, dealer_id)
  ON sales_order WHERE (dealer_id = claim_text('sub'))
  TO dr_dealer;

CREATE DATA GRANT dealer_subscription AS
  SELECT (id, customer_id, product_id, msisdn, status)
  ON subscription WHERE (dealer_id = claim_text('sub'))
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

--
-- 单元格级权限：同一角色在同一张表上有多条 Grant，列清单与谓词各不相同，
-- 因此部分列只在一部分行上可读，读出时包成 CASE WHEN 谓词 THEN 列 END。
-- 这三组谓词有意不引用 claim，便于单独测量遮蔽本身的开销（bench_identity.sh masking）。
--

-- 网络优化外包：数据事件看小区与流量，语音事件看时长；短信事件不可见，对端号码始终不可读
CREATE DATA GRANT netopt_data AS
  SELECT (id, subscription_id, org_id, event_time, event_type, bytes, cell_id)
  ON usage_event WHERE (event_type = '数据')
  TO dr_netopt;

CREATE DATA GRANT netopt_voice AS
  SELECT (id, subscription_id, org_id, event_time, event_type, duration_sec)
  ON usage_event WHERE (event_type = '语音')
  TO dr_netopt;

-- 投诉质检：全部工单可见；内容、客户与时间只对服务类（投诉）工单可读
CREATE DATA GRANT qa_ticket AS
  SELECT (id, org_id, category, priority, status)
  ON ticket TO dr_qa;

CREATE DATA GRANT qa_complaint AS
  SELECT (customer_id, content, opened_at, closed_at)
  ON ticket WHERE (category = '服务')
  TO dr_qa;

-- 区域稽核：全省客户与账单可见；电话只对在网客户可读；
-- 账单金额按城市逐条授权，目前开放江海、海州、临港三市
CREATE DATA GRANT audit_customer AS
  SELECT (id, name, city, org_id, value_tier, status)
  ON customer TO dr_audit;

CREATE DATA GRANT audit_customer_phone AS
  SELECT (phone)
  ON customer WHERE (status = '在网')
  TO dr_audit;

CREATE DATA GRANT audit_bill AS
  SELECT (id, subscription_id, org_id, period, status)
  ON bill TO dr_audit;

CREATE DATA GRANT audit_bill_o01 AS
  SELECT (amount, paid_amount)
  ON bill WHERE (org_id IN ('O-0101', 'O-0102', 'O-0103', 'O-0104'))
  TO dr_audit;

CREATE DATA GRANT audit_bill_o02 AS
  SELECT (amount, paid_amount)
  ON bill WHERE (org_id IN ('O-0201', 'O-0202', 'O-0203', 'O-0204'))
  TO dr_audit;

CREATE DATA GRANT audit_bill_o03 AS
  SELECT (amount, paid_amount)
  ON bill WHERE (org_id IN ('O-0301', 'O-0302', 'O-0303', 'O-0304'))
  TO dr_audit;

RESET search_path;
