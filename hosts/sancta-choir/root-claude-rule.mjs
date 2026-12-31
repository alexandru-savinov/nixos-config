// Puts root's read rule (argument 1, a "permissions" object) back into its
// Claude Code settings when it is missing there. Leaves everything else, and a
// file that already has the rule, as it is. Exits 2 when the file cannot be
// used, so that `claude` does not start without the rule.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const isObject = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
const rule = JSON.parse(process.argv[2]);
const dir = process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), ".claude");
let file = path.join(dir, "settings.json");
try {
  let settings = {};
  let mode = 0o600;
  try {
    file = fs.realpathSync(file);
    const text = fs.readFileSync(file, "utf8");
    mode = fs.statSync(file).mode & 0o777;
    if (text.trim() !== "") settings = JSON.parse(text);
  } catch (e) {
    if (e.code !== "ENOENT") throw e;
    fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  }
  const permissions = settings?.permissions ?? {};
  const own = permissions.additionalDirectories ?? [];
  if (!isObject(settings) || !isObject(permissions) || !Array.isArray(own)) throw new Error("not a settings object");
  const missing = rule.additionalDirectories.filter((d) => !own.includes(d));
  if (permissions.blockReadsOutsideWorkingDirectories !== true || missing.length > 0) {
    settings.permissions = { ...permissions, ...rule, additionalDirectories: [...own, ...missing] };
    const temporary = `${file}.${process.pid}.tmp`;
    fs.writeFileSync(temporary, JSON.stringify(settings, null, 2) + "\n", { flag: "wx", mode });
    fs.renameSync(temporary, file);
  }
} catch (e) {
  // The message of a parse error can quote the file, so only its kind is told.
  console.error(`claude: ${file} cannot be used (${e.code ?? e.name}); repair it first`);
  process.exit(2);
}
