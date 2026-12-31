#!/usr/bin/env node
// Standalone Node 18+ client. Also used by the workspace CLI with its local gateway.
import { createHash, randomBytes } from 'node:crypto';
import { chmodSync, mkdirSync, readFileSync, realpathSync, renameSync, writeFileSync } from 'node:fs';
import { homedir, hostname } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

export const DEFAULT_URL = 'https://min-cloud-production.up.railway.app';

export const usage = `min-agent — scoped JSON actions for the min apps

  min-agent connect <code-or-link> [--name NAME] [--apps mov,pod] [--read-only] [--no-wait]
  min-agent status
  min-agent whoami
  min-agent catalog [app]
  min-agent describe <action>
  min-agent <app> <action> [--field value ...]
  min-agent read|write|call <action> [--json '{"field":"value"}' | --json - | --json @FILE]
  min-agent history | audit | undo [--undo-id ID]

Connect once with a code from any min app (Settings, Agent Access). The token is
created here and saved to a private file; it is never shown or copied.
MIN_AGENT_URL selects another gateway. MIN_AGENT_TOKEN overrides the saved connection.
Action names accept underscores or hyphens. Boolean flags take true or false.
Use the exact field name or kebab-case. JSON always goes to stdout, errors to stderr.`;

function fail(message, error = 'invalid_input', details = {}) {
  throw Object.assign(new Error(message), { code: error, details });
}

// Same sentences as FAILURES in agent-protocol.js; a test keeps them identical.
export const LOCAL_FAILURES = {
  unreachable: ({ address }) => ({
    code: 'unreachable',
    message: `Couldn't reach Min Cloud at ${address}. Nothing was sent.`,
    hint: 'Check the network and the server address, then try again.',
  }),
  timeout: ({ address }) => ({
    code: 'unreachable',
    message: `Min Cloud at ${address} didn't answer in time.`,
    hint: 'If this was a change, run min-agent audit before trying it again.',
  }),
  not_min_cloud: ({ address, status }) => ({
    code: 'gateway_error',
    message: `${address} answered, but not as Min Cloud (HTTP ${status}).`,
    hint: 'Check MIN_AGENT_URL, or try again in a minute.',
  }),
  not_connected: () => ({
    code: 'unauthorized',
    message: 'No connection saved. Get a code in any min app under Agent Access, then run min-agent connect CODE.',
  }),
};

function failLocal(reason, details = {}, extra = {}) {
  const { code, message, hint } = LOCAL_FAILURES[reason](details);
  fail(message, code, { reason, ...(hint ? { hint } : {}), ...extra });
}

function gatewayURL(base) {
  let url;
  try {
    url = new URL(base);
  } catch {
    fail('Use an HTTPS gateway URL, or HTTP on loopback, without credentials or query parameters.');
  }
  const loopback = ['127.0.0.1', '[::1]', 'localhost'].includes(url.hostname);
  if (url.username || url.password || url.search || url.hash ||
      !(url.protocol === 'https:' || (loopback && url.protocol === 'http:'))) {
    fail('Use an HTTPS gateway URL, or HTTP on loopback, without credentials or query parameters.');
  }
  return url;
}

async function send(url, path, { token, body, method } = {}) {
  let response;
  try {
    response = await fetch(url.href.replace(/\/$/, '') + path, {
      method: method || (body ? 'POST' : 'GET'),
      headers: { ...(token ? { Authorization: `Bearer ${token}` } : {}), 'Content-Type': 'application/json' },
      body: body && JSON.stringify(body),
      redirect: 'error', signal: AbortSignal.timeout(30000),
    });
  } catch (error) {
    failLocal(error?.name === 'TimeoutError' || error?.name === 'AbortError' ? 'timeout' : 'unreachable',
      { address: url.origin });
  }
  const result = await response.json().catch(() => null);
  if (!result || typeof result !== 'object') failLocal('not_min_cloud', { address: url.origin, status: response.status });
  if (!response.ok || result.ok !== true) {
    const { error, message, ok, ...details } = result;
    fail(message || `Gateway returned HTTP ${response.status}.`, error || 'gateway_error', details);
  }
  return result;
}

export function remoteClient(base, token) {
  const url = gatewayURL(base);
  const request = (path, body) => {
    if (!token) failLocal('not_connected');
    return send(url, path, { token, body });
  };
  return {
    source: url.origin,
    catalog: async () => (await request('/tools')).tools,
    call: (name, args) => request('/invoke', { name, arguments: args }),
  };
}

// Saved connections. The token is generated here, stored 0600 and never printed.

