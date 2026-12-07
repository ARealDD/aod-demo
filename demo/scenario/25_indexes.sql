--
-- 星海通信 · 客户经营分析场景 —— 索引
--
-- 用法：psql -v ON_ERROR_STOP=1 -f 25_indexes.sql
--
-- 生成数据时先不建索引，数据写完后统一创建，
-- 避免逐行维护索引带来的随机写。
--

SET search_path = telecom, public;

--
-- 索引：覆盖常见的范围列与关联列。
-- status、city 上的索引选择度低，保留下来用于观察计划选择。
--
CREATE INDEX employee_org_idx ON employee (org_id);
CREATE INDEX customer_owner_idx ON customer (owner_employee_id);
CREATE INDEX customer_org_idx ON customer (org_id);
CREATE INDEX customer_dealer_idx ON customer (dealer_id);
CREATE INDEX customer_city_idx ON customer (city);
CREATE INDEX customer_status_idx ON customer (status);
CREATE INDEX customer_phone_idx ON customer (phone);

CREATE INDEX subscription_customer_idx ON subscription (customer_id);
CREATE INDEX subscription_org_idx ON subscription (org_id);
CREATE INDEX subscription_owner_idx ON subscription (owner_employee_id);
CREATE INDEX subscription_msisdn_idx ON subscription (msisdn);
CREATE INDEX subscription_product_idx ON subscription (product_id);

CREATE INDEX sales_order_customer_idx ON sales_order (customer_id);
CREATE INDEX sales_order_org_idx ON sales_order (org_id);
CREATE INDEX sales_order_owner_idx ON sales_order (owner_employee_id);
CREATE INDEX sales_order_dealer_idx ON sales_order (dealer_id);
CREATE INDEX sales_order_created_idx ON sales_order (created_at);

CREATE INDEX bill_subscription_idx ON bill (subscription_id);
CREATE INDEX bill_org_idx ON bill (org_id);
CREATE INDEX bill_owner_idx ON bill (owner_employee_id);
CREATE INDEX bill_period_idx ON bill (period);

CREATE INDEX payment_bill_idx ON payment (bill_id);
CREATE INDEX payment_org_idx ON payment (org_id);
CREATE INDEX payment_paid_idx ON payment (paid_at);

CREATE INDEX usage_monthly_org_idx ON usage_monthly (org_id);
CREATE INDEX usage_monthly_owner_idx ON usage_monthly (owner_employee_id);
CREATE INDEX usage_monthly_period_idx ON usage_monthly (period);

CREATE INDEX usage_event_subscription_idx ON usage_event (subscription_id);
CREATE INDEX usage_event_time_idx ON usage_event (event_time);

CREATE INDEX ticket_customer_idx ON ticket (customer_id);
CREATE INDEX ticket_org_idx ON ticket (org_id);
CREATE INDEX ticket_handler_idx ON ticket (handler_employee_id);
CREATE INDEX ticket_status_idx ON ticket (status);
CREATE INDEX ticket_opened_idx ON ticket (opened_at);

CREATE INDEX sales_lead_customer_idx ON sales_lead (customer_id);
CREATE INDEX sales_lead_org_idx ON sales_lead (org_id);
CREATE INDEX sales_lead_owner_idx ON sales_lead (owner_employee_id);

CREATE INDEX sales_target_employee_idx ON sales_target (employee_id);

RESET search_path;
