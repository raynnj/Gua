<script lang="ts">
  import {
    AlertTriangle,
    ChevronDown,
    Headphones,
    Mic,
    RefreshCw,
    Volume2,
  } from '@lucide/svelte';
  import Popover from '$lib/components/ui/popover.svelte';
  import Slider from '$lib/components/ui/slider.svelte';
  import type { GuaRoomStore } from '../room/roomStore.svelte';

  interface Props {
    store: GuaRoomStore;
  }

  let { store }: Props = $props();

  let open = $state(false);
  let micLevel = $state(0);
  let testingSpeaker = $state(false);
  let retryingMic = $state(false);
  let switchingMic = $state(false);
  let switchingSpeaker = $state(false);

  // 打开面板时刷新设备列表，并实时采集当前麦克风波形能量供直观校验
  $effect(() => {
    if (!open) {
      micLevel = 0;
      return;
    }

    void store.refreshAudioDevices();

    let cancelled = false;
    let rafId = 0;
    let audioCtx: AudioContext | null = null;
    let fallbackStream: MediaStream | null = null;

    const startMeter = async () => {
      try {
        let track = await store.getLocalAudioTrack();
        let stream: MediaStream | null = null;
        if (track && track.readyState === 'live') {
          stream = new MediaStream([track]);
        } else if (navigator.mediaDevices?.getUserMedia) {
          const preferred = store.profile.inputDeviceId;
          fallbackStream = await navigator.mediaDevices.getUserMedia(
            preferred ? { audio: { deviceId: { ideal: preferred } } } : { audio: true },
          );
          stream = fallbackStream;
        }
        if (cancelled || !stream) {
          fallbackStream?.getTracks().forEach((t) => t.stop());
          return;
        }

        const AudioContextCtor =
          window.AudioContext ||
          (window as unknown as { webkitAudioContext?: typeof AudioContext }).webkitAudioContext;
        if (!AudioContextCtor) return;

        audioCtx = new AudioContextCtor();
        if (audioCtx.state === 'suspended') {
          await audioCtx.resume().catch(() => {});
        }
        const source = audioCtx.createMediaStreamSource(stream);
        const analyser = audioCtx.createAnalyser();
        analyser.fftSize = 256;
        analyser.smoothingTimeConstant = 0.72;
        source.connect(analyser);

        const buf = new Uint8Array(analyser.fftSize);
        const tick = () => {
          if (cancelled) return;
          analyser.getByteTimeDomainData(buf);
          let sumSq = 0;
          for (let i = 0; i < buf.length; i++) {
            const centered = (buf[i] - 128) / 128;
            sumSq += centered * centered;
          }
          const rms = Math.sqrt(sumSq / buf.length);
          // 放大语音常见动态区间，便于人眼清晰观察
          micLevel = Math.min(100, Math.round(rms * 360));
          rafId = requestAnimationFrame(tick);
        };
        rafId = requestAnimationFrame(tick);
      } catch {
        micLevel = 0;
      }
    };

    void startMeter();

    return () => {
      cancelled = true;
      if (rafId) cancelAnimationFrame(rafId);
      fallbackStream?.getTracks().forEach((t) => t.stop());
      if (audioCtx) {
        void audioCtx.close().catch(() => {});
      }
      micLevel = 0;
    };
  });

  let hasMicIssue = $derived(
    store.micPermissionStatus === 'denied' ||
      store.micPermissionStatus === 'restricted' ||
      !store.micReady,
  );

  async function handleMicChange(e: Event) {
    const deviceId = (e.currentTarget as HTMLSelectElement).value;
    switchingMic = true;
    try {
      await store.selectMicrophone(deviceId);
    } finally {
      switchingMic = false;
    }
  }

  async function handleSpeakerChange(e: Event) {
    const deviceId = (e.currentTarget as HTMLSelectElement).value;
    switchingSpeaker = true;
    try {
      await store.selectSpeaker(deviceId);
    } finally {
      switchingSpeaker = false;
    }
  }

  async function handleTestSpeaker() {
    if (testingSpeaker) return;
    testingSpeaker = true;
    try {
      await store.testSpeaker();
    } finally {
      testingSpeaker = false;
    }
  }

  async function handleRetryMic() {
    if (retryingMic) return;
    retryingMic = true;
    try {
      await store.retryMicrophone();
    } finally {
      retryingMic = false;
    }
  }
</script>

<Popover
  bind:open
  side="bottom"
  align="end"
  sideOffset={8}
  contentClass="w-76 p-4 space-y-3.5"
