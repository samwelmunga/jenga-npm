/**
 * jenga jobs - guided setup of the recurring job (E107_S06; this file's read-only core is E107_S06_T01)
 *
 *   jenga jobs                  the wizard: show the state, offer the cleanup-session entry, offer the trigger
 *   jenga jobs setup            same as bare `jenga jobs`
 *   jenga jobs status           print the state as plain text; writes nothing
 *   jenga jobs [setup] --dry-run  print the state, the steps the wizard takes and the installer's own plan; writes nothing
 *   jenga jobs --help           this usage and the exit-code table
 *
 * A THIN ORCHESTRATOR. It re-implements nothing the scripts already do:
 *   scripts/jobs-entry.sh     list / add the registry entries (project/configs/jobs.json), validation included
 *   scripts/jobs-install.sh   --status / --dry-run / --install of the launchd or cron trigger; backend choice is its own
 *   scripts/validate-jobs.sh  registry validation, reached through jobs-entry.sh only
 * Scripts are looked up in <root>/scripts/ first, else <root>/node_modules/@jenga-ai/agent/scripts/ (the order
 * jobs-install.sh uses for its own helpers); a missing one is exit 3 naming it, never a guess. The project root is
 * `scripts/resolve-root.sh --strict root` (upward search, JENGA_PROJECT_ROOT honoured), not a second search here.
 *
 * Deterministic: no model call, no network, Node built-ins only. This module never types an answer for the installer.
 *
 * THE WIZARD (E107_S06_T02), steps in this order, each a numbered menu with free text as the last option:
 *   1 state    the registry entries, tick_minutes and whether the trigger is installed (read-only)
 *   2 entry    only when no entry `cleanup-session` exists: plain-words explanation, then add it at every 4th tick, add it
 *              with another N (validated integer >= 1), skip, or other; an explicit y/N confirm shows the exact
 *              `jobs-entry.sh add ...` call before it is made. The entry is added ONLY through `jobs-entry.sh add`.
 *   3 trigger  skipped when already installed. Else the installer's own `--dry-run` plan is printed unchanged, then:
 *              install now, show the command only, skip, or other. "Install now" hands the terminal to
 *              `jobs-install.sh --install` (stdio inherited), so the installer's own typed confirmation is the only
 *              consent. This module writes nothing to the installer's stdin, passes it no bypass and no override, and
 *              never starts it without a terminal on both stdin and stdout.
 * Declining one step leaves the other available; declining both exits 0 with nothing changed. End of input or Ctrl-C at a
 * prompt stops the wizard there (exit 0, nothing further changed).
 * With NO TERMINAL (stdin or stdout not a TTY) the wizard asks nothing and changes nothing: it prints the state, the
 * installer's plan and the exact commands to run yourself, and exits 0.
 * Test seams (opts of runJobs): `prompt(question) -> Promise<string|null>` (null is end of input), `tty` (boolean, replaces
 * the process.stdin/stdout isTTY check), `exec(file, args, options)` (replaces spawnSync for the one installer hand-off).
 *
 * Exit codes (ONE table, EXIT below; the header and --help are rendered from it):
 *   0 ok (also: no terminal, so only the plan and the commands were printed; also: every step declined), 2 usage error,
 *   3 a required script or jq is missing, 4 the project root or the registry could not be resolved, 5 a script step failed
 *   (the script's name and its exit code are printed; for the installer a one-line reason is added: its 5 no terminal,
 *   6 not confirmed, 7 refused, 1 failed).
 *
 * getJobsState() is exported for `jenga doctor` (E107_S06_T03). Stable shape:
 *   { ok: true,  root, scriptsDir, scripts: {<name>: absolute path}, registry, entries: [{id, kind, ref, every_n}], tickMinutes,
 *     triggerInstalled, backend, installerStatus }                       triggerInstalled is true, false or null (unknown); backend is a string or null
 *   { ok: false, code, message, script?, exitCode? }    code is one of the EXIT values above; it never throws, never writes
 */
import fs from "node:fs";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));

/** The package's own scripts directory (this file lives at <package>/lib/commands/jobs.js). */
const PACKAGE_SCRIPTS = path.join(__dirname, "..", "..", "scripts");

