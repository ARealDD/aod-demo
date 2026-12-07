--
-- 星海通信 · 客户经营分析场景 —— 数据生成
--
-- 用法：
--   psql -v ON_ERROR_STOP=1 -v cust=105000 -v seed=42 -f 20_generate.sql
--
-- 规模由 cust 控制，其余表按固定比例派生：
--   S  cust=20000    M  cust=105000    L  cust=500000
--
-- 全部取值由 demo.rand(seed, n, m) 决定，不调用 random()。
-- 同一 seed、同一 cust 在任何环境生成同一份数据。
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
SET maintenance_work_mem = '512MB';
SET work_mem = '256MB';
\timing on

--
-- 客户归属：把 1200 个名额按城市权重分到 24 个网格
-- 江海 420、海州 240、临港 180、青川 144、南岭 120、北湖 96
--
DROP TABLE IF EXISTS demo.city_def;
CREATE TABLE demo.city_def (
    city       text PRIMARY KEY,
    org_prefix text NOT NULL,
    slots      int  NOT NULL,
    start_slot int  NOT NULL,
    grid_count int  NOT NULL
);

INSERT INTO demo.city_def VALUES
  ('江海市', 'O-01', 420,    1, 4),
  ('海州市', 'O-02', 240,  421, 4),
  ('临港市', 'O-03', 180,  661, 4),
  ('青川市', 'O-04', 144,  841, 4),
  ('南岭市', 'O-05', 120,  985, 4),
  ('北湖市', 'O-06',  96, 1105, 4);

DROP TABLE IF EXISTS demo.city_slot;
CREATE TABLE demo.city_slot (
    slot    int PRIMARY KEY,
    org_idx int  NOT NULL,
    org_id  text NOT NULL,
    city    text NOT NULL
);

INSERT INTO demo.city_slot
SELECT d.start_slot + s - 1,
       (s - 1) * d.grid_count / d.slots + 1,
       d.org_prefix || lpad(((s - 1) * d.grid_count / d.slots + 1)::text, 2, '0'),
       d.city
FROM demo.city_def d, generate_series(1, d.slots) s;

CREATE INDEX ON demo.city_slot (org_idx);

--
-- 人员池：按网格取出客户经理与客服，保证固定演示人物也在池中
--
DROP TABLE IF EXISTS demo.owner_pool;
CREATE TABLE demo.owner_pool AS
SELECT org_id, array_agg(id ORDER BY id) AS ids
  FROM telecom.employee
 WHERE role_title = '客户经理'
 GROUP BY org_id;

DROP TABLE IF EXISTS demo.service_pool;
CREATE TABLE demo.service_pool AS
SELECT org_id, array_agg(id ORDER BY id) AS ids
  FROM telecom.employee
 WHERE role_title = '客服'
 GROUP BY org_id;

--
-- 客户：约 5% 为政企客户（每 21 个里 1 个）
--
INSERT INTO telecom.customer
    (id, customer_type, name, id_number, phone, address, city, org_id,
     owner_employee_id, dealer_id, segment, value_tier, credit_score,
     status, tags, profile, created_at)
