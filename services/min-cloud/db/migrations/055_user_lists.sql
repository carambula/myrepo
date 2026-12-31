-- Lists a person or their agent makes. They sync to that account only and never enter the
-- shared catalog. Sharing and promotion add their own tables and widen these checks.
CREATE TABLE IF NOT EXISTS user_lists (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  app TEXT NOT NULL DEFAULT 'mov'
    CONSTRAINT user_lists_app_check CHECK (app IN ('mov', 'pod', 'vid', 'spin', 'fit', 'cyc')),
  title TEXT NOT NULL,
  description TEXT,
  visibility TEXT NOT NULL DEFAULT 'private'
    CONSTRAINT user_lists_visibility_check CHECK (visibility IN ('private')),
  is_ranked BOOLEAN NOT NULL DEFAULT FALSE,
  series_id TEXT,
  edition_label TEXT,
  source_url TEXT,
  created_by TEXT NOT NULL DEFAULT 'user'
    CONSTRAINT user_lists_created_by_check CHECK (created_by IN ('user', 'agent')),
  created_by_agent_id TEXT,
  idempotency_key TEXT,
  revision BIGINT NOT NULL DEFAULT 1,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  deleted_at TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS user_lists_owner_idx ON user_lists (owner_id, app, updated_at DESC);
CREATE UNIQUE INDEX IF NOT EXISTS user_lists_idempotency_idx
  ON user_lists (owner_id, idempotency_key) WHERE idempotency_key IS NOT NULL;

-- movie_id has no foreign key on purpose: catalog cleanup and restore delete mov_movies rows,
-- and an entry must outlive them. tmdb_id and item_snapshot are enough to show it without one.
CREATE TABLE IF NOT EXISTS user_list_entries (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  list_id UUID NOT NULL REFERENCES user_lists(id) ON DELETE CASCADE,
  item_key TEXT NOT NULL,
  movie_id TEXT,
  tmdb_id INT,
  item_snapshot JSONB NOT NULL,
  rank INT,
  position DOUBLE PRECISION NOT NULL,
  picker TEXT,
  category TEXT,
  note TEXT,
  source_title TEXT,
  source_url TEXT,
  added_by TEXT NOT NULL DEFAULT 'user'
    CONSTRAINT user_list_entries_added_by_check CHECK (added_by IN ('user', 'agent')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  deleted_at TIMESTAMPTZ
);

-- One entry per film for each picker and category; a plain list holds each film once.
CREATE UNIQUE INDEX IF NOT EXISTS user_list_entries_item_idx
  ON user_list_entries (list_id, item_key, COALESCE(picker, ''), COALESCE(category, ''))
  WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS user_list_entries_list_idx ON user_list_entries (list_id, position);
