const fs = require('node:fs');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const {
  app,
  BrowserWindow,
  clipboard,
  Menu,
  ipcMain,
  net,
  protocol,
  session,
  shell,
  systemPreferences,
} = require('electron');

const APP_SCHEME = 'gua';
const APP_ORIGIN = `${APP_SCHEME}://localhost:8443`;
const DEV_URL = process.env.GUA_DEV_URL || '';

// 必须在 app.ready 之前注册特权协议：
// - secure: true => window.isSecureContext === true（解锁 WebRTC 麦克风与 crypto.subtle）
// - host 为 localhost:8443 => 满足 aliyun-rtc-sdk isHttps 校验，同时让 aliyun-rts-sdk 使用 https:// 信令
// - 不劫持 https:// 协议，外部 OSS / ARTC / RTS / WASM 网络请求 100% 走原生 Chromium 栈
protocol.registerSchemesAsPrivileged([
  {
    scheme: APP_SCHEME,
    privileges: {
      standard: true,
      secure: true,
      supportFetchAPI: true,
      corsEnabled: true,
      stream: true,
    },
  },
]);

// 允许语音房远端音频与直播在无额外点击手势时自动播放，避免队友后进房时静音
app.commandLine.appendSwitch('autoplay-policy', 'no-user-gesture-required');

const gotSingleLock = app.requestSingleInstanceLock();
if (!gotSingleLock) {
  app.quit();
}

let mainWindow = null;
let isClosingCleanly = false;

function resolveRendererDistDir() {
  if (app.isPackaged) {
    return path.join(process.resourcesPath, 'renderer-dist');
  }
  return path.resolve(__dirname, 'renderer/dist');
}

function registerAppProtocol() {
  const distDir = path.resolve(resolveRendererDistDir());
  protocol.handle(APP_SCHEME, (request) => {
    const url = new URL(request.url);
    let pathname = '/';
    try {
      pathname = decodeURIComponent(url.pathname || '/');
    } catch {
      pathname = '/index.html';
    }
    if (pathname === '/' || pathname === '') {
      pathname = '/index.html';
    }

    const safeRel = path.normalize(pathname).replace(/^([/\\]*\.\.[/\\])+/, '').replace(/^[/\\]+/, '');
    let filePath = path.resolve(distDir, safeRel);
    const rel = path.relative(distDir, filePath);
    if (rel.startsWith('..') || path.isAbsolute(rel) || !fs.existsSync(filePath) || fs.statSync(filePath).isDirectory()) {
      filePath = path.join(distDir, 'index.html');
    }
    return net.fetch(pathToFileURL(filePath).toString());
  });
}

function setupPermissions() {
  const allowedOrigins = new Set([APP_ORIGIN]);
  if (DEV_URL) {
    try {
      allowedOrigins.add(new URL(DEV_URL).origin);
    } catch {
      // ignore invalid DEV_URL
    }
  }

  const allowedPermissions = new Set([
    'media',
    'audioCapture',
    'microphone',
    'speaker-selection',
    'mediaKeySystem',
    'clipboard-read',
    'clipboard-write',
    'clipboard-sanitized-write',
    'fullscreen',
  ]);

  // 注意：Node.js 对自定义协议（如 gua://）的 new URL(...).origin 会返回字符串 "null"，
  // 且 Chromium 部分权限检查会传入字面量 "null" 或空字符串；必须安全提取 protocol + '//' + host，
  // 无效时返回空串以便正确回退到 webContents.getURL()，否则麦克风/扬声器权限会被一律误拒！
  const normalizeOrigin = (value) => {
    if (!value || typeof value !== 'string') return '';
    const trimmed = value.trim();
    if (!trimmed || trimmed.toLowerCase() === 'null') return '';
    try {
      const parsed = new URL(trimmed);
      if (parsed.protocol && parsed.host) {
        return `${parsed.protocol}//${parsed.host}`.toLowerCase();
      }
      return '';
    } catch {
      return '';
    }
  };

  const defaultSession = session.defaultSession;
  defaultSession.setPermissionCheckHandler((webContents, permission, requestingOrigin) => {
    const origin = normalizeOrigin(requestingOrigin) || normalizeOrigin(webContents?.getURL?.());
    if (!allowedOrigins.has(origin)) return false;
    return allowedPermissions.has(permission);
  });

  defaultSession.setPermissionRequestHandler(async (webContents, permission, callback, details) => {
    const origin = normalizeOrigin(details.requestingUrl) || normalizeOrigin(webContents?.getURL?.());
    if (!allowedOrigins.has(origin) || !allowedPermissions.has(permission)) {
      callback(false);
      return;
    }

    if ((permission === 'media' || permission === 'audioCapture' || permission === 'microphone') && process.platform === 'darwin') {
      try {
        const status = systemPreferences.getMediaAccessStatus('microphone');
        if (status === 'not-determined') {
          const granted = await systemPreferences.askForMediaAccess('microphone');
          callback(granted);
          return;
        }
        if (status === 'denied' || status === 'restricted') {
          callback(false);
          return;
        }
      } catch {
        // fallback to allow Chromium prompt
      }
    }

    callback(true);
  });
}

function setupMicPermissionIpc() {
  ipcMain.handle('gua:get-mic-permission', () => {
    if (process.platform === 'darwin') {
      try {
        return systemPreferences.getMediaAccessStatus('microphone');
      } catch {
        return 'unknown';
      }
    }
    return 'granted';
  });

  ipcMain.handle('gua:request-mic-permission', async () => {
    if (process.platform === 'darwin') {
      try {
        const status = systemPreferences.getMediaAccessStatus('microphone');
        if (status === 'granted') return true;
        if (status === 'not-determined') {
          return await systemPreferences.askForMediaAccess('microphone');
        }
        return false;
      } catch {
        return false;
      }
    }
    return true;
  });

  ipcMain.handle('gua:open-mic-settings', async () => {
    if (process.platform === 'darwin') {
      await shell.openExternal('x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone');
      return true;
    }
    if (process.platform === 'win32') {
      await shell.openExternal('ms-settings:privacy-microphone');
      return true;
    }
    return false;
  });

  ipcMain.handle('gua:copy-text', (_event, text) => {
    try {
      clipboard.writeText(String(text ?? ''));
      return true;
    } catch {
      return false;
    }
  });
}

