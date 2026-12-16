// Test for scripts/patch-dsh-tool-jobs.mjs against a real, unpatched
// dsh-tool-jobs/lib/index.js:
//
//   node test-dsh-tool-jobs.mjs <unpatched dsh-tool-jobs/lib/index.js>
//
// The Dockerfile runs it on the base image's file right before patching it, so
// the build fails if the patch would break or alter anything beyond disclosing
// waitDefault/waitCap and reporting timed-out waits on running/stopping jobs.
// scripts/static-check.sh --online runs it against the npm package of the
// pinned dsh version.

import { readFileSync } from 'node:fs';
import { runInNewContext } from 'node:vm';
import { patchToolJobs } from './patch-dsh-tool-jobs.mjs';

const file = process.argv[2];
if (!file) throw new Error('usage: test-dsh-tool-jobs.mjs <unpatched dsh-tool-jobs/lib/index.js>');
const original = readFileSync(file, 'utf8');
const patched = patchToolJobs(original);

let failures = 0;
const fail = (message) => {
  failures++;
  console.error(`FAIL ${message}`);
};
const assertEqual = (label, actual, expected) => {
  if (actual !== expected) fail(`${label}: got ${JSON.stringify(actual)}, expected ${JSON.stringify(expected)}`);
};

/** Evaluate dsh-tool-jobs's compiled module with minimal stubs for its 5 @deepseek-ai/* imports. */
function loadPlugin(source) {
  const stripped = source
    .replace(/^import [^\n]+ from "@deepseek-ai\/[^"]+";\n/gm, '')
    .replace(/\nexport \{[^}]+\};\s*$/, '\n');
  if (/^\s*import\s/m.test(stripped)) {
    throw new Error('unexpected import remained after stripping @deepseek-ai/* imports: update this test');
  }
  const chainable = () => {
    const node = { min: () => node, default: () => node };
    return node;
  };
  class ToolArgsError extends Error {
    constructor(messages) {
      super(messages.join('; '));
      this.name = 'ToolArgsError';
    }
  }
  class TextRetainer {
    constructor({ kind, maxBytes }) {
      this.kind = kind;
      this.maxBytes = maxBytes;
      this.buf = '';
    }
    push(text) {
      this.buf += text;
    }
    finish() {
      const bytes = Buffer.from(this.buf, 'utf8');
      if (bytes.length <= this.maxBytes) return { text: this.buf };
      const slice = this.kind === 'head'
        ? bytes.subarray(0, this.maxBytes)
        : bytes.subarray(bytes.length - this.maxBytes);
      return { text: slice.toString('utf8') };
    }
  }
  const sandbox = {
    z: { object: () => chainable(), number: () => chainable(), union: () => chainable(), natural: () => chainable() },
    boundContextSummary: (s) => s.slice(0, 120),
    createUserMessage: (m) => ({ id: 'msg-1', ...m }),
    TextRetainer,
    ToolArgsError,
    defineTool: (def) => def,
    brandString: (s) => s,
    AbortController,
    AbortSignal,
    Buffer,
    Error,
    Map,
    Number,
    Set,
    TextEncoder,
    WeakMap,
    Math,
    JSON,
    Promise,
  };
  runInNewContext(`${stripped}\nthis.apply = apply;`, sandbox);
  if (typeof sandbox.apply !== 'function') throw new Error('apply() not found in dsh-tool-jobs');
  return sandbox.apply;
}

const applyBefore = loadPlugin(original);
const applyAfter = loadPlugin(patched);

/** Mount apply() on a mock Cordis context and return the registered job_output tool + wait log. */
function mount(applyFn, config, { readJob, waitImpl, listJobs } = {}) {
  const tools = new Map();
  const listeners = new Map();
  const waitCalls = [];
  const ctx = {
    on(event, fn) {
      const list = listeners.get(event) ?? [];
      list.push(fn);
      listeners.set(event, list);
      return () => {
        const idx = list.indexOf(fn);
        if (idx !== -1) list.splice(idx, 1);
      };
    },
    get() {
      return undefined;
    },
    jobs: {
      attachController() {},
      events: { subscribe: () => () => {} },
      list: () => listJobs ?? [],
      read: () => readJob(),
      async wait(id, timeoutMs, caller, signal) {
        waitCalls.push({ id, timeoutMs, caller });
        if (waitImpl) return await waitImpl({ id, timeoutMs, caller, signal, listeners });
      },
    },
    systemPrompt: {
      getSectionOrder: () => 0,
      section() {},
    },
    tools: {
      register(def) {
        tools.set(def.name, def);
      },
    },
  };
  applyFn(ctx, config);
  return { jobOutput: tools.get('job_output'), waitCalls };
}

function makeJob(overrides = {}) {
  return {
    id: 'bash-1234',
    kind: 'bash',
    label: 'npm run lint',
    status: 'running',
    startedAt: 1000,
    output: { total: 0, earliest: 0 },
    ...overrides,
  };
}

