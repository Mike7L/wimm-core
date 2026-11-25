// Shape of GET /api/open-items (server/openItemsApi.ts): paragraphs marked `**[D12]**`.

export type OpenItemAnswer = 'done' | 'open' | 'drop';

export interface OpenItem {
  number: number;
  blockId: number;
  /** Level-2 section (level 1 when there is none): one sector of the orbit each. */
  topic: string;
  /** Closest heading when it is not the topic itself. */
  heading?: string;
  /** The paragraph without its markers. */
  text: string;
  /** Sources the paragraph cites: the size of the circle. */
  sourceCount: number;
  /** Day (YYYY-MM-DD) of the newest dated source the paragraph cites. Display only. */
  lastSourceDay?: string;
  /** The owner's last answer on this screen; the marker stays until the secretary closes it. */
  answer?: OpenItemAnswer;
  answeredAt?: string;
}

export interface ClosedItem {
  number: number;
  date?: string;
  source?: string;
  path?: string;
}

export interface OpenItemsPayload {
  /** The server's local day: ages are counted from it. */
  today: string;
  items: OpenItem[];
  closed: ClosedItem[];
}
