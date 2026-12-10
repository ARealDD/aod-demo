--
-- 星海通信 · 客户经营分析场景 —— NL2SQL 问题库演练
--
-- 用法：psql -v ON_ERROR_STOP=1 -f 60_scenarios.sql
--      前提：已执行 20_generate.sql、30_legacy.sql、permissions.sql
--
-- 每条问题以某个主体执行，注释写明期望看到的结果。
-- 这里写的是“应用生成的 SQL”最终形态，用来验证权限语义；
-- 真实 NL2SQL 由应用根据 metric_definition 与中文 COMMENT 生成。
--
-- 主体切换：以登录账号 telecom_app 重新连接，并带上该人员的令牌。
-- 人员令牌作为最终用户令牌提交（人直接连接），运营 agent 的令牌作为
-- 访问令牌提交。令牌在 identity/tokens.psql 中。
--

\set ON_ERROR_STOP on
\pset pager off
\ir identity/tokens.psql

\set demo_conn 'postgresql:///' :DBNAME '?host=' :HOST '&port=' :PORT '&user=telecom_app'
\set as_e10231 :demo_conn '&end_user_token=' :tok_e10231
\set as_e10005 :demo_conn '&end_user_token=' :tok_e10005
\set as_e10011 :demo_conn '&end_user_token=' :tok_e10011
\set as_e10023 :demo_conn '&end_user_token=' :tok_e10023
\set as_e10031 :demo_conn '&end_user_token=' :tok_e10031
\set as_e10042 :demo_conn '&end_user_token=' :tok_e10042
\set as_d10001 :demo_conn '&end_user_token=' :tok_d10001
\set as_ops_agent :demo_conn '&identity_token=' :tok_ops_agent
\set as_v10001 :demo_conn '&end_user_token=' :tok_v10001
\set as_q10001 :demo_conn '&end_user_token=' :tok_q10001
\set as_a10001 :demo_conn '&end_user_token=' :tok_a10001

\echo
\echo '== Q0 王建国连接后的上下文 =='
\echo '期望：主体 e10231，角色 dr_sales，claim 含姓名与网格'
\c :as_e10231
SELECT subject, roles, claims FROM pg_context_info();

\echo
\echo '== Q1 王建国：我名下这个月流量下降超过 30% 的高价值客户 =='
\echo '期望：只出现 owner = e10231 的客户；id_number、credit_score 为 NULL'
SELECT c.id, c.name, c.phone, c.segment,
       c.id_number, c.credit_score,
       round((prev.data_mb - cur.data_mb) * 100.0 / prev.data_mb, 1) AS drop_pct
  FROM customer c
  JOIN subscription s ON s.customer_id = c.id
  JOIN usage_monthly cur
    ON cur.subscription_id = s.id AND cur.period = date '2025-11-01'
  JOIN usage_monthly prev
    ON prev.subscription_id = s.id AND prev.period = date '2025-10-01'
 WHERE cur.data_mb < prev.data_mb * 0.7
   AND c.value_tier = '高价值'
 ORDER BY drop_pct DESC
 LIMIT 10;

\echo
\echo '== Q2 李国强：江北区各网格新增宽带订单金额排名 =='
\echo '期望：只出现江海市 4 个网格；其他城市 0 行'
\c :as_e10005
SELECT o.id AS org_id, o.name AS org_name, count(*) AS orders,
       sum(so.amount - so.discount) AS amount
  FROM sales_order so
  JOIN org_unit o ON o.id = so.org_id
  JOIN product p ON p.id = so.product_id
 WHERE p.category = '家庭宽带'
 GROUP BY o.id, o.name
 ORDER BY amount DESC;
-- 同一问题换小王执行：只见江北网格
\c :as_e10231
SELECT count(*) AS visible_orders FROM sales_order;

