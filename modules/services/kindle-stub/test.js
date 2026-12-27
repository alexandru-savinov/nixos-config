const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const net = require("node:net");
const vm = require("node:vm");
const { spawn, spawnSync } = require("node:child_process");
const zlib = require("node:zlib");
const { test } = require("node:test");

const [build, tpl, kapitan, dochka, pictures, tom, flatland, figures, fonts, server] = process.argv.slice(2);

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
  const result = spawnSync(process.execPath, [build, tpl, out, kapitan, dochka, pics, text, flat, figures, fonts], { encoding: "utf8" });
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
    // Codex r4: only the pinned centred block of the preface is accepted as one.
    [text => text.replace(/^If my poor Flatland friend[\s\S]*?\n\n/m, p => p.replace(/^(?=\S)/gm, "    ")), /flatland: unexpected centred block in the preface/],
    // Codex r3: an exact END marker line; the motto gets the bracket and heading checks.
    [text => text.replace(/^(\*\*\* END OF THE PROJECT GUTENBERG EBOOK FLATLAND: A ROMANCE OF MANY DIMENSIONS \*\*\*)$/m, "$1 and some prose"), /flatland: no END marker/],
    [text => text.replace(/^(\*\*\* START OF THE PROJECT GUTENBERG EBOOK FLATLAND: A ROMANCE OF MANY DIMENSIONS \*\*\*)$/m, "$1 and some prose"), /flatland: no START marker/],
    [text => text.replace(/^\*\*\* END OF .*$/m, l => l + "\n\nMore prose.\n\n" + l), /flatland: more than one END marker/],
    [text => text.replace('"Be patient, for the world is broad and wide."', '"Be patient [for the world] is broad and wide."'), /flatland: unexpected bracket in the motto of part I/],
    // Codex r2 mutations on #748.
    [text => text.replace(/^ +(?:Of that most rare and excellent Gift of MODESTY|Among the Superior Races)\n/gm, ""), /flatland: unexpected dedication/],
    [text => text.replace("PART I:  THIS WORLD", "PART I:  THIS WORLD\nPART X:  This prose is silently dropped."), /flatland: unexpected contents/],
    [text => text.replace("The Inhabitants of SPACE IN GENERAL", "[unexpected] The Inhabitants of SPACE IN GENERAL"), /flatland: unexpected dedication/],
    [text => text.replace("but a straight line.", "but a straight line.\n\tunexpected indentation"), /flatland: unexpected character in line \d+/],
    [text => text.replace("but a straight line.", "Section 23.  EXTRA SECTION\nbut a straight line."), /flatland: unexpected heading inside a paragraph in section 1: Section 23\./],
    // Codex r5 LOW: the title-page lines and the part headings get the bracket check too (the
    // word check ignores punctuation, so a bracket there would otherwise pass).
    [text => text.replace("(1838-1926.  English scholar", "(1838-1926.  [English] scholar"), /flatland: unexpected bracket in the author line/],
    [text => text.replace("A SQUARE (Edwin A. Abbott)", "A SQUARE [Edwin A. Abbott]"), /flatland: unexpected bracket in the illustrations line/],
    [text => text.replace("PART I:  THIS WORLD\n\n\"Be patient", "PART I:  THIS [WORLD\n\n\"Be patient"), /flatland: unexpected bracket in the heading of part I/],
    [text => text.replace("PART II:  OTHER WORLDS\n\n\"O brave", "PART II:  OTHER [WORLDS]\n\n\"O brave"), /flatland: unexpected bracket in the heading of part II/],
    // Codex #750 r1: a closing bracket alone is refused too.
    [text => text.replace("(1838-1926.  English scholar", "(1838-1926.  English] scholar"), /flatland: unexpected bracket in the author line/],
    [text => text.replace("A SQUARE (Edwin A. Abbott)", "A SQUARE (Edwin A. Abbott])"), /flatland: unexpected bracket in the illustrations line/],
    [text => text.replace("PART I:  THIS WORLD\n\n\"Be patient", "PART I:  THIS WORLD]\n\n\"Be patient"), /flatland: unexpected bracket in the heading of part I/],
    [text => text.replace("PART II:  OTHER WORLDS\n\n\"O brave", "PART II:  OTHER] WORLDS\n\n\"O brave"), /flatland: unexpected bracket in the heading of part II/],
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

// The words a reader sees on f-0..f-22, read back from the written pages.
function pageWords(out) {
  const body = id => fs.readFileSync(path.join(out, "book", id + ".html"), "utf8").split('<div id="col">\n')[1].split("\n</div></div>\n<script>")[0];
  return FLAT_IDS.flatMap(id => (body(id).replace(/<[^>]*>/g, " ").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&")
    .toLowerCase().match(/[\p{L}\p{N}]+/gu) || []));
}
// The words of the source between the markers, less what the figures replace and the source's
// contents list, worked out here independently of build.js.
function sourceWords() {
  const all = fs.readFileSync(flatland, "utf8").replace(/^\uFEFF/, "").replace(/\r\n/g, "\n").split("\n");
  const lines = all.slice(all.indexOf("*** START OF THE PROJECT GUTENBERG EBOOK FLATLAND: A ROMANCE OF MANY DIMENSIONS ***") + 1,
    all.indexOf("*** END OF THE PROJECT GUTENBERG EBOOK FLATLAND: A ROMANCE OF MANY DIMENSIONS ***"));
  const keep = lines.map(() => true);
  const edge = l => /^ {2}-{65}$/.test(l);
  // Title box: all but its last inner line, which the page keeps as text.
  const t0 = lines.findIndex(edge), t1 = lines.findIndex((l, k) => k > t0 && edge(l));
  for (let k = t0; k <= t1; k++) if (k !== t1 - 1) keep[k] = false;
  // The contents list, up to the first PART heading after it.
  const c0 = lines.indexOf("CONTENTS:"), c1 = lines.findIndex((l, k) => k > c0 + 4 && l === "PART I:  THIS WORLD");
  for (let k = c0; k < c1; k++) keep[k] = false;
  // Each stand-in: from "[ASCII approximation follows]" to the next unindented line other than a bracketed note.
  lines.forEach((l, k) => {
    if (l !== "[ASCII approximation follows]") return;
    for (let j = k; j < lines.length && (j === k || lines[j] === "" || /^ /.test(lines[j]) || /^\[for simplicity/.test(lines[j])); j++) keep[j] = false;
  });
  // The end: its heading line and box.
  for (let k = lines.findIndex(l => /^ +THE END of FLATLAND$/.test(l)); k < lines.length; k++) keep[k] = false;
  return lines.filter((l, k) => keep[k]).join("\n").toLowerCase().match(/[\p{L}\p{N}]+/gu);
}

test("Flatland: the written pages carry exactly the words of the text", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const expected = sourceWords();
  assert.ok(expected.length > 34000, String(expected.length));
  assert.deepEqual(pageWords(out), expected);
  // A paragraph removed from a written page is caught.
  const f5 = path.join(out, "book", "f-5.html");
  const html = fs.readFileSync(f5, "utf8");
  const cut = html.replace(/\n<p>[^<]{300,}<\/p>/, "");
  assert.notEqual(cut, html);
  fs.writeFileSync(f5, cut);
  assert.notDeepEqual(pageWords(out), expected);
});

