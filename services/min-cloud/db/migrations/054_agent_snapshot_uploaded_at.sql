-- When a device last sent its copy. updated_at also moves when an agent writes to the copy,
-- so it cannot answer "how fresh is this compared with the device".
ALTER TABLE agent_app_libraries ADD COLUMN IF NOT EXISTS uploaded_at TIMESTAMPTZ;

-- What the device sent, as a hash. A device that sends the same thing again only confirms the
-- copy is current; replacing it would throw away what agents changed since.
ALTER TABLE agent_app_libraries ADD COLUMN IF NOT EXISTS uploaded_hash TEXT;

-- Copies that already exist were pasted in by hand; their last change is the best date there is.
UPDATE agent_app_libraries SET uploaded_at = updated_at WHERE uploaded_at IS NULL;
