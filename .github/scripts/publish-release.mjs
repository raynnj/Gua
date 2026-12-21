#!/usr/bin/env node
/**
 * Zero-dependency helper for publishing build artifacts into a unified GitHub Release tag
 * (rolling `nightly` pre-release or versioned formal release `v*`).
 *
 * Features:
 * - Concurrency-safe release creation (retries when multiple platform workflows run in parallel)
 * - Moves the `nightly` git tag ref to the latest commit SHA without deleting other platforms' assets
 * - Prunes stale assets belonging to the same platform on rolling `nightly` updates
 * - Uploads new assets with `--clobber` and automatic retries
 *
 * Usage:
 *   node .github/scripts/publish-release.mjs \
 *     --tag nightly \
 *     --prerelease true \
 *     --platform android \
 *     --sha <git-sha> \
 *     file1 [file2 ...]
 */
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

export const PLATFORM_ASSET_PATTERNS = {
  android: [
    /^gua-v.*-(debug|release).*\.apk$/i,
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

export function matchesPlatformAsset(platform, assetName) {
  const patterns = PLATFORM_ASSET_PATTERNS[platform];
  if (!patterns) return false;
  return patterns.some((re) => re.test(assetName));
}

export function parseArgs(argv) {
  const opts = {
    tag: '',
    prerelease: false,
    platform: '',
    sha: process.env.GITHUB_SHA || '',
    repo: process.env.GITHUB_REPOSITORY || '',
    title: '',
    notesFile: '',
    files: [],
  };

  let positionalOnly = false;
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (!positionalOnly && arg === '--') {
      positionalOnly = true;
      continue;
    }
    if (!positionalOnly && arg.startsWith('--')) {
      const val = argv[++i];
      if (val === undefined) {
        throw new Error(`Missing value for option ${arg}`);
      }
      switch (arg) {
        case '--tag':
          opts.tag = val.trim();
          break;
        case '--prerelease':
          opts.prerelease = val.trim().toLowerCase() === 'true';
          break;
        case '--platform':
          opts.platform = val.trim().toLowerCase();
          break;
        case '--sha':
          opts.sha = val.trim();
          break;
        case '--repo':
          opts.repo = val.trim();
          break;
        case '--title':
          opts.title = val.trim();
          break;
        case '--notes-file':
          opts.notesFile = val.trim();
          break;
        default:
          throw new Error(`Unknown option: ${arg}`);
      }
    } else {
      opts.files.push(arg);
    }
  }
  return opts;
}

export function buildDefaultReleaseMeta({ tag, prerelease, sha }) {
  const shortSha = (sha || '').slice(0, 7);
  if (tag === 'nightly') {
    return {
      title: 'Gua Nightly',
      notes: [
        'Gua 全原生端自动构建滚动预发布版本（按平台增量更新，保留其余平台最新构建产物）。',
        '',
        '- **Android**：`gua-v*-release*.apk`（正式包名 `com.gua.app`）与 `gua-v*-debug.apk`（调试包名 `com.gua.app.debug`，可共存）。',
        '- **iOS (26.0+)**：`gua-v*-ios-*.ipa`（未签名包可使用 AltStore / SideStore / Sideloadly / TrollStore 自签安装）。',
        '- **macOS (26.0+ Apple Silicon)**：`gua-v*-macos-swiftui-arm64.dmg`（首次打开如遇未公证提示，右键选「打开」或终端运行 `xattr -cr /Applications/Gua.app`）。',
        '- **Windows 11 (x64)**：`Gua-v*-win11-x64-setup.exe`（内置 .NET 10、WinUI 3、VC++ 与原生音视频运行库，双击即装）。',
        '- 校验文件：`android-SHA256SUMS.txt`、`apple-SHA256SUMS.txt`、`windows-SHA256SUMS.txt`。',
      ].join('\n'),
    };
  }

  return {
    title: `Gua ${tag}`,
    notes: [
      `Gua 全原生端统一发布版本 \`${tag}\`${shortSha ? `（commit \`${shortSha}\`）` : ''}${prerelease ? ' [Pre-release]' : ''}。`,
      '',
      '- **Android**：`gua-v*-release*.apk` 与 `gua-v*-debug.apk`',
      '- **iOS (26.0+)**：`gua-v*-ios-*.ipa`',
      '- **macOS (26.0+ Apple Silicon)**：`gua-v*-macos-swiftui-arm64.dmg`',
      '- **Windows 11 (x64)**：`Gua-v*-win11-x64-setup.exe`',
      '- 校验文件：`android-SHA256SUMS.txt`、`apple-SHA256SUMS.txt`、`windows-SHA256SUMS.txt`',
    ].join('\n'),
  };
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function runGh(args, { allowFailure = false } = {}) {
  try {
    const stdout = execFileSync('gh', args, {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    return { ok: true, stdout: stdout.trim(), stderr: '' };
  } catch (err) {
    const stdout = err.stdout ? String(err.stdout).trim() : '';
    const stderr = err.stderr ? String(err.stderr).trim() : String(err.message || err);
    if (allowFailure) {
      return { ok: false, stdout, stderr, status: err.status ?? 1 };
    }
    throw new Error(`gh ${args.join(' ')} failed: ${stderr || stdout}`);
  }
}

function viewRelease(repo, tag) {
  const res = runGh(
    ['release', 'view', tag, '--repo', repo, '--json', 'tagName,isPrerelease,assets'],
    { allowFailure: true },
  );
  if (!res.ok) return null;
  try {
    return JSON.parse(res.stdout);
  } catch {
    return null;
  }
}

async function ensureRelease({ repo, tag, prerelease, sha, title, notes }) {
  const existing = viewRelease(repo, tag);
  if (existing) {
    return existing;
  }

  const createArgs = [
    'release',
    'create',
    tag,
    '--repo',
    repo,
    '--title',
    title,
    '--notes',
    notes,
  ];
  if (sha) {
    createArgs.push('--target', sha);
  }
  if (prerelease) {
    createArgs.push('--prerelease');
  }

  for (let attempt = 1; attempt <= 5; attempt++) {
    const created = runGh(createArgs, { allowFailure: true });
    if (created.ok) {
      console.log(`Created GitHub Release "${tag}" (${prerelease ? 'pre-release' : 'release'}).`);
      return viewRelease(repo, tag);
    }

    // Parallel workflows may have created the same release concurrently.
    const raced = viewRelease(repo, tag);
    if (raced) {
      console.log(`Release "${tag}" was created concurrently by another workflow; reusing it.`);
      return raced;
    }

    const waitMs = attempt * 1500 + Math.floor(Math.random() * 500);
    console.error(`[attempt ${attempt}/5] Failed to create release "${tag}": ${created.stderr}`);
    if (attempt < 5) {
      await sleep(waitMs);
    } else {
      throw new Error(`Unable to create or view GitHub Release "${tag}": ${created.stderr}`);
    }
  }
  return null;
}

function moveNightlyTagRef({ repo, tag, sha }) {
  if (tag !== 'nightly' || !sha) return;
  const res = runGh(
    [
      'api',
      '-X',
      'PATCH',
      `repos/${repo}/git/refs/tags/${encodeURIComponent(tag)}`,
      '-f',
      `sha=${sha}`,
      '-F',
      'force=true',
    ],
    { allowFailure: true },
  );
  if (res.ok) {
    console.log(`Updated git tag "${tag}" -> ${sha.slice(0, 7)}.`);
  } else {
    console.warn(`Warning: could not move tag "${tag}" to ${sha.slice(0, 7)}: ${res.stderr}`);
  }
}

function pruneStalePlatformAssets({ repo, tag, platform, newFiles, releaseInfo }) {
  if (tag !== 'nightly' || !platform || !releaseInfo?.assets?.length) {
    return;
  }
  const newNames = new Set(newFiles.map((f) => path.basename(f)));
  const stale = releaseInfo.assets
    .map((a) => a.name)
    .filter((name) => matchesPlatformAsset(platform, name) && !newNames.has(name));

  for (const name of stale) {
    console.log(`Pruning stale ${platform} asset from "${tag}": ${name}`);
    const res = runGh(
      ['release', 'delete-asset', tag, name, '-y', '--repo', repo],
      { allowFailure: true },
    );
    if (!res.ok) {
      console.warn(`Warning: failed to delete stale asset "${name}": ${res.stderr}`);
    }
  }
}

async function uploadAssetsWithRetry({ repo, tag, files }) {
  for (let attempt = 1; attempt <= 4; attempt++) {
    const res = runGh(
      ['release', 'upload', tag, ...files, '--clobber', '--repo', repo],
      { allowFailure: true },
    );
    if (res.ok) {
      console.log(`Uploaded ${files.length} asset(s) to GitHub Release "${tag}".`);
      return;
    }
    console.error(`[attempt ${attempt}/4] Failed to upload assets to "${tag}": ${res.stderr}`);
    if (attempt < 4) {
      await sleep(attempt * 2000 + Math.floor(Math.random() * 500));
    } else {
      throw new Error(`Failed to upload assets to GitHub Release "${tag}": ${res.stderr}`);
    }
  }
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (!opts.tag) {
    throw new Error('Missing required option: --tag');
  }
  if (!opts.repo) {
    throw new Error('Missing repository (pass --repo or set GITHUB_REPOSITORY)');
  }
  if (opts.files.length === 0) {
    throw new Error('At least one file to upload is required');
  }

  for (const filePath of opts.files) {
    if (!fs.existsSync(filePath)) {
      throw new Error(`Release asset file not found: ${filePath}`);
    }
  }

  const defaults = buildDefaultReleaseMeta(opts);
  const title = opts.title || defaults.title;
  const notes = opts.notesFile
    ? fs.readFileSync(opts.notesFile, 'utf8')
    : defaults.notes;

  const releaseInfo = await ensureRelease({
    repo: opts.repo,
    tag: opts.tag,
    prerelease: opts.prerelease,
    sha: opts.sha,
    title,
    notes,
  });

  moveNightlyTagRef({ repo: opts.repo, tag: opts.tag, sha: opts.sha });
  pruneStalePlatformAssets({
    repo: opts.repo,
    tag: opts.tag,
    platform: opts.platform,
    newFiles: opts.files,
    releaseInfo,
  });

  await uploadAssetsWithRetry({
    repo: opts.repo,
    tag: opts.tag,
    files: opts.files,
  });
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
    console.error(err.message || err);
    process.exit(1);
  });
}