export function credentialsPath(env = process.env) {
  if (env.MIN_AGENT_CREDENTIALS) return env.MIN_AGENT_CREDENTIALS;
  return join(env.XDG_CONFIG_HOME || join(homedir(), '.config'), 'min-agent', 'credentials.json');
}

function readCredentials(path) {
  let raw;
  try {
    raw = readFileSync(path, 'utf8');
  } catch (error) {
    if (error.code === 'ENOENT') return { version: 1, servers: {} };
    fail(`Couldn't read the saved connection at ${path} (${error.code || error.message}).`, 'credentials_unreadable');
  }
  try {
    const data = JSON.parse(raw);
    if (!data || typeof data !== 'object' || typeof data.servers !== 'object' || !data.servers) throw new Error();
    return data;
  } catch {
    fail(`The saved connection at ${path} is damaged. Delete that file and connect again with a new code.`,
      'credentials_unreadable');
  }
}

function writeCredentials(path, data) {
  try {
    mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
    const temporary = `${path}.${process.pid}.tmp`;
    writeFileSync(temporary, `${JSON.stringify(data, null, 2)}\n`, { mode: 0o600 });
    renameSync(temporary, path);
    chmodSync(path, 0o600);
  } catch (error) {
    fail(`Couldn't save the connection at ${path} (${error.code || error.message}). ` +
      'Set MIN_AGENT_CREDENTIALS to a file this agent can write and keep.', 'credentials_unwritable');
  }
}

const sha256 = value => createHash('sha256').update(value).digest('hex');
const normalizeCode = value => String(value ?? '').toUpperCase().replace(/[^0-9A-Z]/g, '');
const ENDED = ['declined', 'approval_expired', 'code_cancelled', 'code_expired', 'code_used', 'code_invalid',
  'token_unknown', 'revoked', 'replaced'];

function saved(env) {
  const path = credentialsPath(env);
  const credentials = readCredentials(path);
  const server = gatewayURL(env.MIN_AGENT_URL || credentials.default || DEFAULT_URL);
  return { path, credentials, server, entry: credentials.servers[server.origin] };
}

function forget(state, field) {
  const entry = state.credentials.servers[state.server.origin];
  if (!entry) return;
  delete entry[field];
  if (!entry.token && !entry.pending) delete state.credentials.servers[state.server.origin];
  writeCredentials(state.path, state.credentials);
}

function activate(state, name) {
  const { credentials, server } = state;
  const entry = credentials.servers[server.origin];
  credentials.servers[server.origin] = {
    name, token: entry.pending.token, codeHash: entry.pending.codeHash, connectedAt: new Date().toISOString(),
  };
  credentials.default = server.origin;
  writeCredentials(state.path, credentials);
}

/**
 * The token for ordinary commands. If a `connect` was interrupted, finish it
 * here: an approved request becomes the saved connection on the next command.
 */
async function resolveToken(env) {
  // An injected token is used exactly as before: no saved file is read or needed.
  if (env.MIN_AGENT_TOKEN) {
    return { server: gatewayURL(env.MIN_AGENT_URL || DEFAULT_URL), token: env.MIN_AGENT_TOKEN, tokenFrom: 'MIN_AGENT_TOKEN' };
  }
  const state = saved(env);
  let { entry } = state;
  let waiting;
  if (entry?.pending) {
    try {
      const result = await send(state.server, '/v1/agent/pair/status', { token: entry.pending.token, method: 'POST' });
      if (result.status === 'approved') {
        activate(state, result.name || entry.pending.name);
        entry = state.credentials.servers[state.server.origin];
      } else {
        waiting = result;
      }
    } catch (error) {
      if (!ENDED.includes(error.details?.reason)) throw error;
      forget(state, 'pending');
      entry = state.credentials.servers[state.server.origin];
      if (!entry?.token) throw error;
    }
  }
  if (entry?.token) return { ...state, entry, token: entry.token, tokenFrom: state.path };
  if (waiting) {
    fail(waiting.message || 'Waiting for approval in the app.', 'unauthorized', {
      reason: 'pending_approval', checkNumber: waiting.checkNumber, hint: 'Run min-agent connect again to keep waiting.',
    });
  }
  const others = Object.keys(state.credentials.servers);
  failLocal('not_connected', {}, others.length ? {
    server: state.server.origin,
    hint: `A connection is saved for ${others.join(', ')}, not ${state.server.origin}. Set MIN_AGENT_URL to use it.`,
  } : { server: state.server.origin });
}

