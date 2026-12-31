// Puts root's read rule (argument 1, a "permissions" object) back into its
// Claude Code settings when they differ there; the list of folders is the rule's
// own and nothing besides. Leaves everything else, and a file that already has
// the rule, as it is. Works only on a regular file and a
// folder of the account's own; the folders above that one are not judged.
// Exits 2 when that is not so or the file cannot be used, so that `claude` does
// not start without the rule.
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const isObject = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
const stop = (code) => {
  throw Object.assign(new Error(code), { code });
};
const own = (stat) => stat.uid === process.getuid() || stop("not this account's own");
const rule = JSON.parse(process.argv[2]);
const dir = path.resolve(process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), ".claude"));
let file = path.join(dir, "settings.json");
let temporary;
try {
  // The folder itself, or the nearest one above it that is already there.
  let there = dir;
  while (!fs.lstatSync(there, { throwIfNoEntry: false })) there = path.dirname(there);
  own(fs.statSync(there));
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  let settings = {};
  let mode = 0o600;
  // lstat: a link that leads nowhere is not the same as no file.
  if (fs.lstatSync(file, { throwIfNoEntry: false })) {
    file = fs.realpathSync(file);
    // Judged and read through one descriptor; NONBLOCK so a pipe cannot hang.
    const { O_RDONLY, O_NOFOLLOW, O_NONBLOCK } = fs.constants;
    const fd = fs.openSync(file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    const stat = fs.fstatSync(fd);
    if (!stat.isFile()) stop("not a regular file");
    own(stat);
    mode = stat.mode & 0o777;
    const text = fs.readFileSync(fd, "utf8");
    fs.closeSync(fd);
    if (text.trim() !== "") settings = JSON.parse(text);
  }
  own(fs.statSync(path.dirname(file)));
  const permissions = settings?.permissions ?? {};
  if (!isObject(settings) || !isObject(permissions)) stop("not a settings object");
  if (Object.keys(rule).some((k) => JSON.stringify(permissions[k]) !== JSON.stringify(rule[k]))) {
    settings.permissions = { ...permissions, ...rule };
    const name = `${file}.${crypto.randomUUID()}.tmp`;
    const out = fs.openSync(name, "wx", mode);
    temporary = name;
    fs.writeFileSync(out, JSON.stringify(settings, null, 2) + "\n");
    fs.closeSync(out);
    fs.renameSync(name, file);
  }
} catch (e) {
  if (temporary) fs.rmSync(temporary, { force: true });
  // The message of a parse error can quote the file, so only its kind is told.
  console.error(`claude: ${file} cannot be used (${e.code ?? e.name}); repair it first`);
  process.exit(2);
}
