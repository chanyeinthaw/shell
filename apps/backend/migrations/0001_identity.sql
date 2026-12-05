CREATE TABLE users (
  id TEXT PRIMARY KEY,
  created_at INTEGER NOT NULL DEFAULT (unixepoch())
);
CREATE TABLE passkeys (
  id TEXT PRIMARY KEY,
  user_id TEXT NOT NULL REFERENCES users(id),
  public_key TEXT NOT NULL,
  counter INTEGER NOT NULL
);
CREATE INDEX passkeys_user ON passkeys(user_id);
CREATE TABLE auth_flows (
  id TEXT PRIMARY KEY,
  pkce_challenge TEXT NOT NULL,
  state TEXT NOT NULL,
  challenge TEXT,
  mode TEXT,
  user_id TEXT NOT NULL,
  expires_at INTEGER NOT NULL
);
CREATE TABLE auth_codes (
  hash TEXT PRIMARY KEY,
  user_id TEXT NOT NULL REFERENCES users(id),
  pkce_challenge TEXT NOT NULL,
  expires_at INTEGER NOT NULL
);
CREATE TABLE sessions (
  hash TEXT PRIMARY KEY,
  user_id TEXT NOT NULL REFERENCES users(id),
  expires_at INTEGER NOT NULL
);
CREATE TABLE installed_apps (
  user_id TEXT NOT NULL REFERENCES users(id),
  app_id TEXT NOT NULL,
  manifest_url TEXT NOT NULL,
  PRIMARY KEY (user_id, app_id)
);
