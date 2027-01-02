PRAGMA journal_mode=WAL;
CREATE TABLE IF NOT EXISTS models (
  id           INTEGER PRIMARY KEY,
  model_id     TEXT NOT NULL UNIQUE,
  model_type   TEXT NOT NULL CHECK (model_type IN
                 ('text','code','image','video','multimodal','audio',
                  'decision','embedding','ocr','roleplay','text-to-speech','translation')),
  priority     INTEGER NOT NULL,
  exhausted    INTEGER NOT NULL DEFAULT 0,
  exhausted_at TEXT,
  expires_on   TEXT          -- YYYY-MM-DD (UTC) or NULL = never expires
);
CREATE INDEX IF NOT EXISTS idx_models_pick ON models(model_type, exhausted, priority);
