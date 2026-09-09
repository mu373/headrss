CREATE TABLE subscription_stats (
  subscription_id INTEGER PRIMARY KEY,
  unread_count INTEGER NOT NULL DEFAULT 0 CHECK (unread_count >= 0),
  newest_published_at INTEGER,
  updated_at INTEGER NOT NULL,
  FOREIGN KEY (subscription_id) REFERENCES subscriptions(id) ON DELETE CASCADE
);

INSERT INTO subscription_stats (
  subscription_id,
  unread_count,
  newest_published_at,
  updated_at
)
SELECT
  s.id,
  COUNT(i.id),
  MAX(i.published_at),
  unixepoch()
FROM subscriptions s
LEFT JOIN items i
  ON i.feed_id = s.feed_id
 AND (
   EXISTS (
     SELECT 1 FROM item_states st
     WHERE st.item_id = i.id
       AND st.user_id = s.user_id
       AND st.is_read = 0
   )
   OR (
     NOT EXISTS (
       SELECT 1 FROM item_states st
       WHERE st.item_id = i.id
         AND st.user_id = s.user_id
         AND st.is_read IS NOT NULL
     )
     AND i.id > COALESCE(s.read_cursor_item_id, 0)
   )
 )
GROUP BY s.id;

CREATE TRIGGER subscription_stats_after_subscription_insert
AFTER INSERT ON subscriptions
BEGIN
  INSERT INTO subscription_stats (
    subscription_id,
    unread_count,
    newest_published_at,
    updated_at
  )
  SELECT NEW.id, COUNT(i.id), MAX(i.published_at), unixepoch()
  FROM (SELECT 1) seed
  LEFT JOIN items i
    ON i.feed_id = NEW.feed_id
   AND (
     EXISTS (
       SELECT 1 FROM item_states st
       WHERE st.item_id = i.id
         AND st.user_id = NEW.user_id
         AND st.is_read = 0
     )
     OR (
       NOT EXISTS (
         SELECT 1 FROM item_states st
         WHERE st.item_id = i.id
           AND st.user_id = NEW.user_id
           AND st.is_read IS NOT NULL
       )
       AND i.id > COALESCE(NEW.read_cursor_item_id, 0)
     )
   );
END;

CREATE TRIGGER subscription_stats_after_cursor_update
AFTER UPDATE OF read_cursor_item_id ON subscriptions
WHEN OLD.read_cursor_item_id IS NOT NEW.read_cursor_item_id
BEGIN
  UPDATE subscription_stats
  SET
    unread_count = (
      SELECT COUNT(*)
      FROM items i
      LEFT JOIN item_states st
        ON st.item_id = i.id AND st.user_id = NEW.user_id
      WHERE i.feed_id = NEW.feed_id
        AND (
          st.is_read = 0
          OR (st.is_read IS NULL AND i.id > COALESCE(NEW.read_cursor_item_id, 0))
        )
    ),
    newest_published_at = (
      SELECT MAX(i.published_at)
      FROM items i
      LEFT JOIN item_states st
        ON st.item_id = i.id AND st.user_id = NEW.user_id
      WHERE i.feed_id = NEW.feed_id
        AND (
          st.is_read = 0
          OR (st.is_read IS NULL AND i.id > COALESCE(NEW.read_cursor_item_id, 0))
        )
    ),
    updated_at = unixepoch()
  WHERE subscription_id = NEW.id;
END;

CREATE TRIGGER subscription_stats_after_item_insert
AFTER INSERT ON items
BEGIN
  UPDATE subscription_stats
  SET
    unread_count = unread_count + 1,
    newest_published_at = CASE
      WHEN newest_published_at IS NULL OR NEW.published_at > newest_published_at
        THEN NEW.published_at
      ELSE newest_published_at
    END ,
    updated_at = unixepoch()
  WHERE subscription_id IN (
    SELECT s.id
    FROM subscriptions s
    WHERE s.feed_id = NEW.feed_id
      AND NEW.id > COALESCE(s.read_cursor_item_id, 0)
  );
END;

