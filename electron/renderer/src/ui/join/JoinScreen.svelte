<script lang="ts">
  import { Dices, Mic, MicOff } from '@lucide/svelte';
  import Button from '$lib/components/ui/button.svelte';
  import Input from '$lib/components/ui/input.svelte';
  import Switch from '$lib/components/ui/switch.svelte';
  import { AVATAR_CATEGORIES, getAvatarSrc, PRESET_AVATARS } from '../assets/sharedAssets';
  import type { GuaRoomStore } from '../room/roomStore.svelte';

  interface Props {
    store: GuaRoomStore;
  }

  let { store }: Props = $props();

  const ROOM_WORDS = ['apex', 'gua', 'night', 'chill', 'dota', 'party', 'squad', 'boss'];
  let roomCode = $state('');
  let activeCategory = $state('all');

  let filteredAvatars = $derived(
    activeCategory === 'all'
      ? PRESET_AVATARS
      : PRESET_AVATARS.filter((item) => item.category === activeCategory),
  );

  function generateRandomRoomCode() {
    const word = ROOM_WORDS[Math.floor(Math.random() * ROOM_WORDS.length)];
    const num = Math.floor(100 + Math.random() * 900);
    roomCode = `${word}-${num}`;
  }

  function handleSubmit(e: SubmitEvent) {
    e.preventDefault();
    const clean = roomCode.trim();
    if (!clean) return;
    void store.enterRoom(clean);
  }
</script>

<div class="h-full w-full flex items-center justify-center p-5 overflow-y-auto gua-scroll bg-background">
  <form
    onsubmit={handleSubmit}
    class="w-full max-w-[420px] bg-card border border-white/[0.07] rounded-3xl p-6 shadow-2xl"
  >
    <!-- 顶部已选头像 + 品牌名 -->
    <div class="flex flex-col items-center">
      <div class="w-20 h-20 rounded-full overflow-hidden ring-4 ring-indigo-500/30 shadow-lg">
        <img
          src={getAvatarSrc(store.profile.avatarId)}
          alt={store.profile.nickname}
          class="w-full h-full object-cover"
        />
      </div>
      <h1 class="mt-2.5 text-xl font-bold tracking-tight text-white">Gua</h1>
    </div>

    <!-- 头像分类标签 -->
    <div class="mt-4 flex items-center justify-center gap-1 flex-wrap">
      {#each AVATAR_CATEGORIES as cat (cat.id)}
        {@const active = activeCategory === cat.id}
        <button
          type="button"
          onclick={() => (activeCategory = cat.id)}
          class={`px-2.5 py-1 rounded-full text-xs font-medium transition cursor-pointer ${
            active
              ? 'bg-indigo-500/25 text-indigo-200 ring-1 ring-indigo-400/50'
              : 'text-slate-400 hover:text-slate-200 hover:bg-white/[0.05]'
          }`}
        >
          {cat.label}
        </button>
      {/each}
    </div>

    <!-- 36 套本地多元预设头像 -->
    <div class="mt-2.5 grid grid-cols-6 gap-2 max-h-[192px] overflow-y-auto gua-scroll p-1">
      {#each filteredAvatars as item (item.id)}
        {@const selected = store.profile.avatarId === item.id}
        <button
          type="button"
          onclick={() => store.updateProfile({ avatarId: item.id })}
          title={item.label}
          class={`aspect-square rounded-2xl overflow-hidden transition transform hover:scale-105 cursor-pointer ${
            selected ? 'ring-2 ring-indigo-400 scale-[1.04]' : 'opacity-75 hover:opacity-100'
          }`}
        >
          <img src={item.src} alt={item.label} class="w-full h-full object-cover" />
        </button>
      {/each}
    </div>

    <!-- 昵称输入 -->
    <div class="mt-5">
      <Input
        type="text"
        maxlength={16}
        value={store.profile.nickname}
        oninput={(e) => store.updateProfile({ nickname: e.currentTarget.value })}
        placeholder="输入你的昵称"
        class="text-center"
      />
    </div>

    <!-- 空白临时房间号 + 随机生成（不保留历史记录） -->
    <div class="mt-3 flex items-center gap-2">
      <Input
        type="text"
        maxlength={32}
        bind:value={roomCode}
        placeholder="输入临时房间号"
        autocomplete="off"
        class="flex-1"
      />
      <Button
        variant="secondary"
        class="h-11 px-3.5 text-xs shrink-0"
        title="随机生成房间号"
        onclick={generateRandomRoomCode}
      >
        <Dices class="w-4 h-4" />
        随机
      </Button>
    </div>

    <!-- 进房默认开麦开关 -->
    <div
      class="mt-4 px-3.5 py-2.5 rounded-xl bg-background/70 border border-white/[0.06] flex items-center justify-between"
    >
      <div class="flex items-center gap-2 text-sm text-slate-300">
        {#if store.profile.joinMicEnabled}
          <Mic class="w-4 h-4 text-emerald-400" />
        {:else}
          <MicOff class="w-4 h-4 text-slate-500" />
        {/if}
        <span>进房默认开麦</span>
      </div>
      <Switch
        checked={store.profile.joinMicEnabled}
        onCheckedChange={(checked) => store.updateProfile({ joinMicEnabled: checked })}
      />
    </div>

    <!-- 进入房间按钮 -->
    <Button
      type="submit"
      variant="gradient"
      size="lg"
      disabled={!roomCode.trim()}
      class="mt-5 w-full font-semibold"
    >
      进入房间
    </Button>
  </form>
</div>
