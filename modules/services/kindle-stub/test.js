const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const vm = require("node:vm");
const { spawnSync } = require("node:child_process");
const { test } = require("node:test");

const [build, tpl, kapitan, dochka, pictures, tom] = process.argv.slice(2);

function fixture(t, editPictures, editText) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kindle-test-"));
  t.after(() => fs.rmSync(dir, { recursive: true }));
  const spec = JSON.parse(fs.readFileSync(pictures, "utf8"));
  if (editPictures) editPictures(spec);
  const pics = path.join(dir, "pictures.json");
  fs.writeFileSync(pics, JSON.stringify(spec));
  const text = path.join(dir, "tom.wiki");
  fs.writeFileSync(text, editText ? editText(fs.readFileSync(tom, "utf8")) : fs.readFileSync(tom));
  const out = path.join(dir, "reader");
  const result = spawnSync(process.execPath, [build, tpl, out, kapitan, dochka, pics, text], { encoding: "utf8" });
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
  assert.deepEqual(books.map(book => book.slug), ["kapitan", "dochka", "tomsawyer"]);
  const tomBook = books[2];
  assert.deepEqual(tomBook.ids, ["t-0", ...Array.from({ length: 36 }, (_, index) => "t-" + (index + 1))]);
  assert.ok(tomBook.imgs.length >= 15 && tomBook.imgs.length <= 20);
  const shelf = fs.readFileSync(path.join(out, "shelf.html"), "utf8");
  assert.equal((shelf.match(/href="\/b\//g) || []).length, 3);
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

test("repagination cannot float a Tom Sawyer plate before its anchor", t => {
  const { out, result } = fixture(t);
  assert.equal(result.status, 0, result.stderr);
  const html = fs.readFileSync(path.join(out, "book", "t-1.html"), "utf8");
  const source = html.slice(html.indexOf("  function nextEl("), html.indexOf("  // Memory:"));

  // The earlier paragraph ends at a page boundary. The anchor starts the
  // next page and the following paragraph is a better fit than the anchor.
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
  assert.deepEqual(children, [earlier, anchor, later, marker, plate]);
  assert.equal(marker.home, anchor);
});