async function runCase(applyFn, config, args, { job, chunks = [], result, waitImpl, agent, signal, outputLimitBytes } = {}) {
  const jobView = makeJob({ ...job, ...(outputLimitBytes !== undefined ? { outputLimitBytes } : {}) });
  const { jobOutput, waitCalls } = mount(applyFn, config, {
    readJob: () => ({ chunks, lossy: false, ...(result !== undefined ? { result } : {}), job: jobView }),
    waitImpl,
    listJobs: [jobView],
  });
  const exec = {
    name: 'job_output',
    arguments: args,
    agent,
    signal: signal ?? new AbortController().signal,
  };
  const value = await jobOutput.execute(args, exec);
  const content = jobOutput.output.render(args, value);
  const finalized = outputLimitBytes !== undefined
    ? jobOutput.finalizeContent(exec, { isError: false, value, content }) ?? content
    : content;
  return { text: finalized[0].text, value, waitCalls };
}

// 1. Parameter schema discloses effective waitDefault and waitCap.
{
  const stdBefore = mount(applyBefore, {}).jobOutput.parameters.timeout_ms.description;
  const stdAfter = mount(applyAfter, {}).jobOutput.parameters.timeout_ms.description;
  const saAfter = mount(applyAfter, { waitTimeoutMs: 5000, maxWaitTimeoutMs: 5000 }).jobOutput.parameters.timeout_ms.description;
  if (stdBefore.includes('30000ms') || stdBefore.includes('600000ms')) {
    fail('unpatched dsh already includes waitDefault/waitCap in timeout_ms description: the patch may be obsolete');
  }
  assertEqual('schema default config', stdAfter, 'Max wait in milliseconds with wait: true. Defaults to 30000ms and is capped at 600000ms.');
  assertEqual('schema 5s config', saAfter, 'Max wait in milliseconds with wait: true. Defaults to 5000ms and is capped at 5000ms.');
}

// 2. Non-waiting reads are unchanged (running, with and without progress).
for (const [label, extraArgs, job] of [
  ['wait omitted', {}, {}],
  ['wait false', { wait: false }, {}],
  ['wait false with progress', { wait: false }, { progress: 'step 2/5' }],
]) {
  const args = { job_id: 'bash-1234', ...extraArgs };
  const b = await runCase(applyBefore, { waitTimeoutMs: 5000, maxWaitTimeoutMs: 5000 }, args, { job });
  const a = await runCase(applyAfter, { waitTimeoutMs: 5000, maxWaitTimeoutMs: 5000 }, args, { job });
  assertEqual(`${label} text`, a.text, b.text);
  assertEqual(`${label} waitCalls`, a.waitCalls.length, 0);
}

// 3. Timed-out wait without timeout_ms reports default timeout.
{
  const cfg = { waitTimeoutMs: 5000, maxWaitTimeoutMs: 5000 };
  const args = { job_id: 'bash-1234', wait: true };
  const b = await runCase(applyBefore, cfg, args);
  const a = await runCase(applyAfter, cfg, args);
  if (b.text.includes('timed out') || b.text.includes('5000ms')) {
    fail('unpatched dsh already reports timed-out waits: the patch may be obsolete');
  }
  assertEqual('default timeout text', a.text, '(no new output)\n[status: running, wait timed out after 5000ms]');
  assertEqual('default timeout waitMs', a.waitCalls[0]?.timeoutMs, 5000);
}

// 4. Timed-out wait with timeout_ms > waitCap reports both effective and requested durations.
{
  const cfg = { waitTimeoutMs: 5000, maxWaitTimeoutMs: 5000 };
  const args = { job_id: 'bash-1234', wait: true, timeout_ms: 600000 };
  const a = await runCase(applyAfter, cfg, args);
  assertEqual('capped timeout text', a.text, '(no new output)\n[status: running, wait timed out after 5000ms (capped from 600000ms)]');
  assertEqual('capped timeout waitMs', a.waitCalls[0]?.timeoutMs, 5000);
}

// 5. Timed-out wait with timeout_ms <= waitCap is NOT reported as capped.
{
  const cfg = { waitTimeoutMs: 5000, maxWaitTimeoutMs: 5000 };
  const args = { job_id: 'bash-1234', wait: true, timeout_ms: 2000 };
  const a = await runCase(applyAfter, cfg, args);
  assertEqual('uncapped timeout text', a.text, '(no new output)\n[status: running, wait timed out after 2000ms]');
  assertEqual('uncapped timeout waitMs', a.waitCalls[0]?.timeoutMs, 2000);
}

// 6. Existing live progress and partial output are preserved alongside the timeout note.
{
  const cfg = { waitTimeoutMs: 5000, maxWaitTimeoutMs: 5000 };
  const args = { job_id: 'bash-1234', wait: true, timeout_ms: 600000 };
  const a = await runCase(applyAfter, cfg, args, {
    job: { progress: 'step 2/5' },
    chunks: [{ channel: 'stdout', text: 'linting src/\n' }],
  });
  assertEqual(
    'progress + output + timeout',
    a.text,
    'linting src/\n[status: running, step 2/5; wait timed out after 5000ms (capped from 600000ms)]',
  );
}

