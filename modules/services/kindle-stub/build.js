// Builds the Kindle shelf from pinned ru.wikisource revisions.
//   «Пятнадцатилетний капитан» (Verne, tr. Petrov 1934, PD-old)
//   «Капитанская дочка» (Pushkin 1836, 1978 edition text, PD-old)
//   «Приключения Тома Сойера» (Twain, tr. Engelhardt 1911, PD-old)
//   Flatland (Abbott 1884, 2nd ed., Project Gutenberg #201 text, the author's figures)
// usage: node build.js <page.tpl.html> <outdir> <kapitan.wiki> <dochka.wiki> <pictures.json> <tom.wiki>
//                      <flatland.txt> <flatland-images-dir> <fonts-dir>
//
// Output: book/<id>.html per chapter and contents page, b-<slug>.html (resume) per book,
// shelf.html ("/"), and books.json, which tells the server which ids exist, where
// each book's position is saved, and which pictures it may serve. Besides the books:
// fonts.html ("/fonts", a page to compare fonts on the Kindle) and its files in font/.
//
// pictures.json: { <slug>: { cover, pictures: [{ chapter, img, anchor, caption, credit }] } }.
// Each picture goes right after the paragraph of its chapter whose text ends with `anchor`
// (the zero-based `nth` match when the anchor repeats). Tom Sawyer also specifies a 1-based
// `after` paragraph, which must be at or beyond the anchor. The server reads JPEGs from imagesDir.
const fs = require("fs"), path = require("path"), crypto = require("crypto"), zlib = require("zlib");

const OLD_LETTERS = { "ѣ": "е", "і": "и", "ѳ": "ф", "ѵ": "и" };
// Only apply grammatical changes to reviewed forms. For example, an -ія noun ends
// in -ия today, while a feminine or neuter plural adjective may end in -ие.
const REFORM_FORMS = {
  онаго: "оного", ея: "её", онѣ: "они",
  однѣ: "одни", однѣхъ: "одних", однѣмъ: "одним", однѣми: "одними",
  другаго: "другого", новаго: "нового", стараго: "старого", бѣлаго: "белого",
  синяго: "синего", послѣдняго: "последнего", добраго: "доброго",
  добрыя: "добрые", старыя: "старые", новыя: "новые", толстыя: "толстые",
  синія: "синие", послѣднія: "последние", какія: "какие", такія: "такие",
  которыя: "которые", исторія: "история", станція: "станция", живаго: "живаго", благо: "благо",
};

function modernizeRussian(text, undecided) {
  // This edition is already modern. Detect an old-spelling input before looking
  // for historical endings or prefixes that may occur in modern words as well.
  if (!/[ѣіѳѵ]|[а-яё]ъ(?!\p{L})/iu.test(text)) return text;
  return text.replace(/[а-яёѣіѳѵ]+/giu, word => {
    const lower = word.toLowerCase();
    let modern = REFORM_FORMS[lower];
    if (!modern) {
      modern = lower.replace(/[ѣіѳѵ]/g, letter => OLD_LETTERS[letter]).replace(/ъ$/, "");
      // Before voiceless consonants, including с. Чрезвычайно retains з before в.
      // Низкий, низший and возчик contain roots, where the spelling is unchanged.
      if (!/^(?:низ[кш]|воз(?:к(?:а|и|е|у|ой|ою|ок|ам|ами|ах)$|чик))/.test(modern)) {
        modern = modern.replace(/^чрез(?=[кпстфхцчшщ])/, "черес")
          .replace(/^(и|ра|ро|бе|во|в|ни|чере)з(?=[кпстфхцчшщ])/, "$1с");
      }
      if (/(?:аго|яго|ыя|ія)$/.test(lower)) undecided.add(word);
    }
    if (lower === modern) return word;
    if (word === word.toUpperCase()) return modern.toUpperCase();
    if (word.charAt(0) === word.charAt(0).toUpperCase()) return modern.charAt(0).toUpperCase() + modern.slice(1);
    return modern;
  });
}

module.exports = { modernizeRussian };
if (require.main !== module) return;

const [tplPath, out, kapitanPath, dochkaPath, picsPath, tomPath, flatlandPath, flatlandImgs, fontsDir] = process.argv.slice(2);
const PICS = JSON.parse(fs.readFileSync(picsPath, "utf8"));
const tpl = fs.readFileSync(tplPath, "utf8");

const esc = s => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
const inline = s => esc(s).replace(/''(.+?)''/g, "<i>$1</i>");
const sentence = s => s.charAt(0) + s.slice(1).toLowerCase();           // "ГЛАВА ВОСЬМАЯ" -> "Глава восьмая"

