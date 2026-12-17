<script lang="ts">
  import { extractSingleEmojiCode, tokenizeEmojiText } from '../../core/protocol/messageValidator';
  import { getEmojiByCode } from '../assets/sharedAssets';

  interface Props {
    text: string;
    allowEnlargeSingle?: boolean;
    class?: string;
  }

  let {
    text,
    allowEnlargeSingle = true,
    class: className = 'text-sm text-slate-200 leading-relaxed break-words whitespace-pre-wrap',
  }: Props = $props();

  let singleEmoji = $derived.by(() => {
    if (!allowEnlargeSingle) return undefined;
    const code = extractSingleEmojiCode(text);
    return code ? getEmojiByCode(code) : undefined;
  });

  let segments = $derived(tokenizeEmojiText(text));
</script>

{#if singleEmoji}
  <div class="py-0.5">
    <img
      src={singleEmoji.src}
      alt={singleEmoji.label}
      title={`:${singleEmoji.code}:`}
      class="w-11 h-11 object-contain select-none"
    />
  </div>
{:else}
  <span class={className}>
    {#each segments as seg, idx (idx)}
      {#if seg.type === 'text'}
        <span>{seg.value}</span>
      {:else}
        {@const emoji = getEmojiByCode(seg.code)}
        {#if emoji}
          <img
            src={emoji.src}
            alt={emoji.label}
            class="inline-block align-middle w-5 h-5 mx-0.5 object-contain select-none"
          />
        {:else}
          <span>{seg.raw}</span>
        {/if}
      {/if}
    {/each}
  </span>
{/if}