test("Flatland: a figure file that is missing or not a PNG fails the build", t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kindle-figs-"));
  t.after(() => fs.rmSync(dir, { recursive: true }));
  // Read and write rather than copy: the store's files are read-only.
  for (const f of fs.readdirSync(figures)) fs.writeFileSync(path.join(dir, f), fs.readFileSync(path.join(figures, f)));
  const run = () => spawnSync(process.execPath, [build, tpl, path.join(dir, "out"), kapitan, dochka, pictures, tom, flatland, dir, fonts], { encoding: "utf8" });
  const fails = re => { const r = run(); assert.notEqual(r.status, 0, String(re)); assert.match(r.stderr, re); };
  const good = fs.readFileSync(path.join(dir, "ill_007.png"));
  const SIG = good.subarray(0, 8);
  const notPng = /flatland: ill_007\.png is not a PNG/;
  // Codex r5 LOW: a file is a PNG only from its signature through a complete chunk sequence
  // (IHDR first, at least one IDAT, IEND last and at the very end).
  // A chunk: length, type, data and its CRC.
  const chunk = (type, data) => {
    const l = Buffer.alloc(4), c = Buffer.alloc(4), td = Buffer.concat([Buffer.from(type, "latin1"), data]);
    l.writeUInt32BE(data.length); c.writeUInt32BE(zlib.crc32(td));
    return Buffer.concat([l, td, c]);
  };
  const IHDR = good.subarray(8, 33), MIDDLE = good.subarray(33, good.length - 12), IEND = good.subarray(good.length - 12);
  assert.equal(IHDR.toString("latin1", 4, 8), "IHDR");
  assert.equal(IEND.toString("latin1", 4, 8), "IEND");
  assert.ok(MIDDLE.includes(Buffer.from("IDAT")));
  // The real figure's chunks: PLTE and pHYs, then its one IDAT.
  const parts = []; for (let at = 33; at < good.length - 12;) { const l = good.readUInt32BE(at); parts.push({ type: good.toString("latin1", at + 4, at + 8), raw: good.subarray(at, at + 12 + l), data: good.subarray(at + 8, at + 8 + l) }); at += 12 + l; }
  const BEFORE = Buffer.concat(parts.filter(p => p.type !== "IDAT").map(p => p.raw));
  const Z = Buffer.concat(parts.filter(p => p.type === "IDAT").map(p => p.data));
  assert.deepEqual(parts.map(p => p.type), ["PLTE", "pHYs", "IDAT"]);
  const withIdat = (...idats) => Buffer.concat([SIG, IHDR, BEFORE, ...idats, IEND]);
  assert.ok(withIdat(...parts.filter(p => p.type === "IDAT").map(p => p.raw)).equals(good)); // the builder reproduces the real file
  const ihdrWith = (k, v) => { const d = Buffer.from(IHDR.subarray(8, 21)); d[k] = v; return chunk("IHDR", d); };
  assert.ok(chunk("IHDR", IHDR.subarray(8, 21)).equals(IHDR));  // chunk() writes the real CRC
  const rowLen = 1 + Math.ceil(IHDR.readUInt32BE(8) * 4 / 8);    // the pins are 4-bit indexed
  const withRaw = edit => { const r = Buffer.from(zlib.inflateSync(Z)); edit(r); return withIdat(chunk("IDAT", zlib.deflateSync(r))); };
  // Codex #750 r1 and r2: one figure per rule in isPng, which only that rule refuses (checked
  // by removing each PNG-GUARD line in turn: each removal fails this test).
  const onlyOne = {
    "ihdr-first": Buffer.concat([SIG, chunk("tEXt", Buffer.alloc(13)), IHDR, MIDDLE, IEND]),
    "ihdr-13": Buffer.concat([SIG, chunk("IHDR", Buffer.concat([IHDR.subarray(8, 21), Buffer.alloc(1)])), MIDDLE, IEND]),
    "one-ihdr": Buffer.concat([SIG, IHDR, IHDR, MIDDLE, IEND]),
    "ihdr-format": Buffer.concat([SIG, ihdrWith(10, 1), MIDDLE, IEND]),                 // compression method 1
    "idat-run": withIdat(chunk("IDAT", Z.subarray(0, 100)), chunk("tEXt", Buffer.alloc(4)), chunk("IDAT", Z.subarray(100))),
    "iend-empty": Buffer.concat([SIG, IHDR, MIDDLE, chunk("IEND", Buffer.alloc(4))]),
    "iend-last": Buffer.concat([good, chunk("tEXt", Buffer.alloc(4))]),
    "inflate": withIdat(chunk("IDAT", Z.subarray(0, Z.length - 20))),                   // a truncated zlib stream
    "data-length": withIdat(chunk("IDAT", zlib.deflateSync(Buffer.concat([zlib.inflateSync(Z), Buffer.alloc(1)])))),
    // Codex #750 r3.
    "chunk-fits": good.subarray(0, 20),                                                  // IHDR declares more than is left
    "crc": (() => { const x = Buffer.from(good); x[29] ^= 1; return x; })(),             // IHDR's CRC flipped
    "plte": Buffer.concat([SIG, IHDR, ...parts.filter(p => p.type === "pHYs").map(p => p.raw), chunk("IDAT", Z), IEND]),
    "filter": withRaw(r => { r[rowLen] = 5; }),                                          // row 2's filter type 5
  };
  const more = [
    withIdat(chunk("IDAT", Buffer.alloc(0))),                                              // one empty IDAT
    Buffer.concat([SIG, IHDR, BEFORE, IEND]),                                              // no IDAT
    Buffer.concat([SIG, ihdrWith(12, 1), MIDDLE, IEND]),                                   // interlaced
    Buffer.concat([SIG, ihdrWith(9, 5), MIDDLE, IEND]),                                    // colour type 5
    withIdat(chunk("IDAT", zlib.deflateSync(zlib.inflateSync(Z).subarray(1)))),            // one byte short
  ];
  for (const bad of [
    Buffer.from("<html>not a picture</html>"),
    SIG,                                                   // the signature alone
    good.subarray(0, good.length - 12),                    // IEND cut off
    good.subarray(0, 33),                                  // signature + IHDR only
    Buffer.concat([good, Buffer.from("trailing")]),        // bytes after IEND
    Buffer.concat([SIG, good.subarray(good.length - 12)]), // signature + IEND, no IHDR
    ...Object.values(onlyOne),
    ...more,
  ]) {
    fs.writeFileSync(path.join(dir, "ill_007.png"), bad);
    fails(notPng);
  }
  // Controls that must pass: the real file, and the same image as two adjacent IDAT chunks.
  for (const ok of [good, withIdat(chunk("IDAT", Z.subarray(0, 100)), chunk("IDAT", Z.subarray(100)))]) {
    fs.writeFileSync(path.join(dir, "ill_007.png"), ok);
    const r = run();
    assert.equal(r.status, 0, r.stderr);
  }
  fs.unlinkSync(path.join(dir, "ill_007.png"));
  fails(/ENOENT.*ill_007\.png/);
});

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
  // No shell: Node itself sets LISTEN_PID to its own pid, as systemd would, then runs server.js.
  const launch = 'process.env.LISTEN_PID = String(process.pid); process.env.LISTEN_FDS = "1"; require(process.argv[1]);';
  const child = spawn(process.execPath, ["-e", launch, path.resolve(server)], {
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
  return { state, port, get };
}

test("server: /pos, /r and /img accept the Flatland ids and figures the build emits, and nothing else", async t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  // Valid PNGs next to the listed ones, but not in books.json: the server must not serve them.
  for (const f of ["fl-11.png", "extra.png"]) fs.writeFileSync(path.join(out, "img", f), fs.readFileSync(path.join(out, "img", "fl-01.png")));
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
  for (const p of ["/img/fl-11.png", "/img/extra.png", "/img/fl-01.jpg", "/img/fl-01.PNG", "/img/..%2Fbooks.json", "/img/books.json"]) {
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

const FONT_FILES = ["literata-regular.ttf", "literata-italic.ttf", "bitter-regular.ttf", "bitter-italic.ttf"];
const LICENCES = ["literata-ofl.txt", "bitter-ofl.txt"];

// The font page's one script, between its fixed markers.
function fontScript(html) {
  const open = "<script>\n", close = "\n</script></body></html>\n";
  const start = html.indexOf(open), end = html.indexOf(close);
  assert.ok(start >= 0 && end > start && html.endsWith(close));
  assert.equal(html.indexOf("<script", start + 1), -1, "one script");
  return html.slice(start + open.length, end);
}

// Run the font page's script on a fake page. widthOf(name) is the width of the test text in a font
// file or a generic family, or null when it is not there. Families resolve through the page's own
// @font-face rules, as in a browser: the file of the asked style, else the family's other file (a
// slanted regular font, as wide as the upright one), else the next family.
function fontStatus(html, widthOf, turns) {
  const faces = [...html.matchAll(/@font-face \{ font-family: "([^"]+)"; font-style: (normal|italic); font-weight: normal; src: url\(\/font\/([a-z.-]+)\)/g)]
    .map(([, family, style, file]) => ({ family, style, file }));
  assert.equal(faces.length, html.split("@font-face").length - 1, "every @font-face is understood");
  const familyWidth = (family, style) => {
    const own = faces.filter(x => x.family === family);
    if (!own.length) return widthOf(family);
    for (const x of [...own.filter(y => y.style === style), ...own.filter(y => y.style !== style)]) {
      const w = widthOf(x.file);
      if (w !== null) return w;
    }
    return null;
  };
  const lines = {}, queue = [];
  for (const m of html.matchAll(/<p class="st" id="([a-z-]+)">([^<]+)<\/p>/g)) lines[m[1]] = { innerHTML: m[2] };
  const document = {
    getElementById: id => lines[id],
    createElement: () => ({
      style: {},
      get offsetWidth() {
        for (const f of this.style.fontFamily.split(",")) {
          const w = familyWidth(f.trim().replace(/['"]/g, ""), this.style.fontStyle || "normal");
          if (w !== null) return w;
        }
        return 0;
      },
    }),
    body: { appendChild() {}, removeChild() {} },
  };
  vm.runInNewContext(fontScript(html), { document, setTimeout: f => queue.push(f) });
  for (let i = 0; i < turns && queue.length; i++) queue.shift()();
  return { lines: Object.fromEntries(Object.entries(lines).map(([k, v]) => [k, v.innerHTML])), pending: queue.length };
}

test("font page: one paragraph of the book in three fonts, scrollable, ES5, licence named", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const html = fs.readFileSync(path.join(out, "fonts.html"), "utf8");
  const samples = [...html.matchAll(/<div class="s ([abc])"><p>(.*)<\/p><\/div>/g)];
  assert.deepEqual(samples.map(m => m[1]), ["a", "b", "c"]);
  const text = samples[0][2];
  assert.ok(samples.every(m => m[2] === text));
  assert.ok(fs.readFileSync(path.join(out, "book", "d-1.html"), "utf8").includes("<p>" + text + "</p>"));
  // The tags in it (<i>) have no Cyrillic letters or hyphens, so they are not counted.
  const count = text.match(/[а-яё-]+/gi).length;
  assert.ok(count >= 60 && count <= 90, "words: " + count);
  for (const part of [/<i>[^<]+<\/i>/, /«[^»]+»,?\s—\s/]) assert.match(text, part);

  assert.doesNotMatch(html, /overflow/);
  assert.doesNotMatch(html, /(?:https?:)?\/\/(?!\s)[a-z]/i);
  assert.match(html, /background: #fff; color: #000/);
  for (const f of FONT_FILES) assert.ok(html.includes('url(/font/' + f + ')'), f);
  for (const f of LICENCES) assert.ok(html.includes('href="/font/' + f + '"'), f);
  assert.doesNotMatch(fontScript(html), /=>|`|\b(?:let|const|class|Promise)\b|document\.fonts/);

  for (const f of [...FONT_FILES, ...LICENCES]) {
    assert.ok(fs.readFileSync(path.join(out, "font", f)).equals(fs.readFileSync(path.join(fonts, f))), f);
  }
  assert.match(fs.readFileSync(path.join(out, "font", "literata-ofl.txt"), "utf8"), /Copyright 2017 The Literata Project Authors[\s\S]*SIL OPEN FONT LICENSE Version 1\.1/);
  assert.match(fs.readFileSync(path.join(out, "font", "bitter-ofl.txt"), "utf8"), /Copyright 2011 The Bitter Project Authors[\s\S]*SIL OPEN FONT LICENSE Version 1\.1/);
  // Not on the shelf.
  assert.doesNotMatch(fs.readFileSync(path.join(out, "shelf.html"), "utf8"), /font\//);
});

test("font page: each status line says only what was measured", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const html = fs.readFileSync(path.join(out, "fonts.html"), "utf8");
  // Without scripts the page itself must not claim a loaded font.
  const still = [...html.matchAll(/<p class="st" id="([a-z-]+)">([^<]+)<\/p>/g)];
  assert.deepEqual(still.map(m => m[1]), ["st-literata", "st-bitter"]);
  for (const m of still) assert.match(m[2], /^Проверить, загрузился ли шрифт, не удалось/);

  const base = { monospace: 900, "sans-serif": 700 };
  const OK = /^Шрифт загрузился: обычный и курсив\.$/, NO = /^Шрифт не загрузился/;
  const run = (files, turns = 1000) => fontStatus(html, f => base[f] ?? files(f), turns);
  const widths = { "literata-regular.ttf": 800, "literata-italic.ttf": 780, "bitter-regular.ttf": 850, "bitter-italic.ttf": 830 };
  const only = (...names) => f => names.includes(f) ? widths[f] : null;

  let r = run(only(...FONT_FILES));
  assert.match(r.lines["st-literata"], OK);
  assert.match(r.lines["st-bitter"], OK);
  assert.equal(r.pending, 0);

  r = run(() => null);
  assert.match(r.lines["st-literata"], NO);
  assert.match(r.lines["st-bitter"], NO);
  assert.equal(r.pending, 0, "the checks end");

  r = run(() => null, 0);
  assert.match(r.lines["st-literata"], /^Проверяем/);

  // One file of a family is missing: the browser shows its sibling instead, which must not count.
  r = run(only("literata-regular.ttf", "bitter-italic.ttf"));
  assert.match(r.lines["st-literata"], /^Загрузился только обычный шрифт, без курсива/);
  assert.match(r.lines["st-bitter"], /^Загрузился только курсив/);
  r = run(only("literata-italic.ttf", "bitter-regular.ttf"));
  assert.match(r.lines["st-literata"], /^Загрузился только курсив/);
  assert.match(r.lines["st-bitter"], /^Загрузился только обычный шрифт, без курсива/);

  // A font that arrives after some checks is still seen.
  let asked = 0;
  r = run(f => f.startsWith("literata") && ++asked > 12 ? widths[f] : null);
  assert.match(r.lines["st-literata"], OK);
  assert.match(r.lines["st-bitter"], NO);

  // A browser that draws every family with one font of its own shows no difference: not loaded.
  r = fontStatus(html, () => 800, 1000);
  assert.match(r.lines["st-literata"], NO);
});

test("server: /fonts and a fixed list of font files", async t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  fs.mkdirSync(path.join(out, "font"), { recursive: true });
  fs.writeFileSync(path.join(out, "font", "extra.ttf"), "x"); // there, but not on the list
  const { port, get } = await serve(t, out);

  const page = await get("/fonts");
  assert.equal(page.status, 200);
  assert.equal(page.type, "text/html; charset=utf-8");
  assert.ok(page.body.equals(fs.readFileSync(path.join(out, "fonts.html"))));
  for (const [f, type] of [...FONT_FILES.map(f => [f, "font/ttf"]), ...LICENCES.map(f => [f, "text/plain; charset=utf-8"])]) {
    const r = await fetch("http://127.0.0.1:" + port + "/font/" + f);
    const body = Buffer.from(await r.arrayBuffer());
    assert.equal(r.status, 200, f);
    assert.equal(r.headers.get("content-type"), type, f);
    assert.equal(r.headers.get("content-length"), String(body.length), f);
    assert.match(r.headers.get("cache-control"), /^max-age=[1-9]/, f);
    assert.ok(body.equals(fs.readFileSync(path.join(fonts, f))), f);
  }
  for (const p of ["/fonts/", "/font/", "/font/extra.ttf", "/font/unknown.ttf", "/font/bitter-regular.TTF", "/font/__proto__",
    "/font/..%2Fbooks.json", "/font/%2e%2e/books.json", "/font/bitter-regular.ttf/", "/font/literata-regular"]) {
    assert.equal((await get(p)).status, 404, p);
  }
  assert.equal((await get("/r/d-1")).status, 200);
});

// A chapter's own script on a fake Kindle: the page's text flows into pages of `cap` signs, and each
// paragraph costs extra, so the two fonts break pages at places that no fraction maps exactly.
// has(file) says whether a font file is there; store is the browser's localStorage between visits.
function openPage(html, { store = new Map(), has = () => true, range = true, hash = "", blank = 0, srv = null, storage = true } = {}) {
  const start = html.lastIndexOf("<script>") + "<script>".length;
  const script = html.slice(start, html.indexOf("</script>", start)).replace("/*SRVPOS*/null", JSON.stringify(srv));
  const body = html.slice(html.indexOf('<div id="col">'), start);
  const texts = [...body.matchAll(/>([^<]*[^<\s][^<]*)/g)].map(m => ({ nodeType: 3, data: m[1] }));
  const W = 600, clock = { ms: 0 }, sent = [], timers = [], probes = [], els = {}, location = { hash, pathname: "/r/x", href: "" };
  const node = id => els[id] || (els[id] = { id, style: {}, className: "", innerHTML: "", offsetHeight: 54, offsetLeft: 0, offsetWidth: 100, getAttribute: () => null });
  for (const m of html.matchAll(/ id="(f[ac])" class="([^"]*)"/g)) node(m[1]).className = m[2];
  const col = Object.assign(node("col"), { nodeType: 1, childNodes: texts.map(x => ({ nodeType: 1, tagName: "P", childNodes: [x] })) });
  const bitter = () => /\bfr\b/.test(col.className);
  const size = () => parseInt(col.style.fontSize, 10) || 28;
  const before = new Map(); // signs and paragraphs before each piece
  texts.reduce((n, x, k) => { before.set(x, { n, k }); return n + x.data.length; }, 0);
  let pageOf = (x, i) => {
    const cap = (bitter() ? 610 : 790) * (28 / size()) ** 2, extra = bitter() ? 95 : 40, b = before.get(x);
    return Math.floor((b.n + b.k * extra + i) / cap);
  };
  const last = texts[texts.length - 1];
  if (blank) { // no text on this page of the present font, as beside a floated picture
    const inner = pageOf;
    pageOf = (x, i) => { const k = inner(x, i); return bitter() ? k : k >= blank ? k + 1 : k; };
  }
  col.getElementsByClassName = () => [];
  col.getBoundingClientRect = () => ({ left: parseInt(col.style.left, 10) || 0, top: 0 });
  Object.defineProperty(col, "scrollWidth", { get: () => (pageOf(last, last.data.length - 1) + 1) * W });
  const document = {
    documentElement: { clientWidth: W, clientHeight: 800 },
    body: { className: "", appendChild() {} },
    getElementById: node,
    createElement: () => {
      const el = { style: {}, get offsetWidth() {
        for (const f of this.style.fontFamily.split(",").map(x => x.trim().replace(/"/g, ""))) {
          const w = { monospace: 900, "sans-serif": 700, "bitter-regular": 850, "bitter-italic": 830 }[f];
          if (!f.startsWith("bitter") || has(f + ".ttf")) return w;
        }
      } };
      probes.push(el);
      return el;
    },
  };
  if (range) document.createRange = () => ({
    setStart(n, i) { this.n = n; this.i = i; }, setEnd() {},
    getClientRects() { return [{ left: pageOf(this.n, this.i) * W + col.getBoundingClientRect().left + 22 }]; },
  });
  vm.runInNewContext(script, {
    document, location, history: { replaceState() {} },
    ...(storage ? { localStorage: { getItem: k => store.has(k) ? store.get(k) : null, setItem: (k, v) => store.set(k, v) } } : {}),
    Image: function () { Object.defineProperty(this, "src", { set: v => sent.push(v) }); },
    setTimeout: (f, ms) => { clock.ms += ms; return timers.push(f); }, clearTimeout: k => { timers[k - 1] = null; },
  });
  const page = () => Math.abs(parseInt(col.style.left, 10)) / W;
  const top = () => { let k = 0; for (const x of texts) for (let i = 0; i < x.data.length; i++, k++) if (pageOf(x, i) >= page()) return { x, i, k }; };
  return {
    store, sent, clock, probes, els, texts, location, page, top,
    pages: () => col.scrollWidth / W,
    shows: ({ x, i }) => pageOf(x, i) === page(),
    font: () => col.className, on: () => ["fa", "fc"].filter(id => /\bon\b/.test(els[id].className)).join(),
    pending: () => timers.filter(Boolean).length,
    wait(n) { for (let k = 0; k < n; k++) { const f = timers.findIndex(Boolean); if (f < 0) return; const run = timers[f]; timers[f] = null; run(); } },
    tap: id => assert.equal(els[id].onclick(), false),
    turn(n) { for (let k = 0; k < Math.abs(n); k++) els.vp.onclick({ clientX: n > 0 ? 500 : 50, target: {} }); },
  };
}

test("font switch: on every page of every book, not on the shelf; the font file is only named for Bitter", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const SWITCH = '<a href="#" id="fa" class="f on">Georgia</a><a href="#" id="fc" class="f">Bitter</a>';
  for (const f of fs.readdirSync(path.join(out, "book"))) {
    const html = fs.readFileSync(path.join(out, "book", f), "utf8");
    assert.equal(html.split(SWITCH).length, 2, f);
    assert.ok(html.indexOf(SWITCH) > html.indexOf('id="mode"') && html.indexOf(SWITCH) < html.indexOf('id="pg"'), f);
    assert.deepEqual([...html.matchAll(/url\(([^)]*)\)/g)].map(m => m[1]), ["/font/bitter-regular.ttf", "/font/bitter-italic.ttf"], f);
    assert.doesNotMatch(html.slice(html.lastIndexOf("<script>")), /=>|`|\b(?:let|const|class|Promise)\b|document\.fonts/, f);
  }
  for (const f of ["shelf.html", "fonts.html"]) assert.doesNotMatch(fs.readFileSync(path.join(out, f), "utf8"), /id="fc"/, f);
});

test("font switch: without a choice the page is as before", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const p = openPage(fs.readFileSync(path.join(out, "book", "1-17.html"), "utf8"));
  p.turn(7);
  assert.equal(p.page(), 7);
  assert.equal(p.font(), "");
  assert.equal(p.on(), "fa");
  assert.equal(p.probes.length + p.pending(), 0, "nothing is measured or fetched");
  assert.deepEqual([...p.store.keys()].sort(), ["k_ch", "k_frac", "k_size"]);
  p.tap("fa"); // the font that is on already
  assert.equal(p.page(), 7);
  assert.equal(p.probes.length + p.pending(), 0);
});

test("font switch: the passage stays, there and back, after a reopen and in the next book", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const html = fs.readFileSync(path.join(out, "book", "1-17.html"), "utf8");
  const p = openPage(html), pagesA = p.pages();
  for (const goal of [1, 13, Math.floor(pagesA / 2), pagesA - 1]) {
    p.turn(goal - p.page());
    const first = p.top();
    for (let k = 0; k < 10; k++) {
      p.tap("fc"); p.wait(5);
      assert.equal(p.font(), "fr fi");
      assert.equal(p.on(), "fc");
      assert.ok(p.pages() > pagesA);
      assert.ok(p.shows(first), "passage of page " + goal + " in Bitter");
      p.tap("fa");
      assert.equal(p.font(), "");
      assert.equal(p.on(), "fa");
      assert.equal(p.page(), goal, "no drift");
    }
  }
  p.turn(20 - p.page());
  p.tap("fc"); p.wait(5);
  p.turn(3);
  const page = p.page(), saved = new Map(p.store);
  assert.equal(p.store.get("k_font"), "c");
  let q = p;
  for (let k = 0; k < 10; k++) {
    // The font is not there at once: the text shows in the present font, and nothing is saved from that.
    let there = false;
    q = openPage(html, { store: q.store, has: () => there });
    q.wait(3);
    assert.equal(q.font(), "");
    assert.deepEqual(q.store, saved);
    assert.equal(q.sent.length, 0);
    there = true;
    q.wait(1);
    assert.equal(q.font(), "fr fi");
    assert.equal(q.page(), page, "no drift over reopens");
  }
  const other = openPage(fs.readFileSync(path.join(out, "book", "t-3.html"), "utf8"), { store: q.store });
  other.wait(5);
  assert.equal(other.font(), "fr fi");
  assert.equal(other.page(), 0);
  // The previous chapter opens at its end, also after the font arrives.
  let there = false;
  const back = openPage(html, { store: q.store, has: () => there, hash: "#end" });
  there = true;
  back.wait(5);
  assert.equal(back.page(), back.pages() - 1);
  // The size buttons keep working after a switch.
  back.tap("plus");
  assert.equal(back.page(), back.pages() - 1);
});

test("font switch: a font that does not load, or only half, leaves the text readable", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const html = fs.readFileSync(path.join(out, "book", "1-17.html"), "utf8");
  const p = openPage(html, { has: () => false });
  p.turn(9);
  p.tap("fc"); p.wait(200);
  assert.equal(p.font(), "");
  assert.equal(p.on(), "fa", "the switch shows the font of the text");
  assert.equal(p.els.fc.innerHTML, "Bitter…");
  assert.equal(p.page(), 9);
  p.turn(2);
  assert.equal(p.page(), 11);
  const again = openPage(html, { store: p.store, has: () => false });
  again.wait(200);
  assert.equal(again.page(), 11);
  again.tap("fa");
  assert.equal(again.els.fc.innerHTML, "Bitter");
  assert.equal(again.pending(), 0);

  const half = openPage(html, { has: f => f === "bitter-regular.ttf" });
  half.tap("fc"); half.wait(100);
  assert.equal(half.font(), "fr");
  assert.equal(half.on(), "fc");
});

test("font switch: a browser that cannot measure text keeps the share of the chapter", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const p = openPage(fs.readFileSync(path.join(out, "book", "1-17.html"), "utf8"), { range: false });
  p.turn(20);
  const f = 20 / (p.pages() - 1);
  for (let k = 0; k < 10; k++) {
    p.tap("fc"); p.wait(5);
    assert.equal(p.page(), Math.round(f * (p.pages() - 1)));
    p.tap("fa");
    assert.equal(p.page(), 20);
  }
});

test("font switch: a page without text does not drift either", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const p = openPage(fs.readFileSync(path.join(out, "book", "1-17.html"), "utf8"), { blank: 20 });
  p.turn(20);
  for (let k = 0; k < 10; k++) {
    p.tap("fc"); p.wait(5);
    assert.equal(p.font(), "fr fi");
    p.tap("fa");
    assert.equal(p.page(), 20);
  }
});

// Positions: only the reader's own action moves one. Chapter 1-17 is long, and Bitter needs more pages.
const longChapter = out => fs.readFileSync(path.join(out, "book", "1-17.html"), "utf8");

test("font switch: a new text size in the middle of a chapter keeps the passage", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  for (const has of [() => true, () => false]) {
    const p = openPage(longChapter(out), { has });
    p.tap("fc"); p.wait(5);
    p.turn(Math.floor(p.pages() / 2));
    const first = p.top(), page = p.page(), pages = p.pages(), sent = p.sent.length;
    for (let k = 0; k < 5; k++) {
      p.tap("plus");
      assert.ok(p.pages() > pages);
      assert.ok(p.shows(first), "larger " + k);
    }
    for (let k = 0; k < 8; k++) { p.tap("minus"); assert.ok(p.shows(first), "smaller " + k); }
    for (let k = 0; k < 3; k++) p.tap("plus");
    assert.equal(p.page(), page);
    assert.equal(p.sent.length, sent);
  }
});

