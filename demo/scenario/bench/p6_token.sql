-- P6 带令牌：各类套餐 ARPU 与用量（原 B9）
-- 执行者：登录账号 telecom_app，提交 林悦 e10042，dr_analyst 的最终用户令牌。
-- 范围：与裸表一侧相同的查询；该角色的 Grant 没有行谓词。
-- 观察：大表关联聚合的遮蔽开销，没有 claim 谓词。
SELECT p.category,
       count(DISTINCT s.id) AS subscriptions,
       round(sum(u.revenue) / count(DISTINCT s.id), 2) AS arpu,
       round(avg(u.data_mb), 0) AS avg_data_mb
  FROM telecom.product p
  JOIN telecom.subscription s ON s.product_id = p.id
  JOIN telecom.usage_monthly u ON u.subscription_id = s.id
 GROUP BY p.category
 ORDER BY 1;