SELECT
  g,
  ct.type,
  CASE ct.type
    WHEN '个人' THEN
      demo.pick(ARRAY['王','李','张','刘','陈','杨','赵','黄','周','吴',
                      '徐','孙','马','朱','胡','郭','林','何','高','罗'], :'seed', g + 1000)
      || demo.pick(ARRAY['伟','芳','娜','敏','静','磊','洋','勇','艳','杰',
                         '娟','涛','明','超','秀兰','桂英','建国','志强','海燕','晓东'], :'seed', g + 2000)
    ELSE
      s.city || demo.pick(ARRAY['建材','物流','电子','纺织','食品','机械','医药','教育',
                                '传媒','能源'], :'seed', g + 3000)
        || demo.pick(ARRAY['有限公司','股份有限公司','集团','科技有限公司'], :'seed', g + 4000)
  END,
  CASE ct.type
    WHEN '个人' THEN '3201' || lpad(demo.rand(:'seed', g + 5000, 100000000)::text, 8, '0')
                          || lpad(demo.rand(:'seed', g + 6000, 10000)::text, 4, '0')
    ELSE '91320100' || lpad(demo.rand(:'seed', g + 7000, 1000000000)::text, 10, '0')
  END,
  CASE WHEN demo.rand(:'seed', g + 8000, 100) < 3 THEN NULL
       ELSE '1' || demo.pick(ARRAY['38','39','58','59','86','87','88'], :'seed', g + 9000)
            || lpad(demo.rand(:'seed', g + 10000, 100000000)::text, 8, '0') END,
  CASE WHEN demo.rand(:'seed', g + 11000, 100) < 2 THEN NULL
       ELSE s.city || demo.pick(ARRAY['人民路','建设路','解放路','中山路','长江路',
                                      '花园街','新华路','环城路','科技大道','工业园'], :'seed', g + 12000)
            || (demo.rand(:'seed', g + 13000, 300) + 1)::text || '号'
            || demo.pick(ARRAY['','','1栋','2栋','3栋','A座','B座'], :'seed', g + 14000) END,
  s.city,
  s.org_id,
  CASE WHEN ct.type = '个人' AND demo.rand(:'seed', g + 15000, 100) < 5 THEN NULL
       ELSE op.ids[1 + demo.rand(:'seed', g + 16000, array_length(op.ids, 1))] END,
  CASE WHEN demo.rand(:'seed', g + 17000, 100) < 5
       THEN 'd' || (10000 + (s.org_idx - 1) * 5 + 1
                    + demo.rand(:'seed', g + 18000, 5))::text END,
  CASE ct.type
    WHEN '政企' THEN '政企'
    ELSE (ARRAY['大众','年轻','家庭','商企'])[demo.rand(:'seed', g + 19000, 4) + 1]
  END,
  CASE WHEN demo.rand(:'seed', g + 20000, 100) < 15 THEN '高价值'
       WHEN demo.rand(:'seed', g + 20000, 100) < 60 THEN '中价值'
       ELSE '低价值' END,
  CASE WHEN demo.rand(:'seed', g + 21000, 100) < 12
       THEN 520 + demo.rand(:'seed', g + 22000, 80)
       ELSE 600 + demo.rand(:'seed', g + 22000, 200) END,
  CASE WHEN demo.rand(:'seed', g + 23000, 100) < 3 THEN '销户'
       WHEN demo.rand(:'seed', g + 23000, 100) < 8 THEN '停机'
       ELSE '在网' END,
  CASE WHEN demo.rand(:'seed', g + 24000, 10) < 3 THEN ARRAY[]::text[]
       ELSE ARRAY[
         demo.pick(ARRAY['VIP','高流量','家庭融合','政企','校园','银龄','新入网','合约用户'], :'seed', g + 25000)
       ] END,
  jsonb_build_object(
    'channel',
      demo.pick(ARRAY['营业厅','线上','门店','客户经理','来电'], :'seed', g + 26000),
    'preferred_time',
      demo.pick(ARRAY['工作日白天','工作日晚间','周末','无偏好'], :'seed', g + 27000),
    'device_brand',
      demo.pick(ARRAY['星海','远航','蓝天','新元','其他'], :'seed', g + 28000),
    'last_login_days', demo.rand(:'seed', g + 29000, 120)
  ),
  date '2022-01-01' + demo.rand(:'seed', g + 30000, 1400)
FROM generate_series(1, :cust) g
CROSS JOIN LATERAL (
  SELECT CASE WHEN g % 21 = 0 THEN '政企' ELSE '个人' END AS type
) ct
CROSS JOIN LATERAL (
  SELECT slot, org_idx, org_id, city FROM demo.city_slot
   WHERE slot = 1 + demo.rand(:'seed', g, 1200)
) s
LEFT JOIN demo.owner_pool op ON op.org_id = s.org_id;

--
-- 个人属性与政企属性
--
INSERT INTO telecom.customer_person (customer_id, gender, birth_date, occupation, employer)
SELECT id,
  CASE WHEN demo.rand(:'seed', id + 31000, 2) = 0 THEN '男' ELSE '女' END,
  date '1960-01-01' + demo.rand(:'seed', id + 32000, 16000),
  demo.pick(ARRAY['职员','教师','医生','个体','学生','退休','工人','公务员','自由职业'], :'seed', id + 33000),
  demo.pick(ARRAY['','江海制造','临港物流','青川电子','省立医院','市一中','自营'], :'seed', id + 34000)
