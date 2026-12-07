--
-- 星海通信 · 客户经营分析场景 —— 中文注释
--
-- 用法：psql -v ON_ERROR_STOP=1 -f 05_comments.sql
--
-- 表与关键列的中文说明，供 NL2SQL 语义层选表、选列与生成条件。
-- 可重复执行。
--

SET search_path = telecom, public;

COMMENT ON TABLE org_unit IS '组织单元：省公司、地市分公司、网格三级';
COMMENT ON COLUMN org_unit.id IS '组织编码，如 O-0101';
COMMENT ON COLUMN org_unit.parent_id IS '上级组织编码';
COMMENT ON COLUMN org_unit.level IS '层级：0 省公司、1 地市、2 网格';
COMMENT ON COLUMN org_unit.path IS '从根到当前节点的组织编码数组';
COMMENT ON COLUMN org_unit.city IS '所属地市';

COMMENT ON TABLE employee IS '员工：客户经理、区域经理、客服、财务、风控、数据分析、渠道经理、DBA';
COMMENT ON COLUMN employee.id IS '员工编号，与演示角色同名，如 e10231';
COMMENT ON COLUMN employee.org_id IS '所属组织';
COMMENT ON COLUMN employee.role_title IS '岗位';
COMMENT ON COLUMN employee.manager_id IS '直接上级';

COMMENT ON TABLE dealer IS '合作门店与自有厅';
COMMENT ON COLUMN dealer.id IS '门店编码，如 d10001';
COMMENT ON COLUMN dealer.org_id IS '所属网格';
COMMENT ON COLUMN dealer.type IS '门店类型：合作门店、自有厅';
COMMENT ON COLUMN dealer.settlement_account IS '结算账号，敏感';

COMMENT ON TABLE product IS '套餐与增值产品';
COMMENT ON COLUMN product.category IS '产品类别：5G套餐、家庭宽带、政企专线、增值包';
COMMENT ON COLUMN product.monthly_fee IS '月费或包年费';
COMMENT ON COLUMN product.cost IS '成本，敏感';
COMMENT ON COLUMN product.attrs IS '套餐属性：语音分钟、流量、带宽、合约期';

COMMENT ON TABLE customer IS '客户主档，个人与政企';
COMMENT ON COLUMN customer.id IS '客户编号';
COMMENT ON COLUMN customer.customer_type IS '客户类型：个人、政企';
COMMENT ON COLUMN customer.id_number IS '身份证号或统一社会信用代码，敏感';
COMMENT ON COLUMN customer.phone IS '联系电话，敏感';
COMMENT ON COLUMN customer.address IS '装机地址，敏感';
COMMENT ON COLUMN customer.org_id IS '归属网格，用于按组织划分数据范围';
COMMENT ON COLUMN customer.owner_employee_id IS '归属客户经理，用于按人划分数据范围';
COMMENT ON COLUMN customer.dealer_id IS '归属门店，渠道客户才有';
COMMENT ON COLUMN customer.segment IS '细分市场：大众、年轻、家庭、商企、政企';
COMMENT ON COLUMN customer.value_tier IS '价值等级：高价值、中价值、低价值';
COMMENT ON COLUMN customer.credit_score IS '信用分，风控专用，敏感';
COMMENT ON COLUMN customer.status IS '客户状态：在网、停机、销户';
COMMENT ON COLUMN customer.tags IS '客户标签数组，如 VIP、高流量';
COMMENT ON COLUMN customer.profile IS '偏好画像：办理渠道、偏好时段、终端品牌、最近登录天数';

COMMENT ON TABLE customer_person IS '个人客户属性';
COMMENT ON COLUMN customer_person.birth_date IS '出生日期';
COMMENT ON COLUMN customer_person.occupation IS '职业';

COMMENT ON TABLE customer_org IS '政企客户属性';
COMMENT ON COLUMN customer_org.industry IS '所属行业';
COMMENT ON COLUMN customer_org.scale IS '企业规模：小微、中型、大型';
COMMENT ON COLUMN customer_org.reg_capital IS '注册资本，敏感';

COMMENT ON TABLE account_team IS '政企客户服务团队';
COMMENT ON COLUMN account_team.team_role IS '团队角色：客户经理、售前、交付';

COMMENT ON TABLE subscription IS '订购：一个号码或一条线路';
COMMENT ON COLUMN subscription.msisdn IS '手机号码';
COMMENT ON COLUMN subscription.status IS '订购状态：预开户、在用、停机、销户';
COMMENT ON COLUMN subscription.org_id IS '归属网格';
COMMENT ON COLUMN subscription.owner_employee_id IS '归属客户经理';
COMMENT ON COLUMN subscription.dealer_id IS '归属门店';
COMMENT ON COLUMN subscription.credit_limit IS '信用额度，政企专用';
COMMENT ON COLUMN subscription.arrears IS '欠费金额';