test("font switch: without a choice a new text size keeps the share of the chapter, as before", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const p = openPage(longChapter(out));
  p.turn(17);
  for (const id of ["plus", "plus", "minus", "plus"]) {
    const f = p.page() / (p.pages() - 1), sent = p.sent.length;
    p.tap(id);
    assert.equal(p.page(), Math.round(f * (p.pages() - 1)));
    assert.equal(p.store.get("k_frac"), (p.page() / (p.pages() - 1)).toFixed(4));
    assert.equal(p.sent.length, sent + 1);
  }
  const again = openPage(longChapter(out), { store: p.store });
  assert.equal(again.page(), p.page());
  assert.equal(again.sent.length, 1);
});

test("font switch: a chapter opened at its end stays there, also reopened before Bitter arrives", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const store = new Map([["k_font", "c"]]);
  openPage(longChapter(out), { store, hash: "#end", has: () => false }).wait(3);
  let there = false;
  const p = openPage(longChapter(out), { store, has: () => there });
  p.wait(2);
  p.tap("plus"); // still the end, in the other font
  p.tap("minus");
  there = true;
  p.wait(2);
  assert.equal(p.font(), "fr fi");
  assert.equal(p.page(), p.pages() - 1);
});

test("font switch: reopened between the switches, a page known only by its share comes back", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  for (const how of [{ range: false }, { blank: 20 }, {}]) {
    for (const n of [7, 20, 33]) {
      if (how.blank && n !== how.blank) continue;
      const store = new Map(), open = () => openPage(longChapter(out), { store, ...how });
      let p = open();
      p.turn(n);
      for (let k = 0; k < 5; k++) {
        p.tap("fc"); p.wait(5);
        p = open(); p.wait(5);
        assert.equal(p.font(), "fr fi");
        p.tap("fa");
        p = open();
        assert.equal(p.page(), n, JSON.stringify(how) + " round " + k);
      }
    }
  }
});