// 7. Stopping job that times out gets the timeout note; settled jobs never do.
{
  const cfg = { waitTimeoutMs: 5000, maxWaitTimeoutMs: 5000 };
  const args = { job_id: 'bash-1234', wait: true };
  const stopping = await runCase(applyAfter, cfg, args, { job: { status: 'stopping' } });
  assertEqual('stopping timeout text', stopping.text, '(no new output)\n[status: stopping, wait timed out after 5000ms]');
  for (const status of ['completed', 'killed', 'failed']) {
    const b = await runCase(applyBefore, cfg, args, { job: { status, detail: 'exit code: 0', finishedAt: 2000 } });
    const a = await runCase(applyAfter, cfg, args, { job: { status, detail: 'exit code: 0', finishedAt: 2000 } });
    assertEqual(`settled ${status} unchanged`, a.text, b.text);
  }
}

// 8. User steer still reports only `user steered` (never double-annotated with timeout).
{
  const cfg = { waitTimeoutMs: 5000, maxWaitTimeoutMs: 5000 };
  const args = { job_id: 'bash-1234', wait: true, timeout_ms: 600000 };
  const agent = { id: 'sess-1', inbox: { nextStep: [{ source: { kind: 'user' } }] } };
  const waitImpl = ({ signal }) => {
    if (signal.aborted) {
      const err = new Error('wait aborted');
      err.name = 'AbortError';
      return Promise.reject(err);
    }
    return Promise.resolve();
  };
  const b = await runCase(applyBefore, cfg, args, { agent, waitImpl });
  const a = await runCase(applyAfter, cfg, args, { agent, waitImpl });
  assertEqual('user steered unchanged', a.text, b.text);
  assertEqual('user steered exact text', a.text, '(no new output)\n[status: running, user steered]');
}

// 9. Caller abort still rejects with AbortError.
{
  const cfg = { waitTimeoutMs: 5000, maxWaitTimeoutMs: 5000 };
  const args = { job_id: 'bash-1234', wait: true };
  const ac = new AbortController();
  ac.abort();
  const waitImpl = ({ signal }) => {
    const err = new Error('wait aborted');
    err.name = 'AbortError';
    return signal.aborted ? Promise.reject(err) : Promise.resolve();
  };
  let caught;
  try {
    await runCase(applyAfter, cfg, args, { signal: ac.signal, waitImpl });
  } catch (error) {
    caught = error;
  }
  assertEqual('caller abort error name', caught?.name, 'AbortError');
}

// 10. finalizeContent preserves the status line when outputLimitBytes truncates body text.
{
  const cfg = { waitTimeoutMs: 5000, maxWaitTimeoutMs: 5000 };
  const args = { job_id: 'bash-1234', wait: true, timeout_ms: 600000 };
  const a = await runCase(applyAfter, cfg, args, {
    chunks: [{ channel: 'stdout', text: `${'x'.repeat(200)}\n` }],
    outputLimitBytes: 120,
  });
  if (!a.text.endsWith('\n[status: running, wait timed out after 5000ms (capped from 600000ms)]')) {
    fail(`finalizeContent dropped timeout suffix: ${JSON.stringify(a.text)}`);
  }
  if (!a.text.includes('[output truncated]')) {
    fail(`finalizeContent did not truncate body: ${JSON.stringify(a.text)}`);
  }
}

// 11. Guards: every anchor mutation must fail the patch loudly.
const guards = [
  ['already patched', () => patchToolJobs(patched)],
  ['waitDefault renamed', () => patchToolJobs(original.replace('const waitDefault = config.waitTimeoutMs ?? 3e4;', 'const defaultWait = config.waitTimeoutMs ?? 3e4;'))],
  ['waitCap renamed', () => patchToolJobs(original.replace('const waitCap = config.maxWaitTimeoutMs ?? 6e5;', 'const maxWait = config.maxWaitTimeoutMs ?? 6e5;'))],
  ['timeout_ms description reworded', () => patchToolJobs(original.replace('Defaults to and is capped by configuration.', 'Capped by config.'))],
  ['releasedBy declaration changed', () => patchToolJobs(original.replace('\t\t\tlet releasedBy;', '\t\t\tlet releasedBy = void 0;'))],
  ['jobs.wait() call changed', () => patchToolJobs(original.replace('Math.min(args.timeout_ms ?? waitDefault, waitCap)', 'Math.min(args.timeout_ms || waitDefault, waitCap)'))],
  ['detail assignment changed', () => patchToolJobs(original.replace('body.job.status === "stopping"', 'body.job.status === "cancelling"'))],
];
for (const [label, attempt] of guards) {
  try {
    attempt();
    fail(`guard did not fire: ${label}`);
  } catch {
    // expected
  }
}

if (failures > 0) {
  console.error(`test-dsh-tool-jobs: ${failures} failure(s)`);
  process.exit(1);
}
console.log('test-dsh-tool-jobs: ok, schema, timeout visibility, steer/settlement parity and guards verified');
