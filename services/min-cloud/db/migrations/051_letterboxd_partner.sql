-- One pending authorization per Min Cloud user. No authorization codes or raw state.
CREATE TABLE IF NOT EXISTS letterboxd_authorizations (
  user_id UUID PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
  state_hash TEXT NOT NULL,
  capabilities TEXT[] NOT NULL,
  expires_at TIMESTAMPTZ NOT NULL
);

CREATE TABLE IF NOT EXISTS letterboxd_links (
  user_id UUID PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
  link_id UUID NOT NULL UNIQUE DEFAULT gen_random_uuid(),
  member_id TEXT NOT NULL UNIQUE,
  username TEXT NOT NULL,
  token_box TEXT NOT NULL,
  expires_at TIMESTAMPTZ NOT NULL,
  capabilities TEXT[] NOT NULL,
  paused BOOLEAN NOT NULL DEFAULT FALSE,
  needs_reconnect BOOLEAN NOT NULL DEFAULT FALSE,
  two_way TEXT[] NOT NULL DEFAULT '{}',
  last_sync_at TIMESTAMPTZ,
  refresh_after TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  refresh_failures INTEGER NOT NULL DEFAULT 0
);

CREATE INDEX IF NOT EXISTS letterboxd_refresh_idx ON letterboxd_links(expires_at)
  WHERE NOT paused AND NOT needs_reconnect AND 'refresh' = ANY(capabilities);

-- Commit an uncertain reservation BEFORE dispatch. A crash/timeout never authorizes
-- a duplicate POST. No review, list notes, private metadata or request body stored.
CREATE TABLE IF NOT EXISTS letterboxd_operations (
  link_id UUID NOT NULL REFERENCES letterboxd_links(link_id) ON DELETE CASCADE,
  operation_id UUID NOT NULL,
  fingerprint TEXT NOT NULL,
  action TEXT NOT NULL,
  origin TEXT NOT NULL CHECK (origin IN ('manual','local')),
  base_version TEXT NOT NULL,
  remote_id TEXT,
  state TEXT NOT NULL DEFAULT 'uncertain' CHECK (state IN ('uncertain','applied','rejected','reviewed')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (link_id, operation_id)
);
