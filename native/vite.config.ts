import { fileURLToPath, URL } from 'node:url'
import { defineConfig } from 'vite'
import { munPlugin } from '@mun/vite'

export default defineConfig({
  plugins: [munPlugin()],
  base: './',
  clearScreen: false,
  resolve: { alias: { '@': fileURLToPath(new URL('./src', import.meta.url)) } },
  server: { host: '127.0.0.1', port: 1421, strictPort: true },
  build: { outDir: 'dist', emptyOutDir: true, sourcemap: false, target: 'es2022' },
})
