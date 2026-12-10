-- M4A 原始：表属主执行同一条 SQL，不遮蔽，结果与带令牌不同。
-- 角色：郑洁 a10001，dr_audit。测什么：leakproof：遮蔽列上的等值比较。
SELECT count(*) FROM telecom.customer WHERE phone = '15879535063';