COMMENT ON TABLE sales_order IS '订单：新装、续约、升级、增值';
COMMENT ON COLUMN sales_order.order_type IS '订单类型';
COMMENT ON COLUMN sales_order.status IS '订单状态：已完成、处理中、已取消';
COMMENT ON COLUMN sales_order.amount IS '订单金额';
COMMENT ON COLUMN sales_order.discount IS '折扣金额';
COMMENT ON COLUMN sales_order.commission IS '门店佣金，渠道专用，敏感';
COMMENT ON COLUMN sales_order.org_id IS '归属网格';
COMMENT ON COLUMN sales_order.owner_employee_id IS '归属客户经理';
COMMENT ON COLUMN sales_order.dealer_id IS '归属门店';

COMMENT ON TABLE bill IS '月账单';
COMMENT ON COLUMN bill.period IS '账期月份';
COMMENT ON COLUMN bill.amount IS '应收金额';
COMMENT ON COLUMN bill.paid_amount IS '已缴金额';
COMMENT ON COLUMN bill.status IS '缴费状态：已缴、部分缴费、未缴';
COMMENT ON COLUMN bill.due_date IS '应缴日期，用于计算欠费账龄';
COMMENT ON COLUMN bill.org_id IS '归属网格';
COMMENT ON COLUMN bill.owner_employee_id IS '归属客户经理';

COMMENT ON TABLE payment IS '缴费记录';
COMMENT ON COLUMN payment.method IS '缴费方式：微信、支付宝、银行卡、营业厅、代扣';
COMMENT ON COLUMN payment.account_no IS '缴费账号，敏感';
COMMENT ON COLUMN payment.paid_at IS '缴费时间';

COMMENT ON TABLE usage_monthly IS '月使用量汇总';
COMMENT ON COLUMN usage_monthly.period IS '统计月份';
COMMENT ON COLUMN usage_monthly.voice_min IS '语音通话分钟数';
COMMENT ON COLUMN usage_monthly.data_mb IS '移动数据流量，单位 MB';
COMMENT ON COLUMN usage_monthly.sms_count IS '短信条数';
COMMENT ON COLUMN usage_monthly.revenue IS '计费收入，敏感';

COMMENT ON TABLE usage_event IS '使用明细事件';
COMMENT ON COLUMN usage_event.event_time IS '事件时间';
COMMENT ON COLUMN usage_event.event_type IS '事件类型：数据、语音、短信';
COMMENT ON COLUMN usage_event.duration_sec IS '持续秒数';
COMMENT ON COLUMN usage_event.bytes IS '数据字节数';
COMMENT ON COLUMN usage_event.cell_id IS '基站小区编号';
COMMENT ON COLUMN usage_event.peer_number IS '对端号码，敏感';

COMMENT ON TABLE ticket IS '工单与投诉';
COMMENT ON COLUMN ticket.category IS '工单类别：网络、账单、服务、终端';
COMMENT ON COLUMN ticket.priority IS '优先级：高、中、低';
COMMENT ON COLUMN ticket.status IS '工单状态：待处理、处理中、已结单';
COMMENT ON COLUMN ticket.content IS '客户描述，长文本，敏感';
COMMENT ON COLUMN ticket.opened_at IS '受理时间';
COMMENT ON COLUMN ticket.closed_at IS '结单时间';
COMMENT ON COLUMN ticket.org_id IS '归属网格';
COMMENT ON COLUMN ticket.handler_employee_id IS '处理人';

COMMENT ON TABLE sales_lead IS '线索与商机';
COMMENT ON COLUMN sales_lead.stage IS '阶段：线索、接触、报价、成交、流失';
COMMENT ON COLUMN sales_lead.expected_value IS '预计金额';
COMMENT ON COLUMN sales_lead.org_id IS '归属网格';
COMMENT ON COLUMN sales_lead.owner_employee_id IS '归属客户经理';

COMMENT ON TABLE sales_target IS '月度销售目标';
COMMENT ON COLUMN sales_target.period IS '目标月份';
COMMENT ON COLUMN sales_target.target_amount IS '目标金额';

COMMENT ON TABLE metric_definition IS '指标口径，供 NL2SQL 语义层使用';
COMMENT ON COLUMN metric_definition.caliber IS '口径说明';
COMMENT ON COLUMN metric_definition.formula IS '计算方式';

COMMENT ON TABLE customer_wide IS '客户宽表：每客户一行，供列裁剪与 SELECT * 对比';

COMMENT ON TABLE legacy.bill_import IS '旧系统账单导入，全部为文本，无索引';
COMMENT ON COLUMN legacy.bill_import.amount_text IS '金额文本，带千分位';
COMMENT ON COLUMN legacy.bill_import.bill_date_text IS '日期文本，格式 YYYY/M/D';
COMMENT ON COLUMN legacy.bill_import.status_text IS '状态文本，缩写与中文混用';

COMMENT ON TABLE legacy.customer_legacy IS '旧系统客户表，用 PG 的 GRANT 与 RLS 授权';
COMMENT ON COLUMN legacy.customer_legacy.owner_code IS '客户经理代码';
COMMENT ON COLUMN legacy.customer_legacy.org_code IS '网格编码';

RESET search_path;
