--
-- 星海通信 · 客户经营分析场景 —— 维度与口径
--
-- 用法：psql -v ON_ERROR_STOP=1 -v seed=42 -f 10_dimensions.sql
--
-- 组织树、员工、门店、产品与指标口径。除演示人物外全部由静态数组与
-- 固定公式组合而成，同一 seed 生成同一结果。
--

\set ON_ERROR_STOP on
\if :{?seed}
\else
\set seed 42
\endif

CREATE SCHEMA IF NOT EXISTS demo;
SET search_path = demo, telecom, public;

--
-- 确定性取值：demo.rand(seed, n, m) 返回 [0, m) 的整数。
-- 用 md5 而非 random()，保证跨环境、跨会话可复现。
--
CREATE OR REPLACE FUNCTION demo.rand(p_seed text, p_n bigint, p_m int)
RETURNS int
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $$
  SELECT (('x' || substr(md5(p_seed || ':' || p_n::text), 1, 7))::bit(28)::int) % p_m
$$;

CREATE OR REPLACE FUNCTION demo.pick(p_arr text[], p_seed text, p_n bigint)
RETURNS text
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $$
  SELECT p_arr[1 + demo.rand(p_seed, p_n, array_length(p_arr, 1))]
$$;

--
-- 组织树：1 个省公司 + 6 个地市 + 24 个网格
--
INSERT INTO telecom.org_unit (id, parent_id, name, level, path, city, created_at) VALUES
  ('O-00',   NULL,    '星海通信江海省公司', 0, '{O-00}',       NULL,     '2018-01-01'),

  ('O-01',   'O-00',  '江海市分公司',       1, '{O-00,O-01}',  '江海市', '2018-01-01'),
  ('O-0101', 'O-01',  '江北网格',           2, '{O-00,O-01,O-0101}', '江海市', '2018-03-01'),
  ('O-0102', 'O-01',  '江南网格',           2, '{O-00,O-01,O-0102}', '江海市', '2018-03-01'),
  ('O-0103', 'O-01',  '高新网格',           2, '{O-00,O-01,O-0103}', '江海市', '2019-06-01'),
  ('O-0104', 'O-01',  '城东网格',           2, '{O-00,O-01,O-0104}', '江海市', '2020-09-01'),

  ('O-02',   'O-00',  '海州市分公司',       1, '{O-00,O-02}',  '海州市', '2018-01-01'),
  ('O-0201', 'O-02',  '海州东网格',         2, '{O-00,O-02,O-0201}', '海州市', '2018-03-01'),
  ('O-0202', 'O-02',  '海州西网格',         2, '{O-00,O-02,O-0202}', '海州市', '2018-03-01'),
  ('O-0203', 'O-02',  '港口网格',           2, '{O-00,O-02,O-0203}', '海州市', '2019-06-01'),
  ('O-0204', 'O-02',  '开发区网格',         2, '{O-00,O-02,O-0204}', '海州市', '2020-09-01'),

  ('O-03',   'O-00',  '临港市分公司',       1, '{O-00,O-03}',  '临港市', '2018-01-01'),
  ('O-0301', 'O-03',  '临港北网格',         2, '{O-00,O-03,O-0301}', '临港市', '2018-03-01'),
  ('O-0302', 'O-03',  '临港南网格',         2, '{O-00,O-03,O-0302}', '临港市', '2018-03-01'),
  ('O-0303', 'O-03',  '保税区网格',         2, '{O-00,O-03,O-0303}', '临港市', '2019-06-01'),
  ('O-0304', 'O-03',  '环湖网格',           2, '{O-00,O-03,O-0304}', '临港市', '2020-09-01'),

  ('O-04',   'O-00',  '青川市分公司',       1, '{O-00,O-04}',  '青川市', '2018-01-01'),
  ('O-0401', 'O-04',  '青川城网格',         2, '{O-00,O-04,O-0401}', '青川市', '2018-03-01'),
  ('O-0402', 'O-04',  '青川北网格',         2, '{O-00,O-04,O-0402}', '青川市', '2018-03-01'),
  ('O-0403', 'O-04',  '青川南网格',         2, '{O-00,O-04,O-0403}', '青川市', '2019-06-01'),
  ('O-0404', 'O-04',  '新城区网格',         2, '{O-00,O-04,O-0404}', '青川市', '2020-09-01'),

  ('O-05',   'O-00',  '南岭市分公司',       1, '{O-00,O-05}',  '南岭市', '2018-01-01'),
  ('O-0501', 'O-05',  '南岭城网格',         2, '{O-00,O-05,O-0501}', '南岭市', '2018-03-01'),
  ('O-0502', 'O-05',  '东岭网格',           2, '{O-00,O-05,O-0502}', '南岭市', '2018-03-01'),
  ('O-0503', 'O-05',  '西岭网格',           2, '{O-00,O-05,O-0503}', '南岭市', '2019-06-01'),
  ('O-0504', 'O-05',  '山南网格',           2, '{O-00,O-05,O-0504}', '南岭市', '2020-09-01'),

  ('O-06',   'O-00',  '北湖市分公司',       1, '{O-00,O-06}',  '北湖市', '2018-01-01'),
  ('O-0601', 'O-06',  '北湖城网格',         2, '{O-00,O-06,O-0601}', '北湖市', '2018-03-01'),
  ('O-0602', 'O-06',  '湖东网格',           2, '{O-00,O-06,O-0602}', '北湖市', '2018-03-01'),
  ('O-0603', 'O-06',  '湖西网格',           2, '{O-00,O-06,O-0603}', '北湖市', '2019-06-01'),
  ('O-0604', 'O-06',  '北湖开发区网格',     2, '{O-00,O-06,O-0604}', '北湖市', '2020-09-01');