FROM telecom.customer WHERE customer_type = '个人';

INSERT INTO telecom.customer_org
    (customer_id, industry, scale, reg_capital, contact_name, contact_phone)
SELECT id,
  demo.pick(ARRAY['制造业','物流','信息技术','批发零售','建筑','教育','医疗','能源'], :'seed', id + 35000),
  demo.pick(ARRAY['小微','中型','大型'], :'seed', id + 36000),
  round((demo.rand(:'seed', id + 37000, 50000) + 100) * 1000.0, 2),
  demo.pick(ARRAY['张经理','李主任','王总','刘主管','陈助理'], :'seed', id + 38000),
  '1' || demo.pick(ARRAY['38','39','58','86'], :'seed', id + 39000)
    || lpad(demo.rand(:'seed', id + 40000, 100000000)::text, 8, '0')
FROM telecom.customer WHERE customer_type = '政企';

--
-- 政企客户服务团队：客户经理 + 售前 + 交付
--
INSERT INTO telecom.account_team (customer_id, employee_id, team_role)
SELECT c.id,
       op.ids[1 + (demo.rand(:'seed', c.id + 41000, array_length(op.ids, 1)) + t.k - 1)
                      % array_length(op.ids, 1)],
       (ARRAY['客户经理','售前','交付','客户经理'])[t.k]
FROM telecom.customer c
LEFT JOIN demo.owner_pool op ON op.org_id = c.org_id
CROSS JOIN generate_series(1, 3) t(k)
WHERE c.customer_type = '政企'
  AND (t.k = 1 OR demo.rand(:'seed', c.id * 10 + t.k, 100) < 60);

--
-- 订购：个人 1–2 条、政企 2–6 条
--
INSERT INTO telecom.subscription
    (id, customer_id, product_id, msisdn, status, activated_at, terminated_at,
     org_id, owner_employee_id, dealer_id, credit_limit, arrears)
SELECT
  row_number() OVER (ORDER BY c.id, k),
  c.id,
  'p' || lpad((1 + demo.rand(:'seed', c.id * 10 + k + 42000, 90))::text, 3, '0'),
  '1' || demo.pick(ARRAY['30','31','32','33','35','36','37','38','39'], :'seed', c.id * 10 + k + 43000)
       || lpad(demo.rand(:'seed', c.id * 10 + k + 44000, 100000000)::text, 8, '0'),
  st.status,
  c.created_at + demo.rand(:'seed', c.id * 10 + k + 45000, 60),
  CASE WHEN st.status = '销户' THEN c.created_at + 400 + demo.rand(:'seed', c.id * 10 + k + 46000, 500)
       ELSE NULL END,
  c.org_id, c.owner_employee_id, c.dealer_id,
  CASE WHEN c.customer_type = '政企' THEN 5000 + demo.rand(:'seed', c.id * 10 + k + 47000, 95000)
       ELSE NULL END,
  CASE WHEN demo.rand(:'seed', c.id * 10 + k + 48000, 100) < 18
       THEN round(demo.rand(:'seed', c.id * 10 + k + 49000, 90000) / 100.0, 2)
       ELSE 0 END
FROM telecom.customer c
CROSS JOIN LATERAL generate_series(1,
  CASE WHEN c.customer_type = '政企' THEN 2 + demo.rand(:'seed', c.id + 50000, 5)
       ELSE 1 + CASE WHEN demo.rand(:'seed', c.id + 51000, 100) < 40 THEN 1 ELSE 0 END END
) k
CROSS JOIN LATERAL (
  SELECT CASE WHEN demo.rand(:'seed', c.id * 10 + k + 52000, 100) < 5 THEN '销户'
              WHEN demo.rand(:'seed', c.id * 10 + k + 52000, 100) < 12 THEN '停机'
              ELSE '在用' END AS status
) st;

--
-- 订单：每客户 4 条
--
INSERT INTO telecom.sales_order
    (id, customer_id, product_id, order_type, status, org_id,
     owner_employee_id, dealer_id, amount, discount, commission, created_at)