CREATE TRIGGER subscription_stats_before_item_delete
BEFORE DELETE ON items
BEGIN
  UPDATE subscription_stats
  SET
    unread_count = MAX(unread_count - 1, 0),
    newest_published_at = CASE
      WHEN newest_published_at = OLD.published_at THEN (
        SELECT MAX(i.published_at)
        FROM items i
        JOIN subscriptions current_subscription
          ON current_subscription.id = subscription_stats.subscription_id
        LEFT JOIN item_states st
          ON st.item_id = i.id
         AND st.user_id = current_subscription.user_id
        WHERE i.feed_id = OLD.feed_id
          AND i.id <> OLD.id
          AND (
            st.is_read = 0
            OR (
              st.is_read IS NULL
              AND i.id > COALESCE(current_subscription.read_cursor_item_id, 0)
            )
          )
      )
      ELSE newest_published_at
    END ,
    updated_at = unixepoch()
  WHERE subscription_id IN (
    SELECT s.id
    FROM subscriptions s
    LEFT JOIN item_states st
      ON st.item_id = OLD.id AND st.user_id = s.user_id
    WHERE s.feed_id = OLD.feed_id
      AND (
        st.is_read = 0
        OR (st.is_read IS NULL AND OLD.id > COALESCE(s.read_cursor_item_id, 0))
      )
  );
END;

-- Item-state mutations update the count by the resolved-read transition. The
-- maximum timestamp is rescanned only when the newest unread item becomes read.
CREATE TRIGGER subscription_stats_after_item_state_insert
AFTER INSERT ON item_states
BEGIN
  UPDATE subscription_stats
  SET
    unread_count = MAX(
      subscription_stats.unread_count
      + CASE WHEN NEW.is_read = 0 OR (NEW.is_read IS NULL AND i.id > COALESCE(s.read_cursor_item_id, 0)) THEN 1 ELSE 0 END
      - CASE WHEN i.id > COALESCE(s.read_cursor_item_id, 0) THEN 1 ELSE 0 END ,
      0
    ),
    newest_published_at = CASE
      WHEN CASE WHEN NEW.is_read = 0 OR (NEW.is_read IS NULL AND i.id > COALESCE(s.read_cursor_item_id, 0)) THEN 1 ELSE 0 END = 1
       AND CASE WHEN i.id > COALESCE(s.read_cursor_item_id, 0) THEN 1 ELSE 0 END = 0
        THEN CASE
          WHEN subscription_stats.newest_published_at IS NULL OR i.published_at > subscription_stats.newest_published_at
            THEN i.published_at
          ELSE subscription_stats.newest_published_at
        END
      WHEN CASE WHEN NEW.is_read = 0 OR (NEW.is_read IS NULL AND i.id > COALESCE(s.read_cursor_item_id, 0)) THEN 1 ELSE 0 END = 0
       AND CASE WHEN i.id > COALESCE(s.read_cursor_item_id, 0) THEN 1 ELSE 0 END = 1
       AND subscription_stats.newest_published_at = i.published_at
        THEN (
          SELECT MAX(other.published_at)
          FROM items other
          LEFT JOIN item_states other_state
            ON other_state.item_id = other.id AND other_state.user_id = s.user_id
          WHERE other.feed_id = s.feed_id
            AND (other_state.is_read = 0 OR (other_state.is_read IS NULL AND other.id > COALESCE(s.read_cursor_item_id, 0)))
        )
      ELSE subscription_stats.newest_published_at
    END ,
    updated_at = unixepoch()
  FROM subscriptions s
  JOIN items i ON i.feed_id = s.feed_id
  WHERE subscription_stats.subscription_id = s.id
    AND s.user_id = NEW.user_id
    AND i.id = NEW.item_id
    AND CASE WHEN NEW.is_read = 0 OR (NEW.is_read IS NULL AND i.id > COALESCE(s.read_cursor_item_id, 0)) THEN 1 ELSE 0 END
        <> CASE WHEN i.id > COALESCE(s.read_cursor_item_id, 0) THEN 1 ELSE 0 END;
END;