--
-- 员工：24 个网格各 24 人 + 省公司 24 人 = 600 人
-- id 形如 e10xxx，与 PG 角色名一致，便于用 current_user 演示“我名下”
--
INSERT INTO telecom.employee (id, name, org_id, role_title, manager_id, phone, hired_at, status)
SELECT
  'e' || (10000 + g)::text,
  demo.pick(ARRAY['王','李','张','刘','陈','杨','赵','黄','周','吴',
                  '徐','孙','马','朱','胡','郭','林','何','高','罗'], :'seed', g)
    || demo.pick(ARRAY['建国','志强','海燕','晓东','敏','静','磊','丽华','文博','雅琴',
                       '国庆','秀英','俊杰','婷婷','浩然','雪梅','子轩','春梅','明','佳'], :'seed', g + 100000),
  CASE
    WHEN g <= 576 THEN (ARRAY[
      'O-0101','O-0102','O-0103','O-0104','O-0201','O-0202','O-0203','O-0204',
      'O-0301','O-0302','O-0303','O-0304','O-0401','O-0402','O-0403','O-0404',
      'O-0501','O-0502','O-0503','O-0504','O-0601','O-0602','O-0603','O-0604'
    ])[(g - 1) / 24 + 1]
    ELSE 'O-00'
  END,
  CASE
    WHEN g > 576 THEN (ARRAY['财务','风控','数据分析','DBA'])[(g - 577) / 6 + 1]
    ELSE (ARRAY['区域经理',
                '客户经理','客户经理','客户经理','客户经理','客户经理','客户经理','客户经理',
                '客户经理','客户经理','客户经理','客户经理','客户经理','客户经理','客户经理',
                '客户经理','客户经理',
                '客服','客服','客服',
                '渠道经理','渠道经理',
                '数据分析','数据分析'])[(g - 1) % 24 + 1]
  END,
  NULL,
  '1' || demo.pick(ARRAY['38','39','58','59','86','87','88'], :'seed', g + 200000)
    || lpad(demo.rand(:'seed', g + 300000, 100000000)::text, 8, '0'),
  date '2016-01-01' + (demo.rand(:'seed', g + 400000, 2900)),
  '在职'
