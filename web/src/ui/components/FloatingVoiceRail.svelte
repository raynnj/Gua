<script lang="ts">
  import { ChevronDown, ChevronUp } from '@lucide/svelte';
  import { getAvatarSrc } from '../assets/sharedAssets';
  import type { VoiceMemberUi } from '../room/roomStore.svelte';

  interface Props {
    members: VoiceMemberUi[];
    watchingStream: string | null;
    collapsed: boolean;
    onlyLive?: boolean;
    onToggleCollapsed: () => void;
    onMemberClick: (member: VoiceMemberUi) => void;
  }

  let {
    members,
    watchingStream,
    collapsed,
    onlyLive = false,
    onToggleCollapsed,
    onMemberClick,
  }: Props = $props();

  let displayMembers = $derived(onlyLive ? members.filter((m) => Boolean(m.liveStream)) : members);
</script>

{#if displayMembers.length > 0}
  {#if collapsed && !onlyLive}
    <div class="glass-rail rounded-2xl p-1.5 flex flex-col items-center shadow-xl">
      <button
        type="button"
        onclick={onToggleCollapsed}
        title="展开在线成员"
        class="w-8 h-8 rounded-xl hover:bg-white/10 flex flex-col items-center justify-center text-slate-200 transition cursor-pointer"
      >
        <span class="text-[11px] font-semibold leading-none">{displayMembers.length}</span>
        <ChevronDown class="w-3.5 h-3.5 text-slate-400 mt-0.5" />
      </button>
    </div>
  {:else}
    <div
      class="glass-rail rounded-2xl p-1.5 flex flex-col items-center gap-2 shadow-xl max-h-[calc(100%-1.5rem)] overflow-y-auto gua-scroll"
    >
      {#each displayMembers as member (member.uid)}
        {@const isLive = Boolean(member.liveStream)}
        {@const isWatching = isLive && watchingStream === member.liveStream}
        <button
          type="button"
          onclick={() => onMemberClick(member)}
          title={`${member.name}${isLive ? ' · 正在直播（点击观看）' : ''}`}
          class={`relative w-8 h-8 rounded-full transition transform hover:scale-105 shrink-0 cursor-pointer ${
            member.isSpeaking ? 'speaking-ring' : ''
          } ${isWatching ? 'ring-2 ring-indigo-400' : ''}`}
        >
          <img
            src={getAvatarSrc(member.avatarId)}
            alt={member.name}
            class="w-8 h-8 rounded-full object-cover"
          />
          {#if isLive}
            <span
              class="absolute -bottom-0.5 -right-0.5 w-3 h-3 rounded-full bg-red-500 ring-2 ring-[#141722]"
            ></span>
          {/if}
        </button>
      {/each}

      {#if !onlyLive}
        <button
          type="button"
          onclick={onToggleCollapsed}
          title="折叠成员列"
          class="w-7 h-5 rounded-lg hover:bg-white/10 flex items-center justify-center text-slate-400 hover:text-slate-200 transition shrink-0 cursor-pointer"
        >
          <ChevronUp class="w-3.5 h-3.5" />
        </button>
      {/if}
    </div>
  {/if}
{/if}
