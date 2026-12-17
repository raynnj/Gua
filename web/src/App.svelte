<script lang="ts">
  import JoinScreen from './ui/join/JoinScreen.svelte';
  import RoomScreen from './ui/room/RoomScreen.svelte';
  import { GuaRoomStore } from './ui/room/roomStore.svelte';

  const store = new GuaRoomStore();

  // 关闭浏览器标签页或 Electron 桌面窗口前彻底退房释放语音连接
  $effect(() => {
    const handleBeforeUnload = () => {
      store.dispose();
    };
    window.addEventListener('beforeunload', handleBeforeUnload);

    const disposeDesktopClose = window.guaDesktop?.onPrepareClose(() => {
      void store.leaveRoom().finally(() => {
        window.guaDesktop?.confirmClose();
      });
    });

    return () => {
      window.removeEventListener('beforeunload', handleBeforeUnload);
      disposeDesktopClose?.();
      store.dispose();
    };
  });
</script>

<div class="h-full w-full relative bg-background text-foreground">
  {#if store.currentRoomCode === null}
    <JoinScreen {store} />
  {:else}
    <RoomScreen {store} />
  {/if}

  {#if store.toast}
    <div
      class="pointer-events-none fixed top-16 left-1/2 -translate-x-1/2 z-50 px-4 py-1.5 rounded-full bg-secondary/95 border border-white/10 text-xs text-white shadow-xl"
    >
      {store.toast}
    </div>
  {/if}
</div>