/** The one exit-code table. Keys are the names the code uses; the text is what the header and --help print. */
export const EXIT = Object.freeze({ ok: 0, usage: 2, missing: 3, unresolved: 4, step_failed: 5 });

const EXIT_TEXT = Object.freeze({
  0: "ok (also: no terminal, so only the plan and the commands were printed; also: every step declined)",
  2: "usage error (unknown subcommand or flag)",
  3: "a required script or jq is missing (the one that is missing is named)",
  4: "the project root or the registry could not be resolved",
  5: "a script step failed (the failing script's name and exit code are printed; for the installer also why: 5 no terminal, 6 not confirmed, 7 refused, 1 failed)",
});

export const EXIT_TABLE = Object.keys(EXIT_TEXT)
  .map((c) => `  ${c}  ${EXIT_TEXT[c]}`)
  .join("\n");

export const JOBS_USAGE = [
  "usage: jenga jobs                     guided setup of the recurring job (entry and trigger)",
  "       jenga jobs setup               same as bare `jenga jobs`",
  "       jenga jobs status              show the registry entries, tick_minutes and whether the trigger is installed",
  "       jenga jobs [setup] --dry-run   show the steps the wizard takes and the installer's plan; writes nothing",
  "       jenga jobs --help              this text",
  "",
  "Scripts are taken from <project>/scripts/, else <project>/node_modules/@jenga-ai/agent/scripts/.",
  "The wizard never answers the installer's own confirmation; with no terminal it installs and changes nothing and prints the commands.",
  "",
  "Exit codes:",
  EXIT_TABLE,
].join("\n");

/** The entry the wizard offers (E107_S06 design table). Exported so T02 and the docs share one definition. */
export const CLEANUP_ENTRY = Object.freeze({ id: "cleanup-session", kind: "workflow", ref: "cleanup-session", every_n: 4 });

const JOB_SCRIPTS = ["jobs-entry.sh", "jobs-install.sh", "validate-jobs.sh"];

const fail = (code, message, extra = {}) => ({ ok: false, code, message, ...extra });

function isFile(p) {
  try {
    return fs.statSync(p).isFile();
  } catch {
    return false;
  }
}

/** First existing `<dir>/<name>` among the candidate directories, or null. */
function firstScript(name, dirs) {
  for (const d of dirs) {
    const p = path.join(d, name);
    if (isFile(p)) return p;
  }
  return null;
}

/** Project-first, node_modules-second. Exported for the tests and for T02. */
export function scriptDirs(root) {
  return [path.join(root, "scripts"), path.join(root, "node_modules", "@jenga-ai", "agent", "scripts")];
}

function haveJq(env) {
  const r = spawnSync("jq", ["--version"], { env, encoding: "utf8" });
  return !r.error && r.status === 0;
}

