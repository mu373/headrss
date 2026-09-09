ALTER TABLE items ADD COLUMN content_key TEXT;
ALTER TABLE items ADD COLUMN content_format TEXT;
ALTER TABLE items ADD COLUMN content_length INTEGER;

CREATE INDEX idx_items_content_key
  ON items(content_key)
  WHERE content_key IS NOT NULL;

CREATE TABLE content_blobs (
  content_key TEXT PRIMARY KEY,
  content_format TEXT NOT NULL,
  content_length INTEGER NOT NULL,
  ref_count INTEGER NOT NULL CHECK (ref_count > 0),
  created_at INTEGER NOT NULL
);

CREATE TABLE content_gc_queue (
  content_key TEXT PRIMARY KEY,
  queued_at INTEGER NOT NULL
);

CREATE TRIGGER content_blobs_after_item_insert
AFTER INSERT ON items
WHEN NEW.content_key IS NOT NULL
BEGIN
  INSERT INTO content_blobs (
    content_key,
    content_format,
    content_length,
    ref_count,
    created_at
  )
  VALUES (
    NEW.content_key,
    COALESCE(NEW.content_format, 'text/html; charset=utf-8'),
    COALESCE(NEW.content_length, 0),
    1,
    unixepoch()
  )
  ON CONFLICT(content_key) DO UPDATE SET
    ref_count = content_blobs.ref_count + 1;

  DELETE FROM content_gc_queue WHERE content_key = NEW.content_key;
END;

CREATE TRIGGER content_blobs_before_item_delete
BEFORE DELETE ON items
WHEN OLD.content_key IS NOT NULL
BEGIN
  INSERT OR IGNORE INTO content_gc_queue (content_key, queued_at)
  SELECT OLD.content_key, unixepoch()
  FROM content_blobs
  WHERE content_key = OLD.content_key
    AND ref_count = 1;

  DELETE FROM content_blobs
  WHERE content_key = OLD.content_key
    AND ref_count = 1;

  UPDATE content_blobs
  SET ref_count = ref_count - 1
  WHERE content_key = OLD.content_key;
END;

CREATE TRIGGER content_blobs_after_item_content_backfill
AFTER UPDATE OF content_key ON items
WHEN OLD.content_key IS NULL AND NEW.content_key IS NOT NULL
BEGIN
  INSERT INTO content_blobs (
    content_key,
    content_format,
    content_length,
    ref_count,
    created_at
  )
  VALUES (
    NEW.content_key,
    COALESCE(NEW.content_format, 'text/html; charset=utf-8'),
    COALESCE(NEW.content_length, 0),
    1,
    unixepoch()
  )
  ON CONFLICT(content_key) DO UPDATE SET
    ref_count = content_blobs.ref_count + 1;

  DELETE FROM content_gc_queue WHERE content_key = NEW.content_key;
END;