FROM generate_series(1, 600) g;

-- 网格或地市经理指向上一级负责人；演示人物固定
UPDATE telecom.employee SET manager_id = 'e10005'
 WHERE org_id LIKE 'O-01%' AND id <> 'e10005';
UPDATE telecom.employee SET manager_id = 'e10005'
 WHERE org_id = 'O-01';
UPDATE telecom.employee SET manager_id = NULL WHERE org_id = 'O-00';

UPDATE telecom.employee SET
    name = CASE id
             WHEN 'e10231' THEN '王建国'
             WHEN 'e10005' THEN '李国强'
             WHEN 'e10011' THEN '陈敏'
             WHEN 'e10023' THEN '周晓燕'
             WHEN 'e10031' THEN '赵磊'
             WHEN 'e10042' THEN '林悦'
           END,
    role_title = CASE id
             WHEN 'e10231' THEN '客户经理'
             WHEN 'e10005' THEN '区域经理'
             WHEN 'e10011' THEN '财务'
             WHEN 'e10023' THEN '客服'
             WHEN 'e10031' THEN '风控'
             WHEN 'e10042' THEN '数据分析'
           END,
    org_id = CASE id
             WHEN 'e10231' THEN 'O-0101'
             WHEN 'e10005' THEN 'O-01'
             WHEN 'e10011' THEN 'O-00'
             WHEN 'e10023' THEN 'O-0101'
             WHEN 'e10031' THEN 'O-00'
             WHEN 'e10042' THEN 'O-00'
           END
 WHERE id IN ('e10231', 'e10005', 'e10011', 'e10023', 'e10031', 'e10042');

--
-- 门店：24 个网格各 5 家，共 120 家
--
INSERT INTO telecom.dealer (id, name, org_id, type, contact_name, settlement_account, status)
SELECT
  'd' || (10000 + g)::text,
  demo.pick(ARRAY['宏达','新星','联通','远航','金桥','百信','恒泰','东方','利民','广源',
                  '新华','天成','鼎盛','华信','长虹'], :'seed', g)
    || (ARRAY['通讯','数码','通信','电子','手机城'])[(g - 1) % 5 + 1]
    || (ARRAY['江北店','江南店','高新店','城东店','东街店','西街店','中心店','旗舰店'])[(g - 1) % 8 + 1],
  (ARRAY[
      'O-0101','O-0102','O-0103','O-0104','O-0201','O-0202','O-0203','O-0204',
      'O-0301','O-0302','O-0303','O-0304','O-0401','O-0402','O-0403','O-0404',
      'O-0501','O-0502','O-0503','O-0504','O-0601','O-0602','O-0603','O-0604'
    ])[(g - 1) / 5 + 1],
  CASE WHEN g % 4 = 0 THEN '自有厅' ELSE '合作门店' END,
  demo.pick(ARRAY['周','孙','郑','钱','冯','蒋','韩','曹','彭','吕'], :'seed', g + 500000)
    || demo.pick(ARRAY['老板','经理','先生','女士'], :'seed', g + 600000),
  '6222' || lpad(demo.rand(:'seed', g + 700000, 100000000)::text, 8, '0')
    || lpad(demo.rand(:'seed', g + 800000, 10000)::text, 4, '0'),
  CASE WHEN g % 11 = 0 THEN '已终止' ELSE '合作中' END
FROM generate_series(1, 120) g;

UPDATE telecom.dealer
   SET name = '周氏通讯江北店', org_id = 'O-0101', type = '合作门店',
       contact_name = '周老板', status = '合作中'
 WHERE id = 'd10001';

