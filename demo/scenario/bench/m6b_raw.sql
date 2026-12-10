-- M6B 原始：表属主执行同一条 SQL，不遮蔽，结果与带令牌不同。
-- 角色：孙婷 q10001，dr_qa。测什么：判别函数在 SELECT 列表（逐行调用）。
SELECT count(*) FILTER (WHERE a) FROM (SELECT true AS a FROM telecom.ticket) t;
