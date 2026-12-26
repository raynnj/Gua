#!/usr/bin/env node
/**
 * Zero-dependency streaming client for pushing and cleaning CI build artifacts in Aliyun OSS.
 *
 * Usage:
 *   Upload files:
 *     node .github/scripts/upload-to-oss.mjs [--prune-platform <android|apple|windows>] <prefix> <file1> [file2 ...]
 *
 *   Clean all objects under a prefix (e.g. downloads/):
 *     node .github/scripts/upload-to-oss.mjs --clean-prefix downloads [--dry-run]
 *
 * Required env vars:
 *   GUA_OSS_ENDPOINT          e.g. https://oss-cn-hangzhou.aliyuncs.com
 *   GUA_OSS_BUCKET            e.g. your-bucket
 *   GUA_OSS_ACCESS_KEY_ID
 *   GUA_OSS_ACCESS_KEY_SECRET
 */
import crypto from 'node:crypto';
import fs from 'node:fs';
import https from 'node:https';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const MAX_RETRIES = 3;

export const OSS_PLATFORM_PATTERNS = {
  android: [
    /^gua-v.*-(debug|release).*\.(zip|apk)$/i,
    /^(android-)?SHA256SUMS\.txt$/i,
  ],
  apple: [
    /^gua-v.*-ios-.*\.ipa$/i,
    /^gua-v.*-macos-.*\.dmg$/i,
    /^apple-SHA256SUMS\.txt$/i,
  ],
  windows: [
    /^Gua-v.*-win11-x64-setup\.exe$/i,
    /^windows-SHA256SUMS\.txt$/i,
  ],
};

export function matchesOssPlatformFile(platform, fileName) {
  const patterns = OSS_PLATFORM_PATTERNS[platform];
  if (!patterns) return false;
  return patterns.some((re) => re.test(fileName));
}

function getContentType(fileName) {
  const ext = path.extname(fileName).toLowerCase();
  switch (ext) {
    case '.apk':
      return 'application/vnd.android.package-archive';
    case '.zip':
      return 'application/zip';
    case '.exe':
      return 'application/vnd.microsoft.portable-executable';
    case '.dmg':
      return 'application/x-apple-diskimage';
    case '.txt':
      return 'text/plain; charset=utf-8';
    default:
      return 'application/octet-stream';
  }
}

export function buildAuthHeader({
  method = 'PUT',
  accessKeyId,
  accessKeySecret,
  contentType = '',
  gmtDate,
  bucket,
  objectKey = '',
}) {
  const canonicalResource = objectKey ? `/${bucket}/${objectKey}` : `/${bucket}/`;
  const stringToSign = `${method}\n\n${contentType}\n${gmtDate}\n${canonicalResource}`;
  const signature = crypto
    .createHmac('sha1', accessKeySecret)
    .update(stringToSign, 'utf8')
    .digest('base64');
  return `OSS ${accessKeyId}:${signature}`;
}

function decodeXmlEntities(text) {
  return text
    .replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'");
}

export function parseListBucketXml(xml) {
  const keys = [];
  const contentsRegex = /<Contents>([\s\S]*?)<\/Contents>/g;
  let match;
  while ((match = contentsRegex.exec(xml)) !== null) {
    const keyMatch = /<Key>([\s\S]*?)<\/Key>/.exec(match[1]);
    if (keyMatch) {
      keys.push(decodeXmlEntities(keyMatch[1]));
    }
  }
  const truncatedMatch = /<IsTruncated>(true|false)<\/IsTruncated>/i.exec(xml);
  const isTruncated = truncatedMatch ? truncatedMatch[1].toLowerCase() === 'true' : false;
  const nextMarkerMatch = /<NextMarker>([\s\S]*?)<\/NextMarker>/.exec(xml);
  const nextMarker = nextMarkerMatch
    ? decodeXmlEntities(nextMarkerMatch[1])
    : keys.length > 0
      ? keys[keys.length - 1]
      : '';
  return { keys, isTruncated, nextMarker };
}

function ossRequest({ method, endpointHost, bucket, accessKeyId, accessKeySecret, requestPath, objectKey = '' }) {
  return new Promise((resolve, reject) => {
    const gmtDate = new Date().toUTCString();
    const auth = buildAuthHeader({
      method,
      accessKeyId,
      accessKeySecret,
      contentType: '',
      gmtDate,
      bucket,
      objectKey,
    });

    const req = https.request(
      {
        hostname: `${bucket}.${endpointHost}`,
        port: 443,
        path: requestPath,
        method,
        headers: {
          Date: gmtDate,
          Authorization: auth,
        },
        timeout: 60_000,
      },
      (res) => {
        let body = '';
        res.setEncoding('utf8');
        res.on('data', (chunk) => {
          body += chunk;
        });
        res.on('end', () => {
          if (res.statusCode && res.statusCode >= 200 && res.statusCode < 300) {
            resolve({ statusCode: res.statusCode, body });
          } else {
            reject(new Error(`OSS ${method} ${requestPath} failed (${res.statusCode}): ${body.slice(0, 1024).trim()}`));
          }
        });
      },
    );

    req.on('timeout', () => {
      req.destroy(new Error(`OSS ${method} request timed out`));
    });
    req.on('error', reject);
    req.end();
  });
}

