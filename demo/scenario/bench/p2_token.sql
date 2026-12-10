-- P2 带令牌：江海市账单按月汇总（原 B2）
-- 执行者：登录账号 telecom_app，提交 李国强 e10005，dr_manager 的最终用户令牌。
-- 范围：不写范围条件，由该角色的 Grant 决定。
-- 观察：claim_json 谓词：失去并行、用不上 org_id 索引。
SELECT period, sum(amount) AS amount, sum(paid_amount) AS paid
  FROM telecom.bill
 GROUP BY period
 ORDER BY period;
