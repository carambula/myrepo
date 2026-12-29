-- Why a connection stopped working: 'revoked' by the person, or 'replaced' when
-- the same agent connected again.
ALTER TABLE agent_connections ADD COLUMN IF NOT EXISTS revoked_reason TEXT;

-- A short-lived code the person starts and an agent claims. The agent sends only
-- the hash of a token it generated; approving copies that hash into
-- agent_connections. No code or token is stored in the clear.
CREATE TABLE IF NOT EXISTS agent_pairings (
  id TEXT PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  code_hash TEXT NOT NULL UNIQUE,
  status TEXT NOT NULL DEFAULT 'waiting'
    CHECK (status IN ('waiting', 'claimed', 'approved', 'denied', 'cancelled')),
  agent_name TEXT,
  token_hash TEXT,
  requested_scopes TEXT[] NOT NULL DEFAULT ARRAY[]::TEXT[],
  check_number TEXT,
  connection_id TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  expires_at TIMESTAMPTZ NOT NULL,
  claimed_at TIMESTAMPTZ,
  resolved_at TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS agent_pairings_user_idx ON agent_pairings (user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS agent_pairings_token_idx ON agent_pairings (token_hash) WHERE token_hash IS NOT NULL;