SELECT
  row_number() OVER (ORDER BY c.id, k),
  c.id,
  p.id,
  (ARRAY['新装','续约','升级','增值'])[1 + demo.rand(:'seed', c.id * 10 + k + 53000, 4)],
  CASE WHEN demo.rand(:'seed', c.id * 10 + k + 54000, 100) < 85 THEN '已完成'
       WHEN demo.rand(:'seed', c.id * 10 + k + 54000, 100) < 95 THEN '处理中'
       ELSE '已取消' END,
  c.org_id, c.owner_employee_id, c.dealer_id,
  CASE WHEN p.category IN ('家庭宽带', '政企专线') THEN p.monthly_fee
       ELSE p.monthly_fee END,
  round(0, 2) + CASE WHEN demo.rand(:'seed', c.id * 10 + k + 55000, 100) < 20
       THEN round(p.monthly_fee * 0.1, 2) ELSE 0 END,
  round(p.monthly_fee * (0.03 + demo.rand(:'seed', c.id * 10 + k + 56000, 50) / 1000.0), 2),
  timestamp '2025-01-01 00:00:00'
    + (demo.rand(:'seed', c.id * 10 + k + 57000, 365) || ' days')::interval
    + (demo.rand(:'seed', c.id * 10 + k + 58000, 86400) || ' seconds')::interval
FROM telecom.customer c
CROSS JOIN generate_series(1, 4) k
CROSS JOIN LATERAL (
  SELECT id, category, monthly_fee
    FROM telecom.product
   WHERE id = 'p' || lpad((1 + demo.rand(:'seed', c.id * 10 + k + 59000, 90))::text, 3, '0')
) p;

--
-- 账单与用量：每条订购 2025 年 12 个月
--
INSERT INTO telecom.bill
    (id, subscription_id, org_id, owner_employee_id, period, amount,
     paid_amount, status, due_date)
SELECT
  row_number() OVER (ORDER BY s.id, m),
  s.id, s.org_id, s.owner_employee_id,
  date '2025-01-01' + ((m - 1) || ' months')::interval,
  amt.amount,
  CASE WHEN pay.r < 82 THEN amt.amount
       WHEN pay.r < 92 THEN round(amt.amount * 0.3, 2)
       ELSE 0 END,
  CASE WHEN pay.r < 82 THEN '已缴'
       WHEN pay.r < 92 THEN '部分缴费'
       ELSE '未缴' END,
  date '2025-01-01' + ((m - 1) || ' months')::interval + interval '20 days'
FROM telecom.subscription s
CROSS JOIN generate_series(1, 12) m
CROSS JOIN LATERAL (
  SELECT round(p.monthly_fee
               + p.monthly_fee * demo.rand(:'seed', s.id * 100 + m + 60000, 30) / 100.0, 2) AS amount
    FROM telecom.product p WHERE p.id = s.product_id
) amt
CROSS JOIN LATERAL (
  SELECT demo.rand(:'seed', s.id * 100 + m + 61000, 100) AS r
) pay;

-- 未缴账单里留一部分部分缴费
UPDATE telecom.bill b
   SET paid_amount = round(b.amount * 0.3, 2), status = '部分缴费'
 WHERE b.status = '未缴'
   AND demo.rand(:'seed', b.id + 62000, 100) < 10;

INSERT INTO telecom.payment (id, bill_id, org_id, amount, method, account_no, paid_at)
SELECT
  row_number() OVER (ORDER BY b.id, k),
  b.id, b.org_id, pay.paid_amt,
  (ARRAY['微信','支付宝','银行卡','营业厅','代扣'])[1 + demo.rand(:'seed', b.id + 63000, 5)],
  '6222' || lpad(demo.rand(:'seed', b.id + 64000, 100000000)::text, 8, '0'),
  b.due_date::timestamp - interval '10 days'
    + (demo.rand(:'seed', b.id + 65000, 20) || ' days')::interval
FROM telecom.bill b
CROSS JOIN generate_series(1, 1) k
CROSS JOIN LATERAL (
  SELECT CASE WHEN b.paid_amount > 0 THEN b.paid_amount ELSE 0 END AS paid_amt
) pay
WHERE b.paid_amount > 0;

INSERT INTO telecom.usage_monthly
    (subscription_id, org_id, owner_employee_id, period,
     voice_min, data_mb, sms_count, revenue)
