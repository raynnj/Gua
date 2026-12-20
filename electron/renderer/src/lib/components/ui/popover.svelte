<script lang="ts">
  import type { Snippet } from 'svelte';
  import { Popover as PopoverPrimitive } from 'bits-ui';
  import { cn } from '$lib/utils';

  interface Props {
    open?: boolean;
    side?: 'top' | 'bottom' | 'left' | 'right';
    align?: 'start' | 'center' | 'end';
    sideOffset?: number;
    contentClass?: string;
    trigger: Snippet;
    children?: Snippet;
  }

  let {
    open = $bindable(false),
    side = 'top',
    align = 'start',
    sideOffset = 10,
    contentClass,
    trigger,
    children,
  }: Props = $props();
</script>

<PopoverPrimitive.Root bind:open>
  <PopoverPrimitive.Trigger>
    {#snippet child({ props })}
      <div {...props} class="inline-flex">
        {@render trigger()}
      </div>
    {/snippet}
  </PopoverPrimitive.Trigger>
  <PopoverPrimitive.Portal>
    <PopoverPrimitive.Content
      {side}
      {align}
      {sideOffset}
      class={cn(
        'z-50 w-60 rounded-2xl border border-white/10 bg-[#181c2a]/95 p-3.5 text-popover-foreground shadow-2xl backdrop-blur-xl focus:outline-none',
        contentClass,
      )}
    >
      {@render children?.()}
    </PopoverPrimitive.Content>
  </PopoverPrimitive.Portal>
</PopoverPrimitive.Root>
