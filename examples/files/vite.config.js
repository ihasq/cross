import { defineConfig } from 'vite';
import cross from 'vite-plugin-cross';
export default defineConfig({ plugins: [cross({ alias: 'files', name: 'Cross Files', permissions: { files: { root: '.' } }, deploy: process.env.CROSS_DEPLOY !== '0' })] });
