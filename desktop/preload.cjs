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
});
