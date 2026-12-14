CREATE TABLE IF NOT EXISTS watches (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  device_id TEXT NOT NULL,
  device_token TEXT,
  url TEXT NOT NULL,
  platform TEXT NOT NULL,
  target_price REAL,
  last_price REAL,
  last_checked_at TEXT,
  created_at TEXT NOT NULL,
  UNIQUE(device_id, url)
);

CREATE TABLE IF NOT EXISTS snapshots (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  url_hash TEXT NOT NULL,
  url TEXT NOT NULL,
  platform TEXT NOT NULL,
  final_price REAL,
  data_json TEXT NOT NULL,
  checked_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_watches_due
  ON watches(last_checked_at);

CREATE INDEX IF NOT EXISTS idx_snapshots_url_time
  ON snapshots(url_hash, checked_at DESC);
