-- M2C 手写等价：表属主写出行过滤与 CASE，结果与带令牌相同。
-- 角色：郑洁 a10001，dr_audit。测什么：遮蔽条件由 6 条 Grant 的谓词 OR 组成：sum(amount)。
SELECT sum(CASE WHEN org_id IN ('O-0101', 'O-0102', 'O-0103', 'O-0104') OR org_id IN ('O-0201', 'O-0202', 'O-0203', 'O-0204') OR org_id IN ('O-0301', 'O-0302', 'O-0303', 'O-0304') OR org_id IN ('O-0401', 'O-0402', 'O-0403', 'O-0404') OR org_id IN ('O-0501', 'O-0502', 'O-0503', 'O-0504') OR org_id IN ('O-0601', 'O-0602', 'O-0603', 'O-0604')
                THEN amount END) AS amount
  FROM telecom.bill;
