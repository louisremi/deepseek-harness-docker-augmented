#!/usr/bin/env node
// Runtime helper invoked by scripts/augmented-entrypoint: seed
// ${OCR_HOME:-${HOME}/.opencodereview}/config.json once on a fresh workspace
// from what dsh already has (DEEPSEEK_API_KEY[_FILE], a --patch provider row
// for @deepseek-ai/dsh-llm-pi-ai, or explicit DSH_OCR_* overrides).
//
// Never writes an API key into config.json (only api_key_cmd), never edits an
// existing config.json, never follows symlinks at the target directory or file,
// and never stops the container on failure (warns and exits 0).
import { execFileSync } from 'node:child_process'
import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

export const DEFAULT_DEEPSEEK_MODEL = 'deepseek-v4-pro'

export const VALID_OCR_PROTOCOLS = new Set([
  'openai',
  'openai-responses',
  'anthropic',
  'anthropic-bedrock',
])

// Built-in providers of the pinned ocr binary (fallback when `ocr` is not on
// PATH, e.g. offline static-check unit tests). At runtime we also query
// `ocr llm providers` when needed so newly added presets stay classified under
// `providers` instead of `custom_providers`.
export const FALLBACK_BUILTIN_PROVIDERS = new Set([
  'anthropic',
  'baidu-qianfan',
  'bedrock',
  'chatgpt',
  'dashscope',
  'dashscope-tokenplan',
  'deepseek',
  'edenai',
  'gemini',
  'hy-tokenplan',
  'iflytek',
  'kimi',
  'kimi-global',
  'litellm',
  'mimo',
  'minimax',
  'minimax-cn',
  'mistral',
  'novita',
  'ollama-cloud',
  'openai',
  'openai-responses',
  'openrouter',
  'siliconflow',
  'siliconflow-cn',
  'tencent-tokenhub',
  'volcengine',
  'xai',
  'z-ai',
  'z-ai-coding',
])

