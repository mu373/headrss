export type AppEnv = {
  Bindings: {
    DB: D1Database;
    CONTENT_BUCKET?: R2Bucket;
    CONTENT_STORAGE_MODE?: "d1" | "dual" | "r2";
    TOKEN_KEY: string;
    CREDENTIAL_KEY: string;
    INGEST_API_KEY: string;
    FETCH_API_KEY: string;
    ADMIN_API_KEY: string;
  };
  Variables: {
    userId: number;
    appPasswordId: number;
    passwordVersion: number;
  };
};