SELECT
  s.id, s.org_id, s.owner_employee_id,
  date '2025-01-01' + ((m - 1) || ' months')::interval,
  demo.rand(:'seed', s.id * 100 + m + 66000, 900),
  (demo.rand(:'seed', s.id * 100 + m + 67000, 50000) + 200)::bigint,
  demo.rand(:'seed', s.id * 100 + m + 68000, 80),
  round(p.monthly_fee
        * (0.8 + demo.rand(:'seed', s.id * 100 + m + 69000, 60) / 100.0), 2)
FROM telecom.subscription s
JOIN telecom.product p ON p.id = s.product_id
CROSS JOIN generate_series(1, 12) m;

-- 约 0.5% 的月汇总与收入对不上，用于数据质量演示
UPDATE telecom.usage_monthly u
   SET revenue = round(u.revenue * 1.35, 2)
 WHERE demo.rand(:'seed', u.subscription_id * 100 + extract(month FROM u.period)::int + 70000, 1000) < 5;

--
-- 使用明细：每条订购 32 条事件
--
INSERT INTO telecom.usage_event
    (id, subscription_id, org_id, owner_employee_id, event_time,
     event_type, duration_sec, bytes, cell_id, peer_number)
SELECT
  row_number() OVER (ORDER BY s.id, k),
  s.id, s.org_id, s.owner_employee_id,
  timestamp '2025-11-01 00:00:00'
    + (demo.rand(:'seed', s.id * 100 + k + 71000, 30) || ' days')::interval
    + (demo.rand(:'seed', s.id * 100 + k + 72000, 86400) || ' seconds')::interval,
  CASE WHEN demo.rand(:'seed', s.id * 100 + k + 73000, 100) < 70 THEN '数据'
       WHEN demo.rand(:'seed', s.id * 100 + k + 73000, 100) < 92 THEN '语音'
       ELSE '短信' END,
  demo.rand(:'seed', s.id * 100 + k + 74000, 3600),
  demo.rand(:'seed', s.id * 100 + k + 75000, 2000000)::bigint,
  'C' || lpad(demo.rand(:'seed', s.id * 100 + k + 76000, 4000)::text, 4, '0'),
  '1' || demo.pick(ARRAY['38','39','58','59','86'], :'seed', s.id * 100 + k + 77000)
       || lpad(demo.rand(:'seed', s.id * 100 + k + 78000, 100000000)::text, 8, '0')
FROM telecom.subscription s
CROSS JOIN generate_series(1, 32) k;

--
-- 工单：每客户 2–3 条
--
INSERT INTO telecom.ticket
    (id, customer_id, org_id, handler_employee_id, category, priority,
     status, content, opened_at, closed_at)
SELECT
  row_number() OVER (ORDER BY c.id, k),
  c.id, c.org_id,
  sp.ids[1 + demo.rand(:'seed', c.id * 10 + k + 80000, array_length(sp.ids, 1))],
  cat.category,
  CASE WHEN demo.rand(:'seed', c.id * 10 + k + 81000, 100) < 10 THEN '高'
       WHEN demo.rand(:'seed', c.id * 10 + k + 81000, 100) < 45 THEN '中'
       ELSE '低' END,
  CASE WHEN demo.rand(:'seed', c.id * 10 + k + 82000, 100) < 78 THEN '已结单'
       WHEN demo.rand(:'seed', c.id * 10 + k + 82000, 100) < 92 THEN '处理中'
       ELSE '待处理' END,
  cat.template,
  timestamp '2025-01-01 00:00:00'
    + (demo.rand(:'seed', c.id * 10 + k + 83000, 330) || ' days')::interval
    + (demo.rand(:'seed', c.id * 10 + k + 84000, 86400) || ' seconds')::interval,
  CASE WHEN demo.rand(:'seed', c.id * 10 + k + 85000, 100) < 78
       THEN timestamp '2025-01-01 00:00:00'
            + (demo.rand(:'seed', c.id * 10 + k + 83000, 330) || ' days')::interval
            + (demo.rand(:'seed', c.id * 10 + k + 86000, 86400) || ' seconds')::interval
       ELSE NULL END
FROM telecom.customer c
LEFT JOIN demo.service_pool sp ON sp.org_id = c.org_id
CROSS JOIN LATERAL generate_series(1,
  2 + CASE WHEN demo.rand(:'seed', c.id + 87000, 100) < 50 THEN 1 ELSE 0 END) k
