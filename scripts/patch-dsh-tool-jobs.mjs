// Build-time patch: make job_output(wait: true) disclose its effective wait
// default/cap and report when a wait expires while the job is still running
// (Dockerfile "Patch: job_output wait visibility"; issue #365).
//
//   node patch-dsh-tool-jobs.mjs <dsh-tool-jobs/lib/index.js>
//
// In stock @deepseek-ai/dsh-tool-jobs, `job_output` silently clamps
// `timeout_ms` to `maxWaitTimeoutMs` (5s in dsh-superagent's worker preset,
// 600s in standard), omits the configured default/cap from the tool schema,
// and renders only `(no new output)\n[status: running]` when the wait expires.
// Without a timeout marker or elapsed duration, a model passing
// `wait: true, timeout_ms: 600000` perceives a 5s capped wait as returning
// immediately and falls into a busy-poll loop.
//
// This patch makes two narrow, visibility-only edits to compiled output:
//   1. Include the configured `waitDefault` and `waitCap` in the `timeout_ms`
//      parameter description (fixed per preset, so prompt prefix stays stable).
//   2. When `wait: true` finishes without a user steer and the job is still
//      `running` or `stopping`, append `wait timed out after <ms>ms` (plus
//      `(capped from <requested>ms)` when `timeout_ms > waitCap`) to
//      `body.job.detail`, using the same status-line mechanism `user steered`
//      already uses.
//
// No wait timing, cancellation, steer-release, or settlement-suppression
// behavior is changed. If upstream changes any line the patch relies on, the
// build fails with `PATCH GUARD:` instead of shipping an unpatched or
// half-patched image. Also exports patchToolJobs() for test-dsh-tool-jobs.mjs.

import { readFileSync, writeFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

const MARK = 'deepseek-harness-augmented: job_output wait visibility';

// Lines the patch relies on. Each must appear exactly once.
const WAIT_DEFAULT_LINE = '\tconst waitDefault = config.waitTimeoutMs ?? 3e4;';
const WAIT_CAP_LINE = '\tconst waitCap = config.maxWaitTimeoutMs ?? 6e5;';
const TIMEOUT_DESC_LINE = '\t\t\t\tdescription: "Max wait in milliseconds with wait: true. Defaults to and is capped by configuration."';
const RELEASED_BY_DECL = '\t\t\tlet releasedBy;';
const WAIT_CALL_LINE = '\t\t\t\t\t\tawait jobs.wait(id, Math.min(args.timeout_ms ?? waitDefault, waitCap), agent?.id, AbortSignal.any([exec.signal, input.signal]));';
const DETAIL_LINE = '\t\t\t\tif (releasedBy !== void 0 && (body.job.status === "running" || body.job.status === "stopping")) body.job.detail = body.job.detail === void 0 ? releasedBy : `${body.job.detail}; ${releasedBy}`;';

const PATCHED_TIMEOUT_DESC_LINE =
  `\t\t\t\t/* ${MARK} */\n` +
  '\t\t\t\tdescription: `Max wait in milliseconds with wait: true. Defaults to ${waitDefault}ms and is capped at ${waitCap}ms.`';

const PATCHED_RELEASED_BY_DECL =
  '\t\t\tlet releasedBy;\n' +
  '\t\t\tlet waitNote;';

const PATCHED_WAIT_CALL_LINE =
  '\t\t\t\t\t\tconst waitMs = Math.min(args.timeout_ms ?? waitDefault, waitCap);\n' +
  '\t\t\t\t\t\tawait jobs.wait(id, waitMs, agent?.id, AbortSignal.any([exec.signal, input.signal]));\n' +
  '\t\t\t\t\t\tif (releasedBy === void 0) waitNote = args.timeout_ms !== void 0 && args.timeout_ms > waitCap ? `wait timed out after ${waitMs}ms (capped from ${args.timeout_ms}ms)` : `wait timed out after ${waitMs}ms`;';

const PATCHED_DETAIL_LINE =
  '\t\t\t\tconst detailNote = releasedBy ?? waitNote;\n' +
  '\t\t\t\tif (detailNote !== void 0 && (body.job.status === "running" || body.job.status === "stopping")) body.job.detail = body.job.detail === void 0 ? detailNote : `${body.job.detail}; ${detailNote}`;';

function count(source, needle) {
  let n = 0;
  for (let at = source.indexOf(needle); at !== -1; at = source.indexOf(needle, at + needle.length)) n++;
  return n;
}

/** Patch the compiled dsh-tool-jobs module; throws if upstream changed. */
export function patchToolJobs(source) {
  if (source.includes(MARK)) throw new Error('already patched');
  for (const [label, needle] of [
    ['waitDefault', WAIT_DEFAULT_LINE],
    ['waitCap', WAIT_CAP_LINE],
    ['timeout_ms description', TIMEOUT_DESC_LINE],
    ['releasedBy declaration', RELEASED_BY_DECL],
    ['jobs.wait() call', WAIT_CALL_LINE],
    ['releasedBy detail assignment', DETAIL_LINE],
  ]) {
    const n = count(source, needle);
    if (n !== 1) throw new Error(`expected exactly one ${label} line, found ${n}: upstream changed dsh-tool-jobs`);
  }
  for (const ident of ['waitNote', 'waitMs', 'detailNote']) {
    if (source.includes(ident)) throw new Error(`${ident} already defined in dsh-tool-jobs`);
  }
  const patched = source
    .replace(TIMEOUT_DESC_LINE, PATCHED_TIMEOUT_DESC_LINE)
    .replace(RELEASED_BY_DECL, PATCHED_RELEASED_BY_DECL)
    .replace(WAIT_CALL_LINE, PATCHED_WAIT_CALL_LINE)
    .replace(DETAIL_LINE, PATCHED_DETAIL_LINE);
  if (
    count(patched, MARK) !== 1 ||
    count(patched, TIMEOUT_DESC_LINE) !== 0 ||
    count(patched, WAIT_CALL_LINE) !== 0 ||
    count(patched, DETAIL_LINE) !== 0 ||
    count(patched, PATCHED_TIMEOUT_DESC_LINE) !== 1 ||
    count(patched, PATCHED_WAIT_CALL_LINE) !== 1 ||
    count(patched, PATCHED_DETAIL_LINE) !== 1
  ) {
    throw new Error('patch did not apply cleanly');
  }
  return patched;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) {
  const file = process.argv[2];
  if (!file) throw new Error('usage: patch-dsh-tool-jobs.mjs <dsh-tool-jobs/lib/index.js>');
  try {
    writeFileSync(file, patchToolJobs(readFileSync(file, 'utf8')));
  } catch (error) {
    console.error(`PATCH GUARD: ${file}: ${error.message}`);
    process.exit(1);
  }
  console.log(`patched ${file}: ${MARK}`);
}
