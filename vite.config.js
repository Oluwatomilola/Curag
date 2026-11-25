import { defineConfig } from 'vite'

export default defineConfig({
  root: 'frontend',
  server: {
    port: 4173,
    strictPort: true,
    proxy: {
      '/rpc': {
        target: process.env.CURAG_LOCAL_RPC ?? 'http://127.0.0.1:8545',
        rewrite: () => '/',
      },
    },
  },
})
