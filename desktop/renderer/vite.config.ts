import path from 'node:path';
import { defineConfig } from 'vite';
import { svelte } from '@sveltejs/vite-plugin-svelte';
import tailwindcss from '@tailwindcss/vite';

export default defineConfig({
  plugins: [svelte(), tailwindcss()],
  resolve: {
    alias: {
      '@': path.resolve(__dirname, 'src'),
      '$lib': path.resolve(__dirname, 'src/lib'),
      '@shared': path.resolve(__dirname, '../../shared'),
    },
  },
  server: {
    fs: {
      allow: [path.resolve(__dirname, '../..')],
    },
  },
  build: {
    rollupOptions: {
      output: {
        manualChunks: {
          'aliyun-rtc': ['aliyun-rtc-sdk'],
          'aliyun-rts': ['aliyun-rts-sdk'],
        },
      },
    },
  },
});