test("font switch: an idle page and an arriving font write and send nothing", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const store = new Map(), first = openPage(longChapter(out), { store });
  first.turn(12);
  let sent = first.sent.length;
  first.tap("fc"); first.wait(5);
  assert.equal(first.font(), "fr fi");
  assert.equal(first.sent.length, sent, "a switch sends nothing");

  // Meanwhile another device has read on.
  const kept = new Map(store), files = new Set();
  const p = openPage(longChapter(out), { store, srv: { ch: "1-17", f: 0.9 }, has: f => files.has(f) });
  p.wait(3);
  files.add("bitter-regular.ttf"); p.wait(25);
  assert.equal(p.font(), "fr");
  files.add("bitter-italic.ttf"); p.wait(5);
  assert.equal(p.font(), "fr fi");
  assert.equal(p.sent.length, 0);
  assert.deepEqual(store, kept);
  p.turn(1);
  assert.equal(p.sent.length, 1);

  // No localStorage: the server's copy is the only one.
  const bare = openPage(longChapter(out), { storage: false, srv: { ch: "1-17", f: 0.5 } });
  assert.equal(bare.page(), Math.round(0.5 * (bare.pages() - 1)));
  sent = bare.sent.length;
  const passage = bare.top(), page = bare.page();
  bare.tap("fc"); bare.wait(5);
  assert.equal(bare.font(), "fr fi");
  assert.ok(bare.shows(passage));
  bare.tap("fa");
  assert.equal(bare.page(), page);
  assert.equal(bare.sent.length, sent);
  bare.turn(1);
  assert.equal(bare.sent.length, sent + 1);
});