async function listObjects({ endpointHost, bucket, accessKeyId, accessKeySecret, prefix, delimiter = '' }) {
  const normalizedPrefix = prefix.replace(/^\/+/, '');
  const prefixWithSlash = normalizedPrefix
    ? normalizedPrefix.endsWith('/')
      ? normalizedPrefix
      : `${normalizedPrefix}/`
    : '';
  const allKeys = [];
  let marker = '';

  while (true) {
    const params = new URLSearchParams({
      'max-keys': '1000',
    });
    if (prefixWithSlash) {
      params.set('prefix', prefixWithSlash);
    }
    if (delimiter) {
      params.set('delimiter', delimiter);
    }
    if (marker) {
      params.set('marker', marker);
    }
    const res = await withRetry(`list ${prefixWithSlash || '/'}`, () =>
      ossRequest({
        method: 'GET',
        endpointHost,
        bucket,
        accessKeyId,
        accessKeySecret,
        requestPath: `/?${params.toString()}`,
        objectKey: '',
      }),
    );
    const parsed = parseListBucketXml(res.body);
    allKeys.push(...parsed.keys);
    if (!parsed.isTruncated || !parsed.nextMarker) {
      break;
    }
    marker = parsed.nextMarker;
  }

  return allKeys;
}

async function deleteObject({ endpointHost, bucket, accessKeyId, accessKeySecret, objectKey }) {
  const encodedPath = '/' + objectKey.split('/').map(encodeURIComponent).join('/');
  return withRetry(`delete ${objectKey}`, () =>
    ossRequest({
      method: 'DELETE',
      endpointHost,
      bucket,
      accessKeyId,
      accessKeySecret,
      requestPath: encodedPath,
      objectKey,
    }),
  );
}

function uploadOnce({ endpointHost, bucket, accessKeyId, accessKeySecret, filePath, objectKey }) {
  return new Promise((resolve, reject) => {
    const stat = fs.statSync(filePath);
    const contentType = getContentType(filePath);
    const gmtDate = new Date().toUTCString();
    const auth = buildAuthHeader({
      method: 'PUT',
      accessKeyId,
      accessKeySecret,
      contentType,
      gmtDate,
      bucket,
      objectKey,
    });

    const encodedPath = '/' + objectKey.split('/').map(encodeURIComponent).join('/');
    const req = https.request(
      {
        hostname: `${bucket}.${endpointHost}`,
        port: 443,
        path: encodedPath,
        method: 'PUT',
        headers: {
          Date: gmtDate,
          'Content-Type': contentType,
          'Content-Length': stat.size,
          Authorization: auth,
        },
        timeout: 180_000,
      },
      (res) => {
        let body = '';
        res.setEncoding('utf8');
        res.on('data', (chunk) => {
          if (body.length < 2048) body += chunk;
        });
        res.on('end', () => {
          if (res.statusCode && res.statusCode >= 200 && res.statusCode < 300) {
            resolve({ statusCode: res.statusCode, etag: res.headers.etag || '', size: stat.size });
          } else {
            reject(new Error(`OSS PUT failed (${res.statusCode}): ${body.trim()}`));
          }
        });
      },
    );

    req.on('timeout', () => {
      req.destroy(new Error('OSS upload request timed out'));
    });
    req.on('error', reject);

    const stream = fs.createReadStream(filePath);
    stream.on('error', (err) => {
      req.destroy(err);
      reject(err);
    });
    stream.pipe(req);
  });
}

async function withRetry(label, fn) {
  let lastErr;
  for (let attempt = 1; attempt <= MAX_RETRIES; attempt++) {
    try {
      return await fn();
    } catch (err) {
      lastErr = err;
      console.error(`[attempt ${attempt}/${MAX_RETRIES}] Failed to ${label}: ${err.message}`);
      if (attempt < MAX_RETRIES) {
        await new Promise((r) => setTimeout(r, attempt * 2000));
      }
    }
  }
  throw lastErr;
}

export function parseCliArgs(argv) {
  const opts = {
    cleanPrefix: '',
    prunePlatform: '',
    dryRun: false,
    positional: [],
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--clean-prefix') {
      opts.cleanPrefix = (argv[++i] || '').trim();
    } else if (arg === '--prune-platform') {
      opts.prunePlatform = (argv[++i] || '').trim().toLowerCase();
    } else if (arg === '--dry-run') {
      opts.dryRun = true;
    } else {
      opts.positional.push(arg);
    }
  }
  return opts;
}

