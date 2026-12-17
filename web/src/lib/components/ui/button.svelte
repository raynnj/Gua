<script lang="ts">
  import type { Snippet } from 'svelte';
  import type { HTMLButtonAttributes } from 'svelte/elements';
  import { cn } from '$lib/utils';

  type Variant = 'default' | 'secondary' | 'ghost' | 'destructive' | 'gradient';
  type Size = 'default' | 'sm' | 'lg' | 'icon';

  interface Props extends HTMLButtonAttributes {
    variant?: Variant;
    size?: Size;
    children?: Snippet;
  }

  let {
    variant = 'default',
    size = 'default',
    type = 'button',
    class: className,
    children,
    ...rest
  }: Props = $props();

  const variantClasses: Record<Variant, string> = {
    default: 'bg-primary text-primary-foreground hover:bg-primary/90',
    gradient:
      'gua-gradient-btn text-white shadow-lg shadow-indigo-600/25 hover:brightness-110 active:scale-[0.99]',
    secondary:
      'bg-secondary text-secondary-foreground border border-white/10 hover:bg-accent hover:text-white',
    ghost: 'bg-white/[0.06] text-slate-300 hover:bg-white/[0.12] hover:text-white',
    destructive: 'bg-destructive text-destructive-foreground hover:bg-red-400',
  };

  const sizeClasses: Record<Size, string> = {
    default: 'h-10 px-4 text-sm',
    sm: 'h-8 px-3 text-xs',
    lg: 'h-11 px-5 text-sm',
    icon: 'h-9 w-9 p-0',
  };
</script>

<button
  {type}
  class={cn(
    'inline-flex items-center justify-center gap-1.5 rounded-xl font-medium transition select-none cursor-pointer disabled:opacity-40 disabled:pointer-events-none',
    variantClasses[variant],
    sizeClasses[size],
    className,
  )}
  {...rest}
>
  {@render children?.()}
</button>
