-- P1 带令牌：本人名下月用量，按月汇总（原 B1）
-- 执行者：登录账号 telecom_app，提交 王建国 e10231，dr_sales 的最终用户令牌。
-- 范围：不写范围条件，由该角色的 Grant 决定。
-- 观察：小结果集；claim 等值谓词能否走 owner_employee_id 索引。
SELECT period, sum(data_mb) AS data_mb, sum(voice_min) AS voice_min
  FROM telecom.usage_monthly
 GROUP BY period
 ORDER BY period;