--
-- 产品：5G 套餐 30、家庭宽带 20、政企专线 15、增值包 25，共 90
--
INSERT INTO telecom.product (id, name, category, monthly_fee, cost, attrs, launched_at)
SELECT
  'p' || lpad(g::text, 3, '0'),
  CASE
    WHEN g <= 30 THEN '星海5G·'
      || (ARRAY['畅享','畅聊','畅游','全家享','青春','银龄','尊享','全能'])[(g - 1) % 8 + 1]
      || (ARRAY['39','59','79','99','129','159','199','239','299','399'])[(g - 1) % 10 + 1] || '元档'
    WHEN g <= 50 THEN '星海宽带·'
      || (ARRAY['100M','200M','300M','500M','1000M','2000M'])[(g - 1) % 6 + 1] || '包年'
    WHEN g <= 65 THEN '星海专线·'
      || (ARRAY['10M','20M','50M','100M','200M'])[(g - 1) % 5 + 1] || '政企版'
    ELSE '星海增值·'
      || (ARRAY['视频会员','云盘','来电显示','国际漫游包','家庭组网','安全防护',
                '办公协同','短信包','流量包','彩铃'])[(g - 51) % 10 + 1]
  END,
  CASE WHEN g <= 30 THEN '5G套餐' WHEN g <= 50 THEN '家庭宽带'
       WHEN g <= 65 THEN '政企专线' ELSE '增值包' END,
  CASE WHEN g <= 30 THEN (ARRAY[39,59,79,99,129,159,199,239,299,399])[(g - 1) % 10 + 1]
       WHEN g <= 50 THEN (ARRAY[600,900,1200,1800,3000,5400])[(g - 1) % 6 + 1]
       WHEN g <= 65 THEN (ARRAY[800,1500,3000,6000,12000])[(g - 1) % 5 + 1]
       ELSE (ARRAY[10,15,20,30,50,99])[(g - 51) % 6 + 1] END,
  CASE WHEN g <= 30 THEN round((ARRAY[39,59,79,99,129,159,199,239,299,399])[(g - 1) % 10 + 1] * 0.62, 2)
       WHEN g <= 50 THEN round((ARRAY[600,900,1200,1800,3000,5400])[(g - 1) % 6 + 1] * 0.58, 2)
       WHEN g <= 65 THEN round((ARRAY[800,1500,3000,6000,12000])[(g - 1) % 5 + 1] * 0.55, 2)
       ELSE round((ARRAY[10,15,20,30,50,99])[(g - 51) % 6 + 1] * 0.40, 2) END,
  jsonb_build_object(
    'voice_min', CASE WHEN g <= 30 THEN 200 + (g % 10) * 100 ELSE NULL END,
    'data_gb',   CASE WHEN g <= 30 THEN 5 + (g % 10) * 10 ELSE NULL END,
    'speed',     CASE WHEN g BETWEEN 31 AND 50
                      THEN (ARRAY[100,200,300,500,1000,2000])[(g - 1) % 6 + 1] ELSE NULL END,
    'contract_months', CASE WHEN g <= 50 THEN 12 ELSE 24 END
  ),
  date '2021-01-01' + (g % 60) * 30
FROM generate_series(1, 90) g;

