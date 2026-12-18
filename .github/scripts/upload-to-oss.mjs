#!/usr/bin/env node
/**
 * Zero-dependency streaming uploader for pushing CI build artifacts to Aliyun OSS.
 * Usage:
 *   node .github/scripts/upload-to-oss.mjs <prefix> <file1> [file2 ...]
 *
 * Required env vars:
 *   GUA_OSS_ENDPOINT          e.g. https://oss-cn-shanghai.aliyuncs.com
 *   GUA_OSS_BUCKET            e.g. raynnj
 *   GUA_OSS_ACCESS_KEY_ID
 *   GUA_OSS_ACCESS_KEY_SECRET
 */
import crypto from 'node:crypto';
import fs from 'node:fs';
import https from 'node:https';
import path from 'node:path';

const MAX_RETRIES = 3;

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

function buildAuthHeader({ accessKeyId, accessKeySecret, contentType, gmtDate, bucket, objectKey }) {
  const stringToSign = `PUT\n\n${contentType}\n${gmtDate}\n/${bucket}/${objectKey}`;
  const signature = crypto
    .createHmac('sha1', accessKeySecret)
    .update(stringToSign, 'utf8')
    .digest('base64');
  return `OSS ${accessKeyId}:${signature}`;
}

function uploadOnce({ endpointHost, bucket, accessKeyId, accessKeySecret, filePath, objectKey }) {
  return new Promise((resolve, reject) => {
    const stat = fs.statSync(filePath);
    const contentType = getContentType(filePath);
    const gmtDate = new Date().toUTCString();
    const auth = buildAuthHeader({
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

async function uploadWithRetry(opts) {
  let lastErr;
  for (let attempt = 1; attempt <= MAX_RETRIES; attempt++) {
    try {
      return await uploadOnce(opts);
    } catch (err) {
      lastErr = err;
      console.error(`[attempt ${attempt}/${MAX_RETRIES}] Failed to upload ${opts.objectKey}: ${err.message}`);
      if (attempt < MAX_RETRIES) {
        await new Promise((r) => setTimeout(r, attempt * 2000));
      }
    }
  }
  throw lastErr;
}

async function main() {
  const [rawPrefix, ...files] = process.argv.slice(2);
  if (!rawPrefix || files.length === 0) {
    console.error('Usage: node upload-to-oss.mjs <prefix> <file1> [file2 ...]');
    process.exit(1);
  }

  const endpoint = (process.env.GUA_OSS_ENDPOINT || '').trim();
  const bucket = (process.env.GUA_OSS_BUCKET || '').trim();
  const accessKeyId = (process.env.GUA_OSS_ACCESS_KEY_ID || '').trim();
  const accessKeySecret = (process.env.GUA_OSS_ACCESS_KEY_SECRET || '').trim();

  if (!endpoint || !bucket || !accessKeyId || !accessKeySecret) {
    console.log('OSS credentials not fully configured; skipping OSS artifact upload.');
    return;
  }

  const endpointHost = endpoint.replace(/^https?:\/\//, '').replace(/\/+$/, '');
  const prefix = rawPrefix.replace(/^\/+|\/+$/g, '');

  for (const filePath of files) {
    if (!fs.existsSync(filePath)) {
      throw new Error(`Artifact file not found: ${filePath}`);
    }
    const baseName = path.basename(filePath);
    const objectKey = prefix ? `${prefix}/${baseName}` : baseName;
    const sizeMb = (fs.statSync(filePath).size / (1024 * 1024)).toFixed(2);
    console.log(`Uploading ${baseName} (${sizeMb} MB) -> oss://${bucket}/${objectKey}`);
    const result = await uploadWithRetry({
      endpointHost,
      bucket,
      accessKeyId,
      accessKeySecret,
      filePath,
      objectKey,
    });
    console.log(`Uploaded oss://${bucket}/${objectKey} (HTTP ${result.statusCode}, ETag ${result.etag})`);
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
