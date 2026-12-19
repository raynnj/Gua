<script lang="ts">
  import { Download, FileText } from '@lucide/svelte';
  import type { CloudConfig } from '../../config/cloudConfig';
  import {
    extractOssObjectTarget,
    resolveFileKind,
    resolveSignedOssGetUrl,
  } from '../../core/media/ossUploader';
  import { FileKinds, type FileBody } from '../../core/protocol/protocolModels';

  interface Props {
    body: FileBody;
    config: CloudConfig;
    onOpenLightbox: (url: string) => void;
  }

  let { body, config, onOpenLightbox }: Props = $props();

  let effectiveKind = $derived(
    body.kind === FileKinds.FILE ? resolveFileKind(body.mime, body.fileName) : body.kind,
  );
  let needsSigning = $derived(extractOssObjectTarget(config, body.url) !== null);
  let resolvedUrl = $state<string | null>(null);
  let videoError = $state(false);

  $effect(() => {
    const raw = body.url;
    videoError = false;
    if (!needsSigning) {
      resolvedUrl = raw;
      return;
    }
    let cancelled = false;
    resolvedUrl = null;
    void resolveSignedOssGetUrl(config, raw).then((signed) => {
      if (!cancelled) {
        resolvedUrl = signed;
      }
    });
    return () => {
      cancelled = true;
    };
  });

  function formatFileSize(bytes: number): string {
    if (bytes < 1024) return `${bytes} B`;
    if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
    if (bytes < 1024 * 1024 * 1024) return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
    return `${(bytes / (1024 * 1024 * 1024)).toFixed(2)} GB`;
  }

  async function handleOpenLightbox() {
    const freshUrl = await resolveSignedOssGetUrl(config, body.url);
    resolvedUrl = freshUrl;
    onOpenLightbox(freshUrl);
  }

  async function handleFileDownload(ev: MouseEvent) {
    if (!needsSigning) return;
    ev.preventDefault();
    const freshUrl = await resolveSignedOssGetUrl(config, body.url);
    resolvedUrl = freshUrl;
    window.open(freshUrl, '_blank', 'noopener,noreferrer');
  }
</script>

{#if effectiveKind === FileKinds.IMAGE || effectiveKind === FileKinds.GIF}
  <button
    type="button"
    onclick={handleOpenLightbox}
    class="mt-1 block rounded-xl overflow-hidden border border-white/10 bg-card hover:opacity-95 transition max-w-xs cursor-pointer"
  >
    {#if resolvedUrl}
      <img
        src={resolvedUrl}
        alt={body.fileName}
        loading="lazy"
        class="max-h-64 max-w-full object-cover"
      />
    {:else}
      <div class="w-44 h-28 bg-white/5 animate-pulse"></div>
    {/if}
  </button>
{:else if effectiveKind === FileKinds.VIDEO && !videoError}
  {#if resolvedUrl}
    <!-- svelte-ignore a11y_media_has_caption -->
    <video
      src={resolvedUrl}
      controls
      playsinline
      preload="metadata"
      onerror={() => (videoError = true)}
      class="mt-1 max-w-sm max-h-72 rounded-xl border border-white/10 bg-black"
    ></video>
  {:else}
    <div class="mt-1 w-64 h-36 rounded-xl border border-white/10 bg-white/5 animate-pulse"></div>
  {/if}
{:else}
  <a
    href={resolvedUrl ?? '#'}
    target="_blank"
    rel="noreferrer"
    download={body.fileName}
    onclick={handleFileDownload}
    class="mt-1 inline-flex items-center gap-2.5 px-3 py-2 rounded-xl bg-card hover:bg-secondary border border-white/10 transition max-w-xs"
  >
    <FileText class="w-5 h-5 text-amber-400 shrink-0" />
    <div class="min-w-0 flex-1">
      <div class="text-xs font-medium text-slate-200 truncate">
        {body.fileName}
      </div>
      <div class="text-[11px] text-slate-400">
        {formatFileSize(body.size)}{videoError ? ' · 当前格式需下载播放' : ''}
      </div>
    </div>
    <Download class="w-4 h-4 text-slate-400 shrink-0" />
  </a>
{/if}