--
-- 指标口径：供 NL2SQL 语义层使用
--
INSERT INTO telecom.metric_definition (name, display_name, caliber, formula, owner) VALUES
  ('arpu', '每用户平均收入', '统计期内月均账单金额，按在用订购数摊薄',
   'sum(bill.amount) / count(DISTINCT subscription.id) / 月数', '市场部'),
  ('churn_rate', '离网率', '统计期内销户订购数占期初在用订购数的比例',
   'count(销户订购) / count(期初订购)', '市场部'),
  ('new_customer', '新增客户', '统计期内首次订购的客户数', 'count(DISTINCT customer.id)', '市场部'),
  ('net_add', '净增客户', '新增客户减离网客户', 'new_customer - churn_customer', '市场部'),
  ('arrears_aging_30', '欠费账龄 30 天内', '账单逾期 1–30 天且未结清的应收金额',
   'sum(bill.amount - bill.paid_amount) WHERE 账龄 BETWEEN 1 AND 30', '财务部'),
  ('arrears_aging_90', '欠费账龄 31–90 天', '账单逾期 31–90 天且未结清的应收金额',
   'sum(bill.amount - bill.paid_amount) WHERE 账龄 BETWEEN 31 AND 90', '财务部'),
  ('arrears_aging_90p', '欠费账龄 90 天以上', '逾期超过 90 天且未结清的应收金额',
   'sum(bill.amount - bill.paid_amount) WHERE 账龄 > 90', '财务部'),
  ('collection_rate', '回款率', '统计期已缴金额占应收金额的比例',
   'sum(bill.paid_amount) / sum(bill.amount)', '财务部'),
  ('high_value_customer', '高价值客户', '价值等级为高价值，且近三月 ARPU 高于同档均值',
   'customer.value_tier = ''高价值''', '市场部'),
  ('data_drop_30', '流量下降 30%', '本月数据流量较上月下降超过 30%',
   '(上月 data_mb - 本月 data_mb) / 上月 data_mb > 0.3', '市场部'),
  ('ticket_close_rate', '工单及时结单率', '24 小时内结单的工单占比',
   'count(结单时长 <= 24h) / count(工单)', '客服部'),
  ('complaint_rate', '投诉率', '每千名客户中的投诉工单数',
   'count(投诉工单) / count(客户) * 1000', '客服部'),
  ('order_amount', '订单金额', '订单成交金额，扣除折扣', 'sales_order.amount - sales_order.discount', '渠道部'),
  ('dealer_commission', '门店佣金', '门店订单对应的佣金合计', 'sum(sales_order.commission)', '渠道部'),
  ('dealer_active', '活跃门店', '当月有订单的门店数', 'count(DISTINCT sales_order.dealer_id)', '渠道部'),
  ('lead_conversion', '线索转化率', '成交线索占全部线索的比例',
   'count(stage = ''成交'') / count(*)', '市场部'),
  ('subscription_active', '在用订购', '状态为在用的订购数', 'count(*) WHERE status = ''在用''', '市场部'),
  ('voice_usage', '语音使用量', '统计期内通话分钟数合计', 'sum(usage_monthly.voice_min)', '网络部'),
  ('data_usage', '数据使用量', '统计期内移动数据流量合计（MB）', 'sum(usage_monthly.data_mb)', '网络部'),
  ('over_limit_ratio', '超套比例', '使用量超过套餐额度的订购占比', 'count(超套) / count(*)', '市场部'),
  ('family_bundle', '家庭融合', '办理融合套餐的客户数', 'count(DISTINCT 融合客户)', '市场部'),
  ('broadband_penetration', '宽带渗透率', '办理宽带的客户占在网客户比例',
   'count(宽带客户) / count(在网客户)', '市场部'),
  ('contract_expiring', '合约到期', '未来 90 天内合约到期的订购数', 'count(*) WHERE 到期日 <= 当前 + 90 天', '市场部'),
  ('credit_low', '低信用客户', '信用分低于 600 的客户数', 'count(*) WHERE credit_score < 600', '风控部'),
  ('risk_arrears', '欠费风险客户', '连续两月欠费且信用分低于 600', 'count(*) WHERE 连续欠费 >= 2 AND credit_score < 600', '风控部'),
  ('roaming_revenue', '漫游收入', '统计期内漫游产生的收入', 'sum(usage_monthly. roaming_revenue)', '财务部'),
  ('cell_load', '基站负荷', '单位时间内每小区平均连接数', 'sum(usage_event.bytes) / count(DISTINCT cell_id)', '网络部'),
  ('handler_load', '客服负荷', '每位客服当月处理的工单数', 'count(ticket) / count(DISTINCT handler)', '客服部'),
  ('target_rate', '目标完成率', '实际订单金额占月度目标的比例',
   'sum(sales_order.amount) / sum(sales_target.target_amount)', '市场部'),
  ('target_gap', '目标缺口', '月度目标与已完成金额之差', 'sum(sales_target.target_amount) - sum(sales_order.amount)', '市场部');

RESET search_path;