// «Пятнадцатилетний капитан»: "ЧАСТЬ" headings, then "ГЛАВА <word>. <title>"; ids 1-1..2-20.
function parseKapitan(text) {
  const fixTitle = s => s.replace(/Свнда/g, "Сэнда");                   // typo in the source heading
  const chapters = [];
  let part = 0, partName = "", cur = null, started = false;
  for (const raw of text.split("\n")) {
    const l = raw.trim();
    const h = l.match(/^=+\s*(.+?)\s*=+$/);
    if (h) {
      const t = h[1];
      if (/^ЧАСТЬ /.test(t)) { part++; partName = sentence(t); started = true; continue; }
      const g = t.match(/^(ГЛАВА [А-ЯЁ ]+?)\.\s*(.*)$/);
      if (g && started) {
        cur = { part, partName, n: 0, title: sentence(g[1]) + ". " + fixTitle(g[2]), paras: [] };
        cur.n = chapters.filter(c => c.part === part).length + 1;
        cur.id = part + "-" + cur.n;
        chapters.push(cur);
      }
      continue;
    }
    if (!cur || !l || /^\[\[Категория:/.test(l) || /^__/.test(l)) continue;
    const right = l.match(/^\{\{right\|(.*)\}\}$/);
    if (right) { cur.paras.push('<p class="r">' + inline(right[1]) + "</p>"); continue; }
    if (/\{\{|<[a-z]/i.test(l)) console.warn("unhandled markup in", cur.id, ":", l.slice(0, 60));
    cur.paras.push("<p>" + inline(l) + "</p>");
  }
  for (const c of chapters) {
    c.head = "<h3>" + c.partName + "</h3>\n<h2>" + c.title + "</h2>";
    c.toc = c.n + ". " + c.title.replace(/^Глава [а-яё ]+\.\s*/, "");
    c.label = "ч. " + c.part + ", гл. " + c.n;
    c.doc = c.id.replace("-", ".");
  }
  if (chapters.length !== 38) throw new Error("kapitan: expected 38 chapters, got " + chapters.length);
  return chapters;
}

// «Капитанская дочка»: one "=== Глава <roman>. <title> ===" heading per chapter, then the
// "ПРИЛОЖЕНИЕ. ПРОПУЩЕННАЯ ГЛАВА" Pushkin left out of the final text; the editors'
// "ПРИМЕЧАНИЯ" after it are not part of the novel and are not built. Ids d-1..d-15.
function parseDochka(text) {
  const lines = text.split("\n");
  const chapters = [];
  let cur = null, pre = [], i = 0, unhandled = 0;
  // ref = a footnote in the text (a translation of a foreign word); shown inline in brackets.
  const body = s => inline(s.replace(/<ref>(.*?)<\/ref>/g, "\u0001$1\u0002"))
    .replace(/\u0001(.*?)\u0002/g, " <small>[$1]</small>")
    .replace(/&lt;sup&gt;(.*?)&lt;\/sup&gt;/g, "<sup>$1</sup>");
  const epigraph = (verse, who) => verse.split(/\n/).map(v => v.trim()).filter(Boolean)
    .map(v => '<p class="r">' + body(v) + "</p>").concat('<p class="r"><i>' + body(who) + "</i></p>");
  const push = h => (cur ? cur.paras : pre).push(h);
  while (i < lines.length && !/^\}\}\s*$/.test(lines[i])) i++;          // skip the {{Отексте ...}} header
  for (i++; i < lines.length; i++) {
    const l = lines[i].trim();
    const h = l.match(/^=+\s*(.+?)\s*=+$/);
    if (h) {
      const t = h[1];
      if (t === "ПРИМЕЧАНИЯ") break;
      if (t === "----") { push('<p class="c">* * *</p>'); continue; }
      const g = t.match(/^Глава ([IVXLC]+)\.\s*(.+)$/i);
      const app = t.match(/^ПРИЛОЖЕНИЕ\.\s*(ПРОПУЩЕННАЯ ГЛАВА)/);
      if (g || app) {
        cur = { paras: [] };
        cur.n = chapters.length + 1;
        cur.id = "d-" + cur.n;
        if (g) {
          cur.title = "Глава " + g[1].toUpperCase() + ". " + sentence(g[2]);
          cur.toc = g[1].toUpperCase() + ". " + sentence(g[2]);
          cur.label = "гл. " + g[1].toUpperCase();
          cur.doc = g[1].toUpperCase();
        } else {
          cur.title = "Приложение. " + sentence(app[1]) + "<sup>1</sup>";
          cur.toc = "Приложение. " + sentence(app[1]);
          cur.label = "приложение";
          cur.doc = "приложение";
        }
        cur.head = "<h2>" + cur.title + "</h2>";
        chapters.push(cur);
        continue;
      }
      throw new Error("dochka: unexpected heading: " + t);
    }
    if (!l || /^\[\[Категория:/.test(l) || /^__/.test(l)) continue;
    let m;
    if (/^\{\{Эпиграф3\|/.test(l)) {                                     // may span lines (<poem>)
      let s = l;
      while (!/\}\}$/.test(s) && i + 1 < lines.length) s += "\n" + lines[++i];
      m = s.match(/^\{\{Эпиграф3\|(?:<poem>)?([\s\S]*?)(?:<\/poem>)?\|([^|]*)\}\}$/);
      if (!m) throw new Error("dochka: cannot parse epigraph: " + s.slice(0, 60));
      epigraph(m[1], m[2]).forEach(push);
      continue;
    }
    if ((m = l.match(/^\{\{right\|(.*)\}\}$/))) { push('<p class="r">' + body(m[1]) + "</p>"); continue; }
    if ((m = l.match(/^<center>(.*)<\/center>$/))) { push('<p class="c">' + body(m[1]) + "</p>"); continue; }
    if ((m = l.match(/^<sup>1<\/sup>\s*(.*)$/))) { push('<p class="n"><sup>1</sup> <i>' + body(m[1]) + "</i></p>"); continue; }
    if (/\{\{|<(?!ref>|\/ref>)[a-z]/i.test(l)) { unhandled++; console.warn("unhandled markup in", cur && cur.id, ":", l.slice(0, 60)); }
    push("<p>" + body(l) + "</p>");
  }
  if (chapters.length !== 15) throw new Error("dochka: expected 14 chapters + appendix, got " + chapters.length);
  if (unhandled) throw new Error("dochka: " + unhandled + " lines with unhandled markup");
  // The book's own epigraph comes before chapter I.
  chapters[0].head = pre.join("\n") + "\n" + chapters[0].head;
  return chapters;
}

// Engelhardt's text has an author preface, 35 numbered chapters and a conclusion.
function parseTom(text) {
  const undecided = new Set();
  const roman = "I II III IV V VI VII VIII IX X XI XII XIII XIV XV XVI XVII XVIII XIX XX XXI XXII XXIII XXIV XXV XXVI XXVII XXVIII XXIX XXX XXXI XXXII XXXIII XXXIV XXXV".split(" ");
  const chapters = [];
  const start = text.search(/^=== Предислов[иі]е автора ===$/m);
  const end = text.indexOf("\n{{---|", start);
  if (start < 0 || end < 0) throw new Error("tom: could not delimit the book text");
  let cur;
  for (const raw of modernizeRussian(text.slice(start, end), undecided).split("\n")) {
    const line = raw.trim();
    if (!line) continue;
    let heading = line.match(/^=== (Предисловие автора|Заключение) ===$/);
    const numbered = line.match(/^=== Глава ([IVX]+) <br>''.*'' ===$/);
    if (numbered) {
      const expected = roman[chapters.length - 1];
      if (numbered[1] !== expected) throw new Error("tom: expected chapter " + expected + ", got " + numbered[1]);
      heading = [line, "Глава " + numbered[1]];
    }
    if (heading) {
      const n = chapters.length;
      if ((heading[1] === "Предисловие автора" && n !== 0) || (heading[1] === "Заключение" && n !== 36)) {
        throw new Error("tom: unexpected " + heading[1]);
      }
      const label = numbered ? "гл. " + numbered[1] : heading[1];
      cur = { id: "t-" + n, head: "<h2>" + heading[1] + "</h2>", toc: heading[1], label, doc: label, paras: [] };
      chapters.push(cur);
      continue;
    }
    const centered = line.match(/^<div style="text-align: center;">(.*)<\/div>$/);
    const signature = line.match(/^\{\{right\|(''Марк Твен'')<br>$/) || line.match(/^(''Гартфорд, 1876'')\}\}$/);
    if (centered) cur.paras.push('<p class="c">' + inline(centered[1]) + "</p>");
    else if (signature && cur.id === "t-0") cur.paras.push('<p class="r">' + inline(signature[1]) + "</p>");
    else {
      if (/^=+|\{\{|\[\[|<\/?[a-z]/i.test(line)) throw new Error("tom: unexpected markup in " + cur.id + ": " + line.slice(0, 80));
      // The transcription joins the author's note label to its first sentence.
      cur.paras.push("<p>" + inline(line.replace(/^(''Примечание автора\.'')(?=\S)/, "$1 ")) + "</p>");
    }
  }
  if (chapters.length !== 37 || chapters.some(ch => !ch.paras.length)) {
    throw new Error("tom: expected nonempty preface, 35 chapters and conclusion, got " + chapters.length + " sections");
  }
  if (undecided.size) console.warn("tom: unresolved pre-reform forms:", [...undecided].sort().join(", "));
  return chapters;
}

// Flatland (Abbott, 1884, 2nd ed.), Project Gutenberg #201 plain text. Ids f-0 (title page,
// dedication and the editor's preface) and f-1..f-22. The parser expects this exact edition and
// throws on anything it does not account for. Prose paragraphs are hard-wrapped, so their lines are
// joined; everything indented is a layout the parser knows (title box, dedication, quotation,
// contents, figure stand-ins, end box) or an error. Each "[Illustration N]" marker is followed by a
// transcriber's "[ASCII approximation follows]" and a drawing in characters: the author's own figure
// (from the HTML edition) takes its place, right after the paragraph before the marker.
const FLAT_FIGS = 10;
const sha = lines => crypto.createHash("sha256").update(lines.join("\n")).digest("hex").slice(0, 16);
// The pinned text's layouts the parser drops or replaces, by hash: a change in any of them (a line
// of prose slipped into a drawing, say) fails the build instead of being dropped with it.
const FLAT_PINNED = {
  title: "33bb375d321cf5a9", dedication: "5a1593a45b104065", centred: ["472753886975437a"], contents: "2bb85e2f843c6731", words: "fed590b9715bf12d:34159", end: "b44c3bc11754b0ec",
  standIns: ["2dde36e95d8a31b8", "00795f3967b1c84a", "fae362e594e5f730", "f75f0ded1d43d397", "fbdcdc15b93d2376", "7e7595743d42f32c", "004f501529840496", "acff4da9e986da01", "0a288d0ea03ae122", "dc03c50007203934"],
  // Paragraphs per page (f-0..f-22), centered blocks included, so lost or added text fails too.
  paras: [9, 9, 7, 14, 18, 12, 20, 8, 7, 12, 14, 9, 16, 16, 25, 18, 73, 12, 19, 38, 14, 8, 15],
};
function figure(img, caption) {
  return '<div class="artmk"></div><div class="art"><img class="pic" data-d="/img/' + img + '" alt="">' +
    (caption ? '<p class="cap">' + esc(caption) + "</p>" : "") + "</div>";
}
function parseFlatland(text) {
  const fail = msg => { throw new Error("flatland: " + msg); };
  const all = text.replace(/^﻿/, "").replace(/\r\n/g, "\n").split("\n");
  // The markers are exact lines, each exactly once.
  const marker = w => "*** " + w + " OF THE PROJECT GUTENBERG EBOOK FLATLAND: A ROMANCE OF MANY DIMENSIONS ***";
  const startAt = all.indexOf(marker("START")), endAt = all.indexOf(marker("END"));
  if (startAt < 0) fail("no START marker");
  if (endAt < 0) fail("no END marker");
  if (all.lastIndexOf(marker("START")) !== startAt) fail("more than one START marker");
  if (all.lastIndexOf(marker("END")) !== endAt) fail("more than one END marker");
  if (endAt < startAt) fail("END marker before START marker");
  const lines = all.slice(startAt + 1, endAt);
  // The pinned text is printable ASCII: a tab or any other character is a surprise.
  lines.forEach((l, k) => { if (!/^[\x20-\x7e]*$/.test(l)) fail("unexpected character in line " + (startAt + 2 + k)); });
  // Lines whose words do not reach the pages (layouts replaced by figures, the source's contents).
  const dropped = new Set();
  const drop = (from, to) => { for (let k = from; k < to; k++) dropped.add(k); };
  const words = s => s.toLowerCase().match(/[\p{L}\p{N}]+/gu) || [];
  const prose = s => esc(s.replace(/--/g, "—").replace(/ {2,}/g, " "));
  // A paragraph: its lines joined. Square brackets only enclose the author's notes, "[Note: ...]",
  // which may run over several paragraphs but not past the end of a section.
  let inNote = false;
  const para = (b, where) => {
    const t = b.join(" ");
    const h = b.find(l => /^(Section \d|PART [IVX]+:)/.test(l));
    if (h) fail("unexpected heading inside a paragraph in " + where + ": " + h.slice(0, 60));
    for (const m of t.matchAll(/\[(Note: )?|\]/g)) {
      if (m[0] === "]" ? !inNote : inNote || !m[1]) fail("unexpected bracket in " + where + ": " + t.slice(Math.max(0, m.index - 30), m.index + 30));
      inNote = m[0] !== "]";
    }
    return "<p>" + prose(t) + "</p>";
  };
  const noteClosed = where => { if (inNote) fail("unclosed [Note: in " + where); };
  // A line outside the paragraphs (title page, part headings) has no notes, so no bracket at all.
  const noBrackets = (l, where) => {
    const k = l.search(/[[\]]/);
    if (k >= 0) fail("unexpected bracket in " + where + ": " + l.slice(Math.max(0, k - 30), k + 30));
    return l;
  };
  const indented = l => /^ /.test(l);
  const titleCase = s => s.toLowerCase().replace(/\b[a-z]/g, c => c.toUpperCase());
  const PARTS = ["I", "II"];

  // Split into blocks of non-blank lines; an indented block may contain blank lines only where
  // the caller asks (figure stand-ins and boxes are read line by line below).
  let i = 0;
  const skipBlank = () => { while (i < lines.length && lines[i] === "") i++; };
  const block = () => { const b = []; while (i < lines.length && lines[i] !== "") b.push(lines[i++]); return b; };
  const expect = (re, what) => { skipBlank(); if (!re.test(lines[i] || "")) fail("expected " + what + ", got: " + (lines[i] || "").slice(0, 60)); return lines[i++]; };
  const box = () => {                                      // a 65-wide character box, kept only as text lines
    const edge = /^ {2}-{65}$/;
    if (!edge.test(lines[i] || "")) fail("expected a box at: " + (lines[i] || "").slice(0, 60));
    const inner = [];
    for (i++; i < lines.length && !edge.test(lines[i]); i++) {
      if (!/^ {2}\|.{63}\|$/.test(lines[i])) fail("unexpected line in a box: " + lines[i].slice(0, 60));
      inner.push(lines[i].slice(3, -1).trim());
    }
    if (i >= lines.length) fail("unclosed box");
    i++;
    return inner;
  };
  // FLATLAND_PIN_DEBUG=1 prints the values FLAT_PINNED expects (for a deliberate re-pin); it checks nothing less.
  const DEBUG = process.env.FLATLAND_PIN_DEBUG ? (k, v) => console.error("PIN", k, JSON.stringify(v)) : () => {};

  // Title page.
  const pre = [];
  expect(/^Flatland: {2}A Romance of Many Dimensions$/, "the title");
  pre.push('<p class="c">Flatland: A Romance of Many Dimensions</p>');
  pre.push('<p class="c">' + prose(noBrackets(expect(/^Edwin A\. Abbott \(1838-1926\. /, "the author line"), "the author line")) + "</p>");
  skipBlank();
  const titleStart = i;
  const title = box();
  DEBUG("title", sha(lines.slice(titleStart, i)));
  if (sha(lines.slice(titleStart, i)) !== FLAT_PINNED.title) fail("unexpected title box");
  drop(titleStart, i - 2); drop(i - 1, i);                // all but its last line, which is kept as text
  // The drawn title page has the first quotation but not the last.
  pre.push(figure("fl-intro.png", ""), '<p class="c"><i>' + esc(title[title.length - 1]) + "</i></p>");
  pre.push('<p class="c">' + prose(noBrackets(expect(/^With Illustrations by the Author, A SQUARE/, "the illustrations line"), "the illustrations line")) + "</p>");
  skipBlank();
  const dedication = block();
  DEBUG("dedication", sha(dedication));
  if (sha(dedication) !== FLAT_PINNED.dedication) fail("unexpected dedication");
  pre.push('<p class="c">' + dedication.map(l => esc(l.trim())).join("<br>") + "</p>");
  skipBlank();
  if (lines[i] !== "Preface to the Second and Revised Edition, 1884.") fail("no preface");
  i++;
  expect(/^By the Editor$/, "the preface byline");
  const preface = { id: "f-0", part: 0, toc: "Preface", label: "Preface", doc: "Preface",
    head: pre.join("\n") + "\n<h2>Preface to the Second and Revised Edition, 1884</h2>\n<p class=\"c\">By the Editor</p>", paras: [] };
  for (skipBlank(); i < lines.length && lines[i] !== "CONTENTS:"; skipBlank()) {
    const b = block();
    if (b.every(indented)) {
      DEBUG("centred", sha(b));
      if (!FLAT_PINNED.centred.includes(sha(b))) fail("unexpected centred block in the preface: " + b[0].trim().slice(0, 60));
      para(b, "the preface");                             // the same bracket and heading checks
      preface.paras.push('<p class="c">' + b.map(l => esc(l.trim())).join("<br>") + "</p>");
    }
    else if (b.some(indented)) fail("unexpected indented line in the preface: " + b.find(indented).slice(0, 60));
    else preface.paras.push(para(b, "the preface"));
  }
  noteClosed("the preface");
  if (i >= lines.length) fail("no contents");
  const contentsStart = i;
  i++;

  // Contents: read for a cross-check of the section titles, not shown (f-index is built instead).
  const contents = [];
  for (;;) {
    skipBlank();
    const l = lines[i];
    if (l === undefined) fail("unterminated contents");
    let m;
    if ((m = l.match(/^ {9}(\S.*)$/)) && contents.length) contents[contents.length - 1].title += " " + m[1];
    else if (contents.length === 22) break;
    else if ((m = l.match(/^ {2,3}(\d+)\. {2}(\S.*)$/))) {
      if (+m[1] !== contents.length + 1) fail("contents entry " + (contents.length + 1) + " is out of order: " + l.trim().slice(0, 60));
      contents.push({ n: +m[1], title: m[2] });
    }
    else if (!/^PART [IVX]+: {2}/.test(l) && l !== "Section") fail("unexpected contents line: " + l.slice(0, 60));
    i++;
  }
  // The contents list is checked line for line; its titles also have to match the headings below.
  let contentsEnd = i; while (lines[contentsEnd - 1] === "") contentsEnd--;
  DEBUG("contents", sha(lines.slice(contentsStart, contentsEnd)));
  if (sha(lines.slice(contentsStart, contentsEnd)) !== FLAT_PINNED.contents) fail("unexpected contents");
  drop(contentsStart, contentsEnd);

  // The parts and their sections.
  const chapters = [preface];
  let part = 0, partName = "", partHead = "", cur = null, figs = 0, endSeen = false;
  while (true) {
    skipBlank();
    if (i >= lines.length) break;
    const l = lines[i];
    let m;
    if ((m = l.match(/^PART ([IVX]+): {2}(\S.*)$/))) {
      if (m[1] !== PARTS[part]) fail("unexpected " + l);
      part++;
      noBrackets(m[2], "the heading of part " + m[1]);
      partName = "Part " + m[1] + ": " + titleCase(m[2]);
      i++;
      skipBlank();
      const motto = block();
      if (motto.length !== 1 || !/^".*"$/.test(motto[0])) fail("expected the motto of part " + m[1]);
      para(motto, "the motto of part " + m[1]);            // the same bracket and heading checks
      partHead = "<h3>" + esc(partName) + "</h3>\n<p class=\"c\"><i>" + esc(motto[0]) + "</i></p>\n";
      continue;
    }
    if (/^Section\b/.test(l)) {
      m = l.match(/^Section (\d+)\. {2}(\S.*)$/);
      if (!m) fail("unexpected heading: " + l.slice(0, 60));
      const n = chapters.length;
      if (+m[1] !== n) fail("expected section " + n + ", got " + m[1]);
      if (cur && !cur.paras.length) fail("section " + cur.n + " is empty");
      if (cur) noteClosed("section " + cur.n);
      if (part !== (n <= 12 ? 1 : 2)) fail("section " + n + " is in the wrong part");
      let t = m[2];
      for (i++; i < lines.length && /^ +\S/.test(lines[i]); i++) t += " " + lines[i].trim();
      const c = contents.find(x => x.n === n);
      if (!c || c.title !== t) fail("contents entry " + n + " does not match its heading: " + t);
      cur = { id: "f-" + n, n, part, partName,
        title: "Section " + n + ". " + t, toc: n + ". " + t, label: "Section " + n, doc: String(n), paras: [] };
      cur.head = partHead + "<h2>" + esc(cur.title) + "</h2>";
      partHead = "";
      chapters.push(cur);
      continue;
    }
    if (!cur) fail("text before section 1: " + l.slice(0, 60));
    if ((m = l.match(/^\[Illustration (\d+)\]$/))) {
      if (+m[1] !== figs + 1) fail("expected illustration " + (figs + 1) + ", got " + m[1]);
      figs++;
      i++;
      skipBlank();
      if (lines[i] !== "[ASCII approximation follows]") fail("illustration " + figs + " is not followed by its ASCII approximation");
      const asciiAt = i;
      i++;
      skipBlank();
      const standIn = i - 1;
      if (/^\[[^\]]*\]$/.test(lines[i]) && !/^\[Illustration/.test(lines[i])) i++;      // a transcriber's note on the stand-in
      let art = 0;
      for (; i < lines.length && (lines[i] === "" || indented(lines[i])); i++) if (lines[i]) art++;
      if (!art) fail("illustration " + figs + " has no ASCII approximation");
      let last = i; while (lines[last - 1] === "") last--;
      DEBUG("standIn" + figs, sha(lines.slice(standIn, last)));
      if (figs <= FLAT_FIGS && sha(lines.slice(standIn, last)) !== FLAT_PINNED.standIns[figs - 1]) {
        fail("illustration " + figs + ": the ASCII approximation is not the pinned one");
      }
      drop(asciiAt, last);
      if (!cur.paras.length) fail("illustration " + figs + " has no paragraph before it");
      if (figs > FLAT_FIGS) continue;                                                  // counted, reported below
      cur.paras[cur.paras.length - 1] += "\n" + figure("fl-" + String(figs).padStart(2, "0") + ".png", "Illustration " + figs);
      continue;
    }
    if (/^ +THE END of FLATLAND$/.test(l)) {
      if (cur.n !== 22) fail("the end in section " + cur.n);
      const endLine = i;
      i++;
      const endStart = i;
      box();
      DEBUG("end", sha(lines.slice(endStart, i)));
      if (sha(lines.slice(endStart, i)) !== FLAT_PINNED.end) fail("unexpected end box");
      endSeen = true;
      drop(endLine, i);
      skipBlank();
      if (i < lines.length) fail("text after the end: " + lines[i].slice(0, 60));
      cur.paras[cur.paras.length - 1] += "\n" + figure("fl-end.png", "");
      continue;
    }
    const b = block();
    if (b.some(indented)) fail("unexpected indented line in section " + cur.n + ": " + b.find(indented).slice(0, 60));
    if (b[0] === "[ASCII approximation follows]") fail("an ASCII approximation without its [Illustration] marker in section " + cur.n);
    cur.paras.push(para(b, "section " + cur.n));
  }
  if (cur && !cur.paras.length) fail("section " + cur.n + " is empty");
  if (cur) noteClosed("section " + cur.n);
  if (chapters.length !== 23) fail("expected 22 sections, got " + (chapters.length - 1));
  if (figs !== FLAT_FIGS) fail("expected " + FLAT_FIGS + " illustrations, got " + figs);
  if (contents.length !== 22) fail("expected 22 contents entries, got " + contents.length);
  if (!endSeen) fail("no end box");
  DEBUG("paras", chapters.map(c => c.paras.length));
  chapters.forEach((c, k) => {
    if (c.paras.length !== FLAT_PINNED.paras[k]) fail((k ? "section " + k : "the preface") + ": expected " + FLAT_PINNED.paras[k] + " paragraphs, got " + c.paras.length);
  });

  // Conservation: the words of the pages, in order, are exactly the words of the text between the
  // markers, less the dropped layouts. Whatever a check above missed, no word is lost or added.
  const fromSource = lines.flatMap((l, k) => dropped.has(k) ? [] : words(l));
  const onPages = chapters.flatMap(c => words([c.head, ...c.paras].join("\n")
    .replace(/<[^>]*>/g, " ").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&")));
  const at = fromSource.findIndex((w, k) => w !== onPages[k]);
  if (at >= 0 || fromSource.length !== onPages.length) {
    const k = at >= 0 ? at : Math.min(fromSource.length, onPages.length);
    fail("the pages do not carry the text word for word, at word " + k + ": source \"" + fromSource.slice(k, k + 8).join(" ") +
      "\", pages \"" + onPages.slice(k, k + 8).join(" ") + "\"");
  }
  // And those words are the pinned ones: any edit to the text fails here, if nothing earlier.
  DEBUG("words", sha(fromSource) + ":" + fromSource.length);
  if (sha(fromSource) + ":" + fromSource.length !== FLAT_PINNED.words) fail("the text is not the pinned one (" + fromSource.length + " words)");
  return chapters;
}

// The figures named in the text, copied from the HTML edition's images/ into out/img and served from there.
const FLAT_FIG_FILES = [...Array.from({ length: FLAT_FIGS }, (_, k) => {
  const n = String(k + 1).padStart(2, "0");
  return ["fl-" + n + ".png", "ill_0" + n + ".png"];
}), ["fl-intro.png", "ill_intro.png"], ["fl-end.png", "ill_ending.png"]];

const books = [
  {
    slug: "kapitan", key: "k", toc: "index", def: "2-8", posFile: "position.json",
    chRe: "^[12]-[0-9]{1,2}$", short: "Капитан",
    title: "Пятнадцатилетний капитан", by: "Жюль Верн · перевод И. Петрова, 1934",
    chapters: parseKapitan(fs.readFileSync(kapitanPath, "utf8")),
  },
  {
    slug: "dochka", key: "kd", toc: "d-index", def: "d-1", posFile: "position-dochka.json",
    chRe: "^d-[0-9]{1,2}$", short: "Дочка",
    title: "Капитанская дочка", by: "Александр Пушкин · 1836",
    chapters: parseDochka(fs.readFileSync(dochkaPath, "utf8")),
  },
  {
    slug: "tomsawyer", key: "kt", toc: "t-index", def: "t-0", posFile: "position-tomsawyer.json",
    chRe: "^t-[0-9]{1,2}$", short: "Том Сойер", anchorOrLater: true,
    title: "Приключения Тома Сойера", by: "Марк Твен · перевод М. Энгельгардта, 1911",
    chapters: parseTom(fs.readFileSync(tomPath, "utf8")),
  },
  {
    slug: "flatland", key: "kf", toc: "f-index", def: "f-0", posFile: "position-flatland.json",
    chRe: "^f-[0-9]{1,2}$", short: "Flatland", lang: "en", figs: FLAT_FIG_FILES,
    title: "Flatland: A Romance of Many Dimensions", by: "Edwin A. Abbott · 1884",
    chapters: parseFlatland(fs.readFileSync(flatlandPath, "utf8")),
  },
];

// Put each picture after its anchor paragraph. Anchors are matched on plain text, ignoring
// spacing, ё/е and the source's '' italics marks.
const IMG_RE = /^[a-z0-9-]{1,32}\.jpg$/;
// Text for matching only (never output): tags and any stray angle bracket dropped, entities left as is.
const plain = h => {
  let t = "", inTag = false;
  for (const ch of h) {
    if (ch === "<") inTag = true;
    else if (ch === ">") inTag = false;
    else if (!inTag) t += ch;
  }
  return t;
};
const norm = t => t.replace(/''/g, "").replace(/ё/g, "е").replace(/\s+/g, " ").trim();
for (const bk of books) {
  const spec = PICS[bk.slug] || { pictures: [] };
  bk.cover = spec.cover || "";
  if (bk.cover && !IMG_RE.test(bk.cover)) throw new Error(bk.slug + ": bad cover " + bk.cover);
  bk.imgs = new Set(bk.cover ? [bk.cover] : []);
  const orig = new Map(); // anchors match the text as parsed, not text with pictures already appended
  for (const pic of spec.pictures) {
    if (!IMG_RE.test(pic.img)) throw new Error(bk.slug + ": bad image name " + pic.img);
    const c = bk.chapters.find(x => x.id === pic.chapter);
    if (!c) throw new Error(bk.slug + ": no chapter " + pic.chapter + " for " + pic.img);
    const a = norm(pic.anchor);
    if (!a) throw new Error(bk.slug + ": empty anchor for " + pic.img);
    if (!orig.has(c)) orig.set(c, c.paras.map(h => norm(plain(h))));
    const hits = orig.get(c).map((t, i) => i).filter(i => orig.get(c)[i].endsWith(a));
    // A short anchor (a one-line reply) can repeat in a chapter: `nth` picks the occurrence.
    const { nth } = pic;
    if (nth !== undefined && (!Number.isInteger(nth) || nth < 0 || nth >= hits.length)) {
      throw new Error(`${bk.slug} ${pic.chapter} ${pic.img}: invalid nth ${JSON.stringify(nth)}. ` +
        `Expected a zero-based integer below the anchor match count (${hits.length}).`);
    }
    if (nth === undefined && hits.length !== 1) {
      throw new Error(bk.slug + " " + pic.chapter + " " + pic.img + ": anchor matches " + hits.length + " paragraphs");
    }
    const anchor = hits[nth ?? 0];
    let at = anchor;
    if (bk.anchorOrLater) {
      if (!Number.isInteger(pic.after) || pic.after < 1 || pic.after > c.paras.length) {
        throw new Error(bk.slug + " " + pic.img + ": invalid placement paragraph");
      }
      at = pic.after - 1;
      if (at < anchor) throw new Error(bk.slug + " " + pic.img + ": placement precedes its anchor");
    }
    c.paras[at] += '\n<div class="artmk"></div><div class="art"><img class="pic" data-d="/img/' + pic.img + '" alt="">' +
      '<p class="cap">' + esc(pic.caption) + '</p><p class="src">' + esc(pic.credit) + "</p></div>";
    bk.imgs.add(pic.img);
  }
}

// A book with its own figures (Flatland) never floats one away from its marker: the figure
// follows its paragraph, at the latest at the top of the next page.
// Every value goes in through a callback: a string replacement would expand "$&", "$'" and the
// like in the text.
const fill = (o) => tpl
  .replace("%%LANG%%", () => o.lang ? ' lang="' + o.lang + '"' : "")
  .replace("%%DOCTITLE%%", () => o.doctitle).replace("%%ID%%", () => o.id).replace(/%%KEY%%/g, () => o.key)
  .replace("%%ART_BACKTRACK%%", () => o.anchorOrLater || o.figs ? 1 : 4)
  .replace("%%ART_FORWARD%%", () => o.figs ? 0 : 4)
  .replace("%%TOC%%", () => o.toc)
  .replace("%%PREV%%", () => o.prev).replace("%%NEXT%%", () => o.next)
  .replace("%%ISCH%%", () => o.isCh ? "true" : "false").replace("%%BODY%%", () => o.body);

// A PNG a decoder will draw: the signature, then whole chunks (length, type, data, CRC), each
// with a correct CRC: one IHDR of 13 bytes, first, with a valid non-interlaced format; a PLTE
// before the image data of an indexed image; the IDAT chunks in one unbroken run, whose zlib
// stream inflates to exactly the size IHDR implies, every row with filter type 0-4; an empty IEND that ends the
// file (no IDAT at all fails the inflate). Each rule is its own line, and test.js has a
// figure that only that line refuses.
// colour type -> [samples per pixel, allowed bit depths]
const PNG_BITS = { 0: [1, [1, 2, 4, 8, 16]], 2: [3, [8, 16]], 3: [1, [1, 2, 4, 8]], 4: [2, [8, 16]], 6: [4, [8, 16]] };
function isPng(b) {
  if (b.length < 8 || !b.subarray(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]))) return false;
  let at = 8, n = 0, ihdr = null, idatRun = 0, plte = false;               // idatRun: 0 before, 1 inside, 2 after the IDAT run
  const idat = [];
  while (at + 12 <= b.length) {
    const len = b.readUInt32BE(at), type = b.toString("latin1", at + 4, at + 8);
    if (at + 12 + len > b.length) return false;              // PNG-GUARD chunk-fits
    const data = b.subarray(at + 8, at + 8 + len);
    if (zlib.crc32(b.subarray(at + 4, at + 8 + len)) !== b.readUInt32BE(at + 8 + len)) return false; // PNG-GUARD crc
    if (n === 0 && type !== "IHDR") return false;              // PNG-GUARD ihdr-first
    if (type === "IHDR" && len !== 13) return false;           // PNG-GUARD ihdr-13
    if (type === "IHDR" && ihdr) return false;                 // PNG-GUARD one-ihdr
    if (type === "IHDR") {
      ihdr = { w: data.readUInt32BE(0), h: data.readUInt32BE(4), depth: data[8], colour: data[9] };
      const f = PNG_BITS[ihdr.colour];
      if (!ihdr.w || !ihdr.h || !f || !f[1].includes(ihdr.depth) || data[10] || data[11] || data[12]) return false; // PNG-GUARD ihdr-format
      ihdr.bits = f ? f[0] * ihdr.depth : 0;
    }
    if (type === "IDAT" && idatRun === 2) return false;        // PNG-GUARD idat-run
    if (type === "PLTE") plte = true;
    if (type === "IDAT" && ihdr.colour === 3 && !plte) return false; // PNG-GUARD plte
    if (type === "IDAT") { idatRun = 1; idat.push(data); } else if (idatRun === 1) idatRun = 2;
    at += 12 + len;
    n++;
    if (type === "IEND") {
      if (len !== 0) return false;                             // PNG-GUARD iend-empty
      if (at !== b.length) return false;                       // PNG-GUARD iend-last
      let raw = null;
      try { raw = zlib.inflateSync(Buffer.concat(idat)); } catch (e) { /* refused on the next line */ }
      if (raw === null) return false;                          // PNG-GUARD inflate
      const row = 1 + Math.ceil(ihdr.w * ihdr.bits / 8);
      if (raw.length !== ihdr.h * row) return false;           // PNG-GUARD data-length
      for (let y = 0; y < ihdr.h; y++) if (raw[y * row] > 4) return false; // PNG-GUARD filter
      return true;
    }
  }
  return false;
}

fs.mkdirSync(path.join(out, "book"), { recursive: true });
for (const bk of books) {
  for (const [name, src] of bk.figs || []) {
    const png = fs.readFileSync(path.join(flatlandImgs, src));
    if (!isPng(png)) throw new Error(bk.slug + ": " + src + " is not a PNG");
    fs.mkdirSync(path.join(out, "img"), { recursive: true });
    fs.writeFileSync(path.join(out, "img", name), png);
  }
  const chs = bk.chapters;
  chs.forEach((c, i) => {
    fs.writeFileSync(path.join(out, "book", c.id + ".html"), fill({
      doctitle: bk.short + " · " + c.doc, id: c.id, key: bk.key, toc: bk.toc, isCh: true,
      body: c.head + "\n" + c.paras.join("\n"), anchorOrLater: bk.anchorOrLater, lang: bk.lang, figs: bk.figs,
      prev: i > 0 ? chs[i - 1].id : "", next: i < chs.length - 1 ? chs[i + 1].id : "",
    }));
  });

  // contents
  let toc = '<p><a href="/">&larr; Все книги</a></p>\n<h2>' + bk.title + "</h2>\n<h3>" + bk.by + "</h3>\n<ul>\n";
  let lastPart = 0;
  for (const c of chs) {
    if (c.part && c.part !== lastPart) { toc += '<li class="part">' + esc(c.partName) + "</li>\n"; lastPart = c.part; }
    toc += '<li id="c-' + c.id + '"><a href="/r/' + c.id + '">' + esc(c.toc) + "</a></li>\n";
  }
  toc += "</ul>";
  fs.writeFileSync(path.join(out, "book", bk.toc + ".html"),
    fill({ doctitle: bk.short + " · содержание", id: bk.toc, key: bk.key, toc: bk.toc, isCh: false, body: toc, prev: "", next: "", anchorOrLater: bk.anchorOrLater, lang: bk.lang, figs: bk.figs }));

  // /b/<slug> -> resume: this browser's position first, else the server's copy (embedded at serve time),
  // else the book's default chapter.
  fs.writeFileSync(path.join(out, "b-" + bk.slug + ".html"),
    '<!DOCTYPE html><html><head><meta charset="utf-8"><title>' + bk.short + "</title>" +
    "<style>body{background:#000;color:#fff;font:24px Georgia,serif;margin:40px}a{color:#fff}</style></head>" +
    '<body><p><a href="/r/' + bk.def + '">' + bk.title + " — читать</a></p>" +
    '<script>(function(){var S=/*SRVPOS*/null,c=null;try{c=localStorage.getItem("' + bk.key + '_ch")}catch(e){}' +
    "if(c&&/" + bk.chRe + '/.test(c))location.replace("/r/"+c);' +
    'else if(S&&S.ch)location.replace("/r/"+S.ch+"#f="+S.f);' +
    'else location.replace("/r/' + bk.def + '");})();</script></body></html>');
}

// "/" -> the shelf. Each book shows where it was left off: this browser first, else the server copy.
const labels = {};
for (const bk of books) for (const c of bk.chapters) labels[c.id] = c.label;
let shelf = '<!DOCTYPE html><html><head><meta charset="utf-8"><title>Книги</title>' +
  "<style>body{background:#000;color:#fff;font:26px Georgia,serif;margin:40px}" +
  "body.day{background:#fff;color:#000}a{color:inherit}h1{font-size:1.1em;margin:0 0 1em 0}" +
  "div.b{border:2px solid;padding:16px 20px;margin:0 0 28px 0}div.b a{text-decoration:none;display:block}" +
  "div.b span{display:block;font-size:0.75em;margin-top:6px}div.b i{display:block;font-size:0.75em;margin-top:8px}" +
  "div.b img{float:left;width:150px;margin:0 20px 0 0}div.b:after{content:'';display:block;clear:both}</style></head>" +
  "<body><h1>Книги</h1>\n";
for (const bk of books) {
  shelf += '<div class="b"><a href="/b/' + bk.slug + '">' + (bk.cover ? '<img src="/img/' + bk.cover + '" alt="">' : "") +
    bk.title + "<span>" + bk.by + "</span>" +
    '<i id="at-' + bk.slug + '"></i></a></div>\n';
}
shelf += "<script>(function(){var L=" + JSON.stringify(labels) + ",B=[";
shelf += books.map(bk => '["' + bk.slug + '","' + bk.key + '",/*SRVPOS:' + bk.slug + "*/null]").join(",");
shelf += "];function ls(k){try{return localStorage.getItem(k)}catch(e){return null}}" +
  'if(ls("k_night")==="0")document.body.className="day";' +
  "for(var i=0;i<B.length;i++){var c=ls(B[i][1]+\"_ch\"),f=parseFloat(ls(B[i][1]+\"_frac\")||\"\"),S=B[i][2];" +
  "if(!(c&&L[c])&&S&&L[S.ch]){c=S.ch;f=S.f}" +
  "if(c&&L[c])document.getElementById(\"at-\"+B[i][0]).innerHTML=\"&#9656; читаете: \"+L[c]+(f>=0&&f<=1?\", \"+Math.round(f*100)+\"%\":\"\")}" +
  "})();</script></body></html>";
fs.writeFileSync(path.join(out, "shelf.html"), shelf);

// "/fonts" -> one paragraph in the reader's present font and in two candidates, at the reader's
// default size and line height. The page scrolls, unlike a chapter, and nothing links to it.
// The line under a candidate says whether its font loaded; until the script has measured that,
// it says that it could not be checked. For the check each file is also a family of its own, named
// after the file: in a shared family the browser would slant the regular font for a missing italic
// one, and that would pass for it. ES5 only, as in page.tpl.html.
const FONT_FILES = ["literata-regular.ttf", "literata-italic.ttf", "literata-ofl.txt", "bitter-regular.ttf", "bitter-italic.ttf", "bitter-ofl.txt"];
const FONT_SAMPLE = "<p>Делать было нечего.";
const sample = books.find(b => b.slug === "dochka").chapters.flatMap(c => c.paras).filter(h => h.startsWith(FONT_SAMPLE));
if (sample.length !== 1) throw new Error("fonts: the sample paragraph matches " + sample.length + " times");
const face = (name, file, style) => '@font-face { font-family: "' + name + '"; font-style: ' + style +
  "; font-weight: normal; src: url(/font/" + file + ') format("truetype"); }\n';
const candidate = (letter, id, name) => "<h2>" + letter + ". " + name + "</h2>\n" +
  '<div class="s ' + letter.toLowerCase() + '">' + sample[0] + "</div>\n" +
  '<p class="st" id="st-' + id + '">Проверить, загрузился ли шрифт, не удалось.</p>\n';
fs.writeFileSync(path.join(out, "fonts.html"), '<!DOCTYPE html>\n<html><head><meta charset="utf-8">\n' +
  '<meta name="viewport" content="width=device-width, initial-scale=1">\n<title>Шрифты</title>\n<style>\n' +
  face("NV Literata", "literata-regular.ttf", "normal") + face("NV Literata", "literata-italic.ttf", "italic") +
  face("NV Bitter", "bitter-regular.ttf", "normal") + face("NV Bitter", "bitter-italic.ttf", "italic") +
  FONT_FILES.filter(f => f.endsWith(".ttf")).map(f => face(f.slice(0, -4), f, "normal")).join("") +
  `html, body { margin: 0; padding: 0; }
body { background: #fff; color: #000; font-family: Georgia, serif; padding: 0 22px 40px 22px; }
h1 { font: bold 26px sans-serif; margin: 18px 0 0 0; }
h2 { font: bold 22px sans-serif; margin: 28px 0 8px 0; padding-top: 10px; border-top: 2px solid #000; }
.s { font-size: 28px; line-height: 1.45; }
.s p { margin: 0; text-indent: 1.4em; }
.b { font-family: "NV Literata", Georgia, serif; }
.c { font-family: "NV Bitter", Georgia, serif; }
.st, .lic { font: 20px sans-serif; margin: 10px 0 0 0; }
.lic { margin-top: 36px; padding-top: 10px; border-top: 2px solid #000; }
.lic a { color: #000; }
</style></head>
<body>
<h1>Какой шрифт читать удобнее?</h1>
<h2>A. Как сейчас</h2>
<div class="s a">` + sample[0] + "</div>\n" + candidate("B", "literata", "Literata") + candidate("C", "bitter", "Bitter") +
  `<p class="lic">NV Literata: Copyright 2017 The Literata Project Authors, <a href="/font/literata-ofl.txt">SIL Open Font License 1.1</a>.
NV Bitter: Copyright 2011 The Bitter Project Authors, <a href="/font/bitter-ofl.txt">SIL Open Font License 1.1</a>.</p>
<script>
(function () {
  var d = document, F = [["st-literata", "literata"], ["st-bitter", "bitter"]], left = 30;
  var t = d.createElement("span");
  t.innerHTML = "Съешь же ещё этих мягких французских булок, да выпей чаю";
  t.style.position = "absolute"; t.style.left = "-9999px"; t.style.top = "0";
  t.style.whiteSpace = "nowrap"; t.style.fontSize = "60px";
  d.body.appendChild(t);
  function width(family) { t.style.fontFamily = family; return t.offsetWidth; }
  // A loaded font gives one width whatever stands behind it, and not the width of either fallback.
  function loaded(name) {
    var m = width('"' + name + '", monospace'), s = width('"' + name + '", sans-serif');
    return m === s && m !== width("monospace") && s !== width("sans-serif");
  }
  function check() {
    var i, r, k, text, wait = false;
    left--;
    for (i = 0; i < F.length; i++) {
      r = loaded(F[i][1] + "-regular"); k = loaded(F[i][1] + "-italic");
      if (r && k) text = "Шрифт загрузился: обычный и курсив.";
      else if (left > 0) { text = "Проверяем, загрузился ли шрифт…"; wait = true; }
      else if (r) text = "Загрузился только обычный шрифт, без курсива.";
      else if (k) text = "Загрузился только курсив, без обычного шрифта.";
      else text = "Шрифт не загрузился: выше показан запасной.";
      d.getElementById(F[i][0]).innerHTML = text;
    }
    if (wait) setTimeout(check, 1000); else d.body.removeChild(t);
  }
  check();
})();
</script></body></html>
`);
fs.mkdirSync(path.join(out, "font"), { recursive: true });
for (const f of FONT_FILES) fs.writeFileSync(path.join(out, "font", f), fs.readFileSync(path.join(fontsDir, f)));

// the server accepts /r/<id> and /pos only for these ids
fs.writeFileSync(path.join(out, "books.json"), JSON.stringify(books.map(bk => ({
  slug: bk.slug, toc: bk.toc, posFile: bk.posFile, ids: bk.chapters.map(c => c.id), imgs: [...bk.imgs].sort(),
  ...(bk.figs ? { figs: bk.figs.map(([name]) => name).sort() } : {}),
}))) + "\n");

for (const bk of books) {
  const chs = bk.chapters, total = chs.reduce((a, c) => a + c.paras.length, 0);
  console.log(bk.slug + ": chapters", chs.length, "paragraphs", total, "pictures", bk.imgs.size + (bk.figs || []).length,
    "| sizes KB min", Math.min(...chs.map(c => c.paras.join("").length)) / 1000 | 0,
    "max", Math.max(...chs.map(c => c.paras.join("").length)) / 1000 | 0);
}
