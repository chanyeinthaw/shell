CREATE TABLE sync_documents (
  user_id TEXT NOT NULL REFERENCES users(id),
  app_id TEXT NOT NULL,
  collection TEXT NOT NULL,
  id TEXT NOT NULL,
  data TEXT,
  revision INTEGER NOT NULL,
  deleted INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (user_id, app_id, collection, id)
);
CREATE TABLE sync_receipts (
  user_id TEXT NOT NULL REFERENCES users(id),
  app_id TEXT NOT NULL,
  id TEXT NOT NULL,
  attempt TEXT NOT NULL,
  status TEXT NOT NULL,
  stale INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (user_id, app_id, id)
);
CREATE TABLE sync_changes (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  user_id TEXT NOT NULL REFERENCES users(id),
  app_id TEXT NOT NULL,
  mutation_id TEXT NOT NULL,
  collection TEXT NOT NULL,
  id TEXT NOT NULL,
  data TEXT,
  revision INTEGER NOT NULL,
  deleted INTEGER NOT NULL,
  UNIQUE (user_id, app_id, mutation_id)
);
CREATE INDEX sync_changes_scope ON sync_changes(user_id, app_id, seq);