CROSS JOIN LATERAL (
  SELECT category, template FROM (VALUES
    ('网络',  '家里宽带断网，已经重启过光猫，还是没有信号。'),
    ('网络',  '手机信号弱，在室内经常掉到 4G，影响视频通话。'),
    ('账单',  '本月账单比上月多了 80 元，想核对一下明细。'),
    ('账单',  '套餐外流量费用不清楚，请解释一下计费方式。'),
    ('服务',  '到营业厅办理过户，排队时间太长，希望改进。'),
    ('服务',  '客服电话多次转接，问题一直没有解决。'),
    ('终端',  '办理的合约机出现屏幕闪烁，要求检测或更换。'),
    ('终端',  '新买的手机无法激活，提示 SIM 卡异常。')
  ) t(category, template)
  WHERE t.category = (ARRAY['网络','账单','服务','终端'])[1 + demo.rand(:'seed', c.id * 10 + k + 88000, 4)]
  LIMIT 1
) cat;

-- 投诉类工单：优先级的分布更偏中性，便于演示投诉率
UPDATE telecom.ticket
   SET priority = '高'
 WHERE category = '服务' AND demo.rand(:'seed', id + 89000, 100) < 20;

--
-- 线索与商机
--
INSERT INTO telecom.sales_lead
    (id, customer_id, org_id, owner_employee_id, stage, expected_value, created_at)
SELECT
  g,
  c.id, c.org_id, c.owner_employee_id,
  CASE WHEN demo.rand(:'seed', g + 90000, 100) < 20 THEN '成交'
       WHEN demo.rand(:'seed', g + 90000, 100) < 35 THEN '流失'
       WHEN demo.rand(:'seed', g + 90000, 100) < 70 THEN '接触'
       ELSE '报价' END,
  round((demo.rand(:'seed', g + 91000, 4000) + 100) * 1.0, 2),
  date '2025-01-01' + demo.rand(:'seed', g + 92000, 330)
FROM generate_series(1, :cust * 12 / 7) g
CROSS JOIN LATERAL (
  SELECT id, org_id, owner_employee_id
    FROM telecom.customer
   WHERE id = 1 + (g - 1) % :cust
) c;

--
-- 月度目标：每个在职员工 12 个月
--
INSERT INTO telecom.sales_target (org_id, employee_id, period, target_amount)
SELECT e.org_id, e.id,
       date '2025-01-01' + ((m - 1) || ' months')::interval,
       round(CASE e.role_title
               WHEN '客户经理' THEN 80000 + demo.rand(:'seed', 93000 + (m * 1000) + length(e.id), 40000)
               WHEN '区域经理' THEN 300000 + demo.rand(:'seed', 94000 + (m * 1000) + length(e.id), 200000)
               WHEN '渠道经理' THEN 150000 + demo.rand(:'seed', 95000 + (m * 1000) + length(e.id), 100000)
               ELSE 20000 + demo.rand(:'seed', 96000 + (m * 1000) + length(e.id), 20000)
             END::numeric, 2)
FROM telecom.employee e
CROSS JOIN generate_series(1, 12) m
WHERE e.status = '在职';

