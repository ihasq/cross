import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import tailwindcss from '@tailwindcss/vite';
import cross from 'vite-plugin-cross';

export default defineConfig(({ command }) => {
  if (command === 'build' && process.env.CF_PAGES !== '1') {
    throw new Error('Cross Files production builds require Cloudflare Pages.');
  }
  return {
    plugins: [
      react(),
      tailwindcss(),
      cross({
        alias: 'files',
        name: 'Cross Files',
        themeColor: '#ffffff',
        permissions: { files: { root: '.' } },
        deploy: false
      })
    ],
    build: { outDir: '../../dist/files', emptyOutDir: true }
  };
});
