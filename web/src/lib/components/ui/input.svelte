<script lang="ts">
  import type { HTMLInputAttributes } from 'svelte/elements';
  import { cn } from '$lib/utils';

  interface Props extends Omit<HTMLInputAttributes, 'value'> {
    value?: string;
    ref?: HTMLInputElement | null;
  }

  let {
    value = $bindable(''),
    ref = $bindable(null),
    class: className,
    ...rest
  }: Props = $props();
</script>

<input
  bind:this={ref}
  bind:value
  class={cn(
    'flex h-11 w-full rounded-xl bg-background border border-input px-3.5 text-sm text-foreground placeholder:text-slate-500 focus:outline-none focus:border-primary transition disabled:opacity-50',
    className,
  )}
  {...rest}
/>
