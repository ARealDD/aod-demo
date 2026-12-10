-- P6 裸表：各类套餐 ARPU 与用量（原 B9）
-- 执行者：表属主，不带令牌（按规格不受 Data Grant 约束）。
-- 范围：与带令牌一侧相同的查询。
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
