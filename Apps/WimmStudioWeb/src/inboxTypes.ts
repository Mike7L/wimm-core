// Shape of GET /api/inbox (server/inboxApi.ts), the web port of Studio's "Что нового".

export interface InboxSource {
  id: string;
  kind?: 'audio' | 'image' | 'text' | 'pdf' | 'unknown';
  createdAt?: string;
  durationSeconds?: number;
}

export interface InboxChange {
  blockId: number;
  kind: 'added' | 'edited';
  previous?: string;
  text: string;
  /** Read-mark key, the same as Studio's (`hash` in document_changes.rs). */
  hash: string;
  /** Level-2 section the paragraph lives in: one story ring each. */
  story: string;
  storyTitle: string;
  heading?: string;
  sectionId?: string;
  sectionHeading?: string;
  sources: InboxSource[];
}

export interface InboxQuestion {
  number: number;
  text: string;
  /** Bold lead of the queue item: the document chapter for questions moved from chapters. */
  topic?: string;
  sources: string[];
  /** Answer options from the queue item's sub-list: one tap answers. Absent for a free-text question. */
  options?: { key: string; label: string; pros?: string[]; cons?: string[] }[];
  /** Key of the option the secretary recommends, and why. */
  recommend?: string;
  why?: string;
  sourceInfo: InboxSource[];
  blockId?: number;
  storyTitle?: string;
  heading?: string;
}

export interface InboxReply {
  threadId: string;
  blockId: number | null;
  heading?: string;
  quote?: string;
  at: string;
  /** Thread status: `applied` means the secretary already changed the document. */
  status?: string;
  /** The owner's reaction (✂️ …) shows as the opening message, with an empty text. */
  messages: { author: string; text: string; at: string; reaction?: { emoji: string; intent?: string } }[];
}

export interface InboxPass {
  date: string;
  label: string;
  summary: string;
}

export interface InboxPayload {
  docModifiedAt: string;
  baseline: { kind: 'seen' | 'backup'; date: string; name: string } | null;
  changes: InboxChange[];
  questions: InboxQuestion[];
  replies: InboxReply[];
  passes: InboxPass[];
  /** Paragraphs with an open "agree" reaction in threads.jsonl (the heart). */
  liked: { blockId: number; threadId: string }[];
}
