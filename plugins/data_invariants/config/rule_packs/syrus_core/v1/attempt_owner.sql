SELECT x.id AS row_id, x.work_intent_id, x.parent_work_unit_id, x.preempted_by_work_unit_id
FROM work_units x
JOIN work_intents i ON i.id = x.work_intent_id
WHERE x.kind <> i.kind OR x.parent_work_unit_id = x.id OR x.preempted_by_work_unit_id = x.id
