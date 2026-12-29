SELECT x.id AS row_id, x.work_unit_id, x.job_id
FROM work_unit_members x
JOIN work_unit_members m ON m.work_unit_id = x.work_unit_id AND m.id < x.id
WHERE x.role = 'primary' AND m.role = 'primary'
GROUP BY x.id, x.work_unit_id, x.job_id
