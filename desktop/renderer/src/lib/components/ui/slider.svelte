<script lang="ts">
  import { Slider as SliderPrimitive } from 'bits-ui';
  import { cn } from '$lib/utils';

  interface Props {
    value: number;
    min?: number;
    max?: number;
    step?: number;
    onValueChange?: (value: number) => void;
    rangeClass?: string;
    class?: string;
  }

  let {
    value = $bindable(0),
    min = 0,
    max = 100,
    step = 1,
    onValueChange,
    rangeClass = 'bg-ring',
    class: className,
  }: Props = $props();
</script>

<SliderPrimitive.Root
  type="single"
  bind:value
  {min}
  {max}
  {step}
  {onValueChange}
  class={cn('relative flex w-full touch-none select-none items-center py-1.5', className)}
>
  <span class="relative h-1.5 w-full grow overflow-hidden rounded-full bg-white/15">
    <SliderPrimitive.Range class={cn('absolute h-full rounded-full', rangeClass)} />
  </span>
  <SliderPrimitive.Thumb
    index={0}
    class="block h-3.5 w-3.5 rounded-full border-2 border-white bg-ring shadow transition-transform hover:scale-110 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring cursor-pointer"
  />
</SliderPrimitive.Root>
