-- Assistants that connect over MCP with OAuth. Each approval becomes an ordinary
-- agent_connections row, so it is listed, limited, audited and revoked like any other.

-- Clients that registered themselves (RFC 7591). Clients described by a metadata
-- document at an https URL are not stored.
CREATE TABLE IF NOT EXISTS agent_oauth_clients (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  redirect_uris TEXT[] NOT NULL,
  secret_hash TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  last_used_at TIMESTAMPTZ
);

ALTER TABLE agent_connections ADD COLUMN IF NOT EXISTS oauth_client_id TEXT;
ALTER TABLE agent_connections ADD COLUMN IF NOT EXISTS expires_at TIMESTAMPTZ;

-- One-time codes handed back after approval. Kept after use so a replay can end the connection it made.
CREATE TABLE IF NOT EXISTS agent_oauth_codes (
  code_hash TEXT PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  client_id TEXT NOT NULL,
  client_name TEXT NOT NULL,
  redirect_uri TEXT NOT NULL,
  code_challenge TEXT NOT NULL,
  scopes TEXT[] NOT NULL,
  expires_at TIMESTAMPTZ NOT NULL,
  connection_id TEXT REFERENCES agent_connections(id) ON DELETE CASCADE
);

-- Refresh tokens are replaced on every use. Used ones stay until they expire, to catch reuse.
CREATE TABLE IF NOT EXISTS agent_oauth_refresh (
  token_hash TEXT PRIMARY KEY,
  connection_id TEXT NOT NULL REFERENCES agent_connections(id) ON DELETE CASCADE,
  expires_at TIMESTAMPTZ NOT NULL,
  used_at TIMESTAMPTZ
);
CREATE INDEX IF NOT EXISTS agent_oauth_refresh_connection_idx ON agent_oauth_refresh (connection_id);