>
  {#snippet trigger()}
    <button
      type="button"
      title="音频设备设置"
      class={`h-9 px-2 rounded-xl flex items-center justify-center gap-0.5 transition cursor-pointer ${
        hasMicIssue
          ? 'bg-amber-500/15 text-amber-300 hover:bg-amber-500/25'
          : open
            ? 'bg-white/15 text-white'
            : 'hover:bg-white/[0.08] text-slate-400 hover:text-white'
      }`}
    >
      {#if hasMicIssue}
        <AlertTriangle class="w-3.5 h-3.5" />
      {/if}
      <ChevronDown class={`w-4 h-4 transition-transform ${open ? 'rotate-180' : ''}`} />
    </button>
  {/snippet}

  <div class="space-y-3.5">
    <div class="flex items-center justify-between">
      <span class="text-xs font-semibold text-white">音频设备</span>
      <button
        type="button"
        onclick={() => void store.refreshAudioDevices()}
        title="刷新设备列表"
        class="h-6 px-2 rounded-lg hover:bg-white/10 text-[11px] text-slate-400 hover:text-white flex items-center gap-1 transition cursor-pointer"
      >
        <RefreshCw class="w-3 h-3" />
        <span>刷新</span>
      </button>
    </div>

    {#if hasMicIssue}
      <div class="rounded-xl bg-amber-500/10 border border-amber-400/25 p-2.5 space-y-2">
        <div class="text-[11px] text-amber-200 leading-relaxed">
          {#if store.micPermissionStatus === 'denied' || store.micPermissionStatus === 'restricted'}
            系统未授予麦克风权限，请在系统隐私设置中开启后重启应用。
          {:else}
            {store.micErrorMessage || '麦克风暂未就绪，请检查系统权限或切换输入设备。'}
          {/if}
        </div>
        <div class="flex items-center gap-2">
          {#if typeof window !== 'undefined' && window.guaDesktop}
            <button
              type="button"
              onclick={() => void store.openMicPrivacySettings()}
              class="h-7 px-2.5 rounded-lg bg-amber-500/20 hover:bg-amber-500/30 text-[11px] font-medium text-amber-100 transition cursor-pointer"
            >
              打开系统麦克风设置
            </button>
          {/if}
          <button
            type="button"
            disabled={retryingMic}
            onclick={() => void handleRetryMic()}
            class="h-7 px-2.5 rounded-lg bg-white/10 hover:bg-white/15 text-[11px] text-slate-200 transition cursor-pointer disabled:opacity-50"
          >
            {retryingMic ? '重试中...' : '重试连接'}
          </button>
        </div>
      </div>
    {/if}

    <!-- 输入设备（麦克风） -->
    <div class="space-y-1.5">
      <label class="flex items-center gap-1.5 text-xs text-slate-300" for="gua-mic-select">
        <Mic class="w-3.5 h-3.5 text-emerald-400" />
        <span>麦克风（输入）</span>
      </label>
      <select
        id="gua-mic-select"
        value={store.profile.inputDeviceId}
        disabled={switchingMic}
        onchange={handleMicChange}
        class="w-full h-9 px-2.5 rounded-xl bg-secondary/90 border border-white/10 text-xs text-white focus:outline-none focus:border-indigo-400 cursor-pointer disabled:opacity-60"
      >
        <option value="" class="bg-[#181c2a] text-white">跟随系统默认</option>
        {#each store.microphones as mic (mic.deviceId)}
          <option value={mic.deviceId} class="bg-[#181c2a] text-white">
            {mic.label}
          </option>
        {/each}
      </select>

      <!-- 实时麦克风音量条 -->
      <div class="flex items-center gap-2 pt-0.5">
        <span class="text-[11px] text-slate-400 shrink-0">输入检测</span>
        <div class="flex-1 h-1.5 rounded-full bg-white/10 overflow-hidden">
          <div
            class={`h-full rounded-full transition-all duration-75 ${
              store.micEnabled ? 'bg-emerald-400' : 'bg-slate-500'
            }`}
            style={`width: ${store.micEnabled ? micLevel : 0}%`}
          ></div>
        </div>
        <span class="text-[10px] text-slate-500 w-8 text-right shrink-0">
          {#if !store.micEnabled}
            已闭麦
          {:else if micLevel > 4}
            正常
          {:else}
            静音
          {/if}
        </span>
      </div>
    </div>

    <!-- 输出设备（扬声器 / 耳机） -->
    <div class="space-y-1.5">
      <div class="flex items-center justify-between">
        <label class="flex items-center gap-1.5 text-xs text-slate-300" for="gua-speaker-select">
          <Headphones class="w-3.5 h-3.5 text-indigo-400" />
          <span>扬声器 / 耳机（输出）</span>
        </label>
        <button
          type="button"
          disabled={testingSpeaker}
          onclick={() => void handleTestSpeaker()}
          class="h-6 px-2 rounded-lg bg-indigo-500/20 hover:bg-indigo-500/30 text-[11px] text-indigo-200 flex items-center gap-1 transition cursor-pointer disabled:opacity-50"
        >
          <Volume2 class="w-3 h-3" />
          <span>{testingSpeaker ? '播放中' : '测试声音'}</span>
        </button>
      </div>
      <select
        id="gua-speaker-select"
        value={store.profile.outputDeviceId}
        disabled={switchingSpeaker}
        onchange={handleSpeakerChange}
        class="w-full h-9 px-2.5 rounded-xl bg-secondary/90 border border-white/10 text-xs text-white focus:outline-none focus:border-indigo-400 cursor-pointer disabled:opacity-60"
      >
        <option value="" class="bg-[#181c2a] text-white">跟随系统默认</option>
        {#each store.speakers as spk (spk.deviceId)}
          <option value={spk.deviceId} class="bg-[#181c2a] text-white">
            {spk.label}
          </option>
        {/each}
      </select>
    </div>

    <!-- 语音输出音量 -->
    <div class="pt-1 border-t border-white/[0.07]">
      <div class="flex items-center justify-between text-xs mb-1.5">
        <span class="text-slate-300">语音音量</span>
        <span class="text-emerald-300 font-mono tabular-nums">{store.profile.voiceVolume}%</span>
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