function connectOptions(args) {
  const options = { apps: undefined, write: true, wait: true, name: undefined, target: undefined };
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];
    if (arg === '--read-only') options.write = false;
    else if (arg === '--no-wait') options.wait = false;
    else if (arg === '--name' || arg === '--apps') {
      const value = args[i += 1];
      if (!value || value.startsWith('--')) fail(`Expected a value after ${arg}.`);
      if (arg === '--name') options.name = value;
      else options.apps = value.split(',').map(item => item.trim()).filter(Boolean);
    } else if (arg.startsWith('--') || options.target) fail(`Unexpected ${arg}. Usage: min-agent connect <code-or-link>.`);
    else options.target = arg;
  }
  if (!options.target) fail('Give the code from the app: min-agent connect K7QM-2XRP.');
  return options;
}

async function connect(args, env, log) {
  const options = connectOptions(args);
  const link = /^https?:\/\//i.test(options.target) ? new URL(options.target) : null;
  const code = normalizeCode(link ? (link.hash.slice(1) || link.searchParams.get('code')) : options.target);
  if (code.length !== 8) {
    fail("That doesn't look like a code. Codes look like K7QM-2XRP.", 'code_invalid', { reason: 'code_invalid' });
  }
  const state = saved(link ? { ...env, MIN_AGENT_URL: link.origin } : env);
  const { credentials, server } = state;
  const entry = credentials.servers[server.origin] ?? {};
  const codeHash = sha256(code);
  const name = options.name || env.MIN_AGENT_NAME || (entry.pending?.codeHash === codeHash && entry.pending.name)
    || entry.name || `Agent on ${hostname()}`;
  const connected = (result, extra = {}) => ({
    ok: true, connected: true, name: result.name || name, server: server.origin,
    access: result.access ?? result.requested, savedTo: state.path, ...extra,
  });
  // Running connect again with a code that already worked is not an error.
  if (entry.token && entry.codeHash === codeHash && !entry.pending) {
    return connected(await send(server, '/v1/agent/pair/status', { token: entry.token, method: 'POST' }));
  }
  // Save before claiming: a code is single-use, so the token must survive an interruption.
  if (entry.pending?.codeHash !== codeHash) {
    entry.pending = { token: `minagt_${randomBytes(32).toString('base64url')}`, codeHash, name, startedAt: new Date().toISOString() };
    credentials.servers[server.origin] = entry;
    writeCredentials(state.path, credentials);
  }
  const { token } = entry.pending;
  const override = env.MIN_AGENT_TOKEN
    ? 'MIN_AGENT_TOKEN is set and overrides this saved connection. Unset it to use the new one.' : undefined;
  if (override) log(override);
  const finish = (result) => {
    activate(state, result.name || name);
    return connected(result, override ? { note: override } : {});
  };
  const ended = (error) => {
    if (ENDED.includes(error.details?.reason)) forget(state, 'pending');
    throw error;
  };
  let result = await send(server, '/v1/agent/pair/claim', {
    body: { code, name, tokenHash: sha256(token), apps: options.apps, write: options.write },
  }).catch(ended);
  if (result.status !== 'approved') {
    log(`${result.name} is waiting for approval in the app. Check number: ${result.checkNumber}`);
    if (!options.wait) {
      return {
        ok: true, connected: false, pending: true, name: result.name, server: server.origin,
        checkNumber: result.checkNumber, expiresAt: result.expiresAt,
        next: 'Approve in the app, then run min-agent status.',
      };
    }
  }
  let misses = 0;
  for (;;) {
    try {
      result = await send(server, '/v1/agent/pair/status', { token, method: 'POST' });
      misses = 0;
    } catch (error) {
      if (error.code !== 'unreachable' || (misses += 1) >= 5) ended(error);
    }
    if (result.status === 'approved') return finish(result);
    await new Promise(resolve => setTimeout(resolve, Math.min(Math.max(result.pollAfterMs || 2000, 250), 10000)));
  }
}

const accessFromScopes = (scopes = []) => Object.fromEntries(scopes.filter(scope => scope.includes('.'))
  .map(scope => scope.split('.')).sort((a, b) => a[1].localeCompare(b[1])).map(([app, level]) => [app, level]));

