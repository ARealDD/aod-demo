-- M6B 手写等价：表属主写出行过滤与 CASE，结果与带令牌相同。
-- 角色：孙婷 q10001，dr_qa。测什么：判别函数在 SELECT 列表（逐行调用）。
SELECT count(*) FILTER (WHERE a) FROM (SELECT category = '服务' AS a FROM telecom.ticket) t;