--
-- 宽表：每客户一行，供 SELECT * 与列裁剪对比
--
WITH sub_agg AS (
  SELECT customer_id,
         count(*)::int AS subscription_cnt,
         count(*) FILTER (WHERE status = '在用')::int AS active_cnt
    FROM telecom.subscription
   GROUP BY customer_id
), usage_agg AS (
  SELECT s.customer_id,
         round(avg(u.revenue), 2) AS arpu,
         round(avg(u.data_mb), 2) AS data_mb_avg,
         round(avg(u.voice_min), 2) AS voice_min_avg
    FROM telecom.subscription s
    JOIN telecom.usage_monthly u ON u.subscription_id = s.id
   GROUP BY s.customer_id
), bill_agg AS (
  SELECT s.customer_id,
         round(sum(b.amount), 2) AS bill_total,
         round(sum(b.amount - b.paid_amount), 2) AS arrears_total
    FROM telecom.subscription s
    JOIN telecom.bill b ON b.subscription_id = s.id
   GROUP BY s.customer_id
), ticket_agg AS (
  SELECT customer_id,
         count(*)::int AS ticket_cnt,
         count(*) FILTER (WHERE category = '服务')::int AS complaint_cnt,
         max(opened_at) AS last_ticket_at
    FROM telecom.ticket
   GROUP BY customer_id
), lead_agg AS (
  SELECT customer_id, count(*)::int AS lead_cnt
    FROM telecom.sales_lead
   GROUP BY customer_id
), order_agg AS (
  SELECT customer_id, max(created_at) AS last_order_at
    FROM telecom.sales_order
   GROUP BY customer_id
), pri AS (
  SELECT DISTINCT ON (s2.customer_id)
         s2.customer_id, p2.monthly_fee, p2.name AS product_name,
         p2.category AS product_category,
         (s2.activated_at + interval '24 months')::date AS contract_end
    FROM telecom.subscription s2
    JOIN telecom.product p2 ON p2.id = s2.product_id
   ORDER BY s2.customer_id, s2.id
)
INSERT INTO telecom.customer_wide
    (customer_id, name, customer_type, city, org_id, owner_employee_id,
     dealer_id, segment, value_tier, credit_score, phone, address,
     gender, birth_date, occupation, industry, scale,
     subscription_cnt, active_cnt, arpu, data_mb_avg, voice_min_avg,
     bill_total, arrears_total, ticket_cnt, complaint_cnt, lead_cnt,
     last_order_at, last_ticket_at, churn_risk, last_login_days,
     preferred_channel, preferred_time, device_brand, device_model,
     monthly_fee, product_name, product_category, contract_end,
     is_family, family_size, broadband_flag, vip_flag, note_1, note_2, note_3)
SELECT
  c.id, c.name, c.customer_type, c.city, c.org_id, c.owner_employee_id,
  c.dealer_id, c.segment, c.value_tier, c.credit_score, c.phone, c.address,
  p.gender, p.birth_date, p.occupation,
  o.industry, o.scale,
  coalesce(sa.subscription_cnt, 0), coalesce(sa.active_cnt, 0),
  ua.arpu, ua.data_mb_avg, ua.voice_min_avg,
  coalesce(ba.bill_total, 0), coalesce(ba.arrears_total, 0),
  coalesce(ta.ticket_cnt, 0), coalesce(ta.complaint_cnt, 0),
  coalesce(la.lead_cnt, 0),
  oa.last_order_at, ta.last_ticket_at,
  CASE WHEN c.credit_score < 600 OR coalesce(ba.arrears_total, 0) > 500 THEN '高'
       WHEN coalesce(ba.arrears_total, 0) > 100 THEN '中'
       ELSE '低' END,
  (c.profile ->> 'last_login_days')::int,
  c.profile ->> 'channel',
  c.profile ->> 'preferred_time',
  c.profile ->> 'device_brand',
  c.profile ->> 'device_model',
  pri.monthly_fee, pri.product_name, pri.product_category, pri.contract_end,
  (c.id % 5 = 0), 1 + (c.id % 4),
  (c.id % 7 = 0), (c.value_tier = '高价值'),
  '备注' || (c.id % 100)::text, NULL, NULL
FROM telecom.customer c
LEFT JOIN telecom.customer_person p ON p.customer_id = c.id
LEFT JOIN telecom.customer_org o ON o.customer_id = c.id
LEFT JOIN sub_agg sa ON sa.customer_id = c.id
LEFT JOIN usage_agg ua ON ua.customer_id = c.id
LEFT JOIN bill_agg ba ON ba.customer_id = c.id
LEFT JOIN ticket_agg ta ON ta.customer_id = c.id
LEFT JOIN lead_agg la ON la.customer_id = c.id
LEFT JOIN order_agg oa ON oa.customer_id = c.id
LEFT JOIN pri ON pri.customer_id = c.id;

ANALYZE telecom.customer;
ANALYZE telecom.subscription;
ANALYZE telecom.sales_order;
ANALYZE telecom.bill;
ANALYZE telecom.payment;
ANALYZE telecom.usage_monthly;
ANALYZE telecom.usage_event;
ANALYZE telecom.ticket;
ANALYZE telecom.sales_lead;
ANALYZE telecom.customer_wide;
ANALYZE telecom.sales_target;

RESET search_path;
