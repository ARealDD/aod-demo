-- M4B 手写等价：表属主写出行过滤与 CASE，结果与带令牌相同。
-- 角色：孙婷 q10001，dr_qa。测什么：leakproof：遮蔽列上的范围条件。
SELECT count(*) FROM telecom.ticket
 WHERE CASE WHEN category = '服务' THEN opened_at END >= '2025-11-25';