test("font switch: the checks stop after about a minute when a file does not come", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  for (const [file, font] of [["", ""], ["bitter-regular.ttf", "fr"], ["bitter-italic.ttf", ""]]) {
    let late = false;
    const p = openPage(longChapter(out), { has: f => late || f === file });
    p.turn(5);
    p.tap("fc"); p.wait(1000);
    assert.equal(p.pending(), 0, "silent, with " + (file || "no file"));
    assert.ok(p.clock.ms >= 45000 && p.clock.ms <= 70000, p.clock.ms + " ms");
    assert.equal(p.font(), font);
    late = true;
    p.turn(1); // no new check, and the text stays as it is
    assert.equal(p.font(), font);
    p.tap("fc"); // asked again
    assert.equal(p.font(), "fr fi");
    assert.equal(p.pending(), 0);
  }
});

test("font switch: a place saved without a choice keeps its passage when Bitter was chosen in another book", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const store = new Map(), a = openPage(longChapter(out), { store });
  a.turn(12);
  const passage = a.top();
  openPage(fs.readFileSync(path.join(out, "book", "t-3.html"), "utf8"), { store }).tap("fc");
  for (const srv of [null, { ch: "1-17", f: Number(store.get("k_frac")) }]) {
    const st = new Map(store); // once from this browser, once from the server's copy
    if (srv) { st.delete("k_ch"); st.delete("k_frac"); }
    const kept = new Map(st), files = new Set(), p = openPage(longChapter(out), { store: st, srv, has: f => files.has(f) });
    p.wait(2);
    files.add("bitter-regular.ttf").add("bitter-italic.ttf");
    p.wait(2);
    assert.equal(p.font(), "fr fi");
    assert.ok(p.shows({ x: p.texts[a.texts.indexOf(passage.x)], i: passage.i }));
    assert.deepEqual(st, kept);
    assert.equal(p.sent.length, 0);
    p.tap("fa");
    assert.equal(p.page(), 12);
    assert.equal(openPage(longChapter(out), { store: st }).page(), 12);
  }
});

