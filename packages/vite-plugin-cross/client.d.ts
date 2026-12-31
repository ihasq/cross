import type { CrossPermissions } from './index.js';
export interface RequestOptions { signal?: AbortSignal }
export interface DirectoryEntry { name: string; type: 'directory' | 'file' | 'other' }
export interface DetailedEntry extends DirectoryEntry {
  type: 'file' | 'directory';
  size: number | null;
  modified: number;
}
export interface OutputEvent { seq: number; stream: 'stdout' | 'stderr'; data: string }
export interface StdioOutput { events: OutputEvent[]; next: number; truncated: boolean; running: boolean; exitCode: number | null; signal: string | null }
export interface StdioSession {
  id: string;
  write(data: string, options?: RequestOptions & { end?: boolean }): Promise<void>;
  poll(options?: RequestOptions): Promise<StdioOutput>;
  kill(options?: RequestOptions): Promise<void>;
}
export class CrossError extends Error { status: number; constructor(status: number, message: string) }
export const files: {
  list(path: string, options: RequestOptions & { details: true }): Promise<DetailedEntry[]>;
  list(path?: string, options?: RequestOptions & { details?: boolean }): Promise<DirectoryEntry[]>;
  read(path: string, options?: RequestOptions): Promise<string>;
  write(path: string, content: string, options?: RequestOptions & { createOnly?: boolean; modified?: number }): Promise<void>;
  download(path: string, options?: RequestOptions): Promise<Blob>;
  upload(path: string, blob: Blob, options?: RequestOptions): Promise<void>;
  copy(path: string, destination: string, options?: RequestOptions): Promise<void>;
  move(path: string, destination: string, options?: RequestOptions): Promise<void>;
  remove(path: string, options?: RequestOptions): Promise<void>;
  mkdir(path: string, options?: RequestOptions): Promise<void>;
};
export const stdio: { spawn(command: string, args?: string[], options?: RequestOptions & { cwd?: string }): Promise<StdioSession> };
export const cross: {
  info(options?: RequestOptions): Promise<{ alias: string; version: number; permissions: CrossPermissions }>;
  files: typeof files;
  stdio: typeof stdio;
};
export default cross;
