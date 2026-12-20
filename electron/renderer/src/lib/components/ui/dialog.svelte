<script lang="ts">
  import type { Snippet } from 'svelte';
  import { Dialog as DialogPrimitive } from 'bits-ui';
  import { X } from '@lucide/svelte';
  import { cn } from '$lib/utils';

  interface Props {
    open?: boolean;
    onOpenChange?: (open: boolean) => void;
    title?: string;
    class?: string;
    children?: Snippet;
  }

  let {
    open = $bindable(false),
    onOpenChange,
    title,
    class: className,
    children,
  }: Props = $props();
</script>

<DialogPrimitive.Root bind:open {onOpenChange}>
  <DialogPrimitive.Portal>
    <DialogPrimitive.Overlay
      class="fixed inset-0 z-50 bg-black/65 backdrop-blur-sm"
    />
    <DialogPrimitive.Content
      class={cn(
        'fixed left-1/2 top-1/2 z-50 w-[calc(100%-2rem)] max-w-md -translate-x-1/2 -translate-y-1/2 rounded-2xl border border-white/10 bg-popover p-5 text-popover-foreground shadow-2xl focus:outline-none',
        className,
      )}
    >
      {#if title}
        <div class="flex items-center justify-between mb-2">
          <DialogPrimitive.Title class="text-base font-semibold text-white">
            {title}
          </DialogPrimitive.Title>
          <DialogPrimitive.Close
            class="w-8 h-8 rounded-lg hover:bg-white/10 flex items-center justify-center text-slate-400 hover:text-white transition cursor-pointer"
          >
            <X class="w-4 h-4" />
          </DialogPrimitive.Close>
        </div>
      {/if}
      {@render children?.()}
    </DialogPrimitive.Content>
  </DialogPrimitive.Portal>
</DialogPrimitive.Root>
