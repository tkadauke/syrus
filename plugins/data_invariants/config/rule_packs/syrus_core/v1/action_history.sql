SELECT x.id AS row_id, x.chat_pending_action_id, x.pending_action_item_id
FROM pending_action_transitions x
JOIN pending_action_items i ON i.id = x.pending_action_item_id
WHERE x.chat_pending_action_id <> i.chat_pending_action_id