function setupAppMenu() {
  if (process.platform === 'darwin') {
    // macOS 需要标准 Edit 菜单才能正常使用 Cmd+C / Cmd+V / Cmd+A / Cmd+Z
    const template = [
      {
        label: app.name,
        submenu: [
          { role: 'about', label: '关于 Gua' },
          { type: 'separator' },
          { role: 'hide', label: '隐藏 Gua' },
          { role: 'hideOthers', label: '隐藏其他' },
          { role: 'unhide', label: '全部显示' },
          { type: 'separator' },
          { role: 'quit', label: '退出 Gua' },
        ],
      },
      {
        label: '编辑',
        submenu: [
          { role: 'undo', label: '撤销' },
          { role: 'redo', label: '重做' },
          { type: 'separator' },
          { role: 'cut', label: '剪切' },
          { role: 'copy', label: '复制' },
          { role: 'paste', label: '粘贴' },
          { role: 'selectAll', label: '全选' },
        ],
      },
      {
        label: '窗口',
        submenu: [
          { role: 'minimize', label: '最小化' },
          { role: 'close', label: '关闭窗口' },
        ],
      },
    ];
    Menu.setApplicationMenu(Menu.buildFromTemplate(template));
  } else {
    Menu.setApplicationMenu(null);
  }
}

function createMainWindow() {
  const win = new BrowserWindow({
    width: 1180,
    height: 760,
    minWidth: 420,
    minHeight: 620,
    title: 'Gua',
    backgroundColor: '#0d0f16',
    autoHideMenuBar: true,
    show: false,
    webPreferences: {
      preload: path.join(__dirname, 'preload.cjs'),
      contextIsolation: true,
      nodeIntegration: false,
      sandbox: true,
      // 仅本地桌面端运行（窗口已锁定 APP_ORIGIN 且禁止跳转外部页面），关闭同源策略以直连私有 OSS 无需配 CORS 并可直接读取分片 ETag
      webSecurity: false,
      backgroundThrottling: false,
    },
  });

  win.once('ready-to-show', () => {
    win.show();
  });

  const normalizeNavOrigin = (value) => {
    if (!value || typeof value !== 'string') return '';
    try {
      const parsed = new URL(value);
      return parsed.protocol && parsed.host ? `${parsed.protocol}//${parsed.host}`.toLowerCase() : '';
    } catch {
      return '';
    }
  };

  const allowedNavOrigins = new Set([APP_ORIGIN.toLowerCase()]);
  if (DEV_URL) {
    const devOrigin = normalizeNavOrigin(DEV_URL);
    if (devOrigin) allowedNavOrigins.add(devOrigin);
  }

  // 锁定窗口只能停留在本应用本地源，禁止页面跳转到任何外部网页
  win.webContents.on('will-navigate', (event, targetUrl) => {
    const origin = normalizeNavOrigin(targetUrl);
    if (origin && allowedNavOrigins.has(origin)) return;
    event.preventDefault();
    if (targetUrl.startsWith('https://') || targetUrl.startsWith('http://')) {
      void shell.openExternal(targetUrl);
    }
  });

  // 外部链接（例如下载 OSS 文件）用系统浏览器打开，不弹出空白 Electron 窗口
  win.webContents.setWindowOpenHandler(({ url }) => {
    if (url.startsWith('https://') || url.startsWith('http://')) {
      void shell.openExternal(url);
    }
    return { action: 'deny' };
  });

  // 关闭窗口前通知前端先彻底 leaveRoom() 释放 ARTC 频道，避免残留计费
  win.on('close', (event) => {
    if (isClosingCleanly || win.webContents.isDestroyed()) {
      return;
    }
    event.preventDefault();
    isClosingCleanly = true;

    const onReadyToClose = (ipcEvent) => {
      if (ipcEvent.sender !== win.webContents) return;
      cleanupAndDestroy();
    };

    const forceTimer = setTimeout(() => {
      cleanupAndDestroy();
    }, 1500);

    function cleanupAndDestroy() {
      clearTimeout(forceTimer);
      ipcMain.removeListener('gua:ready-to-close', onReadyToClose);
      if (!win.isDestroyed()) {
        win.destroy();
      }
    }

    ipcMain.on('gua:ready-to-close', onReadyToClose);
    win.webContents.send('gua:prepare-close');
  });

  win.on('closed', () => {
    mainWindow = null;
    isClosingCleanly = false;
  });

  if (DEV_URL) {
    void win.loadURL(DEV_URL);
  } else {
    void win.loadURL(`${APP_ORIGIN}/`);
  }

  mainWindow = win;
}

if (gotSingleLock) {
  app.on('second-instance', () => {
    if (mainWindow) {
      if (mainWindow.isMinimized()) mainWindow.restore();
      mainWindow.focus();
    }
  });

  app.whenReady().then(() => {
    registerAppProtocol();
    setupPermissions();
    setupMicPermissionIpc();
    setupAppMenu();
    createMainWindow();

    app.on('activate', () => {
      if (BrowserWindow.getAllWindows().length === 0) {
        createMainWindow();
      }
    });
  });

  app.on('window-all-closed', () => {
    app.quit();
  });
}
