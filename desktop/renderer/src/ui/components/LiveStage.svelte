<script lang="ts">
  import {
    Maximize2,
    Mic,
    MicOff,
    Minimize2,
    SlidersHorizontal,
    Volume2,
    VolumeX,
    X,
  } from '@lucide/svelte';
  import Popover from '$lib/components/ui/popover.svelte';
  import Slider from '$lib/components/ui/slider.svelte';
  import { isTextChat } from '../../core/protocol/protocolModels';
  import type { GuaRoomStore, VoiceMemberUi } from '../room/roomStore.svelte';
  import EmojiRichText from './EmojiRichText.svelte';
  import FloatingVoiceRail from './FloatingVoiceRail.svelte';

  interface Props {
    store: GuaRoomStore;
  }

  let { store }: Props = $props();

  let videoEl = $state<HTMLVideoElement | null>(null);
  let volumeOpen = $state(false);
  let quickText = $state('');

  // 将 <video> DOM 生命周期绑定给 RTS 播放器
  $effect(() => {
    store.attachVideoElement(videoEl);
    return () => {
      store.attachVideoElement(null);
    };
  });

  // 全屏模式 Esc 退出
  $effect(() => {
    if (!store.fullscreenStage) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        store.toggleFullscreen();
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  });

  // 全屏弹幕层严格过滤非文字消息，仅消费 type === 'text'
  let textOnlyDanmaku = $derived(store.danmakuEntries.filter((entry) => isTextChat(entry.item)));
  let liveVolPct = $derived(Math.round(store.profile.liveVolume * 100));

  async function handleQuickSend() {
    const trimmed = quickText.trim();
    if (!trimmed) return;
    const ok = await store.sendTextMessage(trimmed);
    if (ok) {
      quickText = '';
    }
  }

  function handleSwitchMember(member: VoiceMemberUi) {
    store.watchMember(member);
  }
</script>

<div
  class={store.fullscreenStage
    ? 'fixed inset-0 z-40 bg-black flex flex-col overflow-hidden'
    : 'relative w-full h-full bg-black flex flex-col overflow-hidden'}
