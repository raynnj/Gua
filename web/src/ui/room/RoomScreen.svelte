<script lang="ts">
  import {
    ArrowLeft,
    Download,
    FileText,
    HeadphoneOff,
    Headphones,
    Image as ImageIcon,
    Loader2,
    Mic,
    MicOff,
    Plus,
    Radio,
    SendHorizontal,
    Smile,
    X,
  } from '@lucide/svelte';
  import Button from '$lib/components/ui/button.svelte';
  import Input from '$lib/components/ui/input.svelte';
  import { MAX_TEXT_UTF8_BYTES, utf8ByteLength } from '../../core/protocol/messageValidator';
  import { FileKinds, isFileChat, isTextChat } from '../../core/protocol/protocolModels';
  import { CUSTOM_EMOJIS, getAvatarSrc } from '../assets/sharedAssets';
  import EmojiRichText from '../components/EmojiRichText.svelte';
  import FloatingVoiceRail from '../components/FloatingVoiceRail.svelte';
  import LiveStage from '../components/LiveStage.svelte';
  import ObsStreamModal from '../components/ObsStreamModal.svelte';
  import type { GuaRoomStore } from './roomStore.svelte';

  interface Props {
    store: GuaRoomStore;
  }

  let { store }: Props = $props();

  let inputText = $state('');
  let plusOpen = $state(false);
  let emojiOpen = $state(false);
  let obsOpen = $state(false);
  let railCollapsed = $state(false);
  let lightboxUrl = $state<string | null>(null);
  let draggingFile = $state(false);

  let scrollEl = $state<HTMLDivElement | null>(null);
  let imageInputEl = $state<HTMLInputElement | null>(null);
  let fileInputEl = $state<HTMLInputElement | null>(null);
  let textInputEl = $state<HTMLInputElement | null>(null);

  let byteLen = $derived(utf8ByteLength(inputText));
  let showCounter = $derived(byteLen >= 500);
  let overLimit = $derived(byteLen > MAX_TEXT_UTF8_BYTES);
  let isWatching = $derived(Boolean(store.watchingStream));

  // 新消息到达自动滚到底部
  $effect(() => {
    const _len = store.messages.length;
    if (_len >= 0 && scrollEl) {
      scrollEl.scrollTop = scrollEl.scrollHeight;
    }
  });

  function formatTime(ts: number): string {
    const d = new Date(ts);
    return `${String(d.getHours()).padStart(2, '0')}:${String(d.getMinutes()).padStart(2, '0')}`;
  }

  function formatFileSize(bytes: number): string {
    if (bytes < 1024) return `${bytes} B`;
    if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
    if (bytes < 1024 * 1024 * 1024) return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
    return `${(bytes / (1024 * 1024 * 1024)).toFixed(2)} GB`;
  }

  async function handleSend() {
    if (!inputText.trim() || overLimit) return;
    const ok = await store.sendTextMessage(inputText);
    if (ok) {
      inputText = '';
      emojiOpen = false;
    }
  }

  function handleInsertEmoji(code: string) {
    inputText = `${inputText}::${code}::`;
    textInputEl?.focus();
  }

  function handlePaste(e: ClipboardEvent) {
    const items = e.clipboardData?.items;
    if (!items) return;
    for (const item of Array.from(items)) {
      if (item.kind === 'file') {
        const file = item.getAsFile();
        if (file) {
          e.preventDefault();
          void store.sendFile(file);
          return;
        }
      }
    }
  }

  function handleDrop(e: DragEvent) {
    e.preventDefault();
    draggingFile = false;
    const file = e.dataTransfer?.files?.[0];
    if (file) {
      void store.sendFile(file);
    }
  }

  function handleFileSelected(e: Event) {
    const target = e.currentTarget as HTMLInputElement;
    const file = target.files?.[0];
    target.value = '';
    if (file) void store.sendFile(file);
  }
</script>

<!-- svelte-ignore a11y_no_static_element_interactions -->
<div
  class="h-full w-full flex flex-col bg-background relative overflow-hidden"
  ondragover={(e) => {
    e.preventDefault();
    draggingFile = true;
  }}
  ondragleave={(e) => {
    if (e.currentTarget === e.target) draggingFile = false;
  }}
  ondrop={handleDrop}
