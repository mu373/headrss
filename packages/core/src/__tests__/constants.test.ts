import { describe, expect, it } from "vitest";

import { CSRF_TTL, GREADER_TOKEN_TTL, TOKEN_TTL } from "../constants.js";

describe("authentication token lifetimes", () => {
  it("keeps native API tokens short and Google Reader tokens long-lived", () => {
    expect(TOKEN_TTL).toBe(7 * 24 * 60 * 60);
    expect(GREADER_TOKEN_TTL).toBe(365 * 24 * 60 * 60);
    expect(CSRF_TTL).toBe(GREADER_TOKEN_TTL);
  });
});
