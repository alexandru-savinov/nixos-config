// Puts root's read rule (argument 1, a "permissions" object) back into its
// Claude Code settings when it is missing there. Leaves everything else, and a
// file that already has the rule, as it is. Works only on a regular file and a
// folder of the account's own. Exits 2 when that is not so or the file cannot
// be used, so that `claude` does not start without the rule.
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
const dir = process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), ".claude");
let file = path.join(dir, "settings.json");
let temporary;
try {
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
  const folders = permissions.additionalDirectories ?? [];
  if (!isObject(settings) || !isObject(permissions) || !Array.isArray(folders)) stop("not a settings object");
  const missing = rule.additionalDirectories.filter((d) => !folders.includes(d));
  if (permissions.blockReadsOutsideWorkingDirectories !== true || missing.length > 0) {
    settings.permissions = { ...permissions, ...rule, additionalDirectories: [...folders, ...missing] };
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