CREATE TRIGGER subscription_stats_after_item_state_update
AFTER UPDATE OF is_read ON item_states
WHEN OLD.is_read IS NOT NEW.is_read
BEGIN
  UPDATE subscription_stats
  SET
    unread_count = MAX(
      subscription_stats.unread_count
      + CASE WHEN NEW.is_read = 0 OR (NEW.is_read IS NULL AND i.id > COALESCE(s.read_cursor_item_id, 0)) THEN 1 ELSE 0 END
      - CASE WHEN OLD.is_read = 0 OR (OLD.is_read IS NULL AND i.id > COALESCE(s.read_cursor_item_id, 0)) THEN 1 ELSE 0 END ,
      0
    ),
    newest_published_at = CASE
      WHEN CASE WHEN NEW.is_read = 0 OR (NEW.is_read IS NULL AND i.id > COALESCE(s.read_cursor_item_id, 0)) THEN 1 ELSE 0 END = 1
       AND CASE WHEN OLD.is_read = 0 OR (OLD.is_read IS NULL AND i.id > COALESCE(s.read_cursor_item_id, 0)) THEN 1 ELSE 0 END = 0
        THEN CASE
          WHEN subscription_stats.newest_published_at IS NULL OR i.published_at > subscription_stats.newest_published_at
            THEN i.published_at
          ELSE subscription_stats.newest_published_at
        END
      WHEN CASE WHEN NEW.is_read = 0 OR (NEW.is_read IS NULL AND i.id > COALESCE(s.read_cursor_item_id, 0)) THEN 1 ELSE 0 END = 0
       AND CASE WHEN OLD.is_read = 0 OR (OLD.is_read IS NULL AND i.id > COALESCE(s.read_cursor_item_id, 0)) THEN 1 ELSE 0 END = 1
       AND subscription_stats.newest_published_at = i.published_at
        THEN (
          SELECT MAX(other.published_at)
          FROM items other
          LEFT JOIN item_states other_state
            ON other_state.item_id = other.id AND other_state.user_id = s.user_id
          WHERE other.feed_id = s.feed_id
            AND (other_state.is_read = 0 OR (other_state.is_read IS NULL AND other.id > COALESCE(s.read_cursor_item_id, 0)))
        )
      ELSE subscription_stats.newest_published_at
    END ,
    updated_at = unixepoch()
  FROM subscriptions s
  JOIN items i ON i.feed_id = s.feed_id
  WHERE subscription_stats.subscription_id = s.id
    AND s.user_id = NEW.user_id
    AND i.id = NEW.item_id;
END;

CREATE TRIGGER subscription_stats_after_item_state_delete
AFTER DELETE ON item_states
BEGIN
  UPDATE subscription_stats
  SET
    unread_count = MAX(
      subscription_stats.unread_count
      + CASE WHEN i.id > COALESCE(s.read_cursor_item_id, 0) THEN 1 ELSE 0 END
      - CASE WHEN OLD.is_read = 0 OR (OLD.is_read IS NULL AND i.id > COALESCE(s.read_cursor_item_id, 0)) THEN 1 ELSE 0 END ,
      0
    ),
    newest_published_at = CASE
      WHEN CASE WHEN i.id > COALESCE(s.read_cursor_item_id, 0) THEN 1 ELSE 0 END = 1
       AND CASE WHEN OLD.is_read = 0 OR (OLD.is_read IS NULL AND i.id > COALESCE(s.read_cursor_item_id, 0)) THEN 1 ELSE 0 END = 0
        THEN CASE
          WHEN subscription_stats.newest_published_at IS NULL OR i.published_at > subscription_stats.newest_published_at
            THEN i.published_at
          ELSE subscription_stats.newest_published_at
        END
      WHEN CASE WHEN i.id > COALESCE(s.read_cursor_item_id, 0) THEN 1 ELSE 0 END = 0
       AND CASE WHEN OLD.is_read = 0 OR (OLD.is_read IS NULL AND i.id > COALESCE(s.read_cursor_item_id, 0)) THEN 1 ELSE 0 END = 1
       AND subscription_stats.newest_published_at = i.published_at
        THEN (
          SELECT MAX(other.published_at)
          FROM items other
          LEFT JOIN item_states other_state
            ON other_state.item_id = other.id AND other_state.user_id = s.user_id
          WHERE other.feed_id = s.feed_id
            AND (other_state.is_read = 0 OR (other_state.is_read IS NULL AND other.id > COALESCE(s.read_cursor_item_id, 0)))
        )
      ELSE subscription_stats.newest_published_at
    END ,
    updated_at = unixepoch()
  FROM subscriptions s
  JOIN items i ON i.feed_id = s.feed_id
  WHERE subscription_stats.subscription_id = s.id
    AND s.user_id = OLD.user_id
    AND i.id = OLD.item_id
    AND CASE WHEN i.id > COALESCE(s.read_cursor_item_id, 0) THEN 1 ELSE 0 END
        <> CASE WHEN OLD.is_read = 0 OR (OLD.is_read IS NULL AND i.id > COALESCE(s.read_cursor_item_id, 0)) THEN 1 ELSE 0 END;
END;
