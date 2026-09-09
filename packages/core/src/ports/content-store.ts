export interface ContentReference {
  key: string;
  format: string;
  length: number;
}

export interface ContentObject extends ContentReference {
  content: string;
}

export interface ContentStore {
  put(content: string, format?: string): Promise<ContentReference>;
  get(key: string): Promise<ContentObject | null>;
  delete(key: string): Promise<void>;
}
