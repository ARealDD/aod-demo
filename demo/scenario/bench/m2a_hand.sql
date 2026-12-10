-- M2A 手写等价：表属主写出行过滤与 CASE，结果与带令牌相同。
-- 角色：郑洁 a10001，dr_audit。测什么：遮蔽条件由 1 条 Grant 的谓词组成：sum(amount)。
SELECT sum(CASE WHEN org_id IN ('O-0101', 'O-0102', 'O-0103', 'O-0104')
                THEN amount END) AS amount
  FROM telecom.bill;