\echo
\echo '== Q3 陈敏：全省欠费账龄分布与本月回款率 =='
\echo '期望：金额可见；客户电话、地址为 NULL'
\c :as_e10011
SELECT CASE WHEN date '2025-12-31' - b.due_date <= 30 THEN '1-30 天'
            WHEN date '2025-12-31' - b.due_date <= 90 THEN '31-90 天'
            ELSE '90 天以上' END AS aging,
       count(*) AS bills,
       sum(b.amount - b.paid_amount) AS outstanding
  FROM bill b
 WHERE b.amount > b.paid_amount
 GROUP BY 1
 ORDER BY 1;

SELECT round(sum(b.paid_amount) * 100.0 / sum(b.amount), 2) AS collection_rate
  FROM bill b
 WHERE b.period = date '2025-11-01';

SELECT count(*) AS customers,
       count(phone) AS readable_phones
  FROM customer;

\echo
\echo '== Q4 周晓燕：本网格最近几单投诉处理到哪了 =='
\echo '期望：能看到工单内容与客户电话；账单金额不出现在结果里'
\c :as_e10023
SELECT c.id, c.name, c.phone, t.category, t.status, t.opened_at,
       left(t.content, 24) AS content
  FROM ticket t
  JOIN customer c ON c.id = t.customer_id
 WHERE t.category = '服务'
 ORDER BY t.opened_at DESC
 LIMIT 5;

\echo
\echo '== Q5 赵磊：信用分低于 600 且连续两月欠费的客户 =='
\echo '期望：信用分可见；电话、地址为 NULL'
\c :as_e10031
SELECT c.id, c.name, c.credit_score, c.phone,
       count(*) FILTER (WHERE b.amount > b.paid_amount) AS unpaid_months,
       sum(b.amount - b.paid_amount) AS outstanding
  FROM customer c
  JOIN subscription s ON s.customer_id = c.id
  JOIN bill b ON b.subscription_id = s.id
 WHERE c.credit_score < 600
 GROUP BY c.id, c.name, c.credit_score, c.phone
HAVING count(*) FILTER (WHERE b.amount > b.paid_amount) >= 2
 ORDER BY outstanding DESC
 LIMIT 10;

\echo
\echo '== Q6 周老板：我门店本月佣金与订单 =='
\echo '期望：只出现 dealer_id = d10001 的订单；其他门店 0 行'
\c :as_d10001
SELECT count(*) AS orders,
       sum(so.amount - so.discount) AS amount,
       sum(so.commission) AS commission
  FROM sales_order so
 WHERE so.dealer_id = 'd10001';

SELECT count(*) AS other_dealers
  FROM sales_order so
 WHERE so.dealer_id <> 'd10001';

SELECT dealer_id, count(*) FROM sales_order GROUP BY dealer_id;

\echo
\echo '== Q7 林悦：各套餐 ARPU 与离网率 =='
\echo '期望：只见聚合结果；客户姓名、电话为 NULL'
\c :as_e10042
SELECT p.category,
       count(DISTINCT s.id) AS subscriptions,
       round(avg(u.revenue), 2) AS arpu,
       round(count(*) FILTER (WHERE s.status = '销户') * 100.0 / count(*), 2) AS churn_pct
  FROM product p
  JOIN subscription s ON s.product_id = p.id
  JOIN usage_monthly u ON u.subscription_id = s.id
 GROUP BY p.category
 ORDER BY arpu DESC;

SELECT count(*) AS customers, count(name) AS readable_names FROM customer;

\echo
\echo '== Q8 王建国：把本人客户张三的联系电话改成新号码 =='
\echo '期望：本人客户更新成功（这里取名下第一个客户）；他人客户 0 行'
\c :as_e10231
WITH target AS (
  SELECT id FROM customer WHERE owner_employee_id = 'e10231' ORDER BY id LIMIT 1
)
UPDATE customer c
   SET phone = '13900000001'
  FROM target
 WHERE c.id = target.id
 RETURNING c.id, c.name, c.phone;

-- 他人的客户：0 行，不报错
UPDATE customer c
   SET phone = '13900000002'
 WHERE c.id NOT IN (SELECT id FROM customer);

