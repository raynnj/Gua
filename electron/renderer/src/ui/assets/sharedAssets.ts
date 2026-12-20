import avatarManifest from '@shared/avatars/manifest.json';
import emojiManifest from '@shared/emojis/manifest.json';

export interface AvatarCategoryMeta {
  id: string;
  label: string;
}

export interface PresetAvatarMeta {
  id: number;
  key: string;
  label: string;
  category: string;
  src: string;
}

const avatarModules = import.meta.glob<string>('@shared/avatars/avatar_*.svg', {
  eager: true,
  import: 'default',
});

const avatarByFile = new Map<string, string>();
for (const [path, src] of Object.entries(avatarModules)) {
  const fileName = path.split('/').pop();
  if (fileName) avatarByFile.set(fileName, src);
}

export const AVATAR_CATEGORIES: AvatarCategoryMeta[] = avatarManifest.categories;

export const PRESET_AVATARS: PresetAvatarMeta[] = avatarManifest.avatars.map((item) => ({
  id: item.id,
  key: item.key,
  label: item.label,
  category: item.category,
  src: avatarByFile.get(item.file) ?? '',
}));

const AVATAR_BY_ID = new Map<number, PresetAvatarMeta>(
  PRESET_AVATARS.map((item) => [item.id, item]),
);

export function getAvatarSrc(avatarId: number): string {
  const safeId =
    Number.isInteger(avatarId) && avatarId >= 0 && avatarId < PRESET_AVATARS.length
      ? avatarId
      : 0;
  return AVATAR_BY_ID.get(safeId)?.src ?? PRESET_AVATARS[0]?.src ?? '';
}

export interface CustomEmojiMeta {
  code: string;
  label: string;
  src: string;
  animated: boolean;
}

const emojiModules = import.meta.glob<string>('@shared/emojis/*.webp', {
  eager: true,
  import: 'default',
});

const emojiByFile = new Map<string, string>();
for (const [path, src] of Object.entries(emojiModules)) {
  const fileName = path.split('/').pop();
  if (fileName) emojiByFile.set(fileName, src);
}

export const CUSTOM_EMOJIS: CustomEmojiMeta[] = emojiManifest.emojis.map((item) => ({
  code: item.code,
  label: item.label,
  src: emojiByFile.get(item.file) ?? '',
  animated: item.animated ?? true,
}));

const EMOJI_BY_CODE = new Map<string, CustomEmojiMeta>(
  CUSTOM_EMOJIS.map((item) => [item.code, item]),
);

export function getEmojiByCode(code: string): CustomEmojiMeta | undefined {
  return EMOJI_BY_CODE.get(code);
}
