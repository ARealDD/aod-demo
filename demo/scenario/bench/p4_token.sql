-- P4 带令牌：江北网格客户—订购—账单关联（原 B3，按价值等级分组）
-- 执行者：登录账号 telecom_app，提交 赵磊 e10031，dr_risk 的最终用户令牌。
-- 范围：与裸表一侧相同的查询；该角色的 Grant 没有行谓词。
-- 观察：没有行谓词，只有遮蔽开销；风控读不到 segment，按 value_tier 分组。
SELECT c.value_tier, count(DISTINCT c.id) AS customers,
       round(avg(b.amount), 2) AS avg_bill
  FROM telecom.customer c
  JOIN telecom.subscription s ON s.customer_id = c.id
  JOIN telecom.bill b ON b.subscription_id = s.id
 WHERE c.org_id = 'O-0101'
 GROUP BY c.value_tier
 ORDER BY 1;
