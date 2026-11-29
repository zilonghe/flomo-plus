CREATE TABLE IF NOT EXISTS walk_feedback (
  account TEXT NOT NULL,
  id TEXT NOT NULL,
  kind TEXT NOT NULL CHECK (kind IN ('note', 'tag', 'book')),
  target TEXT NOT NULL,
  label TEXT NOT NULL DEFAULT '',
  focus_note_id TEXT,
  created_at TEXT NOT NULL,
  PRIMARY KEY (account, id)
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_walk_feedback_account_kind_target
  ON walk_feedback(account, kind, target);
CREATE INDEX IF NOT EXISTS idx_walk_feedback_account_created
  ON walk_feedback(account, created_at DESC, id DESC);
