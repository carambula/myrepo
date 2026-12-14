-- Apps without first-party Min Cloud storage can exchange an explicit snapshot.
CREATE TABLE IF NOT EXISTS agent_app_libraries (
  user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  app TEXT NOT NULL CHECK (app IN ('vid', 'cyc', 'spin', 'fit')),
  library JSONB NOT NULL DEFAULT '{}'::jsonb,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (user_id, app)
);

-- Agent-supplied metadata belongs to the user, not the shared catalogs.
ALTER TABLE user_library_mov ADD COLUMN IF NOT EXISTS agent_metadata JSONB;
ALTER TABLE user_library_pod ADD COLUMN IF NOT EXISTS agent_author TEXT;
