ALTER TABLE sync_receipts ADD COLUMN conflict TEXT;

-- Guard statements insert NULL here only when a batch precondition fails; D1 rolls back the whole batch.
CREATE TABLE sync_batch_abort (
  deny TEXT NOT NULL
);

CREATE TABLE sync_changes_v3 (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  user_id TEXT NOT NULL REFERENCES users(id),
  app_id TEXT NOT NULL,
  batch_id TEXT NOT NULL,
  documents TEXT NOT NULL,
  UNIQUE (user_id, app_id, batch_id)
);
INSERT INTO sync_changes_v3(seq, user_id, app_id, batch_id, documents)
SELECT seq, user_id, app_id, mutation_id,
  json_array(json_object(
    'collection', collection,
    'id', id,
    'data', json(data),
    'revision', revision,
    'deleted', deleted
  ))
FROM sync_changes;
DROP TABLE sync_changes;
ALTER TABLE sync_changes_v3 RENAME TO sync_changes;
CREATE INDEX sync_changes_scope ON sync_changes(user_id, app_id, seq);
