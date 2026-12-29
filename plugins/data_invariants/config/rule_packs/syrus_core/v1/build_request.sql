SELECT x.id AS row_id, x.runtime_image_build_request_id, x.runtime_image_build_attempt_id
FROM runtime_image_build_evidences x
JOIN runtime_image_build_attempts a ON a.id = x.runtime_image_build_attempt_id
WHERE a.runtime_image_build_request_id <> x.runtime_image_build_request_id
