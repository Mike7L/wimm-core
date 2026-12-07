/** On-device TeraTTSv2 voices (`wimm-cli speak`, Studio's voice, Alyona's engine). */
export const TERA_VOICE_IDS = ['ru_f2', 'ru_f1', 'ru_m1', 'ru_m5'] as const;

/**
 * A voice id read from browser storage. Ids of the removed Supertonic-3 engine
 * (`F1`…`F5`, `M1`…`M5`) read as the TeraTTSv2 voice of the same sex; `SYSTEM` and the
 * Tera ids stay as they are.
 */
export function storedVoice(raw: string | null | undefined, fallback: string): string {
  const value = (raw ?? '').trim();
  if (!value) return fallback;
  if (value === 'SYSTEM' || (TERA_VOICE_IDS as readonly string[]).includes(value.toLowerCase())) {
    return value === 'SYSTEM' ? value : value.toLowerCase();
  }
  if (/^F[1-5]$/i.test(value)) return 'ru_f2';
  if (/^M[1-5]$/i.test(value)) return 'ru_m5';
  return fallback;
}