test("font switch: a chapter opened at its end is at its end in every font and size", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const html = id => fs.readFileSync(path.join(out, "book", id + ".html"), "utf8");
  for (const early of [true, false]) for (const chosen of [true, false]) {
    const store = new Map();
    let there = true;
    const first = openPage(html("1-5"), { store });
    if (chosen) { first.tap("fc"); first.wait(3); }
    first.turn(-1);
    assert.equal(first.location.href, "/r/1-4#end");
    there = !early;
    let p = openPage(html("1-4"), { store, hash: "#end", has: () => there });
    p.wait(3);
    const atEnd = what => assert.equal(p.page(), p.pages() - 1, what + JSON.stringify({ early, chosen }));
    atEnd("opened ");
    if (!chosen) { p.tap("fc"); p.wait(3); atEnd("Bitter "); }
    p.tap("fa"); atEnd("Georgia ");
    p.tap("plus"); atEnd("larger ");
    p = openPage(html("1-4"), { store });
    atEnd("reopened ");
    p.tap("minus"); atEnd("smaller ");
    p.tap("fc"); p.wait(3); atEnd("Bitter again ");
    p.tap("fa");
    p.turn(1);
    assert.equal(p.location.href, "/r/1-5");
    // After the reader's own turn the passage counts again.
    p.turn(-2); p.turn(2);
    const own = p.top();
    p.tap("fc"); p.wait(3);
    assert.ok(p.shows(own));
  }
});