async function main() {
  const opts = parseCliArgs(process.argv.slice(2));

  const endpoint = (process.env.GUA_OSS_ENDPOINT || '').trim();
  const bucket = (process.env.GUA_OSS_BUCKET || '').trim();
  const accessKeyId = (process.env.GUA_OSS_ACCESS_KEY_ID || '').trim();
  const accessKeySecret = (process.env.GUA_OSS_ACCESS_KEY_SECRET || '').trim();

  if (!endpoint || !bucket || !accessKeyId || !accessKeySecret) {
    console.log('OSS credentials not fully configured; skipping OSS operation.');
    return;
  }

  const endpointHost = endpoint.replace(/^https?:\/\//, '').replace(/\/+$/, '');

  if (opts.cleanPrefix) {
    const cleanPrefix = opts.cleanPrefix.replace(/^\/+|\/+$/g, '');
    if (!cleanPrefix) {
      throw new Error('Refusing to clean empty/root OSS prefix.');
    }
    const keys = await listObjects({
      endpointHost,
      bucket,
      accessKeyId,
      accessKeySecret,
      prefix: cleanPrefix,
    });
    const targets = keys.filter((k) => k.startsWith(`${cleanPrefix}/`));
    console.log(`Found ${targets.length} object(s) under oss://${bucket}/${cleanPrefix}/`);
    for (const key of targets) {
      if (opts.dryRun) {
        console.log(`[dry-run] Would delete oss://${bucket}/${key}`);
      } else {
        await deleteObject({ endpointHost, bucket, accessKeyId, accessKeySecret, objectKey: key });
        console.log(`Deleted oss://${bucket}/${key}`);
      }
    }
    console.log(
      opts.dryRun
        ? `[dry-run] Checked ${targets.length} object(s).`
        : `Cleaned ${targets.length} object(s) under oss://${bucket}/${cleanPrefix}/`,
    );
    return;
  }

  const [rawPrefix, ...files] = opts.positional;
  if (rawPrefix === undefined || files.length === 0) {
    console.error(
      'Usage: node upload-to-oss.mjs [--prune-platform <android|apple|windows>] <prefix|.> <file1> [file2 ...]',
    );
    process.exit(1);
  }

  const trimmedPrefix = rawPrefix.trim();
  const prefix = trimmedPrefix === '.' || trimmedPrefix === '/' ? '' : trimmedPrefix.replace(/^\/+|\/+$/g, '');
  const newNames = new Set(files.map((f) => path.basename(f)));

  for (const filePath of files) {
    if (!fs.existsSync(filePath)) {
      throw new Error(`Artifact file not found: ${filePath}`);
    }
    const baseName = path.basename(filePath);
    const objectKey = prefix ? `${prefix}/${baseName}` : baseName;
    const sizeMb = (fs.statSync(filePath).size / (1024 * 1024)).toFixed(2);
    console.log(`Uploading ${baseName} (${sizeMb} MB) -> oss://${bucket}/${objectKey}`);
    const result = await withRetry(`upload ${objectKey}`, () =>
      uploadOnce({
        endpointHost,
        bucket,
        accessKeyId,
        accessKeySecret,
        filePath,
        objectKey,
      }),
    );
    console.log(`Uploaded oss://${bucket}/${objectKey} (HTTP ${result.statusCode}, ETag ${result.etag})`);
  }

  if (opts.prunePlatform) {
    const existingKeys = await listObjects({
      endpointHost,
      bucket,
      accessKeyId,
      accessKeySecret,
      prefix,
      delimiter: '/',
    });
    const prefixSlash = prefix ? `${prefix}/` : '';
    const staleKeys = existingKeys.filter((key) => {
      if (prefixSlash && !key.startsWith(prefixSlash)) return false;
      const relative = prefixSlash ? key.slice(prefixSlash.length) : key;
      // Only prune direct children under prefix (or bucket root), preserving versioned subdirectories (e.g. v0.2.0/).
      if (!relative || relative.includes('/')) return false;
      return matchesOssPlatformFile(opts.prunePlatform, relative) && !newNames.has(relative);
    });
    for (const staleKey of staleKeys) {
      await deleteObject({ endpointHost, bucket, accessKeyId, accessKeySecret, objectKey: staleKey });
      console.log(`Pruned stale ${opts.prunePlatform} OSS object: oss://${bucket}/${staleKey}`);
    }
  }
}

function isDirectRun() {
  if (!process.argv[1]) return false;
  try {
    const selfPath = fs.realpathSync(fileURLToPath(import.meta.url));
    const entryPath = fs.realpathSync(process.argv[1]);
    return process.platform === 'win32'
      ? selfPath.toLowerCase() === entryPath.toLowerCase()
      : selfPath === entryPath;
  } catch {
    return false;
  }
}

if (isDirectRun()) {
  main().catch((err) => {
    console.error(err);
    process.exit(1);
  });
}
