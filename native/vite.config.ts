import { fileURLToPath, pathToFileURL } from 'node:url'
import { defineConfig } from 'vite'

const here = (path: string) => fileURLToPath(new URL(path, import.meta.url))
// The Mün toolchain is linked into ../web (`npm run link:mun` there); the shared sources live there too.
const { munPlugin } = await import(pathToFileURL(here('../web/node_modules/@mun/vite/dist/index.js')).href)

export default defineConfig({
  plugins: [munPlugin()],
  base: './',
  clearScreen: false,
  resolve: {
    alias: [
      // The native build replaces the two modules that talk HTTP; everything else is shared as-is.
      { find: /^@\/remote\/transport$/, replacement: here('./src/transport.ts') },
      { find: /^@\/remote\/attachments$/, replacement: here('./src/attachments.ts') },
      { find: /^@\//, replacement: here('../web/src') + '/' },
    ],
  },
  server: { host: '127.0.0.1', port: 1421, strictPort: true, fs: { allow: [here('..')] } },
  build: { outDir: 'dist', emptyOutDir: true, sourcemap: false, target: 'es2022' },
})
