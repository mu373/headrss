/// <reference types="node" />

import { readFileSync } from "node:fs";
import { DatabaseSync, type SQLInputValue } from "node:sqlite";
import { describe, expect, it } from "vitest";

import { D1EntryStore } from "./d1-entry-store.js";

interface CapturedQuery {
  sql: string;
  params: unknown[];
}

const createCapturingDatabase = (captured: CapturedQuery[]): D1Database =>
  ({
    prepare(sql: string) {
      return {
        bind(...params: unknown[]) {
          return {
            async all() {
              captured.push({ sql, params });
              return { results: [] };
            },
          };
        },
      };
    },
  }) as unknown as D1Database;

const createSqliteDatabase = (
  database: DatabaseSync,
  captured: CapturedQuery[],
): D1Database =>
  ({
    prepare(sql: string) {
      return {
        bind(...params: unknown[]) {
          return {
            async all() {
              captured.push({ sql, params });
              return {
                results: database
                  .prepare(sql)
                  .all(...(params as SQLInputValue[])),
              };
            },
          };
        },
      };
    },
  }) as unknown as D1Database;

describe("D1EntryStore stream query planning", () => {
  it("scans reading-list items in global publication order", async () => {
    const captured: CapturedQuery[] = [];
    const store = new D1EntryStore(createCapturingDatabase(captured));

    await store.listEntryIds(42, {
      streamId: "user/-/state/com.google/reading-list",
      count: 200,
      excludeTag: "user/-/state/com.google/read",
      sortOrder: "newest",
    });

    expect(captured).toHaveLength(1);
    const query = captured[0];
    expect(query?.sql).toContain("FROM items i INDEXED BY idx_items_published");
    expect(query?.sql).toContain("CROSS JOIN subscriptions s");
    expect(query?.sql).toContain("s.feed_id = i.feed_id");
    expect(query?.params).toEqual([42, 42, 201]);
  });

  it("retains the feed-specific join for a single-feed stream", async () => {
    const captured: CapturedQuery[] = [];
    const store = new D1EntryStore(createCapturingDatabase(captured));

    await store.listEntryIds(42, {
      streamId: "feed/https://example.com/feed.xml",
      count: 20,
      sortOrder: "newest",
    });

    expect(captured).toHaveLength(1);
    const query = captured[0];
    expect(query?.sql).toContain("FROM items i\n");
    expect(query?.sql).toContain(
      "JOIN subscriptions s ON s.feed_id = i.feed_id AND s.user_id = ?",
    );
    expect(query?.sql).not.toContain("INDEXED BY idx_items_published");
    expect(query?.sql).not.toContain("CROSS JOIN subscriptions s");
    expect(query?.params).toEqual([42, 42, "https://example.com/feed.xml", 21]);
  });

  it("preserves unread overrides and continuation order", async () => {
    const database = new DatabaseSync(":memory:");
    const migration = readFileSync(
      new URL("./migrations/0001_init.sql", import.meta.url),
      "utf8",
    );
    database.exec(migration);
    database.exec(`
      INSERT INTO users (id, username, created_at)
      VALUES (1, 'reader', 0);

      INSERT INTO feeds (id, url, created_at, updated_at)
      VALUES
        (1, 'https://example.com/one.xml', 0, 0),
        (2, 'https://example.com/two.xml', 0, 0);

      INSERT INTO subscriptions (
        id,
        user_id,
        feed_id,
        read_cursor_item_id
      )
      VALUES
        (1, 1, 1, 3),
        (2, 1, 2, 0);

      INSERT INTO items (
        id,
        public_id,
        feed_id,
        guid,
        published_at,
        created_at
      )
      VALUES
        (1, 'item-1', 1, 'guid-1', 100, 0),
        (2, 'item-2', 2, 'guid-2', 200, 0),
        (3, 'item-3', 1, 'guid-3', 300, 0),
        (4, 'item-4', 2, 'guid-4', 400, 0);

      INSERT INTO item_states (item_id, user_id, is_read, is_starred)
      VALUES
        (1, 1, 0, 0),
        (4, 1, 1, 0);
    `);

    try {
      const captured: CapturedQuery[] = [];
      const store = new D1EntryStore(createSqliteDatabase(database, captured));
      const filter = {
        streamId: "user/-/state/com.google/reading-list",
        count: 1,
        excludeTag: "user/-/state/com.google/read",
        sortOrder: "newest" as const,
      };

      const firstPage = await store.listEntryIds(1, filter);
      expect(firstPage.items.map((item) => item.id)).toEqual([2]);
      expect(firstPage.continuation).toEqual({ publishedAt: 200, id: 2 });
      const continuation = firstPage.continuation;
      if (continuation === undefined) {
        throw new Error("Expected the first page to have a continuation.");
      }

      const secondPage = await store.listEntryIds(1, {
        ...filter,
        continuation,
      });
      expect(secondPage.items.map((item) => item.id)).toEqual([1]);
      expect(secondPage.continuation).toBeUndefined();

      const firstQuery = captured[0];
      if (firstQuery === undefined) {
        throw new Error("Expected the first page query to be captured.");
      }
      const plan = database
        .prepare(`EXPLAIN QUERY PLAN ${firstQuery.sql}`)
        .all(...(firstQuery.params as SQLInputValue[])) as Array<{
        detail: string;
      }>;
      expect(plan[0]?.detail).toContain(
        "SCAN i USING INDEX idx_items_published",
      );
      expect(plan.map((step) => step.detail).join("\n")).not.toContain(
        "USE TEMP B-TREE",
      );
    } finally {
      database.close();
    }
  });
});
