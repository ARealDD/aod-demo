-- M4B 原始：表属主执行同一条 SQL，不遮蔽，结果与带令牌不同。
-- 角色：孙婷 q10001，dr_qa。测什么：leakproof：遮蔽列上的范围条件。
SELECT count(*) FROM telecom.ticket WHERE opened_at >= '2025-11-25';
