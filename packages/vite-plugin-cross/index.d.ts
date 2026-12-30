import type { Plugin } from 'vite';
export interface CrossPermissions {
  /** Explicit access to visible UTF-8 files under this HOME-relative root. */
  files?: false | { root: string };
  /** Arbitrary commands run as the Cross Unix user; this grants that user's authority. */
  stdio?: boolean;
}
export interface CrossOptions {
  alias: string;
  name?: string;
  description?: string;
  permissions?: CrossPermissions;
  themeColor?: string;
  /** Install on build by default. Set false for CI artifacts. */
  deploy?: boolean;
  /** Defaults to ~/.cross/apps. */
  appsDir?: string;
}
export default function cross(options: CrossOptions): Plugin;
export function validateOptions(options: CrossOptions): CrossOptions & { permissions: CrossPermissions };
export function deployApp(source: string, appsDir: string, alias: string): Promise<void>;
