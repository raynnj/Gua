/// <reference types="vite/client" />

declare module 'aliyun-rts-sdk/dist/aliyun-rts-sdk-without-adapter.js' {
  import { AliRTS } from 'aliyun-rts-sdk';
  export { AliRTS };
}

export interface GuaDesktopBridge {
  platform: string;
  onPrepareClose(callback: () => void): () => void;
  confirmClose(): void;
}

declare global {
  interface Window {
    guaDesktop?: GuaDesktopBridge;
  }
}