\echo
\echo '== Q9 写后置条件：渠道把订单改到别的门店 =='
\echo '期望：报 new row violates data grants（新行不再满足行谓词）'
\set ON_ERROR_STOP off
\c :as_d10001
UPDATE sales_order
   SET dealer_id = 'd10002'
 WHERE dealer_id = 'd10001'
   AND id = (SELECT min(id) FROM sales_order WHERE dealer_id = 'd10001');

\echo
\echo '== Q10 整行引用：写语句引用全部列 =='
\echo '期望：报 column "customer_type" ... is not readable under data grants'
\c :as_e10231
UPDATE customer SET phone = '13900000003'
 WHERE customer IS NOT NULL;

\set ON_ERROR_STOP on
\echo
\echo '== Q11 聚合里的遮蔽值 =='
\echo '期望：count(*) 计入行；count(phone) 只计入可读的单元格'
SELECT count(*) AS rows, count(phone) AS phones, count(id_number) AS id_numbers
  FROM customer;

\echo
\echo '== Q12 运营 agent：只看监控口径，不看客户明细 =='
\echo '期望：工单按网格聚合可见；客户表 0 行（没有授给 dr_ops_agent 的 Grant）'
\c :as_ops_agent
SELECT org_id, count(*) AS open_tickets
  FROM ticket
 WHERE status <> '已结单'
 GROUP BY org_id
 ORDER BY open_tickets DESC
 LIMIT 5;

SELECT count(*) AS visible_customers FROM customer;

\echo
\echo '== Q13 星联网优（网络优化外包）：同一列在不同行上可读性不同 =='
\echo '期望：短信事件不可见；流量只在数据事件上可读，时长只在语音事件上可读；对端号码全为 NULL'
\c :as_v10001
SELECT event_type, count(*) AS events,
       count(bytes) AS readable_bytes,
       count(duration_sec) AS readable_duration,
       count(peer_number) AS readable_peer
  FROM usage_event
 GROUP BY event_type
 ORDER BY event_type;

\echo '流量最高的 5 个小区（cell_id 只在数据事件上可读）'
SELECT cell_id, round(sum(bytes) / 1048576.0, 1) AS mb
  FROM usage_event
 WHERE event_type = '数据'
 GROUP BY cell_id
 ORDER BY mb DESC
 LIMIT 5;

\echo
\echo '== Q14 孙婷（投诉质检）：投诉工单的内容与时间可读，其他工单只见类别与状态 =='
\echo '期望：只有服务类工单的 content 可读；is_column_authorized 区分“无权”与“本来为空”'
\c :as_q10001
SELECT category, count(*) AS tickets,
       count(content) AS readable_content,
       count(*) FILTER (WHERE is_column_authorized(content)) AS authorized_content
  FROM ticket
 GROUP BY category
 ORDER BY category;

\echo '“最近 5 条投诉”：ORDER BY opened_at DESC 会先返回时间被遮蔽（NULL）的非投诉工单'
SELECT id, category, opened_at
  FROM ticket
 ORDER BY opened_at DESC
 LIMIT 5;

\echo '正确写法：DESC NULLS LAST（或加上 WHERE category = ''服务''）'
SELECT id, category, opened_at
  FROM ticket
 ORDER BY opened_at DESC NULLS LAST
 LIMIT 5;

\echo
\echo '== Q15 郑洁（区域稽核）：金额按城市逐条授权，电话只对在网客户可读 =='
\echo '期望：江海、海州、临港三市有金额；另外三市账单照常计数，金额为 NULL'
\c :as_a10001
SELECT o.city, count(*) AS bills,
       count(b.amount) AS readable_amount,
       sum(b.amount) AS amount
  FROM bill b
  JOIN org_unit o ON o.id = b.org_id
 GROUP BY o.city
 ORDER BY o.city;

SELECT status, count(*) AS customers, count(phone) AS readable_phones
  FROM customer
 GROUP BY status
 ORDER BY status;