const EFFORT_SUFFIX_RE = /:(off|minimal|low|medium|high|xhigh|max)$/
const SAFE_PATH_RE = /^[A-Za-z0-9._/@:+-]+$/
const ENV_NAME_RE = /^[A-Za-z_][A-Za-z0-9_]*$/
const DISALLOWED_CMD_RE = /[`\0\r\n]/

function readEnv(env, key) {
  const raw = env[key]
  if (typeof raw !== 'string') return ''
  return raw.trim()
}

export function mapPiAiProtocol(api) {
  if (typeof api !== 'string') return null
  switch (api.trim()) {
    case 'openai':
    case 'openai-completions':
      return 'openai'
    case 'openai-responses':
    case 'openai-codex-responses':
    case 'azure-openai-responses':
      return 'openai-responses'
    case 'anthropic':
    case 'anthropic-messages':
      return 'anthropic'
    case 'anthropic-bedrock':
    case 'bedrock-converse-stream':
      return 'anthropic-bedrock'
    default:
      return null
  }
}

export function buildCatCmd(filePath) {
  if (typeof filePath !== 'string' || !filePath) {
    return { error: 'key file path is empty' }
  }
  if (DISALLOWED_CMD_RE.test(filePath)) {
    return { error: 'key file path contains characters disallowed in ocr api_key_cmd (backtick, newline, or NUL)' }
  }
  if (SAFE_PATH_RE.test(filePath)) {
    return { cmd: `cat ${filePath}` }
  }
  return { cmd: `cat '${filePath.replaceAll("'", "'\\''")}'` }
}

export function buildPrintenvCmd(envName) {
  if (typeof envName !== 'string' || !ENV_NAME_RE.test(envName)) {
    return { error: `invalid environment variable name (${envName || 'empty'})` }
  }
  return { cmd: `printenv ${envName}` }
}

export function parseRoleModel(spec) {
  if (typeof spec !== 'string') return null
  const trimmed = spec.trim()
  const slash = trimmed.indexOf('/')
  if (slash <= 0 || slash === trimmed.length - 1) return null
  const provider = trimmed.slice(0, slash).trim()
  const model = trimmed.slice(slash + 1).trim().replace(EFFORT_SUFFIX_RE, '')
  if (!provider || !model) return null
  return { provider, model }
}

function isValidHttpUrl(raw) {
  try {
    const u = new URL(raw)
    return u.protocol === 'http:' || u.protocol === 'https:'
  } catch {
    return false
  }
}

// Parse `ocr llm providers` output so newly added presets in future ocr bumps
// are recognized automatically. Falls back cleanly when `ocr` is unavailable.
export function loadBuiltinProviders() {
  const providers = new Set(FALLBACK_BUILTIN_PROVIDERS)
  try {
    const out = execFileSync('ocr', ['llm', 'providers'], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'ignore'],
      timeout: 5000,
    })
    let inTable = false
    for (const line of out.split('\n')) {
      if (!inTable) {
        if (/^\s*----+\s+----/.test(line)) inTable = true
        continue
      }
      const trimmed = line.trim()
      if (!trimmed) break
      const name = trimmed.split(/\s+/)[0]
      if (name && /^[a-z0-9][a-z0-9-]*$/i.test(name)) {
        providers.add(name.toLowerCase())
      }
    }
  } catch {
    // Fallback list is already populated.
  }
  return providers
}

// Minimal indentation-based YAML subset parser used only when `yq` is not
// installed (e.g. offline static-check on bare workstations). Handles the
// block mappings, block sequences, inline `- key: val` items, quoted scalars,
// and comments used in Cordis `--patch` files.
export function parseMinimalYaml(text) {
  const stripComment = (line) => {
    let quote = null
    for (let i = 0; i < line.length; i++) {
      const ch = line[i]
      if (quote === "'") {
        if (ch === "'" && line[i + 1] === "'") { i++; continue }
        if (ch === "'") quote = null
      } else if (quote === '"') {
        if (ch === '\\') { i++; continue }
        if (ch === '"') quote = null
      } else {
        if (ch === "'" || ch === '"') quote = ch
        else if (ch === '#' && (i === 0 || /\s/.test(line[i - 1]))) return line.slice(0, i)
      }
    }
    return line
  }

  const parseScalar = (raw) => {
    let s = raw.trim()
    if (!s) return ''
    // Strip leading YAML tags such as !override or !!str.
    s = s.replace(/^![!\w:/.-]+\s*/, '')
    if (!s) return ''
    if (s.startsWith("'") && s.endsWith("'") && s.length >= 2) {
      return s.slice(1, -1).replaceAll("''", "'")
    }
    if (s.startsWith('"') && s.endsWith('"') && s.length >= 2) {
      try { return JSON.parse(s) } catch { return s.slice(1, -1) }
    }
    if (s === 'true') return true
    if (s === 'false') return false
    if (s === 'null' || s === '~') return null
    if (s === '[]') return []
    if (s === '{}') return {}
    if (/^-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?$/.test(s)) return Number(s)
    return s
  }

  const splitKeyVal = (s) => {
    let quote = null
    for (let i = 0; i < s.length; i++) {
      const ch = s[i]
      if (quote === "'") {
        if (ch === "'" && s[i + 1] === "'") { i++; continue }
        if (ch === "'") quote = null
      } else if (quote === '"') {
        if (ch === '\\') { i++; continue }
        if (ch === '"') quote = null
      } else {
        if (ch === "'" || ch === '"') quote = ch
        else if (ch === ':' && (i + 1 === s.length || s[i + 1] === ' ' || s[i + 1] === '\t')) {
          const key = parseScalar(s.slice(0, i))
          const rest = s.slice(i + 1).trim()
          return { key: String(key), rest }
        }
      }
    }
    return null
  }

  const lines = []
  for (const rawLine of text.split(/\r?\n/)) {
    const cleaned = stripComment(rawLine).replace(/\s+$/, '')
    if (!cleaned.trim() || /^---\s*$/.test(cleaned.trim()) || /^\.\.\.\s*$/.test(cleaned.trim())) continue
    const indent = cleaned.length - cleaned.trimStart().length
    lines.push({ indent, text: cleaned.trimStart() })
  }

  let idx = 0
  const parseNode = (minIndent) => {
    if (idx >= lines.length || lines[idx].indent < minIndent) return null
    const baseIndent = lines[idx].indent
    if (lines[idx].text === '-' || lines[idx].text.startsWith('- ')) {
      const arr = []
      while (idx < lines.length && lines[idx].indent === baseIndent) {
        const t = lines[idx].text
        if (t !== '-' && !t.startsWith('- ')) break
        const rest = t.length > 1 ? t.slice(2).trimStart() : ''
        const itemIndent = baseIndent + 2
        idx++
        if (!rest) {
          arr.push(parseNode(baseIndent + 1))
          continue
        }
        const kv = splitKeyVal(rest)
        if (kv) {
          const obj = {}
          obj[kv.key] = kv.rest ? parseScalar(kv.rest) : parseNode(itemIndent + 1)
          while (idx < lines.length && lines[idx].indent === itemIndent) {
            const sub = splitKeyVal(lines[idx].text)
            if (!sub) break
            idx++
            obj[sub.key] = sub.rest ? parseScalar(sub.rest) : parseNode(itemIndent + 1)
          }
          arr.push(obj)
        } else {
          arr.push(parseScalar(rest))
        }
      }
      return arr
    }
    const obj = {}
    while (idx < lines.length && lines[idx].indent === baseIndent) {
      const kv = splitKeyVal(lines[idx].text)
      if (!kv) break
      idx++
      if (kv.rest) {
        obj[kv.key] = parseScalar(kv.rest)
      } else if (idx < lines.length && lines[idx].indent > baseIndent) {
        obj[kv.key] = parseNode(baseIndent + 1)
      } else if (idx < lines.length && lines[idx].indent === baseIndent && (lines[idx].text === '-' || lines[idx].text.startsWith('- '))) {
        // YAML allows sequence items at the same indent as their parent mapping key.
        obj[kv.key] = parseNode(baseIndent)
      } else {
        obj[kv.key] = null
      }
    }
    return obj
  }

  return parseNode(0)
}

export function loadPatchDocument(filePath) {
  let raw
  try {
    raw = fs.readFileSync(filePath, 'utf8')
  } catch {
    return null
  }
  if (filePath.endsWith('.json')) {
    try { return JSON.parse(raw) } catch { return null }
  }
  try {
    const out = execFileSync('yq', ['-o=json', '.', filePath], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'ignore'],
      timeout: 5000,
    })
    return JSON.parse(out)
  } catch (err) {
    if (err && err.code === 'ENOENT') {
      try { return parseMinimalYaml(raw) } catch { return null }
    }
    // If yq failed (e.g. custom YAML tag), try the minimal fallback too.
    try { return parseMinimalYaml(raw) } catch { return null }
  }
}

function extractModelIds(models) {
  if (!Array.isArray(models)) return []
  const ids = []
  for (const m of models) {
    if (typeof m === 'string' && m.trim()) ids.push(m.trim())
    else if (m && typeof m === 'object' && typeof m.id === 'string' && m.id.trim()) ids.push(m.id.trim())
  }
  return ids
}

function normalizeProviderSpec(name, cfg) {
  if (!name || typeof name !== 'string' || !cfg || typeof cfg !== 'object') return null
  const trimmedName = name.trim()
  if (!trimmedName) return null
  const baseURL = typeof cfg.baseURL === 'string' ? cfg.baseURL.trim()
    : (typeof cfg.baseUrl === 'string' ? cfg.baseUrl.trim() : (typeof cfg.url === 'string' ? cfg.url.trim() : ''))
  const api = typeof cfg.api === 'string' ? cfg.api.trim() : ''
  const protocol = api ? mapPiAiProtocol(api) : null
  const apiKeyEnv = typeof cfg.apiKeyEnv === 'string' ? cfg.apiKeyEnv.trim() : ''
  const models = extractModelIds(cfg.models)
  return { name: trimmedName, baseURL, protocol, rawApi: api, apiKeyEnv, models }
}

// Extract provider routes from a Cordis `--patch` document. Supports both:
//   - `@deepseek-ai/dsh-llm-pi-ai/provider` rows (recommended for overlays)
//   - `@deepseek-ai/dsh-llm-pi-ai` / `id: llm-pi-ai` `config.providers` maps
export function extractPatchProviders(doc, target = new Map()) {
  const visitEntry = (entry) => {
    if (!entry || typeof entry !== 'object') return
    if (Array.isArray(entry)) {
      for (const item of entry) visitEntry(item)
      return
    }
    for (const op of ['insert', 'append', 'prepend', 'replace', 'entries', 'children']) {
      if (entry[op]) visitEntry(entry[op])
    }
    const name = typeof entry.name === 'string' ? entry.name.trim() : ''
    const id = typeof entry.id === 'string' ? entry.id.trim() : ''
    const cfg = entry.config || (entry.patch && entry.patch.config) || (entry.set && entry.set.config)
    if (!cfg || typeof cfg !== 'object') return

    if (name === '@deepseek-ai/dsh-llm-pi-ai/provider' || name === 'dsh-llm-pi-ai/provider') {
      const spec = normalizeProviderSpec(cfg.provider, cfg)
      if (spec) target.set(spec.name, spec)
      return
    }
    if (
      name === '@deepseek-ai/dsh-llm-pi-ai'
      || name === 'dsh-llm-pi-ai'
      || id === 'llm-pi-ai'
      || id === 'dsh-llm-pi-ai'
    ) {
      if (cfg.providers && typeof cfg.providers === 'object' && !Array.isArray(cfg.providers)) {
        for (const [provName, provCfg] of Object.entries(cfg.providers)) {
          const spec = normalizeProviderSpec(provName, provCfg)
          if (spec) target.set(spec.name, spec)
        }
      }
    }
  }
  visitEntry(doc)
  return target
}

export function extractPatchPaths(argv, dshHome) {
  const paths = []
  const seen = new Set()
  const add = (p) => {
    if (!p || typeof p !== 'string') return
    const trimmed = p.trim()
    if (!trimmed || trimmed.startsWith('/opt/deepseek-harness/')) return
    if (seen.has(trimmed)) return
    seen.add(trimmed)
    paths.push(trimmed)
  }
  if (dshHome) {
    const homePatch = path.join(dshHome, 'cordis.patch.yml')
    if (fs.existsSync(homePatch)) add(homePatch)
  }
  if (Array.isArray(argv)) {
    for (let i = 0; i < argv.length; i++) {
      const arg = argv[i]
      if (arg === '--patch' && i + 1 < argv.length) {
        add(argv[i + 1])
        i++
      } else if (typeof arg === 'string' && arg.startsWith('--patch=')) {
        add(arg.slice('--patch='.length))
      }
    }
  }
  return paths
}

export function resolveOcrConfig({
  env = process.env,
  argv = [],
  deepseekKeyFile = '',
  dshHome = '',
  builtinProviders = FALLBACK_BUILTIN_PROVIDERS,
  loadPatch = loadPatchDocument,
  checkFile = (p) => {
    try { fs.accessSync(p, fs.constants.R_OK); return fs.statSync(p).isFile() } catch { return false }
  },
} = {}) {
  const overrideProvider = readEnv(env, 'DSH_OCR_PROVIDER')
  if (/^(none|0)$/i.test(overrideProvider)) {
    return { status: 'skip' }
  }

  const overrideModel = readEnv(env, 'DSH_OCR_MODEL')
  const overrideUrl = readEnv(env, 'DSH_OCR_URL')
  const overrideProtocol = readEnv(env, 'DSH_OCR_PROTOCOL')
  const overrideKeyCmd = readEnv(env, 'DSH_OCR_API_KEY_CMD')
  const overrideKeyFile = readEnv(env, 'DSH_OCR_API_KEY_FILE')
  const overrideKeyEnv = readEnv(env, 'DSH_OCR_API_KEY_ENV')

  const keyOverrideCount = [overrideKeyCmd, overrideKeyFile, overrideKeyEnv].filter(Boolean).length
  if (keyOverrideCount > 1) {
    return { status: 'warn', message: 'set at most one of DSH_OCR_API_KEY_CMD, DSH_OCR_API_KEY_FILE, DSH_OCR_API_KEY_ENV' }
  }

  let explicitKeyCmd = ''
  if (overrideKeyCmd) {
    if (DISALLOWED_CMD_RE.test(overrideKeyCmd)) {
      return { status: 'warn', message: 'DSH_OCR_API_KEY_CMD contains disallowed characters (backtick, newline, or NUL)' }
    }
    explicitKeyCmd = overrideKeyCmd
  } else if (overrideKeyFile) {
    const built = buildCatCmd(overrideKeyFile)
    if (built.error) return { status: 'warn', message: `DSH_OCR_API_KEY_FILE: ${built.error}` }
    if (!checkFile(overrideKeyFile)) {
      return { status: 'warn', message: `DSH_OCR_API_KEY_FILE (${overrideKeyFile}) is missing or unreadable` }
    }
    explicitKeyCmd = built.cmd
  } else if (overrideKeyEnv) {
    const built = buildPrintenvCmd(overrideKeyEnv)
    if (built.error) return { status: 'warn', message: `DSH_OCR_API_KEY_ENV: ${built.error}` }
    explicitKeyCmd = built.cmd
  }

  if (overrideProtocol && !VALID_OCR_PROTOCOLS.has(overrideProtocol)) {
    return {
      status: 'warn',
      message: `invalid DSH_OCR_PROTOCOL (${overrideProtocol}); expected one of: ${[...VALID_OCR_PROTOCOLS].join(', ')}`,
    }
  }
  if (overrideUrl && !isValidHttpUrl(overrideUrl)) {
    return { status: 'warn', message: `invalid DSH_OCR_URL (${overrideUrl}); expected an http(s) URL` }
  }

  const patchProviders = new Map()
  for (const patchPath of extractPatchPaths(argv, dshHome)) {
    const doc = loadPatch(patchPath)
    if (doc) extractPatchProviders(doc, patchProviders)
  }

  const roleHints = []
  for (const key of ['DSH_SUPERAGENT_EXECUTOR_MODEL', 'DSH_SUPERAGENT_EVAL_MODEL']) {
    const parsed = parseRoleModel(readEnv(env, key))
    if (parsed) {
      roleHints.push({
        provider: parsed.provider === 'deepseek-official' ? 'deepseek' : parsed.provider,
        model: parsed.model,
      })
    }
  }

  const hasDeepseekFile = Boolean(deepseekKeyFile)
  const hasDeepseekEnv = Boolean(readEnv(env, 'DEEPSEEK_API_KEY'))
  const hasDeepseek = hasDeepseekFile || hasDeepseekEnv
  const hasAnyOverride = Boolean(
    overrideProvider || overrideModel || overrideUrl || overrideProtocol || explicitKeyCmd,
  )

  const patchHasCredential = (row) => {
    if (explicitKeyCmd) return true
    if (row.name.toLowerCase() === 'bedrock') return true
    if (row.apiKeyEnv && ENV_NAME_RE.test(row.apiKeyEnv) && readEnv(env, row.apiKeyEnv)) return true
    return false
  }

  let providerName = ''
  let patchRow = null
  let source = ''

  if (overrideProvider) {
    providerName = overrideProvider
    patchRow = patchProviders.get(providerName) || null
    source = patchRow ? `DSH_OCR_PROVIDER + --patch (${providerName})` : `DSH_OCR_PROVIDER (${providerName})`
  } else {
    // 1. Follow the primary Superagent role model if it points to a configured provider.
    for (const hint of roleHints) {
      if (hint.provider === 'deepseek' && hasDeepseek) {
        providerName = 'deepseek'
        patchRow = patchProviders.get('deepseek') || null
        source = 'DEEPSEEK_API_KEY' + (hasDeepseekFile ? '_FILE' : '')
        break
      }
      const matched = patchProviders.get(hint.provider)
      if (matched && patchHasCredential(matched)) {
        providerName = matched.name
        patchRow = matched
        source = `--patch (${matched.name})`
        break
      }
    }

    // 2. Otherwise prefer a --patch provider row whose credential is active (last wins).
    if (!providerName && patchProviders.size > 0) {
      for (const row of patchProviders.values()) {
        if (patchHasCredential(row)) {
          providerName = row.name
          patchRow = row
          source = `--patch (${row.name})`
        }
      }
    }

    // 3. Otherwise reuse DeepSeek API config when present.
    if (!providerName && hasDeepseek) {
      providerName = 'deepseek'
      patchRow = patchProviders.get('deepseek') || null
      source = hasDeepseekFile ? 'DEEPSEEK_API_KEY_FILE' : 'DEEPSEEK_API_KEY'
    }

    // 4. Explicit DSH_OCR_* overrides with no provider resolved.
    if (!providerName) {
      if (hasAnyOverride) {
        return {
          status: 'warn',
          message: 'DSH_OCR_PROVIDER is required when no DEEPSEEK_API_KEY[_FILE] or --patch provider is configured',
        }
      }
      return { status: 'skip' }
    }
  }

  const isBuiltin = builtinProviders.has(providerName.toLowerCase())
  const providerKey = isBuiltin ? providerName.toLowerCase() : providerName

  // Resolve api_key_cmd (never embed a secret value).
  let apiKeyCmd = explicitKeyCmd
  if (!apiKeyCmd && patchRow && patchRow.apiKeyEnv) {
    const built = buildPrintenvCmd(patchRow.apiKeyEnv)
    if (built.error) {
      return { status: 'warn', message: `--patch provider ${providerKey} apiKeyEnv: ${built.error}` }
    }
    apiKeyCmd = built.cmd
  }
  if (!apiKeyCmd && providerKey === 'deepseek') {
    if (hasDeepseekFile) {
      const built = buildCatCmd(deepseekKeyFile)
      if (built.error) return { status: 'warn', message: `DEEPSEEK_API_KEY_FILE: ${built.error}` }
      apiKeyCmd = built.cmd
    } else if (hasDeepseekEnv) {
      apiKeyCmd = 'printenv DEEPSEEK_API_KEY'
    }
  }
  if (!apiKeyCmd && !isBuiltin) {
    return {
      status: 'warn',
      message: `custom OCR provider "${providerKey}" has no API key source; set DSH_OCR_API_KEY_FILE, DSH_OCR_API_KEY_ENV, DSH_OCR_API_KEY_CMD, or apiKeyEnv in --patch`,
    }
  }

  const url = overrideUrl || (patchRow && patchRow.baseURL) || ''
  if (url && !isValidHttpUrl(url)) {
    return { status: 'warn', message: `OCR provider "${providerKey}" has invalid URL (${url})` }
  }
  if (!isBuiltin && !url) {
    return {
      status: 'warn',
      message: `custom OCR provider "${providerKey}" requires a URL; set DSH_OCR_URL or baseURL in --patch`,
    }
  }

  let protocol = overrideProtocol || (patchRow && patchRow.protocol) || ''
  if (!protocol && patchRow && patchRow.rawApi) {
    return {
      status: 'warn',
      message: `OCR provider "${providerKey}" uses --patch api "${patchRow.rawApi}", which has no direct OCR protocol mapping; set DSH_OCR_PROTOCOL`,
    }
  }
  if (!isBuiltin && !protocol) {
    return {
      status: 'warn',
      message: `custom OCR provider "${providerKey}" requires a protocol; set DSH_OCR_PROTOCOL (openai|openai-responses|anthropic|anthropic-bedrock) or api in --patch`,
    }
  }

  const matchingHint = roleHints.find((h) => h.provider === providerName || h.provider.toLowerCase() === providerKey)
  let model = overrideModel
    || (matchingHint && matchingHint.model)
    || (patchRow && patchRow.models && patchRow.models[0])
    || (providerKey === 'deepseek' ? DEFAULT_DEEPSEEK_MODEL : '')
  if (!model) {
    return {
      status: 'warn',
      message: `OCR provider "${providerKey}" has no model configured; set DSH_OCR_MODEL`,
    }
  }

  const entry = {}
  if (apiKeyCmd) entry.api_key_cmd = apiKeyCmd
  if (url) entry.url = url
  if (protocol) entry.protocol = protocol
  entry.model = model

  const config = {
    provider: providerKey,
    ...(isBuiltin
      ? { providers: { [providerKey]: entry } }
      : { custom_providers: { [providerKey]: entry } }),
    llm: {},
  }

  return { status: 'seed', config, model, source }
}

export function resolveOcrDir(env = process.env) {
  const ocrHome = readEnv(env, 'OCR_HOME')
  if (ocrHome) {
    if (!path.isAbsolute(ocrHome)) {
      return { error: `OCR_HOME (${ocrHome}) must be an absolute path` }
    }
    return { dir: path.normalize(ocrHome) }
  }
  const home = readEnv(env, 'HOME')
  if (!home || !path.isAbsolute(home)) {
    return { error: 'HOME is unset or not absolute' }
  }
  return { dir: path.join(home, '.opencodereview') }
}

function lstatOrNull(p) {
  try { return fs.lstatSync(p) } catch (err) {
    if (err && err.code === 'ENOENT') return null
    throw err
  }
}

export function writeOcrConfig({ ocrDir, config }) {
  const dirStat = lstatOrNull(ocrDir)
  if (dirStat) {
    if (dirStat.isSymbolicLink() || !dirStat.isDirectory()) {
      return { status: 'warn', message: `${ocrDir} exists and is a symlink or not a directory; not seeding OCR config` }
    }
  }

  const configPath = path.join(ocrDir, 'config.json')
  const existing = lstatOrNull(configPath)
  if (existing) {
    return { status: 'exists', path: configPath }
  }

  fs.mkdirSync(ocrDir, { recursive: true, mode: 0o755 })
  // Re-verify after mkdir in case of a concurrent symlink swap.
  const afterDirStat = lstatOrNull(ocrDir)
  if (!afterDirStat || afterDirStat.isSymbolicLink() || !afterDirStat.isDirectory()) {
    return { status: 'warn', message: `${ocrDir} is not a real directory; not seeding OCR config` }
  }

  const tmpPath = path.join(ocrDir, `.config.json.augmented-seed.${process.pid}`)
  const payload = JSON.stringify(config, null, 4) + '\n'
  let fd = null
  try {
    fd = fs.openSync(tmpPath, fs.constants.O_WRONLY | fs.constants.O_CREAT | fs.constants.O_EXCL, 0o600)
    fs.writeFileSync(fd, payload, 'utf8')
    fs.closeSync(fd)
    fd = null
    try {
      fs.linkSync(tmpPath, configPath)
    } catch (err) {
      if (err && err.code === 'EEXIST') {
        return { status: 'exists', path: configPath }
      }
      // Some filesystems disallow hard links; fall back to rename only if still absent.
      if (err && (err.code === 'EPERM' || err.code === 'EXDEV' || err.code === 'ENOSYS')) {
        if (lstatOrNull(configPath)) return { status: 'exists', path: configPath }
        fs.renameSync(tmpPath, configPath)
        return { status: 'written', path: configPath }
      }
      throw err
    }
    return { status: 'written', path: configPath }
  } finally {
    if (fd !== null) {
      try { fs.closeSync(fd) } catch {}
    }
    try { fs.unlinkSync(tmpPath) } catch {}
  }
}

function parseCliArgs(args) {
  let deepseekKeyFile = ''
  let dshHome = ''
  let passthrough = []
  for (let i = 0; i < args.length; i++) {
    const a = args[i]
    if (a === '--') {
      passthrough = args.slice(i + 1)
      break
    }
    if (a === '--deepseek-key-file' && i + 1 < args.length) {
      deepseekKeyFile = args[++i]
    } else if (a === '--dsh-home' && i + 1 < args.length) {
      dshHome = args[++i]
    }
  }
  return { deepseekKeyFile, dshHome, passthrough }
}

function main() {
  const { deepseekKeyFile, dshHome, passthrough } = parseCliArgs(process.argv.slice(2))
  const dirResult = resolveOcrDir(process.env)
  if (dirResult.error) {
    console.error(`augmented: ocr: ${dirResult.error}; skipping OCR config seeding`)
    return
  }
  const configPath = path.join(dirResult.dir, 'config.json')
  try {
    if (lstatOrNull(configPath)) return
  } catch (err) {
    console.error(`augmented: ocr: could not inspect ${configPath} (${err.message}); continuing`)
    return
  }

  // Only query `ocr llm providers` when a non-deepseek provider might be used.
  const maybeCustom = Boolean(readEnv(process.env, 'DSH_OCR_PROVIDER'))
    || extractPatchPaths(passthrough, dshHome).length > 0
  const builtinProviders = maybeCustom ? loadBuiltinProviders() : FALLBACK_BUILTIN_PROVIDERS

  const resolved = resolveOcrConfig({
    env: process.env,
    argv: passthrough,
    deepseekKeyFile,
    dshHome,
    builtinProviders,
  })
  if (resolved.status === 'skip') return
  if (resolved.status === 'warn') {
    console.error(`augmented: ocr: ${resolved.message}; not seeding ${configPath}`)
    return
  }

  try {
    const written = writeOcrConfig({ ocrDir: dirResult.dir, config: resolved.config })
    if (written.status === 'written') {
      console.error(
        `augmented: seeded ${written.path} (provider=${resolved.config.provider}, model=${resolved.model}, from ${resolved.source})`,
      )
    } else if (written.status === 'warn') {
      console.error(`augmented: ocr: ${written.message}`)
    }
  } catch (err) {
    console.error(`augmented: could not seed ${configPath} (${err.message}); continuing without OCR provider config`)
  }
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main()
}
