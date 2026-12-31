// Reads the plain texts of one named Claude Code conversation file, newest
// first, up to a fixed size. Read-only; the file is never resumed or written.
//
// What is taken: the program's last summary, and the owner's own messages and
// Sancta's answers from the newest backwards until the room is full. What is left out: tool calls and their results,
// thinking, subagents, and every message that is not marked as typed by a
// human (other agents, notifications, scheduled prompts, hooks). Only the part
// that is used is checked; what lies before it is not looked at.
//
// Run by hand, `node conversation.mjs FILE` prints counts only, never text.
import { constants } from "fs";
import { open, realpath } from "fs/promises";
import path from "path";
import { fileURLToPath } from "url";

// Bytes of all records as they are sent. Tokens cannot be counted here; ordinary
// prose has more than 2.5 bytes per token, so this is roughly 100 000 at most.
export const CONVERSATION_BYTES = 250000;
const SUMMARY_BYTES = 80000; // whole records, like the limit above
const MESSAGE_BYTES = 40000;
const ENVELOPE_BYTES = 200; // room for the other fields of a record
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
  const characters = Array.from(text.slice(0, limit));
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
  if (content.some(block => typeof block?.type !== "string"
      || (block.type === "text" && typeof block.text !== "string"))) {
    throw new ConversationError("unexpected");
  }
  return content
    .filter(block => block.type === "text")
    .map(block => block.text)
    .join("\n")
    .trim();
}

// The time goes into the prompt and into the counts: only a real one.
export const time = value => typeof value === "string"
  && /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d{1,6})?Z$/.test(value) ? value : null;

// Returns null for every record that is left out.
function classify(record, session) {
  if (!record || typeof record !== "object" || Array.isArray(record)) {
    throw new ConversationError("unexpected");
  }
  const ts = time(record.timestamp);
  const marks = [record.isSidechain, record.isMeta, record.isCompactSummary, record.isApiErrorMessage, record.attachment?.isMeta];
  if (marks.some(mark => mark !== undefined && mark !== null && typeof mark !== "boolean")) {
    throw new ConversationError("unexpected");
  }
  if (record.isSidechain) return null;
  if (!["user", "assistant", "attachment"].includes(record.type)) return null;
  if (record.sessionId !== undefined && record.sessionId !== session) {
    throw new ConversationError("unexpected");
  }
  if (record.type === "attachment") {
    const queued = record.attachment;
    if (queued?.type !== "queued_command" || queued.origin?.kind !== "human"
        || queued.isMeta || record.isMeta) return null;
    // The record around it must not name another sender.
    if (record.origin && record.origin.kind !== "human") throw new ConversationError("unexpected");
    return { from: "owner", ts, text: plainText(queued.prompt) };
  }
  if (!record.message || record.message.role !== record.type) throw new ConversationError("unexpected");
  const text = plainText(record.message.content);
  if (record.type === "assistant") {
    return record.isApiErrorMessage ? null : { from: "sancta", ts, text };
  }
  if (record.isCompactSummary) return { from: "summary", ts, text };
  if (record.isMeta || record.origin?.kind !== "human") return null;
  return { from: "owner", ts, text };
}

async function readWhole(file) {
  let handle;
  try {
    // No link on the whole way: the named conversation or none. O_NONBLOCK so
    // that something else than a file cannot hold the worker.
    if (await realpath(file) !== path.resolve(file)) throw new ConversationError("unreadable");
    handle = await open(file, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  } catch (error) {
    if (error.code === "ENOENT") throw new ConversationError("missing");
    throw new ConversationError("unreadable");
  }
  try {
    const info = await handle.stat();
    if (!info.isFile() || info.nlink !== 1 || info.size > FILE_BYTES) throw new ConversationError("unreadable");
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

export const recordBytes = records => records.reduce((sum, record) => sum + size(record) + 1, 0);

export async function readConversation(file, limit = CONVERSATION_BYTES) {
  const buffer = await readWhole(file);
  const session = path.basename(file, ".jsonl");
  const decoder = new TextDecoder("utf-8", { fatal: true });
  const newest = [];
  let summary = null;
  let used = 0;
  let left = 0; // messages left out after the summary, or at the beginning without one
  let full = false;
  // A last line without its line end is still being written and is left out.
  let end = buffer.lastIndexOf(10);
  while (end > 0 && !(full && summary)) {
    const start = buffer.lastIndexOf(10, end - 1) + 1;
    const bytes = buffer.subarray(start, end);
    end = start - 1;
    if (!bytes.length) continue;
    let record;
    try { record = JSON.parse(decoder.decode(bytes)); } catch { throw new ConversationError("unexpected"); }
    const message = classify(record, session);
    if (!message?.text) continue;
    if (message.from === "summary") {
      if (summary) continue; // an older one is contained in the newer one
      summary = { ...message, text: cut(message.text, SUMMARY_BYTES - ENVELOPE_BYTES) };
      newest.push(summary);
      continue;
    }
    if (!full) message.text = cut(message.text, MESSAGE_BYTES - ENVELOPE_BYTES);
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
  if (!summary || messages[0].from === "summary") left += messages.length - kept.length;
  if (recordBytes(kept) > limit) throw new ConversationError("unexpected");
  return { left, summary: Boolean(summary), messages: kept };
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const { left, messages } = await readConversation(process.argv[2]);
    const count = from => messages.filter(message => message.from === from).length;
    process.stdout.write(JSON.stringify({
      summary: count("summary"),
      owner: count("owner"),
      sancta: count("sancta"),
      left_out: left,
      bytes: recordBytes(messages),
      first: messages[0]?.ts ?? null,
      last: messages.at(-1)?.ts ?? null,
    }) + "\n");
  } catch (error) {
    process.stderr.write((error instanceof ConversationError ? error.message : "conversation failed") + "\n");
    process.exitCode = 1;
  }
}
