-- M2B 原始：表属主执行同一条 SQL，不遮蔽，结果与带令牌不同。
-- 角色：郑洁 a10001，dr_audit。测什么：遮蔽条件由 3 条 Grant 的谓词 OR 组成（永久配置）：sum(amount)。
SELECT sum(amount) AS amount FROM telecom.bill;