async function status(env) {
  let state;
  try {
    state = await resolveToken(env);
  } catch (error) {
    error.details = { connected: false, ...error.details };
    throw error;
  }
  const about = { server: state.server.origin, tokenFrom: state.tokenFrom };
  try {
    let result;
    try {
      result = await send(state.server, '/v1/agent/pair/status', { token: state.token, method: 'POST' });
    } catch (error) {
      // The local loopback gateway has no pairing; ask it who we are instead.
      if (error.code !== 'not_found') throw error;
      const who = await send(state.server, '/invoke', { token: state.token, body: { name: 'whoami', arguments: {} } });
      result = { status: 'approved', name: who.connection?.name, access: accessFromScopes(who.scopes) };
    }
    if (result.status !== 'approved') {
      fail(result.message || 'Waiting for approval in the app.', 'unauthorized',
        { reason: 'pending_approval', checkNumber: result.checkNumber });
    }
    return {
      ok: true, connected: true, name: result.name, ...about, access: result.access,
      connectedAt: result.connection?.createdAt, lastUsedAt: result.connection?.lastUsedAt,
      ...(result.snapshots ? { snapshots: result.snapshots } : {}),
    };
  } catch (error) {
    error.details = { ...about, connected: false, ...error.details };
    throw error;
  }
}

function inputFor(schema, args) {
  if (args[0] === '--json') {
    if (args.length !== 2) fail('Pass only --json OBJECT, --json - for stdin or --json @FILE.');
    let text = args[1];
    if (text === '-') text = readFileSync(0, 'utf8');
    else if (text.startsWith('@')) {
      try {
        text = readFileSync(text.slice(1), 'utf8');
      } catch (error) {
        fail(`Couldn't read ${text.slice(1)} (${error.code || error.message}).`);
      }
    }
    let input;
    try {
      input = JSON.parse(text);
    } catch {
      fail('Invalid JSON input.');
    }
    if (!input || typeof input !== 'object' || Array.isArray(input)) fail('Expected a JSON object.');
    return input;
  }
  const input = {};
  const properties = schema.properties || {};
  for (let i = 0; i < args.length; i += 2) {
    const flag = args[i];
    const raw = args[i + 1];
    if (!flag.startsWith('--') || raw == null || raw.startsWith('--')) fail(`Expected --field value at ${flag}.`);
    const key = Object.keys(properties).find(key => key === flag.slice(2)
      || key.replace(/([a-z])([A-Z])/g, '$1-$2').toLowerCase() === flag.slice(2));
    if (!key || Object.hasOwn(input, key)) fail(`Unknown or repeated option ${flag}.`);
    const types = [properties[key].type].flat();
    if (types.includes('string')) input[key] = raw;
    else {
      try { input[key] = JSON.parse(raw); } catch { fail(`Expected ${types.join(' or ')} for ${flag}.`); }
    }
  }
  return input;
}

const aliases = { history: 'list_undo_history', audit: 'list_audit_log', undo: 'undo', whoami: 'whoami' };

export async function runAction(client, argv) {
  const [command, ...rest] = argv;
  const tools = await client.catalog();
  if (command === 'catalog') {
    const selected = rest.length ? tools.filter(tool => tool.app === rest[0]) : tools;
    if (!selected.length || rest.length > 1) fail('Expected at most one granted app.');
    return { ok: true, source: client.source, tools: selected };
  }
  const alias = Object.hasOwn(aliases, command);
  const name = alias ? aliases[command] : rest.shift()?.replaceAll('-', '_');
  if (!name) fail('Specify an action. See min-agent catalog.');
  const tool = tools.find(tool => tool.name === name);
  if (!tool) {
    // Not in this connection's catalog, so the gateway refuses it before reading
    // any input. Ask it, to report why in its words: which app, and what is granted.
    await client.call(name, {});
    fail(`Action ${name} is unavailable for this connection. See min-agent catalog.`, 'unavailable');
  }
  if (command === 'describe' && !rest.length) return { ok: true, source: client.source, tool };
  if (!alias && command !== 'call' && command !== tool.app && command !== tool.kind) {
    fail(`${name} is a ${tool.kind} action for ${tool.app || 'this connection'}.`);
  }
  const input = inputFor(tool.inputSchema, rest);
  return { ...await client.call(name, input), source: client.source };
}

/** Run one command against Min Cloud (or the gateway in MIN_AGENT_URL) and return its JSON result. */
export async function main(argv, env = process.env, log = message => console.error(message)) {
  if (argv[0] === 'connect') return connect(argv.slice(1), env, log);
  if (argv[0] === 'status') return status(env);
  const { server, token } = await resolveToken(env);
  return runAction(remoteClient(server.origin, token), argv);
}

export function reportError(error) {
  const payload = error.toJSON?.() ?? { error: error.code || 'error', message: error.message, ...error.details };
  console.error(JSON.stringify({ ok: false, ...payload }));
  process.exitCode = 1;
}

if (process.argv[1] && realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const argv = process.argv.slice(2);
  if (!argv.length || ['--help', 'help'].includes(argv[0])) console.log(usage);
  else {
    try {
      console.log(JSON.stringify(await main(argv), null, 2));
    } catch (error) {
      reportError(error);
    }
  }
}
