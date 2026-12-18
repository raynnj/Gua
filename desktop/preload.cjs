const { contextBridge, ipcRenderer } = require('electron');

contextBridge.exposeInMainWorld('guaDesktop', {
  platform: process.platform,
  onPrepareClose(callback) {
    const listener = () => callback();
    ipcRenderer.on('gua:prepare-close', listener);
    return () => ipcRenderer.removeListener('gua:prepare-close', listener);
  },
  confirmClose() {
    ipcRenderer.send('gua:ready-to-close');
  },
  getMicPermissionStatus() {
    return ipcRenderer.invoke('gua:get-mic-permission');
  },
  requestMicPermission() {
    return ipcRenderer.invoke('gua:request-mic-permission');
  },
  openMicPrivacySettings() {
    return ipcRenderer.invoke('gua:open-mic-settings');
  },
  copyText(text) {
    return ipcRenderer.invoke('gua:copy-text', String(text ?? ''));
  },
});
