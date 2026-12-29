import type { AlternativeSearch, BrowseSearch, CheckInput, CheckStage, OfflinePackInfo } from '@vegsnap/core';
import { countryCode } from '@vegsnap/core';
import type { HistoryResult } from './history';
import type { Settings } from './settings';
import type { AccountOptions, CompanionCommand } from './companion-state';
import { validGtin } from './extraction';
// A label such as "EAN-13:", "GTIN 14", "Strichcode" or "streckkod nr" directly before the digits.
const BARCODE_LABEL = /(?<!\p{L})(?:ean|gtin|upc|barcode|bar code|strichcode|streckkod(?:en)?)[^\d\n]{0,12}?(?:(?:8|12|13|14)[^\d\n]{1,12}?)?(\d{8,14})(?!\d)/giu;
/** The barcode a user supplied in text: the whole text, or a labelled number. Dates and lot numbers in
 * pasted label text often pass a GTIN checksum, and the barcode decides which database product is attached. */
export function textBarcode(text: string): string | undefined {
  return validGtin(text.trim()) ?? [...text.matchAll(BARCODE_LABEL)].map(match => validGtin(match[1])).find(Boolean);
}
export function scanInput(input: { text: string; category: CheckInput['category']; complete: boolean; images: string[]; market?: string; autoMarket?: boolean }): CheckInput {
  return { ...input, barcode: textBarcode(input.text), complete: input.complete ? true : undefined };
}
/** Page titles and structured product names provide identity, not ingredients. Selected text remains user composition. */
export function inspectedInput(page: { selection: string; title: string; products: { name?: string; barcode?: string }[] }): Pick<CheckInput, 'text' | 'name' | 'barcode'> {
  if (page.selection.trim()) return { text: page.selection };
  const product = page.products.length === 1 ? page.products[0] : undefined;
  return { text: '', name: product?.name || page.title, ...(product?.barcode ? { barcode: product.barcode } : {}) };
}
export type Request =
  | { type: 'state' }
  | { type: 'import-offline-pack'; text: string }
  | { type: 'remove-offline-pack'; region: string }
  | { type: 'import-history'; text: string }
  | { type: 'browse-offline'; input: BrowseSearch }
  | { type: 'set-language'; language: Settings['language'] }
  | { type: 'set-chatgpt-model'; model: string }
  | { type: 'update-settings'; patch: Partial<Settings> }
  | { type: 'set-api-token'; endpoint: string; token: string }
  | { type: 'set-store'; store: string; enabled: boolean }
  | { type: 'check'; input: CheckInput; requestId?: string; previousId?: string }
  | { type: 'research-alternatives'; input: AlternativeSearch; requestId: string }
  | { type: 'cancel-alternative-research'; requestId: string }
  | { type: 'background-check'; barcode: string }
  | { type: 'open-check'; barcode?: string; name?: string; brand?: string; sourceUrl?: string }
  | { type: 'pending'; id: string }
  | { type: 'delete'; id?: string }
  | { type: 'history-photos'; ids: string[] }
  | { type: 'set-result-market'; id: string; market: string }
  | { type: 'cache-community-result'; expected: string; result: HistoryResult }
  | { type: 'hide-reply'; id: string }
  | { type: 'restore-replies' }
  | { type: 'hosted'; command: 'connect' | 'status' | 'disconnect'; recheck?: string }
  | ({ type: 'companion'; command: CompanionCommand } & AccountOptions);
export interface CheckProgressMessage { type: 'check-progress'; requestId: string; stage: CheckStage; }
export interface CheckReply extends HistoryResult { onlineConsent?: 'database' | 'ai'; }
export interface Pending { text?: string; imageUrl?: string; barcode?: string; name?: string; brand?: string; sourceUrl?: string; market?: string; createdAt: number; }
export function pendingInput(pending: Pending): CheckInput {
  return { ...scanInput({ text: pending.text ?? '', category: 'other', complete: false, images: [] }),
    ...(pending.barcode ? { barcode: pending.barcode } : {}), name: pending.name, brand: pending.brand, sourceUrl: pending.sourceUrl, market: pending.market };
}
/** History entries omit `photos`; request them with `history-photos` for the entries being shown. */
export interface State { settings: Settings; history: HistoryResult[]; hasKey: boolean; offlinePacks: OfflinePackInfo[]; hiddenReplies: string[]; }
/** `cached` marks a background lookup answered from the service worker's cache. */
export type Reply<T> = { ok: true; result: T; cached?: boolean } | { ok: false; error: string };
export function isRecord(v: unknown): v is Record<string, unknown> { return v !== null && typeof v === 'object' && !Array.isArray(v); }
export function isBackgroundRequest(value: unknown): value is Extract<Request, { type: 'background-check' | 'open-check' }> {
  if (!isRecord(value)) return false;
  if (value.type === 'background-check') return validGtin(value.barcode) !== undefined;
  return value.type === 'open-check' &&
    (value.barcode === undefined || validGtin(value.barcode) !== undefined) &&
    (value.name === undefined || typeof value.name === 'string' && value.name.trim().length > 0 && value.name.length <= 500) &&
    (value.brand === undefined || typeof value.brand === 'string' && value.brand.length <= 300) &&
    (value.sourceUrl === undefined || typeof value.sourceUrl === 'string' && value.sourceUrl.length <= 2000) &&
    (validGtin(value.barcode) !== undefined || typeof value.name === 'string' && typeof value.sourceUrl === 'string');
}
export function isCheckInput(v: unknown): v is CheckInput {
  if (!isRecord(v)) return false;
  if (v.autoMarket !== undefined && typeof v.autoMarket !== 'boolean') return false;
  const strings = ['text', 'barcode', 'name', 'brand', 'market', 'sourceUrl'];
  if (!strings.every(key => v[key] === undefined || (typeof v[key] === 'string' && v[key].length <= 30_000))) return false;
  if (v.market !== undefined && (typeof v.market !== 'string' || !/^[A-Z]{2}$/.test(v.market) || !countryCode(v.market))) return false;
  if (v.category !== undefined && !['food', 'drink', 'cosmetics', 'household', 'clothing', 'shoes', 'other'].includes(String(v.category))) return false;
  if (v.locale !== undefined && !['en', 'de', 'sv'].includes(String(v.locale))) return false;
  if (v.complete !== undefined && typeof v.complete !== 'boolean') return false;
  return v.images === undefined || (Array.isArray(v.images) && v.images.length <= 3 && v.images.every(x => typeof x === 'string' && x.length < 4_000_000 && /^data:image\/jpeg;base64,[A-Za-z0-9+/=]+$/.test(x)));
}
export function allowBackground(senderUrl: string | undefined, origins: readonly string[]): boolean {
  if (!senderUrl) return false;
  try {
    const url = new URL(senderUrl);
    if (url.protocol !== 'https:' || url.port || url.username || url.password) return false;
    return origins.some(origin => {
      const match = /^https:\/\/(\*\.)?([^/]+)\/\*$/.exec(origin);
      if (!match) return false;
      return url.hostname === match[2] || !!match[1] && url.hostname.endsWith(`.${match[2]}`);
    });
  } catch { return false; }
}
