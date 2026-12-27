import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

export default defineConfig({
  plugins: [react()],
  build: {
    outDir: 'dist',
  },
  server: {
    port: 3000,
    proxy: {
      '/api': {
        target: 'https://api.vprocvoice.ygtxl.dpdns.org',
        changeOrigin: true,
        secure: true,
      },
    },
  },
});