function bash(script, args, { cwd, env }) {
  const r = spawnSync("bash", [script, ...args], { cwd, env, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
  return { status: r.error ? 127 : r.status === null ? 128 : r.status, stdout: r.stdout || "", stderr: r.stderr || "" };
}

/**
 * Resolve the project root with scripts/resolve-root.sh. That script has to be found before the root is known, so it
 * is looked for in $JENGA_PROJECT_ROOT/scripts, <cwd>/scripts, <cwd>/node_modules/@jenga-ai/agent/scripts and last in
 * the package's own scripts directory (which is the same directory as the second node_modules path in a consumer).
 */
function resolveRoot({ cwd, env }) {
  const dirs = [];
  if (env.JENGA_PROJECT_ROOT) dirs.push(path.join(env.JENGA_PROJECT_ROOT, "scripts"));
  dirs.push(...scriptDirs(cwd), PACKAGE_SCRIPTS);
  const rr = firstScript("resolve-root.sh", dirs);
  if (!rr) return fail(EXIT.missing, "required script not found: resolve-root.sh", { script: "resolve-root.sh" });
  const r = bash(rr, ["--strict", "root"], { cwd, env });
  const root = r.stdout.trim();
  if (r.status !== 0 || !root) {
    const why = (r.stderr.trim() || `exit ${r.status}`).split("\n")[0];
    return fail(EXIT.unresolved, `the project root could not be resolved: ${why}`, { script: "resolve-root.sh", exitCode: r.status });
  }
  return { ok: true, root };
}

/**
 * Collect the state of the recurring job without writing anything.
 * @param {object} [opts]
 * @param {string} [opts.root]  project root; when absent it is resolved from cwd with resolve-root.sh (JENGA_PROJECT_ROOT honoured)
 * @param {string} [opts.cwd]   default process.cwd()
 * @param {object} [opts.env]   default process.env
 */
export function getJobsState(opts = {}) {
  const cwd = opts.cwd || process.cwd();
  const env = { ...(opts.env || process.env) };

  let root = opts.root;
  if (root) {
    env.JENGA_PROJECT_ROOT = root; // the caller named the root; the scripts must agree with it
  } else {
    const r = resolveRoot({ cwd, env });
    if (!r.ok) return r;
    root = r.root;
  }

  const dirs = scriptDirs(root);
  const found = {};
  for (const name of JOB_SCRIPTS) {
    found[name] = firstScript(name, dirs);
    if (!found[name]) {
      return fail(EXIT.missing, `required script not found: ${name} (looked in ${dirs.join(" and ")})`, { script: name });
    }
  }
  if (!haveJq(env)) return fail(EXIT.missing, "jq is not installed (the jobs scripts need it)", { script: "jq" });

  const run = (name, args) => {
    const r = bash(found[name], args, { cwd: root, env });
    return r;
  };
  const stepFailed = (name, r) => {
    const why = (r.stderr.trim() || r.stdout.trim()).split("\n")[0];
    return fail(EXIT.step_failed, `${name} exited ${r.status}${why ? `: ${why}` : ""}`, { script: name, exitCode: r.status });
  };

  const p = run("jobs-entry.sh", ["path"]);
  const registry = p.stdout.trim();
  if (p.status !== 0 || !registry) {
    return fail(EXIT.unresolved, `the registry could not be resolved: jobs-entry.sh path exited ${p.status}`, { script: "jobs-entry.sh", exitCode: p.status });
  }
  let doc;
  try {
    doc = JSON.parse(fs.readFileSync(registry, "utf8"));
  } catch (e) {
    return fail(EXIT.unresolved, `the registry could not be read: ${registry} (${e.message})`, { script: "jobs-entry.sh" });
  }

  const l = run("jobs-entry.sh", ["list"]);
  if (l.status !== 0) return stepFailed("jobs-entry.sh", l);
  const entries = l.stdout
    .split("\n")
    .filter((line) => line.trim() !== "")
    .map((line) => {
      const [id, kind, ref, everyN] = line.split("\t");
      return { id, kind, ref, every_n: Number(everyN) };
    });

  const s = run("jobs-install.sh", ["--status"]);
  if (s.status !== 0) return stepFailed("jobs-install.sh", s);
  const inst = /^Installed:\s*(.*)$/m.exec(s.stdout);
  const be = /^Backend:\s*(\S+)/m.exec(s.stdout);
  let triggerInstalled = null;
  if (inst) {
    if (/^yes\b/.test(inst[1])) triggerInstalled = true;
    else if (/^no\b/.test(inst[1])) triggerInstalled = false;
  }

  return {
    ok: true,
    root,
    scriptsDir: path.dirname(found["jobs-entry.sh"]),
    scripts: { ...found },
    registry,
    entries,
    tickMinutes: Number.isInteger(doc.tick_minutes) ? doc.tick_minutes : null,
    triggerInstalled,
    backend: be ? be[1] : null,
    installerStatus: s.stdout.trimEnd(),
  };
}

// ---------------------------------------------------------------------------------------------------------------
// output

function out(io, text) {
  io.stdout.write(`${text}\n`);
}

function usageError(io, message) {
  io.stderr.write(`${message}\n${JOBS_USAGE}\n`);
  return EXIT.usage;
}

function failureLine(io, state) {
  io.stderr.write(`jenga jobs: ${state.message}\n`);
  return state.code;
}

/** Plain-text rendering of getJobsState(). */
export function renderState(state) {
  const lines = [
    "Recurring jobs",
    `  Project root:   ${state.root}`,
    `  Registry:       ${state.registry}`,
    `  tick_minutes:   ${state.tickMinutes === null ? "unknown" : state.tickMinutes}`,
  ];
  if (state.entries.length === 0) {
    lines.push("  Entries:        none");
  } else {
    lines.push(`  Entries (${state.entries.length}):`);
    for (const e of state.entries) {
      const every =
        state.tickMinutes === null || !Number.isFinite(e.every_n)
          ? `every ${e.every_n} tick(s)`
          : `every ${e.every_n} tick(s), about every ${e.every_n * state.tickMinutes} min`;
      lines.push(`    ${e.id}  (${e.kind} ${e.ref}, ${every})`);
    }
  }
  const trig = state.triggerInstalled === true ? "installed" : state.triggerInstalled === false ? "not installed" : "unknown";
  lines.push(`  Trigger:        ${trig}${state.backend ? ` (${state.backend})` : ""}`);
  lines.push("", "Installer status (scripts/jobs-install.sh --status):");
  for (const l of state.installerStatus.split("\n")) lines.push(`  ${l}`);
  return lines.join("\n");
}

/** The calls the wizard will make, as printed text. `entryPresent` decides whether step 2 is skipped. */
function wizardSteps(state) {
  const has = state.entries.some((e) => e.id === CLEANUP_ENTRY.id);
  const entry = state.scripts["jobs-entry.sh"];
  const inst = state.scripts["jobs-install.sh"];
  const lines = [
    "Steps the wizard will take, in this order (each is a numbered menu with free text last):",
    "  1. Show the state above.   [jobs-entry.sh list, jobs-install.sh --status]",
  ];
  if (has) {
    lines.push(`  2. Offer the ${CLEANUP_ENTRY.id} entry: already in the registry, so this step is skipped and nothing is added twice.`);
  } else {
    lines.push(
      `  2. Offer the ${CLEANUP_ENTRY.id} entry (every ${CLEANUP_ENTRY.every_n} ticks by default; you may pick another N or skip).`,
      "     It would run, only after you accept:",
      `       bash ${entry} add --id ${CLEANUP_ENTRY.id} --kind ${CLEANUP_ENTRY.kind} --ref ${CLEANUP_ENTRY.ref} --every-n ${CLEANUP_ENTRY.every_n}`,
    );
  }
  lines.push(
    "  3. Offer the system trigger: print the installer's plan first, then, on your go-ahead and only with a terminal, hand the",
    "     terminal to the installer, which asks for its own typed yes (the wizard never answers it):",
    `       bash ${inst} --dry-run`,
    `       bash ${inst} --install`,
    "     With no terminal nothing is installed; the plan and the exact command are printed.",
  );
  return lines.join("\n");
}

// ---------------------------------------------------------------------------------------------------------------
// modes

function runStatus(io, opts) {
  const state = getJobsState(opts);
  if (!state.ok) return failureLine(io, state);
  out(io, renderState(state));
  return EXIT.ok;
}

function runDryRun(io, opts) {
  const state = getJobsState(opts);
  if (!state.ok) return failureLine(io, state);
  out(io, "jenga jobs --dry-run: nothing will be written, installed or logged.\n");
  out(io, renderState(state));
  out(io, `\n${wizardSteps(state)}\n`);
  const env = { ...(opts.env || process.env), JENGA_PROJECT_ROOT: state.root };
  const inst = state.scripts["jobs-install.sh"];
  const r = bash(inst, ["--dry-run"], { cwd: state.root, env });
  if (r.status !== 0) {
    io.stderr.write(`jenga jobs: jobs-install.sh --dry-run exited ${r.status}\n${r.stderr}`);
    return EXIT.step_failed;
  }
  out(io, "Installer plan (scripts/jobs-install.sh --dry-run):");
  for (const l of r.stdout.trimEnd().split("\n")) out(io, `  ${l}`);
  return EXIT.ok;
}

// ---------------------------------------------------------------------------------------------------------------
// the wizard (E107_S06_T02)

/** Answers that count as agreement to this wizard's own y/N questions (never anything given to the installer). */
const AGREE = new Set(["y", "yes"]);
const MAX_TRIES = 3;

/** Thrown when input ends or the user presses Ctrl-C at a prompt: the wizard stops there, nothing further changes. */
class WizardStop extends Error {}

/**
 * A prompt function over readline: `ask(question) -> Promise<string|null>` (null: end of input or Ctrl-C). One readline
 * interface is created and closed per question, so stdin is released (paused, raw mode restored) before the terminal is
 * handed to the installer. Exported so the tests can see what the real one looks like; they inject their own.
 */
export function createPrompt({ input = process.stdin, output = process.stdout } = {}) {
  return (question) =>
    new Promise((resolve) => {
      const rl = createInterface({ input, output });
      let done = false;
      const finish = (value) => {
        if (done) return;
        done = true;
        rl.close();
        resolve(value);
      };
      rl.on("close", () => finish(null));
      rl.on("SIGINT", () => {
        output.write("\n");
        finish(null);
      });
      rl.question(question, (answer) => finish(answer));
    });
}

async function ask(ctx, question) {
  const a = await ctx.ask(question);
  if (a === null || a === undefined) throw new WizardStop();
  return String(a).trim();
}

/**
 * A numbered menu with free text as the last option. Returns the chosen number (1..options.length+1; the last is the
 * free-text option) or 0 after MAX_TRIES invalid answers (treated as a decline by the caller).
 */
async function pick(ctx, title, options) {
  const n = options.length + 1;
  out(ctx.io, `\n${title}`);
  options.forEach((o, i) => out(ctx.io, `  ${i + 1}. ${o}`));
  out(ctx.io, `  ${n}. Other (describe below)`);
  for (let t = 0; t < MAX_TRIES; t++) {
    const a = await ask(ctx, `Choose 1-${n}: `);
    if (/^[0-9]+$/.test(a) && Number(a) >= 1 && Number(a) <= n) return Number(a);
    out(ctx.io, `"${a}" is not one of 1-${n}.`);
  }
  out(ctx.io, "No valid choice; this step is skipped.");
  return 0;
}

/** Free text, validated as it is given: validate(text) returns {value} or {error}. Returns the value or undefined. */
async function freeText(ctx, question, validate) {
  for (let t = 0; t < MAX_TRIES; t++) {
    const a = await ask(ctx, question);
    const v = validate(a);
    if (!v.error) return v.value;
    out(ctx.io, v.error);
  }
  out(ctx.io, "No valid answer; this step is skipped.");
  return undefined;
}

async function confirm(ctx, question) {
  const a = await ask(ctx, `${question} [y/N] `);
  return AGREE.has(a.toLowerCase());
}

const SAFE_ARG = /^[A-Za-z0-9_@%+=:,./-]+$/;
/** A path or word as it would be typed in a shell: left alone when plain, single-quoted otherwise. */
function shq(s) {
  return SAFE_ARG.test(s) ? s : `'${String(s).replace(/'/g, `'\\''`)}'`;
}

/** "about every 60 minutes (hourly)" from the entry's every_n and the registry's tick_minutes. */
export function describeInterval(everyN, tickMinutes) {
  if (!Number.isInteger(tickMinutes)) return `every ${everyN} tick${everyN === 1 ? "" : "s"}`;
  const m = everyN * tickMinutes;
  const extra = m === 60 ? " (hourly)" : m > 60 && m % 60 === 0 ? ` (every ${m / 60} hours)` : "";
  return `every ${everyN} tick${everyN === 1 ? "" : "s"}, about every ${m} minutes${extra}`;
}

function entryAddArgs(n) {
  return ["add", "--id", CLEANUP_ENTRY.id, "--kind", CLEANUP_ENTRY.kind, "--ref", CLEANUP_ENTRY.ref, "--every-n", String(n)];
}

const entryCommand = (state, n) => `bash ${[shq(state.scripts["jobs-entry.sh"]), ...entryAddArgs(n)].join(" ")}`;
const installCommand = (state) => `bash ${shq(state.scripts["jobs-install.sh"])} --install`;

function explainEntry(io, state) {
  out(
    io,
    [
      `The ${CLEANUP_ENTRY.id} entry (what it does, unattended):`,
      "  Once the trigger is installed, the tick runs this job by itself, with no session open and nobody to ask.",
      "  It does exactly two things:",
      "    - it ends orphaned, aged scratchpad wait loops only: forgotten `until ...; do sleep N; done` loops that no live",
      "      session sits above any more and that are older than the age threshold (j.reap --scratchpad);",
      "    - it removes provably-safe worktrees and branches only (j.tidy --auto-safe): clean tree, nothing the target branch",
      "      lacks, no live process inside.",
      "  It never touches a dirty worktree, an unmerged branch, a live session or anything younger than the threshold.",
      `  The default is ${describeInterval(CLEANUP_ENTRY.every_n, state.tickMinutes)}.`,
    ].join("\n"),
  );
}

/** Run `jobs-entry.sh add` for cleanup-session, relaying its output verbatim. Returns 0 or the failure's exit code. */
function addEntry(ctx, n) {
  const script = ctx.state.scripts["jobs-entry.sh"];
  out(ctx.io, "Adding the entry (the validator checks the whole registry, which can take a while on a slow machine)...");
  const r = bash(script, entryAddArgs(n), { cwd: ctx.state.root, env: ctx.scriptEnv });
  if (r.stdout) ctx.io.stdout.write(r.stdout.endsWith("\n") ? r.stdout : `${r.stdout}\n`);
  if (r.stderr) ctx.io.stderr.write(r.stderr.endsWith("\n") ? r.stderr : `${r.stderr}\n`);
  if (r.status !== 0) ctx.io.stderr.write(`jenga jobs: jobs-entry.sh exited ${r.status}; the entry was not added.\n`);
  return r.status;
}

const validateN = (text) =>
  /^[1-9][0-9]{0,8}$/.test(text) ? { value: Number(text) } : { error: `"${text}" is not an integer of at least 1 (for example 4).` };

/** Step 2. Returns {code} (non-zero ends the wizard) and what happened for the summary. */
async function stepEntry(ctx) {
  const { io, state } = ctx;
  out(io, "\nStep 2 of 3: the cleanup-session entry");
  if (state.entries.some((e) => e.id === CLEANUP_ENTRY.id)) {
    out(io, `  The ${CLEANUP_ENTRY.id} entry is already in the registry; nothing is added.`);
    return { code: 0, result: "already present" };
  }
  explainEntry(io, state);
  const choice = await pick(ctx, "What would you like to do?", [
    `Add it, ${describeInterval(CLEANUP_ENTRY.every_n, state.tickMinutes)}`,
    "Add it with another N (it then runs every Nth tick)",
    "Skip it",
  ]);
  let n;
  if (choice === 1) n = CLEANUP_ENTRY.every_n;
  else if (choice === 2) n = await freeText(ctx, "N (an integer of at least 1): ", validateN);
  else if (choice === 4) {
    const v = await freeText(ctx, "An integer N to add the entry every Nth tick, or `skip`: ", (t) =>
      /^skip$/i.test(t) ? { value: null } : validateN(t),
    );
    n = v;
  }
  if (n === undefined || n === null) {
    out(io, "  Skipped; the registry is unchanged.");
    return { code: 0, result: "skipped" };
  }
  out(io, `  ${CLEANUP_ENTRY.id} would run ${describeInterval(n, state.tickMinutes)}.`);
  out(io, `  This runs: ${entryCommand(state, n)}`);
  if (!(await confirm(ctx, "Add the entry now?"))) {
    out(io, "  Not added; the registry is unchanged.");
    return { code: 0, result: "declined" };
  }
  const code = addEntry(ctx, n);
  if (code !== 0) return { code: EXIT.step_failed, result: "failed" };
  return { code: 0, result: `added (every ${n} tick${n === 1 ? "" : "s"})` };
}

/** The installer's own --dry-run plan, printed unchanged. Returns 0 or EXIT.step_failed. */
function printInstallerPlan(ctx) {
  const r = bash(ctx.state.scripts["jobs-install.sh"], ["--dry-run"], { cwd: ctx.state.root, env: ctx.scriptEnv });
  if (r.status !== 0) {
    ctx.io.stderr.write(`jenga jobs: jobs-install.sh --dry-run exited ${r.status}\n${r.stderr}`);
    return EXIT.step_failed;
  }
  out(ctx.io, "The installer's plan (scripts/jobs-install.sh --dry-run), unchanged:");
  ctx.io.stdout.write(r.stdout.endsWith("\n") ? r.stdout : `${r.stdout}\n`);
  return 0;
}

const INSTALLER_WHY = Object.freeze({
  1: "the installation failed and was rolled back",
  5: "no terminal on stdin and stdout; nothing was written",
  6: "the installer's confirmation was not given; nothing was written",
  7: "the installer refused; nothing was changed",
});

/** Hand the terminal to `jobs-install.sh --install`. The ONLY place the installer is started with --install. */
function handOffInstall(ctx) {
  // Defence in depth: this path is only reachable with a terminal, but the check is repeated at the call itself.
  if (!ctx.tty) return { code: EXIT.ok, result: "not started (no terminal)" };
  const script = ctx.state.scripts["jobs-install.sh"];
  out(ctx.io, "\nHanding the terminal to the installer. It prints its plan again and asks for its own typed confirmation;");
  out(ctx.io, "anything but its exact confirmation word cancels, and nothing is installed unless you give it.\n");
  const r = ctx.exec("bash", [script, "--install"], { cwd: ctx.state.root, env: ctx.scriptEnv, stdio: "inherit" });
  const status = r && r.error ? 127 : r && r.status !== null && r.status !== undefined ? r.status : 128;
  if (status === 0) return { code: 0, result: "installed" };
  const why = INSTALLER_WHY[status] || "see the installer's output above";
  ctx.io.stderr.write(`jenga jobs: jobs-install.sh --install exited ${status}: ${why}.\n`);
  return { code: EXIT.step_failed, result: `not installed (installer exit ${status})` };
}

/** Step 3. */
async function stepTrigger(ctx) {
  const { io, state } = ctx;
  out(io, "\nStep 3 of 3: the system trigger");
  if (state.triggerInstalled === true) {
    out(io, "  The trigger is already installed; nothing is done.");
    out(io, `  (To reinstall, for example after changing tick_minutes, run it yourself: ${installCommand(state)})`);
    return { code: 0, result: "already installed" };
  }
  if (state.triggerInstalled === null) out(io, "  The installer's status did not say whether the trigger is installed; it is offered anyway.");
  out(io, "  The trigger is what runs the tick on a schedule with no session open. Installing it is a system change that runs code");
  out(io, "  as you, on a schedule, outside any session; the installer asks for its own typed confirmation before it writes anything.\n");
  const planCode = printInstallerPlan(ctx);
  if (planCode !== 0) return { code: planCode, result: "failed" };

  const choice = await pick(ctx, "What would you like to do?", [
    "Install now (the terminal goes to the installer, which asks you to confirm)",
    "Show the command only",
    "Skip it",
  ]);
  let action = ["skip", "install", "show", "skip"][choice] || "skip";
  if (choice === 4) {
    const v = await freeText(ctx, "`install`, `show` or `skip`: ", (t) => {
      const w = t.toLowerCase();
      return w === "install" || w === "show" || w === "skip" ? { value: w } : { error: `"${t}" is not install, show or skip.` };
    });
    action = v === undefined ? "skip" : v;
  }
  if (action === "show") {
    out(io, `  Run it yourself when you are ready:\n    ${installCommand(state)}`);
    return { code: 0, result: "command shown" };
  }
  if (action === "skip") {
    out(io, "  Skipped; nothing was installed.");
    return { code: 0, result: "skipped" };
  }
  const r = handOffInstall(ctx);
  if (r.code === 0 && r.result === "installed") {
    const after = getJobsState({ root: state.root, cwd: ctx.cwd, env: ctx.env });
    if (after.ok) out(io, `\nTrigger: ${after.triggerInstalled === true ? "installed" : after.triggerInstalled === false ? "not installed" : "unknown"}${after.backend ? ` (${after.backend})` : ""}`);
  }
  return r;
}

/** With no terminal: ask nothing, change nothing, print what to run. */
function noTerminalReport(ctx) {
  const { io, state } = ctx;
  out(io, "\nNo terminal on stdin and stdout: the wizard asks nothing and changes nothing.");
  out(io, "To switch the recurring job on yourself, run the commands below in a terminal.");
  let step = 1;
  if (state.entries.some((e) => e.id === CLEANUP_ENTRY.id)) {
    out(io, `\n${CLEANUP_ENTRY.id} entry: already in the registry, nothing to add.`);
  } else {
    out(io, "");
    explainEntry(io, state);
    out(io, `\n  ${step++}. Add the entry (change --every-n to run it less or more often):\n       ${entryCommand(state, CLEANUP_ENTRY.every_n)}`);
  }
  if (state.triggerInstalled === true) {
    out(io, "\nTrigger: already installed, nothing to install.");
  } else {
    out(io, "");
    const planCode = printInstallerPlan(ctx);
    if (planCode !== 0) return { code: planCode };
    out(io, `\n  ${step++}. Install the trigger (the installer asks you to confirm on the terminal):\n       ${installCommand(state)}`);
  }
  return { code: 0 };
}

/**
 * The interactive wizard. Honours --dry-run in runJobs (runDryRun) before it is ever called, so it never sees that flag.
 * opts: cwd, env, root, prompt, tty, exec (see the header).
 */
async function runWizard(io, opts) {
  const state = getJobsState(opts);
  if (!state.ok) return failureLine(io, state);
  const env = { ...(opts.env || process.env), JENGA_PROJECT_ROOT: state.root };
  const tty = typeof opts.tty === "boolean" ? opts.tty : Boolean(process.stdin.isTTY && process.stdout.isTTY);
  const ctx = {
    io,
    state,
    tty,
    cwd: opts.cwd,
    env: opts.env,
    scriptEnv: env,
    ask: opts.prompt || createPrompt(),
    exec: opts.exec || ((file, args, o) => spawnSync(file, args, o)),
  };

  out(io, "Step 1 of 3: the current state\n");
  out(io, renderState(state));

  if (!tty) return noTerminalReport(ctx).code;

  const summary = [];
  try {
    const e = await stepEntry(ctx);
    summary.push(`  cleanup-session entry: ${e.result}`);
    if (e.code !== 0) return e.code;
    const t = await stepTrigger(ctx);
    summary.push(`  system trigger:        ${t.result}`);
    if (t.code !== 0) {
      out(io, `\nSummary:\n${summary.join("\n")}`);
      return t.code;
    }
  } catch (err) {
    if (!(err instanceof WizardStop)) throw err;
    out(io, "\n\nNo answer (end of input); stopping here. Nothing further was changed.");
  }
  if (summary.length) out(io, `\nSummary:\n${summary.join("\n")}`);
  return EXIT.ok;
}

/**
 * Dispatch `jenga jobs ...`. Sets process.exitCode and returns the code.
 * @param {string[]} args
 * @param {object} [opts]  cwd, env, root, stdout, stderr, prompt, tty, exec (seams for the tests); noExitCode: do not set process.exitCode
 */
export async function runJobs(args = [], opts = {}) {
  const io = { stdout: opts.stdout || process.stdout, stderr: opts.stderr || process.stderr };
  let sub = null;
  let dryRun = false;
  let help = false;
  let code = null;

  for (const a of args) {
    if (a === "--help" || a === "-h") help = true;
    else if (a === "--dry-run") dryRun = true;
    else if ((a === "setup" || a === "status") && sub === null) sub = a;
    else if (a === "help" && sub === null && args.length === 1) help = true;
    else {
      code = usageError(io, `unknown ${a.startsWith("-") ? "flag" : "sub-command"} "${a}"`);
      break;
    }
  }

  if (code === null && help) {
    out(io, JOBS_USAGE);
    code = EXIT.ok;
  } else if (code === null && sub === "status" && dryRun) {
    code = usageError(io, "jenga jobs status is read-only; --dry-run applies to the wizard (jenga jobs --dry-run)");
  } else if (code === null) {
    const base = { cwd: opts.cwd, env: opts.env, root: opts.root };
    if (sub === "status") code = runStatus(io, base);
    else if (dryRun) code = runDryRun(io, base);
    else code = await runWizard(io, { ...base, prompt: opts.prompt, tty: opts.tty, exec: opts.exec });
  }

  if (!opts.noExitCode) process.exitCode = code;
  return code;
}

export default { runJobs, getJobsState, renderState, createPrompt, EXIT, JOBS_USAGE, CLEANUP_ENTRY };