test("font switch: a place saved in one text size is found after the size changed in another book", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const html = id => fs.readFileSync(path.join(out, "book", id + ".html"), "utf8");
  for (let n = 1; n < 15; n++) {
    const store = new Map(), a = openPage(html("1-4"), { store });
    a.turn(n);
    const passage = a.top(), other = openPage(html("t-3"), { store });
    other.tap("fc"); other.wait(3);
    other.tap("plus");
    for (let k = 0; k < 2; k++) {
      const p = openPage(html("1-4"), { store });
      p.wait(3);
      assert.equal(p.font(), "fr fi");
      assert.ok(p.shows({ x: p.texts[a.texts.indexOf(passage.x)], i: passage.i }), "page " + n);
      p.tap("fa"); p.tap("minus");
      assert.equal(p.page(), n);
      p.tap("plus"); p.tap("fc");
    }
  }
});

test("font switch: the end of a chapter of one page is not its start", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const html = id => fs.readFileSync(path.join(out, "book", id + ".html"), "utf8");
  for (const reopened of [false, true]) {
    const store = new Map(), first = openPage(html("t-1"), { store });
    for (let k = 0; k < 3; k++) first.tap("minus");
    first.turn(-1);
    assert.equal(first.location.href, "/r/t-0#end");
    let p = openPage(html("t-0"), { store, hash: "#end" });
    assert.equal(p.pages(), 1);
    assert.match(p.sent.join(), /f=0\.0000/); // what is sent stays as it was
    if (reopened) p = openPage(html("t-0"), { store });
    p.tap("fc"); p.wait(3);
    assert.equal(p.pages(), 2);
    assert.equal(p.page(), 1);
    p = openPage(html("t-0"), { store });
    p.wait(3);
    assert.equal(p.page(), 1);
  }
});