>
  <video
    bind:this={videoEl}
    autoplay
    playsinline
    class="w-full h-full object-contain bg-black"
  ></video>

  {#if store.livePlayError}
    <div
      class="absolute inset-0 flex items-center justify-center bg-black/70 px-6 text-center pointer-events-none"
    >
      <div class="max-w-xs text-sm text-slate-300 leading-relaxed">{store.livePlayError}</div>
    </div>
  {/if}

  <!-- 全屏弹幕层（严格仅渲染 text 消息） -->
  {#if store.fullscreenStage && store.danmakuEnabled}
    <div class="absolute inset-0 overflow-hidden pointer-events-none z-10">
      {#each textOnlyDanmaku as entry (entry.key)}
        <div
          class="gua-danmaku-item text-base font-semibold text-white flex items-center gap-1"
          style={`top: ${entry.topPercent}%; animation-duration: ${entry.durationSec}s;`}
        >
          <span class="text-indigo-200/90">{entry.item.name}：</span>
          {#if isTextChat(entry.item)}
            <EmojiRichText
              text={entry.item.body.text}
              allowEnlargeSingle={false}
              class="text-base font-semibold text-white"
            />
          {/if}
        </div>
      {/each}
    </div>
  {/if}

  <!-- 左上 LIVE + 主播名 -->
  <div
    class="absolute top-3 left-3 z-20 flex items-center gap-2 px-2.5 py-1 rounded-full bg-black/60 backdrop-blur-md border border-white/10"
  >
    <span class="px-1.5 py-0.5 rounded text-[11px] font-bold bg-red-500 text-white tracking-wide">
      LIVE
    </span>
    <span class="text-xs font-medium text-white max-w-[140px] truncate">
      {store.watchingHostName}
    </span>
  </div>

  <!-- 右上关闭画面 -->
  <button
    type="button"
    onclick={() => store.stopWatching()}
    title="关闭画面"
    class="absolute top-3 right-3 z-20 w-8 h-8 rounded-full bg-black/60 hover:bg-black/80 backdrop-blur-md border border-white/10 flex items-center justify-center text-slate-200 transition cursor-pointer"
  >
    <X class="w-4 h-4" />
  </button>

  <!-- 全屏模式右侧迷你浮动头像（一键切换主播） -->
  {#if store.fullscreenStage}
    <div class="absolute right-3 top-1/2 -translate-y-1/2 z-20">
      <FloatingVoiceRail
        members={store.members}
        watchingStream={store.watchingStream}
        collapsed={false}
        onlyLive
        onToggleCollapsed={() => {}}
        onMemberClick={handleSwitchMember}
      />
    </div>
  {/if}

  <!-- 底部控制条 -->
  <div
    class="absolute bottom-0 inset-x-0 z-20 px-3 py-2.5 bg-gradient-to-t from-black/85 via-black/45 to-transparent flex items-center justify-between gap-2"
  >
    <div class="flex items-center gap-2 shrink-0">
      <Popover bind:open={volumeOpen} side="top" align="start" sideOffset={10}>
        {#snippet trigger()}
          <button
            type="button"
            class="h-8 px-2.5 rounded-lg bg-white/10 hover:bg-white/20 text-xs text-white flex items-center gap-1.5 transition cursor-pointer"
          >
            <SlidersHorizontal class="w-3.5 h-3.5" />
            <span>双轨音量</span>
          </button>
        {/snippet}

        <div class="space-y-3">
          <div>
            <div class="flex items-center justify-between text-xs mb-1">
              <span class="text-slate-300">直播音量</span>
              <span class="text-indigo-300 font-mono tabular-nums">{liveVolPct}%</span>
            </div>
            <Slider
              value={liveVolPct}
              min={0}
              max={100}
              rangeClass="bg-indigo-400"
              onValueChange={(v) => store.setLiveVolume(v / 100)}
            />
          </div>
          <div>
            <div class="flex items-center justify-between text-xs mb-1">
              <span class="text-slate-300">语音音量</span>
              <span class="text-emerald-300 font-mono tabular-nums">
                {store.profile.voiceVolume}%
              </span>
            </div>
            <Slider
              value={store.profile.voiceVolume}
              min={0}
              max={100}
              rangeClass="bg-emerald-400"
              onValueChange={(v) => store.setVoiceVolume(v)}
            />
          </div>
        </div>
      </Popover>

      <button
        type="button"
        onclick={() => store.toggleLiveMute()}
        title={store.liveMuted ? '取消直播静音' : '静音直播'}
        class="w-8 h-8 rounded-lg bg-white/10 hover:bg-white/20 flex items-center justify-center text-white transition cursor-pointer"
      >
        {#if store.liveMuted}
          <VolumeX class="w-4 h-4 text-red-400" />
        {:else}
          <Volume2 class="w-4 h-4" />
        {/if}
      </button>

      {#if store.fullscreenStage}
        <button
          type="button"
          onclick={() => store.toggleMic()}
          title={store.micEnabled ? '闭麦' : '开麦'}
          class={`w-8 h-8 rounded-lg flex items-center justify-center transition cursor-pointer ${
            store.micEnabled
              ? 'bg-emerald-500/20 text-emerald-300 hover:bg-emerald-500/30'
              : 'bg-red-500/25 text-red-300 hover:bg-red-500/35'
          }`}
        >
          {#if store.micEnabled}
            <Mic class="w-4 h-4" />
          {:else}
            <MicOff class="w-4 h-4" />
          {/if}
        </button>
      {/if}
    </div>

    <!-- 全屏快捷弹幕输入 -->
    {#if store.fullscreenStage}
      <div class="flex-1 max-w-md flex items-center gap-1.5">
        <input
          type="text"
          bind:value={quickText}
          onkeydown={(e) => {
            if (e.key === 'Enter' && !e.isComposing) {
              e.preventDefault();
              void handleQuickSend();
            }
          }}
          placeholder="发条弹幕..."
          class="flex-1 h-8 px-3 rounded-lg bg-black/60 border border-white/15 text-xs text-white placeholder-slate-400 focus:outline-none focus:border-indigo-400"
        />
        <button
          type="button"
          onclick={handleQuickSend}
          class="h-8 px-3 rounded-lg bg-indigo-500 hover:bg-indigo-400 text-xs font-medium text-white transition cursor-pointer"
        >
          发送
        </button>
      </div>
    {/if}

    <div class="flex items-center gap-2 shrink-0">
      {#if store.fullscreenStage}
        <button
          type="button"
          onclick={() => store.toggleDanmaku()}
          class={`h-8 px-2.5 rounded-lg text-xs transition border cursor-pointer ${
            store.danmakuEnabled
              ? 'bg-indigo-500/30 border-indigo-400/35 text-indigo-100 hover:bg-indigo-500/45'
              : 'bg-white/10 border-white/10 text-slate-300 hover:bg-white/20'
          }`}
        >
          {store.danmakuEnabled ? '弹幕 开' : '弹幕 关'}
        </button>
      {/if}
      <button
        type="button"
        onclick={() => store.toggleFullscreen()}
        title={store.fullscreenStage ? '退出全屏' : '全屏观看'}
        class="w-8 h-8 rounded-lg bg-white/10 hover:bg-white/20 flex items-center justify-center text-white transition cursor-pointer"
      >
        {#if store.fullscreenStage}
          <Minimize2 class="w-4 h-4" />
        {:else}
          <Maximize2 class="w-4 h-4" />
        {/if}
      </button>
    </div>
  </div>
</div>
