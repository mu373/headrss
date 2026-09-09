import { describe, expect, it } from "vitest";

import { R2ContentStore } from "./r2-content-store.js";

describe("R2ContentStore", () => {
  it("uses a stable content hash key and reads the object back", async () => {
    const objects = new Map<
      string,
      { body: Uint8Array; contentType: string }
    >();
    const bucket = {
      async put(
        key: string,
        body: Uint8Array,
        options: R2PutOptions,
      ): Promise<null> {
        if (!objects.has(key)) {
          const metadata = options.httpMetadata;
          objects.set(key, {
            body,
            contentType:
              metadata instanceof Headers
                ? (metadata.get("content-type") ?? "application/octet-stream")
                : (metadata?.contentType ?? "application/octet-stream"),
          });
        }
        return null;
      },
      async get(key: string) {
        const object = objects.get(key);
        if (object === undefined) {
          return null;
        }
        return {
          httpMetadata: { contentType: object.contentType },
          size: object.body.byteLength,
          text: async () => new TextDecoder().decode(object.body),
        };
      },
      async delete(key: string): Promise<void> {
        objects.delete(key);
      },
    } as unknown as R2Bucket;
    const store = new R2ContentStore(bucket);

    const first = await store.put("<p>full body</p>");
    const second = await store.put("<p>full body</p>");

    expect(first).toEqual(second);
    expect(first.key).toMatch(/^sha256\/[0-9a-f]{64}$/);
    expect(objects).toHaveLength(1);
    await expect(store.get(first.key)).resolves.toMatchObject({
      content: "<p>full body</p>",
      key: first.key,
      format: "text/html; charset=utf-8",
    });

    await store.delete(first.key);
    await expect(store.get(first.key)).resolves.toBeNull();
  });
});
