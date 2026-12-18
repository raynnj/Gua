/// <reference types="vite/client" />

declare module 'aliyun-rts-sdk/dist/aliyun-rts-sdk-without-adapter.js' {
  import { AliRTS } from 'aliyun-rts-sdk';
  export { AliRTS };
}

export type MicPermissionStatus =
  | 'not-determined'
  | 'granted'
  | 'denied'
  | 'restricted'
  | 'unknown';

export interface GuaDesktopBridge {
  platform: string;
  onPrepareClose(callback: () => void): () => void;
  confirmClose(): void;
  getMicPermissionStatus(): Promise<MicPermissionStatus>;
  requestMicPermission(): Promise<boolean>;
  openMicPrivacySettings(): Promise<boolean>;
  copyText(text: string): Promise<boolean>;
}

declare global {
  interface Window {
    guaDesktop?: GuaDesktopBridge;
  }
}
