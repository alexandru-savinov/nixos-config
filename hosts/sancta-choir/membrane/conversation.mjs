// Reads the plain texts of one named Claude Code conversation file, newest
// first, up to a fixed size. Read-only; the file is never resumed or written.
//
// What is taken: the program's last summary, and the owner's own messages and
// Sancta's answers from the newest backwards until the room is full. What is left out: tool calls and their results,
// thinking, subagents, and every message that is not marked as typed by a
// human (other agents, notifications, scheduled prompts, hooks).
//
// Run by hand, `node conversation.mjs FILE` prints counts only, never text.
import { constants } from "fs";
import { open } from "fs/promises";
import path from "path";
import { fileURLToPath } from "url";

// Tokens are not counted here but bounded. Ordinary text has more than 2.5
// bytes per token, so 250 000 bytes stay below about 100 000 tokens.
export const CONVERSATION_BYTES = 250000;
const SUMMARY_BYTES = 80000;
const MESSAGE_BYTES = 40000;
const FILE_BYTES = 256 * 1024 * 1024;
const CUT = " [cut here]";

// Error texts are fixed words: they reach the log and must not carry content.
export class ConversationError extends Error {
  constructor(kind) {
    super("conversation " + kind);
    this.kind = kind;
  }
}

const size = text => Buffer.byteLength(JSON.stringify(text), "utf8");

export function cut(text, limit) {
  if (size(text) <= limit) return text;
  const characters = Array.from(text);
  let low = 0;
  let high = characters.length;
  while (low < high) {
    const middle = Math.ceil((low + high) / 2);
    if (size(characters.slice(0, middle).join("") + CUT) <= limit) low = middle;
    else high = middle - 1;
  }
  return characters.slice(0, low).join("") + CUT;
}

function plainText(content) {
  if (typeof content === "string") return content.trim();
  if (!Array.isArray(content)) throw new ConversationError("unexpected");
  return content
    .filter(block => block?.type === "text" && typeof block.text === "string")
    .map(block => block.text)
    .join("\n")
    .trim();
}

// Returns null for every record that is left out.
function classify(record) {
  if (!record || typeof record !== "object" || Array.isArray(record)) {
    throw new ConversationError("unexpected");
  }
  if (record.isSidechain) return null;
  if (record.type === "attachment") {
    const queued = record.attachment;
    if (queued?.type !== "queued_command" || queued.origin?.kind !== "human" || queued.isMeta) return null;
    return { from: "owner", ts: record.timestamp, text: plainText(queued.prompt) };
  }
  if (record.type !== "user" && record.type !== "assistant") return null;
  if (!record.message) throw new ConversationError("unexpected");
  const text = plainText(record.message.content);
  if (record.type === "assistant") {
    return record.isApiErrorMessage ? null : { from: "sancta", ts: record.timestamp, text };
  }
  if (record.isCompactSummary) return { from: "summary", ts: record.timestamp, text };
  if (record.isMeta || record.origin?.kind !== "human") return null;
  return { from: "owner", ts: record.timestamp, text };
}

async function readWhole(file) {
  let handle;
  try {
    handle = await open(file, constants.O_RDONLY | constants.O_NOFOLLOW);
  } catch (error) {
    throw new ConversationError(error.code === "ENOENT" ? "missing" : "unreadable");
  }
  try {
    const info = await handle.stat();
    if (!info.isFile() || info.size > FILE_BYTES) throw new ConversationError("unreadable");
    // Only what is there now: the file may grow while it is read.
    const buffer = Buffer.alloc(info.size);
    let filled = 0;
    while (filled < info.size) {
      const { bytesRead } = await handle.read(buffer, filled, info.size - filled, filled);
      if (bytesRead === 0) throw new ConversationError("unreadable");
      filled += bytesRead;
    }
    return buffer;
  } catch (error) {
    throw error instanceof ConversationError ? error : new ConversationError("unreadable");
  } finally {
    await handle.close();
  }
}

export async function readConversation(file, limit = CONVERSATION_BYTES) {
  const buffer = await readWhole(file);
  const newest = [];
  let summary = null;
  let used = 0;
  let left = 0; // messages between the summary and the first later one that is kept
  let full = false;
  // A last line without its line end is still being written and is left out.
  let end = buffer.lastIndexOf(10);
  while (end > 0 && !(full && summary)) {
    const start = buffer.lastIndexOf(10, end - 1) + 1;
    const line = buffer.toString("utf8", start, end).trim();
    end = start - 1;
    if (!line) continue;
    let record;
    try { record = JSON.parse(line); } catch { throw new ConversationError("unexpected"); }
    const message = classify(record);
    if (!message?.text) continue;
    if (message.from === "summary") {
      if (summary) continue; // an older one is contained in the newer one
      summary = { ...message, text: cut(message.text, SUMMARY_BYTES) };
      newest.push(summary);
      continue;
    }
    if (!full) message.text = cut(message.text, MESSAGE_BYTES);
    const cost = size(message) + 1;
    // The room of the longest summary is kept free until the end.
    if (full || used + cost > limit - SUMMARY_BYTES) {
      full = true;
      if (!summary) left += 1;
      continue;
    }
    used += cost;
    newest.push(message);
  }
  if (!newest.length) throw new ConversationError("unexpected");
  const messages = newest.reverse();
  // Begin at a message of the owner, not in the middle of an answer. The
  // summary stays in any case; with no message of the owner so does the rest.
  const first = messages.findIndex(message => message.from === "owner");
  const kept = messages.filter((message, index) => index >= first || message.from === "summary");
  if (messages[0].from === "summary") left += messages.length - kept.length;
  return { left, messages: kept };
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const { left, messages } = await readConversation(process.argv[2]);
    const count = from => messages.filter(message => message.from === from).length;
    process.stdout.write(JSON.stringify({
      summary: count("summary"),
      owner: count("owner"),
      sancta: count("sancta"),
      left_out_after_summary: left,
      bytes: messages.reduce((sum, message) => sum + size(message) + 1, 0),
      first: messages[0]?.ts ?? null,
      last: messages.at(-1)?.ts ?? null,
    }) + "\n");
  } catch (error) {
    process.stderr.write((error instanceof ConversationError ? error.message : "conversation failed") + "\n");
    process.exitCode = 1;
  }
}