>
  <!-- 顶栏：左上返回退房 + 纯房间号与在线人数；右侧仅麦克风与闭耳 -->
  <header
    class="shrink-0 h-13 px-3.5 py-2 bg-card border-b border-white/[0.07] flex items-center justify-between gap-3"
  >
    <div class="flex items-center gap-2.5 min-w-0">
      <button
        type="button"
        onclick={() => void store.leaveRoom()}
        title="退出房间"
        class="w-9 h-9 rounded-xl hover:bg-white/[0.07] flex items-center justify-center text-slate-300 hover:text-white transition shrink-0 cursor-pointer"
      >
        <ArrowLeft class="w-5 h-5" />
      </button>
      <div class="flex items-center gap-2.5 min-w-0">
        <span class="text-[15px] font-semibold text-white truncate">
          {store.currentRoomCode}
        </span>
        <span class="inline-flex items-center gap-1.5 text-xs text-slate-400 shrink-0">
          <span class="w-2 h-2 rounded-full bg-emerald-500"></span>
          <span>{store.members.length} 人在线</span>
        </span>
      </div>
    </div>

    <div class="flex items-center gap-2 shrink-0">
      <Button
        variant="ghost"
        size="icon"
        onclick={() => store.toggleMic()}
        title={store.micEnabled ? '闭麦' : '开麦'}
        class={store.micEnabled
          ? 'bg-emerald-500/15 text-emerald-400 hover:bg-emerald-500/25 hover:text-emerald-300'
          : 'bg-red-500/15 text-red-400 hover:bg-red-500/25 hover:text-red-300'}
      >
        {#if store.micEnabled}
          <Mic class="w-4 h-4" />
        {:else}
          <MicOff class="w-4 h-4" />
        {/if}
      </Button>
      <Button
        variant="ghost"
        size="icon"
        onclick={() => store.toggleDeafen()}
        title={store.deafened ? '取消闭耳' : '闭耳'}
        class={store.deafened
          ? 'bg-red-500/15 text-red-400 hover:bg-red-500/25 hover:text-red-300'
          : ''}
      >
        {#if store.deafened}
          <HeadphoneOff class="w-4 h-4" />
        {:else}
          <Headphones class="w-4 h-4" />
        {/if}
      </Button>
    </div>
  </header>

  <!-- 主体：桌面宽屏看播自动左右分栏（左大屏直播 + 右 360px 聊天）；窄屏上下布局 -->
  <div class={`flex-1 min-h-0 flex overflow-hidden ${isWatching ? 'flex-col lg:flex-row' : 'flex-col'}`}>
    {#if isWatching}
      <section
        class="shrink-0 w-full aspect-video lg:aspect-auto lg:flex-1 lg:min-w-0 lg:h-full bg-black border-b lg:border-b-0 lg:border-r border-white/[0.07]"
      >
        <LiveStage {store} />
      </section>
    {/if}

    <!-- 聊天区域 -->
    <section
      class={`min-h-0 flex flex-col bg-background relative ${
        isWatching ? 'flex-1 lg:flex-none lg:w-[360px] xl:w-[380px]' : 'flex-1'
      }`}
    >
      <!-- 消息列表 + 右侧浮动语音列（严格限定在消息区内部，绝不遮挡底部输入框） -->
      <div class="flex-1 min-h-0 relative overflow-hidden flex flex-col">
        <div
          bind:this={scrollEl}
          class="flex-1 min-h-0 overflow-y-auto gua-scroll px-4 py-4 pr-14"
        >
          <div class="max-w-3xl mx-auto space-y-3.5">
            {#if store.messages.length === 0}
              <div class="py-16 text-center text-xs text-slate-500">
                发一条消息或直接开麦聊天吧
              </div>
            {:else}
              {#each store.messages as item (item.id)}
                {@const isMe = item.uid === store.profile.uid}
                <div class="flex items-start gap-2.5">
                  <img
                    src={getAvatarSrc(item.avatar)}
                    alt={item.name}
                    class="w-8 h-8 rounded-full object-cover shrink-0 mt-0.5"
                  />
                  <div class="min-w-0 flex-1">
                    <div class="flex items-baseline gap-2">
                      <span
                        class={`text-xs font-semibold ${isMe ? 'text-indigo-300' : 'text-slate-200'}`}
                      >
                        {item.name}
                      </span>
                      <span class="text-[11px] text-slate-500">{formatTime(item.ts)}</span>
                    </div>

                    <div class="mt-0.5">
                      {#if isTextChat(item)}
                        <EmojiRichText text={item.body.text} />
                      {:else if isFileChat(item)}
                        {#if item.body.kind === FileKinds.IMAGE || item.body.kind === FileKinds.GIF}
                          <button
                            type="button"
                            onclick={() => (lightboxUrl = item.body.url)}
                            class="mt-1 block rounded-xl overflow-hidden border border-white/10 bg-card hover:opacity-95 transition max-w-xs cursor-pointer"
                          >
                            <img
                              src={item.body.url}
                              alt={item.body.fileName}
                              loading="lazy"
                              class="max-h-64 max-w-full object-cover"
                            />
                          </button>
                        {:else if item.body.kind === FileKinds.VIDEO}
                          <!-- svelte-ignore a11y_media_has_caption -->
                          <video
                            src={item.body.url}
                            controls
                            preload="metadata"
                            class="mt-1 max-w-xs max-h-64 rounded-xl border border-white/10 bg-black"
                          ></video>
                        {:else}
                          <a
                            href={item.body.url}
                            target="_blank"
                            rel="noreferrer"
                            download={item.body.fileName}
                            class="mt-1 inline-flex items-center gap-2.5 px-3 py-2 rounded-xl bg-card hover:bg-secondary border border-white/10 transition max-w-xs"
                          >
                            <FileText class="w-5 h-5 text-amber-400 shrink-0" />
                            <div class="min-w-0 flex-1">
                              <div class="text-xs font-medium text-slate-200 truncate">
                                {item.body.fileName}
                              </div>
                              <div class="text-[11px] text-slate-400">
                                {formatFileSize(item.body.size)}
                              </div>
                            </div>
                            <Download class="w-4 h-4 text-slate-400 shrink-0" />
                          </a>
                        {/if}
                      {/if}
                    </div>
                  </div>
                </div>
              {/each}
            {/if}
          </div>
        </div>

        <div class="absolute right-2.5 top-3 z-20">
          <FloatingVoiceRail
            members={store.members}
            watchingStream={store.watchingStream}
            collapsed={railCollapsed}
            onToggleCollapsed={() => (railCollapsed = !railCollapsed)}
            onMemberClick={(member) => store.watchMember(member)}
          />
        </div>
      </div>

      <!-- + 展开折叠面板（图片 / 文件 / 开播） -->
      {#if plusOpen}
        <div class="shrink-0 px-4 py-3 bg-card border-t border-white/[0.07]">
          <div class="max-w-3xl mx-auto grid grid-cols-3 gap-2.5">
            <Button
              variant="secondary"
              size="sm"
              class="h-10"
              onclick={() => {
                plusOpen = false;
                imageInputEl?.click();
              }}
            >
              <ImageIcon class="w-4 h-4 text-sky-400" />
              <span>图片</span>
            </Button>
            <Button
              variant="secondary"
              size="sm"
              class="h-10"
              onclick={() => {
                plusOpen = false;
                fileInputEl?.click();
              }}
            >
              <FileText class="w-4 h-4 text-amber-400" />
              <span>文件</span>
            </Button>
            <Button
              variant="secondary"
              size="sm"
              class="h-10"
              onclick={() => {
                plusOpen = false;
                obsOpen = true;
              }}
            >
              <Radio
                class={`w-4 h-4 text-red-400 ${store.isBroadcastingLive ? 'animate-pulse' : ''}`}
              />
              <span>{store.isBroadcastingLive ? '直播中' : '开播'}</span>
            </Button>
          </div>
        </div>
      {/if}

      <!-- 自定义表情选择器 -->
      {#if emojiOpen}
        <div class="shrink-0 px-4 py-2.5 bg-card border-t border-white/[0.07]">
          <div class="max-w-3xl mx-auto flex items-center gap-2 flex-wrap">
            {#each CUSTOM_EMOJIS as emoji (emoji.code)}
              <button
                type="button"
                onclick={() => handleInsertEmoji(emoji.code)}
                class="px-2.5 py-1.5 rounded-xl bg-secondary hover:bg-accent flex items-center gap-1.5 text-xs text-slate-300 transition cursor-pointer"
              >
                <img src={emoji.src} alt={emoji.label} class="w-5 h-5 object-contain" />
                <span>{emoji.label}</span>
              </button>
            {/each}
          </div>
        </div>
      {/if}

      <!-- 上传进度条（大文件支持分片与断点续传） -->
      {#if store.uploadProgress}
        <div class="shrink-0 px-3.5 py-2 bg-card border-t border-white/[0.07]">
          <div class="max-w-3xl mx-auto space-y-1.5">
            <div class="flex items-center justify-between gap-2 text-xs">
              <div class="flex items-center gap-2 min-w-0">
                <Loader2 class="w-3.5 h-3.5 text-indigo-400 animate-spin shrink-0" />
                <span class="text-slate-200 truncate">{store.uploadProgress.fileName}</span>
                {#if store.uploadProgress.resumed}
                  <span class="px-1.5 py-0.5 rounded bg-emerald-500/15 text-emerald-300 text-[10px] shrink-0">
                    续传中
                  </span>
                {/if}
              </div>
              <div class="flex items-center gap-2 shrink-0">
                <span class="text-slate-400 font-mono tabular-nums">
                  {formatFileSize(store.uploadProgress.uploadedBytes)} / {formatFileSize(store.uploadProgress.totalBytes)} · {store.uploadProgress.percent}%
                </span>
                <button
                  type="button"
                  onclick={() => store.cancelUpload()}
                  title="取消上传"
                  class="w-6 h-6 rounded-lg hover:bg-white/10 flex items-center justify-center text-slate-400 hover:text-red-400 transition cursor-pointer"
                >
                  <X class="w-3.5 h-3.5" />
                </button>
              </div>
            </div>
            <div class="h-1.5 w-full rounded-full bg-white/10 overflow-hidden">
              <div
                class="h-full rounded-full gua-gradient-btn transition-all duration-150"
                style={`width: ${store.uploadProgress.percent}%`}
              ></div>
            </div>
          </div>
        </div>
      {/if}

      <!-- 底部输入栏 -->
      <div class="shrink-0 px-3.5 py-2.5 bg-card border-t border-white/[0.07]">
        <div class="max-w-3xl mx-auto flex items-center gap-2">
          <Button
            variant="ghost"
            size="icon"
            title="更多"
            onclick={() => {
              emojiOpen = false;
              plusOpen = !plusOpen;
            }}
            class={plusOpen ? 'bg-indigo-500/25 text-indigo-300' : ''}
          >
            <Plus class={`w-5 h-5 transition-transform ${plusOpen ? 'rotate-45' : ''}`} />
          </Button>

          <div class="flex-1 min-w-0 relative flex items-center">
            <Input
              bind:ref={textInputEl}
              bind:value={inputText}
              type="text"
              onpaste={handlePaste}
              onkeydown={(e) => {
                if (e.key === 'Enter' && !e.shiftKey) {
                  e.preventDefault();
                  void handleSend();
                }
              }}
              placeholder={store.uploadingFile ? '正在上传...' : '说点什么…'}
              class="h-10 pr-20"
            />
            {#if showCounter}
              <span
                class={`absolute right-10 text-[11px] font-mono tabular-nums ${
                  overLimit ? 'text-red-400' : 'text-amber-400'
                }`}
              >
                {byteLen}/{MAX_TEXT_UTF8_BYTES}
              </span>
            {/if}
            <button
              type="button"
              onclick={() => {
                plusOpen = false;
                emojiOpen = !emojiOpen;
              }}
              title="表情"
              class="absolute right-1.5 w-7 h-7 rounded-lg hover:bg-white/10 flex items-center justify-center text-slate-400 hover:text-white transition cursor-pointer"
            >
              <Smile class="w-4 h-4" />
            </button>
          </div>

          <Button
            variant="gradient"
            size="default"
            disabled={!inputText.trim() || overLimit || store.uploadingFile}
            onclick={() => void handleSend()}
            class="px-3.5 shrink-0"
          >
            {#if store.uploadingFile}
              <Loader2 class="w-4 h-4 animate-spin" />
            {:else}
              <SendHorizontal class="w-4 h-4" />
            {/if}
          </Button>
        </div>
      </div>
    </section>
  </div>

  <!-- 隐藏文件选择器 -->
  <input
    bind:this={imageInputEl}
    type="file"
    accept="image/*,video/*"
    class="hidden"
    onchange={handleFileSelected}
  />
  <input bind:this={fileInputEl} type="file" class="hidden" onchange={handleFileSelected} />

  <!-- 拖拽上传覆盖提示 -->
  {#if draggingFile}
    <div
      class="fixed inset-0 z-50 bg-indigo-950/60 backdrop-blur-sm border-2 border-dashed border-indigo-400 flex items-center justify-center pointer-events-none"
    >
      <div class="px-5 py-3 rounded-2xl bg-card border border-indigo-400/40 text-sm text-indigo-100 font-medium">
        松开鼠标即可发送图片或文件
      </div>
    </div>
  {/if}

  <!-- 图片大图预览 -->
  {#if lightboxUrl}
    <div
      role="dialog"
      aria-modal="true"
      aria-label="图片预览"
      class="fixed inset-0 z-50 bg-black/85 backdrop-blur-sm flex items-center justify-center p-4"
    >
      <button
        type="button"
        aria-label="关闭预览"
        onclick={() => (lightboxUrl = null)}
        class="fixed inset-0 w-full h-full cursor-default"
      ></button>
      <button
        type="button"
        onclick={() => (lightboxUrl = null)}
        title="关闭"
        class="absolute top-4 right-4 z-10 w-9 h-9 rounded-full bg-white/10 hover:bg-white/20 flex items-center justify-center text-white cursor-pointer"
      >
        <X class="w-5 h-5" />
      </button>
      <img
        src={lightboxUrl}
        alt="预览"
        class="relative z-10 max-w-full max-h-full object-contain rounded-xl shadow-2xl"
      />
    </div>
  {/if}

  <!-- 房内 OBS 开播弹窗 -->
  <ObsStreamModal
    bind:open={obsOpen}
    whipUrl={store.whipPushUrl}
    isBroadcasting={store.isBroadcastingLive}
    onToggleBroadcast={() => store.toggleBroadcast()}
  />
</div>
