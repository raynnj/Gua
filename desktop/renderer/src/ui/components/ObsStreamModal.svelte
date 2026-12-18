<script lang="ts">
  import { Check, Copy } from '@lucide/svelte';
  import Button from '$lib/components/ui/button.svelte';
  import Dialog from '$lib/components/ui/dialog.svelte';

  interface Props {
    open: boolean;
    getFreshWhipUrl: () => string | null;
    isBroadcasting: boolean;
    onToggleBroadcast: () => void;
  }

  let {
    open = $bindable(false),
    getFreshWhipUrl,
    isBroadcasting,
    onToggleBroadcast,
  }: Props = $props();

  let whipUrl = $state<string | null>(null);
  let copied = $state(false);
  let copiedTimer: ReturnType<typeof setTimeout> | null = null;

  $effect(() => {
    if (open) {
      whipUrl = getFreshWhipUrl();
      copied = false;
    } else if (copiedTimer) {
      clearTimeout(copiedTimer);
      copiedTimer = null;
    }
  });

  async function writeToClipboard(text: string): Promise<boolean> {
    // 桌面端优先使用 Electron 原生剪贴板，避免自定义协议或弹窗焦点导致 Web Clipboard API 静默失败
    if (typeof window !== 'undefined' && window.guaDesktop?.copyText) {
      try {
        const ok = await window.guaDesktop.copyText(text);
        if (ok) return true;
      } catch {
        // fall through to browser clipboard APIs
      }
    }

    if (typeof navigator !== 'undefined' && navigator.clipboard?.writeText) {
      try {
        await navigator.clipboard.writeText(text);
        return true;
      } catch {
        // fall through to execCommand fallback
      }
    }

    if (typeof document !== 'undefined') {
      const textarea = document.createElement('textarea');
      textarea.value = text;
      textarea.setAttribute('readonly', '');
      textarea.style.position = 'fixed';
      textarea.style.opacity = '0';
      textarea.style.pointerEvents = 'none';
      document.body.appendChild(textarea);
      textarea.select();
      try {
        return document.execCommand('copy');
      } catch {
        return false;
      } finally {
        textarea.remove();
      }
    }

    return false;
  }

  async function handleCopy() {
    const target = whipUrl || getFreshWhipUrl();
    if (!target) return;
    if (!whipUrl) {
      whipUrl = target;
    }
    const ok = await writeToClipboard(target);
    if (ok) {
      copied = true;
      if (copiedTimer) clearTimeout(copiedTimer);
      copiedTimer = setTimeout(() => {
        copied = false;
        copiedTimer = null;
      }, 1800);
    }
  }
</script>

<Dialog bind:open title="电脑开播">
  {#if whipUrl}
    <p class="text-xs text-slate-400 leading-relaxed">
      在电脑 OBS「设置 → 推流」中将服务选为 <span class="text-slate-200 font-medium">WHIP</span>
      ，粘贴下方地址（Bearer Token 留空），再点击下方按钮通知房间内好友观看。
    </p>

    <div class="mt-3.5 p-3 rounded-xl bg-background border border-white/10 flex items-center gap-2">
      <code class="flex-1 text-xs text-indigo-300 break-all font-mono select-all">
        {whipUrl}
      </code>
      <Button
        variant="secondary"
        size="sm"
        onclick={handleCopy}
        class="bg-indigo-500/20 hover:bg-indigo-500/35 border-transparent text-indigo-200 shrink-0"
      >
        {#if copied}
          <Check class="w-3.5 h-3.5" />
          已复制
        {:else}
          <Copy class="w-3.5 h-3.5" />
          复制
        {/if}
      </Button>
    </div>

    <div class="mt-4 flex items-center justify-end gap-2">
      <Button variant="ghost" size="sm" class="h-9 px-4" onclick={() => (open = false)}>
        关闭
      </Button>
      <Button
        variant={isBroadcasting ? 'secondary' : 'destructive'}
        size="sm"
        class="h-9 px-4 font-semibold"
        onclick={onToggleBroadcast}
      >
        {isBroadcasting ? '结束直播' : '开始直播'}
      </Button>
    </div>
  {:else}
    <div class="mt-1 text-sm text-slate-400 leading-relaxed">
      当前版本尚未启用直播推流服务，请联系房主配置后重新构建。
    </div>
  {/if}
</Dialog>