// A reader who taps at random. Only a page turn, a chapter newly opened, or (as before) a new text size
// without a choice may move the place. Between those: the passage stays on the page, an end stays the
// end, the same font and size always show the same page, and waiting or reopening saves nothing.
test("font switch: a random walk moves the place only by the reader's own page turn", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const htmls = new Map(), html = id => htmls.get(id) || htmls.set(id, fs.readFileSync(path.join(out, "book", id + ".html"), "utf8")).get(id);
  const steps = Number(process.env.WALK_STEPS) || 1500;
  const counts = {};
  [{}, { range: false }, { blank: 9 }, {}].forEach((how, seed) => {
    let rnd = 1000 + seed;
    const random = n => { rnd = (rnd * 1103515245 + 12345) % 2147483648; return Math.floor(rnd / 65536) % n; };
    const key = id => /^t/.test(id) ? "kt" : "k";
    const store = new Map(), srv = {}, last = {}, log = [];
    let p, id, place, sent, there, cached = false;
    const say = () => "mode " + seed + ": " + log.slice(-25).join(", ");
    const isOwn = (q = p) => { // the place is now what the page shows
      const top = q.top();
      place = { passage: top && how.range !== false && q.shows(top) ? { n: q.texts.indexOf(top.x), i: top.i } : null, pages: new Map() };
    };
    // Without a choice the end is laid out by its share, as before: in a chapter of one page that is 0.
    const endMoved = () => {
      if (place.end && !store.has("k_font") && p.page() < p.pages() - 1) { const { size } = place; isOwn(); place.size = size; }
    };
    const check = () => {
      for (; sent < p.sent.length; sent++) {
        const m = /ch=([^&]+)&f=([0-9.]+)/.exec(p.sent[sent]);
        srv[key(m[1])] = { ch: m[1], f: Number(m[2]) };
      }
      if (place.end) assert.equal(p.page(), p.pages() - 1, "not at the end; " + say());
      if (place.passage) assert.ok(p.shows({ x: p.texts[place.passage.n], i: place.passage.i }), "passage lost; " + say());
      const layout = p.font() + "/" + (store.get("k_fs") || 28);
      if (!place.pages.has(layout)) place.pages.set(layout, p.page());
      assert.equal(p.page(), place.pages.get(layout), "drift; " + say());
    };
    const open = (to, hash = "") => {
      if (id) last[key(id)] = { id, place, size: place.size };
      const was = last[key(to)], saved = store.get(key(to) + "_ch") === to && !hash, before = new Map(store);
      const size = store.get("k_fs") || "28";
      there = cached && random(2) === 0;
      id = to; sent = 0;
      const srvPos = srv[key(to)] || null;
      p = openPage(html(to), { store, hash, srv: srvPos, has: () => there, ...how });
      const chosen = store.has("k_font");
      if (saved && chosen) { assert.deepEqual(store, before, "reopening saved; " + say()); assert.equal(p.sent.length, 0, say()); }
      // Without a choice a share opened in another size shows, and saves, another page: as before.
      if (hash) place = { end: true, pages: new Map() };
      else if (saved && was && was.id === to && (chosen || was.size === size)) place = was.place;
      // A share names the page of the present font, though Bitter may be there at once.
      else isOwn(openPage(html(to), { store: before, srv: srvPos, has: () => false, ...how }));
      place.size = size;
      endMoved();
    };
    open("1-5");
    check();
    for (let k = 0; k < steps; k++) {
      const what = ["turn", "turn", "turn", "fa", "fc", "fc", "plus", "minus", "reopen", "book", "font", "wait", "wait", "jump", "wipe"][random(15)];
      counts[what] = (counts[what] || 0) + 1;
      if (what === "turn") {
        const by = random(2) ? 1 : -1, n = 1 + random(9);
        log.push("turn " + by * n);
        for (let i = 0; i < n && !p.location.href; i++) {
          const page = p.page();
          p.turn(by);
          if (p.page() !== page) { isOwn(); place.size = store.get("k_fs") || "28"; }
        }
        const m = /^\/r\/([^#]+)(#end)?$/.exec(p.location.href);
        check();
        if (m) { log.push(p.location.href); counts.chapter = (counts.chapter || 0) + 1; open(m[1], m[2]); }
      } else if (what === "font") {
        log.push("font arrives");
        there = cached = true;
      } else if (what === "wait") {
        const n = random(4) ? 1 + random(4) : 100, before = new Map(store), had = p.sent.length;
        log.push("wait " + n);
        p.wait(n);
        assert.deepEqual(store, before, "waiting saved; " + say());
        assert.equal(p.sent.length, had, say());
      } else if (what === "reopen") {
        log.push("reopen " + id);
        open(id);
      } else if (what === "book" || what === "jump") {
        // The other book where it was left, or any chapter from the contents.
        const k = what === "book" ? (key(id) === "k" ? "kt" : "k") : key(id);
        const to = what === "book" ? store.get(k + "_ch") || (k === "k" ? "1-5" : "t-3") : k === "k" ? ["1-4", "1-17", "2-15"][random(3)] : ["t-1", "t-0", "t-20"][random(3)];
        log.push("open " + to);
        open(to);
      } else if (what === "wipe") {
        if (random(6)) continue;
        log.push("wiped");
        store.clear(); id = null; for (const b in last) delete last[b];
        open(srv.k ? srv.k.ch : "1-5");
      } else {
        const size = store.get("k_fs"), chosen = store.has("k_font"), had = p.sent.length;
        log.push(what);
        p.tap(what);
        if (!chosen && (what === "plus" || what === "minus")) {
          if (place.end) endMoved(); else isOwn();
          place.size = store.get("k_fs") || "28";
        } else assert.equal(p.sent.length, had, say());
      }
      check();
    }
  });
  if (process.env.WALK_STEPS) console.log(JSON.stringify(counts));
});
