import type {
  ContentObject,
  ContentReference,
  ContentStore,
} from "@headrss/core";

const DEFAULT_FORMAT = "text/html; charset=utf-8";

export class R2ContentStore implements ContentStore {
  readonly #bucket: R2Bucket;

  public constructor(bucket: R2Bucket) {
    this.#bucket = bucket;
  }

  public async put(
    content: string,
    format = DEFAULT_FORMAT,
  ): Promise<ContentReference> {
    const encoded = new TextEncoder().encode(content);
    const key = `sha256/${await sha256Hex(encoded)}`;

    await this.#bucket.put(key, encoded, {
      httpMetadata: { contentType: format },
      onlyIf: { etagDoesNotMatch: "*" },
    });

    return { key, format, length: encoded.byteLength };
  }

  public async get(key: string): Promise<ContentObject | null> {
    const object = await this.#bucket.get(key);
    if (object === null) {
      return null;
    }

    const content = await object.text();
    return {
      key,
      content,
      format: object.httpMetadata?.contentType ?? DEFAULT_FORMAT,
      length: object.size,
    };
  }

  public async delete(key: string): Promise<void> {
    await this.#bucket.delete(key);
  }
}

async function sha256Hex(value: Uint8Array): Promise<string> {
  const input = new ArrayBuffer(value.byteLength);
  new Uint8Array(input).set(value);
  const digest = await crypto.subtle.digest("SHA-256", input);
  return Array.from(new Uint8Array(digest), (byte) =>
    byte.toString(16).padStart(2, "0"),
  ).join("");
}
