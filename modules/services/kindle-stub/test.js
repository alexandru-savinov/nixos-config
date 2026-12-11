const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const net = require("node:net");
const vm = require("node:vm");
const { spawn, spawnSync } = require("node:child_process");
const { test } = require("node:test");

const [build, tpl, kapitan, dochka, pictures, tom, flatland, figures, server] = process.argv.slice(2);

// editFlatland gets the Flatland text with LF line ends (the pinned file has a BOM and CRLF).
function fixture(t, editPictures, editText, editFlatland) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kindle-test-"));
  t.after(() => fs.rmSync(dir, { recursive: true }));
  const spec = JSON.parse(fs.readFileSync(pictures, "utf8"));
  if (editPictures) editPictures(spec);
  const pics = path.join(dir, "pictures.json");
  fs.writeFileSync(pics, JSON.stringify(spec));
  const text = path.join(dir, "tom.wiki");
  fs.writeFileSync(text, editText ? editText(fs.readFileSync(tom, "utf8")) : fs.readFileSync(tom));
  const flat = path.join(dir, "flatland.txt");
  fs.writeFileSync(flat, editFlatland ? editFlatland(fs.readFileSync(flatland, "utf8").replace(/\r\n/g, "\n")) : fs.readFileSync(flatland));
  const out = path.join(dir, "reader");
  const result = spawnSync(process.execPath, [build, tpl, out, kapitan, dochka, pics, text, flat, figures], { encoding: "utf8" });
  return { out, result };
}

test("Russian spelling reform and uncertain grammatical forms", () => {
  const { modernizeRussian } = require(path.resolve(build));
  const undecided = new Set();
  assert.equal(
    modernizeRussian("Бѣлый хлѣбъ, міръ, ариѳметика, сѵнодъ, подъѣздъ, стараго, синяго, добрыя, синія, исторія, изправить, разсказъ, безполезный, возпитать, чрезполосица, чрезвычайно, онаго, онѣ, ея, однѣми, Живаго, невѣдомыя, станція, низкій, низко, низшій, возчикъ, возка, благо.", undecided),
    "Белый хлеб, мир, арифметика, синод, подъезд, старого, синего, добрые, синие, история, исправить, рассказ, бесполезный, воспитать, чересполосица, чрезвычайно, оного, они, её, одними, Живаго, неведомыя, станция, низкий, низко, низший, возчик, возка, благо.",
  );
  assert.deepEqual([...undecided], ["невѣдомыя"]);
  assert.equal(modernizeRussian("Живаго, станция, разсказ. кленетца.", new Set()), "Живаго, станция, разсказ. кленетца.");
});

test("a picture's nth cannot be the string 'length'", t => {
  const { result } = fixture(t, spec => { spec.tomsawyer.pictures[0].nth = "length"; });
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /invalid nth "length".*zero-based integer/);
});

test("a picture's nth cannot exceed the range of anchor matches", t => {
  const nth = Number.MAX_SAFE_INTEGER;
  const { result } = fixture(t, spec => { spec.tomsawyer.pictures[0].nth = nth; });
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /invalid nth 9007199254740991.*zero-based integer/);
});

test("Tom Sawyer accepts a later placement but rejects one before the matched anchor", t => {
  const paragraphs = ["Opening paragraph.", "The plate's anchor.", "Later paragraph."];
  const anchor = "The plate's anchor.";
  const editText = text => text.replace(/^(=== Предисловие автора ===\n)[\s\S]*?(?=^=== Глава I )/m,
    "$1" + paragraphs.join("\n\n") + "\n\n");
  const editPictures = spec => {
    const plate = spec.tomsawyer.pictures[0];
    Object.assign(plate, { chapter: "t-0", anchor, nth: 0, after: paragraphs.length });
    return plate;
  };
  const valid = fixture(t, editPictures, editText).result;
  assert.equal(valid.status, 0, valid.stderr);

  const { result } = fixture(t, spec => {
    const plate = editPictures(spec);
    // The anchor's zero-based index is the previous paragraph's one-based number.
    plate.after = paragraphs.findIndex(paragraph => paragraph.endsWith(anchor));
  }, editText);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /placement precedes its anchor/);
});

test("Tom Sawyer needs every chapter in source order", t => {
  const { result } = fixture(t, null, text => text.replace("=== Глава XVI <", "=== Глава XVII <"));
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /expected chapter XVI/);
});

test("pre-reform spelling in excluded notes does not change the book", t => {
  const { out, result } = fixture(t, null, text => text
    .replace("Ответа не\u00a0было.", "Разсказ.")
    .replace("Первая публикация перевода:", "Первая публикація перевода:"));
  assert.equal(result.status, 0, result.stderr);
  const chapter = fs.readFileSync(path.join(out, "book", "t-1.html"), "utf8");
  assert.match(chapter, /<p>Разсказ\.<\/p>/);
});

test("shelf, complete Tom Sawyer text, and offline pages", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const books = JSON.parse(fs.readFileSync(path.join(out, "books.json")));
  assert.deepEqual(books.map(book => book.slug), ["kapitan", "dochka", "tomsawyer", "flatland"]);
  const tomBook = books[2];
  assert.deepEqual(tomBook.ids, ["t-0", ...Array.from({ length: 36 }, (_, index) => "t-" + (index + 1))]);
  assert.ok(tomBook.imgs.length >= 15 && tomBook.imgs.length <= 20);
  const shelf = fs.readFileSync(path.join(out, "shelf.html"), "utf8");
  assert.equal((shelf.match(/href="\/b\//g) || []).length, 4);
  assert.ok(shelf.includes("Приключения Тома Сойера"));
  const authorNote = fs.readFileSync(path.join(out, "book", "t-21.html"), "utf8");
  assert.match(authorNote, /<i>Примечание автора\.<\/i> Приведенные выше/);
  for (const file of [...fs.readdirSync(out).filter(f => f.endsWith(".html")),
    ...fs.readdirSync(path.join(out, "book")).map(f => path.join("book", f))]) {
    const html = fs.readFileSync(path.join(out, file), "utf8");
    assert.doesNotMatch(html, /(?:href|src|data-d)=["'](?:https?:)?\/\//i, file);
    if (/\/t-|^b-tomsawyer|^shelf/.test(file)) assert.doesNotMatch(html, /https?:\/\//i, file);
  }
});

// Run a generated page's picture layout (placeArt) on a fake column: the earlier paragraph
// ends at a page boundary, the anchor starts the next page and the following paragraph is a
// better fit than the anchor. Returns the column's children after two layouts.
function layoutAfterAnchor(html) {
  const source = html.slice(html.indexOf("  function nextEl("), html.indexOf("  // Memory:"));
  const children = [];
  function element(tagName, className, top) {
    return {
      tagName, className, nodeType: 1, style: {},
      get nextSibling() { return children[children.indexOf(this) + 1]; },
      get previousSibling() { return children[children.indexOf(this) - 1]; },
      getBoundingClientRect() {
        return { top: top ?? this.previousSibling.getBoundingClientRect().top };
      },
      getElementsByTagName: () => [],
    };
  }
  const earlier = element("P", "", 0);
  const anchor = element("P", "", 15);
  const marker = element("DIV", "artmk");
  const plate = element("DIV", "art");
  const later = element("P", "", 60);
  children.push(earlier, anchor, marker, plate, later);
  const col = {
    getElementsByClassName: name => children.filter(el => el.className === name),
    getBoundingClientRect: () => ({ top: 0 }),
    insertBefore(el, reference) {
      if (el === reference) return;
      const previous = children.indexOf(el);
      if (previous !== -1) children.splice(previous, 1);
      children.splice(reference ? children.indexOf(reference) : children.length, 0, el);
    },
    removeChild: el => children.splice(children.indexOf(el), 1),
  };
  const context = { col, H: 100, document: { createElement: () => element("DIV", "") } };
  vm.runInNewContext(source + "\nplaceArt(); placeArt();", context);
  return { children, earlier, anchor, marker, plate, later };
}

test("repagination cannot float a Tom Sawyer plate before its anchor", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const { children, earlier, anchor, marker, plate, later } =
    layoutAfterAnchor(fs.readFileSync(path.join(out, "book", "t-1.html"), "utf8"));
  assert.deepEqual(children, [earlier, anchor, later, marker, plate]);
  assert.equal(marker.home, anchor);
});

test("repagination keeps a Flatland figure right after its marker paragraph", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  for (const id of ["f-1", "f-6", "f-19"]) {
    const { children, earlier, anchor, marker, plate, later } =
      layoutAfterAnchor(fs.readFileSync(path.join(out, "book", id + ".html"), "utf8"));
    // The marker fills the rest of the anchor's page, so the figure starts the next page.
    assert.deepEqual(children, [earlier, anchor, marker, plate, later], id);
    assert.equal(marker.style.height, "85px", id);
  }
});

// Flatland: the section each [Illustration N] marker is in, and the end of the paragraph before it.
const FIGS = [
  ["f-1", "but a straight line."], ["f-2", "should approach without circumspection."],
  ["f-6", "distinguish them?"], ["f-6", "towards the extremities C and D."],
  ["f-9", "HALF RED, HALF GREEN."], ["f-13", "the same Straight Line?\""],
  ["f-14", "and the interval between each.\""], ["f-16", "to a point and finally vanishes."],
  ["f-18", "of which the Sphere had made mention."], ["f-19", "to condole with him. Follow me.\""],
];
const FIG_NAMES = [...FIGS.map((_, i) => "fl-" + String(i + 1).padStart(2, "0") + ".png"), "fl-end.png", "fl-intro.png"];
const FLAT_IDS = Array.from({ length: 23 }, (_, i) => "f-" + i);
const reEsc = s => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

test("Flatland: preface, 22 sections, each figure at its marker, English pages", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const books = JSON.parse(fs.readFileSync(path.join(out, "books.json")));
  const book = books.find(b => b.slug === "flatland");
  assert.deepEqual(book, { slug: "flatland", toc: "f-index", posFile: "position-flatland.json",
    ids: FLAT_IDS, imgs: [], figs: [...FIG_NAMES].sort() });
  for (const b of books.slice(0, 3)) assert.equal(b.figs, undefined, b.slug);
  for (const f of FIG_NAMES) {
    const src = { "fl-intro.png": "ill_intro.png", "fl-end.png": "ill_ending.png" }[f] || "ill_0" + f.slice(3, 5) + ".png";
    assert.ok(fs.readFileSync(path.join(out, "img", f)).equals(fs.readFileSync(path.join(figures, src))), f);
  }
  const page = id => fs.readFileSync(path.join(out, "book", id + ".html"), "utf8");
  // The chapter text only: the template's script has its own "--".
  const body = id => page(id).split('<div id="col">\n')[1].split("\n</div></div>\n<script>")[0];
  const all = FLAT_IDS.map(body).join("\n");
  FIGS.forEach(([id, before], i) => {
    const img = FIG_NAMES[i];
    assert.equal(all.split('data-d="/img/' + img + '"').length, 2, img + " appears once");
    assert.match(page(id), new RegExp(reEsc(before) + '</p>\\n<div class="artmk"></div><div class="art"><img class="pic" data-d="/img/' +
      reEsc(img) + '" alt=""><p class="cap">Illustration ' + (i + 1) + "</p></div>"), img);
  });
  assert.match(page("f-0"), /data-d="\/img\/fl-intro\.png"/);
  assert.match(page("f-22"), /baseless fabric of a dream\.<\/p>\n<div class="artmk"><\/div><div class="art"><img class="pic" data-d="\/img\/fl-end\.png"/);
  assert.doesNotMatch(all, /ASCII approximation|\[Illustration|octogon|Gutenberg|\*\*\*|CONTENTS|--|\|  /);
  for (const id of [...FLAT_IDS, "f-index"]) assert.match(page(id), /^<!DOCTYPE html>\n<html lang="en"><head>/, id);
  for (const id of ["2-8", "d-1", "t-0", "index"]) assert.match(page(id), /^<!DOCTYPE html>\n<html><head>/, id);

  const f0 = page("f-0");
  assert.match(f0, /<h2>Preface to the Second and Revised Edition, 1884<\/h2>/);
  assert.match(f0, /To<br>The Inhabitants of SPACE IN GENERAL<br>And H\. C\. IN PARTICULAR/);
  assert.match(f0, /"Fie, fie, how franticly I square my talk!"/);
  assert.match(f0, /<p>If my poor Flatland friend retained the vigour of mind which he enjoyed when he began/);
  assert.match(f0, /'One touch of Nature makes all worlds akin'\."/);
  assert.match(page("f-1"), /<h3>Part I: This World<\/h3>\n<p class="c"><i>"Be patient, for the world is broad and wide\."<\/i><\/p>\n<h2>Section 1\. Of the Nature of Flatland<\/h2>/);
  assert.match(page("f-13"), /<h3>Part II: Other Worlds<\/h3>/);
  assert.match(page("f-16"), /<h2>Section 16\. How the Stranger vainly endeavoured to reveal to me in words the mysteries of Spaceland<\/h2>/);
  assert.match(page("f-3"), /parents\. \[Note: "What need of a certificate\?" a Spaceland critic may/);
  assert.match(body("f-12"), /—/);
  for (const id of FLAT_IDS) assert.ok((page(id).match(/<p>[^<]/g) || []).length >= 3, id);
  const toc = page("f-index");
  assert.equal((toc.match(/<li id="c-f-[0-9]+"><a href="\/r\/f-[0-9]+">/g) || []).length, 23);
  assert.match(toc, /<li class="part">Part I: This World<\/li>\n<li id="c-f-1">/);
  assert.match(toc, /<li class="part">Part II: Other Worlds<\/li>\n<li id="c-f-13">/);
  const start = fs.readFileSync(path.join(out, "b-flatland.html"), "utf8");
  assert.match(start, /\/\^f-\[0-9\]\{1,2\}\$\/\.test\(c\)/);
  assert.match(start, /location\.replace\("\/r\/f-0"\)/);
});

test("Flatland: a surprise in the text fails the build", t => {
  const swapSection = (text, from, to) => text.replace("\nSection " + from + ".  ", "\nSection " + to + ".  ");
  for (const [edit, re] of [
    [text => text.replace(/^\*\*\* START OF .*$/m, ""), /flatland: no START marker/],
    [text => text.replace(/^\*\*\* END OF .*$/m, ""), /flatland: no END marker/],
    [text => text.replace(/^Section 7\.  Concerning Irregular Figures\n/m, ""), /flatland: expected section 7, got 8/],
    [text => swapSection(text, 8, 9), /flatland: expected section 8, got 9/],
    [text => text.replace(/^(Section 22\.  How I then tried to diffuse the Theory)$/m, "Section 23.  An extra one\n\nText.\n\n$1"), /flatland: expected section 22, got 23/],
    [text => text.replace(/\nSection 22\.  [\s\S]*?(?=\n\*\*\* END OF)/, "\n"), /flatland: expected 22 sections, got 21/],
    [text => text.replace(/(^Section 11\.  Concerning our Priests\n)[\s\S]*?(?=^Section 12\.)/m, "$1\n\n"), /flatland: section 11 is empty/],
    [text => text.replace("Section 3.  Concerning", "Section 3. Concerning"), /flatland: unexpected heading: Section 3\. Concerning/],
    [text => text.replace("[Illustration 5]\n", ""), /flatland: an ASCII approximation without its \[Illustration\] marker in section 9/],
    [text => text.replace("[Illustration 5]\n", "[Illustration 6]\n"), /flatland: expected illustration 5, got 6/],
    [text => text.replace(/\n\nOnce more we ascended into space\./, "\n\n[Illustration 11]\n\n[ASCII approximation follows]\n\n   x\n\nOnce more we ascended into space."), /flatland: expected 10 illustrations, got 11/],
    [text => text.replace(/(\[Illustration 4\]\n\n)\[ASCII approximation follows\]\n/, "$1"), /flatland: illustration 4 is not followed by its ASCII approximation/],
    [text => text.replace("but a straight line.\n", "but a straight line.\n\n    an indented surprise\n"), /flatland: unexpected indented line in section 1/],
    [text => text.replace("PART II:  OTHER WORLDS\n\n\"O brave", "PART III:  OTHER WORLDS\n\n\"O brave"), /flatland: unexpected/],
    [text => text.replace("  20.  How the Sphere encouraged me in a Vision", "  20.  How the Sphere encouraged me"), /flatland: unexpected contents/],
    [text => text.replace("Section 20.  How the Sphere encouraged me in a Vision", "Section 20.  How the Sphere encouraged me in a Dream"), /flatland: contents entry 20 does not match/],
    [text => text.replace("Preface to the Second and Revised Edition, 1884.", "Preface."), /flatland: no preface/],
    [text => text.replace(/^(By the Editor\n)[\s\S]*?(?=^CONTENTS:)/m, "$1\n"), /flatland: the preface: expected 9 paragraphs, got 0/],
    [text => text.replace(/^( {2}\(1\) {5}_{10}.*)$/m, "$1\n   a line of prose hidden in the drawing"), /flatland: illustration 1: the ASCII approximation is not the pinned one/],
    [text => text.replace(/^ {2}(\(1\) {5}_{10})/m, " $1"), /flatland: illustration 1: the ASCII approximation is not the pinned one/],
    [text => text.replace("but a straight line.\n", "but a straight [sic] line.\n"), /flatland: unexpected bracket in section 1/],
    [text => text.replace("but a straight line.\n", "but a straight line.]\n"), /flatland: unexpected bracket in section 1/],
    [text => text.replace("dwell.]\n", "dwell.\n"), /flatland: unclosed \[Note: in section 15/],
    [text => text.replace("[Note:  When I say", "[Note:  [Note:  When I say"), /flatland: unexpected bracket in section 15/],
    [text => text.replace(/^(   1\.  [^\n]+)\n(   2\.  [^\n]+)$/m, "$2\n$1"), /flatland: contents entry 1 is out of order/],
    [text => text.replace(/ +THE END of FLATLAND\n[\s\S]*?(?=\n\*\*\* END OF)/, "A page mentions \"/img/fl-end.png\" in plain prose.\n"), /flatland: no end box/],
    [text => text.replace("Melted into air into thin air |", "Melted into air, into thin air|"), /flatland: unexpected end box/],
    [text => text.replace("FLATLAND                                       SPACELAND", "FLATLAND                                       SPACELAND!"), /flatland: unexpected/],
    [text => text.replace(/\n\nOnce more we ascended into space\./, "\n\nA paragraph more.\n\nOnce more we ascended into space."), /flatland: section 19: expected \d+ paragraphs, got \d+/],
    // Codex r2 mutations on #748.
    [text => text.replace(/^ +(?:Of that most rare and excellent Gift of MODESTY|Among the Superior Races)\n/gm, ""), /flatland: unexpected dedication/],
    [text => text.replace("PART I:  THIS WORLD", "PART I:  THIS WORLD\nPART X:  This prose is silently dropped."), /flatland: unexpected contents/],
    [text => text.replace("The Inhabitants of SPACE IN GENERAL", "[unexpected] The Inhabitants of SPACE IN GENERAL"), /flatland: unexpected dedication/],
    [text => text.replace("but a straight line.", "but a straight line.\n\tunexpected indentation"), /flatland: unexpected character in line \d+/],
    [text => text.replace("but a straight line.", "Section 23.  EXTRA SECTION\nbut a straight line."), /flatland: unexpected heading inside a paragraph in section 1: Section 23\./],
    // Text the structural checks let through still has to be the pinned text, word for word.
    [text => text.replace("but a straight line.", "but a straight and narrow line."), /flatland: the text is not the pinned one/],
    [text => text.replace("Hearing these words the King", "Hearing these the King"), /flatland: the text is not the pinned one/],
  ]) {
    // Every edit must change the text, or the case tests nothing.
    let changed = false;
    const { result } = fixture(t, null, null, text => { const out = edit(text); changed = out !== text; return out; });
    assert.ok(changed, "the edit changed nothing: " + String(re));
    assert.notEqual(result.status, 0, String(re));
    assert.match(result.stderr, re);
  }
});

test("Flatland: a part title is escaped in the heading and the contents", t => {
  const { out, result } = fixture(t, null, null, text => text.replace("PART II:  OTHER WORLDS\n\n\"O brave", "PART II:  OTHER <> & WORLDS\n\n\"O brave"));
  assert.equal(result.status, 0, result.stderr);
  const f13 = fs.readFileSync(path.join(out, "book", "f-13.html"), "utf8");
  const toc = fs.readFileSync(path.join(out, "book", "f-index.html"), "utf8");
  for (const html of [f13, toc]) {
    assert.match(html, /Part II: Other &lt;&gt; &amp; Worlds/);
    assert.doesNotMatch(html, /Other <>/);
  }
});

test("page text with $' and $& is written as is", t => {
  const { out, result } = fixture(t, null, null, text => text.replace("but a straight line.", () => "but a straight $' line $&."));
  assert.equal(result.status, 0, result.stderr);
  assert.match(fs.readFileSync(path.join(out, "book", "f-1.html"), "utf8"), /but a straight \$' line \$&amp;\.<\/p>\n<div class="artmk">/);
});

test("Flatland: the emitted pages carry every word of the text between the markers", t => {
  // The build checks this itself; here it must also hold for what was written to disk.
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const words = h => (h.replace(/<[^>]*>/g, " ").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&")
    .toLowerCase().match(/[\p{L}\p{N}]+/gu) || []);
  const body = id => fs.readFileSync(path.join(out, "book", id + ".html"), "utf8").split('<div id="col">\n')[1].split("\n</div></div>\n<script>")[0];
  const emitted = FLAT_IDS.flatMap(id => words(body(id)));
  const src = fs.readFileSync(flatland, "utf8").replace(/\r\n/g, "\n");
  const inner = src.slice(src.search(/^\*\*\* START OF/m), src.search(/^\*\*\* END OF/m)).replace(/^.*\n/, "");
  const source = inner.toLowerCase().match(/[\p{L}\p{N}]+/gu);       // plain text: no tags to strip
  assert.ok(emitted.length > 33000, String(emitted.length));
  // Every emitted word comes from the source in order; what the source has beyond that is only
  // the contents list, the ASCII stand-ins, the boxes' other lines and the transcriber's notes.
  let k = 0;
  for (const w of emitted) { while (k < source.length && source[k] !== w) k++; assert.ok(k++ < source.length, w); }
  assert.ok(source.length - emitted.length < 1200, String(source.length - emitted.length));
});

test("Flatland: a figure file that is missing or not a PNG fails the build", t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kindle-figs-"));
  t.after(() => fs.rmSync(dir, { recursive: true }));
  // Read and write rather than copy: the store's files are read-only.
  for (const f of fs.readdirSync(figures)) fs.writeFileSync(path.join(dir, f), fs.readFileSync(path.join(figures, f)));
  const run = () => spawnSync(process.execPath, [build, tpl, path.join(dir, "out"), kapitan, dochka, pictures, tom, flatland, dir], { encoding: "utf8" });
  fs.writeFileSync(path.join(dir, "ill_007.png"), "<html>not a picture</html>");
  assert.match(run().stderr, /flatland: ill_007\.png is not a PNG/);
  fs.unlinkSync(path.join(dir, "ill_007.png"));
  assert.match(run().stderr, /ENOENT.*ill_007\.png/);
});

// A shell from PATH (the build's stdenv has one; a sandbox may have no /bin/sh).
const SH = (process.env.PATH || "").split(":").map(d => path.join(d, "sh")).find(f => {
  try { fs.accessSync(f, fs.constants.X_OK); return fs.statSync(f).isFile(); } catch (e) { return false; }
}) || "/bin/sh";
// A complete 1x1 JPEG (SOI ... EOI).
const JPEG = Buffer.from("/9j/4AAQSkZJRgABAQAAZABkAAD/4QCARXhpZgAATU0AKgAAAAgABAEaAAUAAAABAAAAPgEbAAUAAAABAAAARgEoAAMAAAABAAIAAIdpAAQAAAABAAAATgAAAAAAAABkAAAAAQAAAGQAAAABAAOgAQADAAAAAQABAACgAgAEAAAAAQAAAAGgAwAEAAAAAQAAAAEAAAAA/+0AOFBob3Rvc2hvcCAzLjAAOEJJTQQEAAAAAAAAOEJJTQQlAAAAAAAQ1B2M2Y8AsgTpgAmY7PhCfv/AABEIAAEAAQMBIgACEQEDEQH/xAAfAAABBQEBAQEBAQAAAAAAAAAAAQIDBAUGBwgJCgv/xAC1EAACAQMDAgQDBQUEBAAAAX0BAgMABBEFEiExQQYTUWEHInEUMoGRoQgjQrHBFVLR8CQzYnKCCQoWFxgZGiUmJygpKjQ1Njc4OTpDREVGR0hJSlNUVVZXWFlaY2RlZmdoaWpzdHV2d3h5eoOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4eLj5OXm5+jp6vHy8/T19vf4+fr/xAAfAQADAQEBAQEBAQEBAAAAAAAAAQIDBAUGBwgJCgv/xAC1EQACAQIEBAMEBwUEBAABAncAAQIDEQQFITEGEkFRB2FxEyIygQgUQpGhscEJIzNS8BVictEKFiQ04SXxFxgZGiYnKCkqNTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqCg4SFhoeIiYqSk5SVlpeYmZqio6Slpqeoqaqys7S1tre4ubrCw8TFxsfIycrS09TV1tfY2dri4+Tl5ufo6ery8/T19vf4+fr/2wBDABsbGxsbGy8bGy9CLy8vQllCQkJCWXBZWVlZWXCIcHBwcHBwiIiIiIiIiIijo6Ojo6O+vr6+vtXV1dXV1dXV1dX/2wBDASEjIzYyNl0yMl3fl3yX39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39/f39//3QAEAAH/2gAMAwEAAhEDEQA/AOhooooA/9k=", "base64");
assert.ok(JPEG.subarray(0, 2).equals(Buffer.from([0xff, 0xd8])) && JPEG.subarray(-2).equals(Buffer.from([0xff, 0xd9])));

// Start server.js the way systemd does: a listening socket on fd 3, LISTEN_PID = its own pid.
async function serve(t, out, imgDir) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kindle-srv-"));
  const state = path.join(dir, "state");
  fs.mkdirSync(state);
  fs.writeFileSync(path.join(dir, "wifistub"), "x");
  const sock = net.createServer();
  await new Promise(resolve => sock.listen(0, "127.0.0.1", resolve));
  const { port } = sock.address();
  const child = spawn(SH, ["-c", 'LISTEN_PID=$$ LISTEN_FDS=1 exec "$0" "$1"', process.execPath, server], {
    stdio: ["ignore", "pipe", "pipe", sock._handle.fd],
    env: { PATH: process.env.PATH, STATE_DIR: state, READER_DIR: out, WIFISTUB: path.join(dir, "wifistub"), ...(imgDir ? { IMG_DIR: imgDir } : {}) },
  });
  sock.close();
  t.after(() => { child.kill(); fs.rmSync(dir, { recursive: true }); });
  let log = "";
  await new Promise((resolve, reject) => {
    child.stdout.on("data", d => { log += d; if (log.includes("listening")) resolve(); });
    child.stderr.on("data", d => { log += d; });
    child.on("exit", code => reject(new Error("server exited " + code + ": " + log)));
  });
  const get = async (p, headers) => {
    const r = await fetch("http://127.0.0.1:" + port + p, { headers });
    return { status: r.status, type: r.headers.get("content-type"), body: Buffer.from(await r.arrayBuffer()) };
  };
  return { state, get };
}

test("server: /pos, /r and /img accept the Flatland ids and figures the build emits, and nothing else", async t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const { state, get } = await serve(t, out);
  const posOf = f => JSON.parse(fs.readFileSync(path.join(state, f), "utf8"));

  for (const ch of ["f-0", "f-22"]) {
    assert.equal((await get("/pos?ch=" + ch + "&f=0.25")).status, 204, ch);
    assert.deepEqual(posOf("position-flatland.json"), { ch, f: 0.25 });
  }
  assert.match(String((await get("/b/flatland")).body), /\{"ch":"f-22","f":0\.25\}/);
  assert.match(String((await get("/")).body), /\{"ch":"f-22","f":0\.25\}/);
  for (const ch of ["f-23", "f-100", "f-1x", "x-1", "ff-1", "f-index", "F-1", "a-1", "a-30"]) {
    assert.equal((await get("/pos?ch=" + ch + "&f=0.5")).status, 400, ch);
  }
  assert.deepEqual(posOf("position-flatland.json"), { ch: "f-22", f: 0.25 });
  // The book comes from the id, so a Flatland id never lands in another book's file.
  for (const f of ["position.json", "position-dochka.json", "position-tomsawyer.json"]) {
    assert.ok(!fs.existsSync(path.join(state, f)), f);
  }
  assert.doesNotMatch(String((await get("/b/kapitan")).body), /f-22/);

  for (const p of ["/r/f-0", "/r/f-22", "/r/f-index"]) assert.equal((await get(p)).status, 200, p);
  for (const p of ["/r/f-23", "/r/f-100", "/r/ff-1", "/r/a-1", "/r/a-index"]) assert.equal((await get(p)).status, 404, p);

  for (const f of FIG_NAMES) {
    const r = await get("/img/" + f);
    assert.equal(r.status, 200, f);
    assert.equal(r.type, "image/png", f);
    assert.ok(r.body.equals(fs.readFileSync(path.join(out, "img", f))), f);
  }
  for (const p of ["/img/fl-11.png", "/img/fl-01.jpg", "/img/fl-01.PNG", "/img/..%2Fbooks.json", "/img/books.json"]) {
    assert.equal((await get(p)).status, 404, p);
  }

  // The three other books behave as before.
  for (const [ch, f] of [["2-8", "position.json"], ["d-3", "position-dochka.json"], ["t-0", "position-tomsawyer.json"], ["t-36", "position-tomsawyer.json"]]) {
    assert.equal((await get("/pos?ch=" + ch + "&f=0.5")).status, 204, ch);
    assert.deepEqual(posOf(f), { ch, f: 0.5 });
  }
  for (const ch of ["2-21", "d-16", "t-37", "3-1"]) assert.equal((await get("/pos?ch=" + ch + "&f=0.5")).status, 400, ch);
  for (const p of ["/r/index", "/r/d-index", "/r/t-index", "/r/2-8", "/r/d-3", "/r/t-36"]) assert.equal((await get(p)).status, 200, p);
  assert.deepEqual(posOf("position-flatland.json"), { ch: "f-22", f: 0.25 });
});

test("server: the other books' JPEG pictures come from IMG_DIR; oversized requests are refused", async t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const books = JSON.parse(fs.readFileSync(path.join(out, "books.json")));
  const tomImgs = books.find(b => b.slug === "tomsawyer").imgs;
  const imgDir = fs.mkdtempSync(path.join(os.tmpdir(), "kindle-img-"));
  t.after(() => fs.rmSync(imgDir, { recursive: true }));
  fs.writeFileSync(path.join(imgDir, "cover-kapitan.jpg"), JPEG);
  fs.writeFileSync(path.join(imgDir, tomImgs[0]), JPEG);
  fs.writeFileSync(path.join(imgDir, "unlisted.jpg"), JPEG);
  const { get } = await serve(t, out, imgDir);

  for (const f of ["cover-kapitan.jpg", tomImgs[0]]) {
    const r = await get("/img/" + f);
    assert.equal(r.status, 200, f);
    assert.equal(r.type, "image/jpeg", f);
    assert.ok(r.body.equals(JPEG), f);
  }
  assert.equal((await get("/img/" + tomImgs[1])).status, 404, "listed but missing");
  assert.equal((await get("/img/unlisted.jpg")).status, 404, "present but not listed");
  assert.equal((await get("/img/fl-01.png")).status, 200);

  // Node's header limit (16 KiB) refuses an oversized request line or header; the server lives on.
  assert.equal((await get("/r/f-1?" + "x".repeat(20000))).status, 431);
  assert.equal((await get("/", { "x-big": "y".repeat(20000) })).status, 431);
  assert.equal((await get("/pos?ch=f-1&f=0.5&n=" + "9".repeat(16))).status, 400);
  assert.equal((await get("/r/f-1")).status, 200);
});
