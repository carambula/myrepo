#!/usr/bin/env node
// Standalone Node 18+ client. Also used by the workspace CLI with its local gateway.
import { readFileSync, realpathSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

export const usage = `min-agent — scoped JSON actions for the min apps

  min-agent whoami
  min-agent catalog [app]
  min-agent describe <action>
  min-agent <app> <action> [--field value ...]
  min-agent read|write|call <action> [--json '{"field":"value"}' | --json -]
  min-agent history | audit | undo [--undo-id ID]

Use MIN_AGENT_TOKEN. Set MIN_AGENT_URL to select a gateway.
Action names accept underscores or hyphens. Boolean flags take true or false.
Use the exact field name or kebab-case. JSON always goes to stdout, errors to stderr.`;

function fail(message, error = 'invalid_input', details = {}) {
  throw Object.assign(new Error(message), { code: error, details });
}

export function remoteClient(base, token) {
  const url = new URL(base);
  const loopback = ['127.0.0.1', '[::1]', 'localhost'].includes(url.hostname);
  if (url.username || url.password || url.search || url.hash ||
      !(url.protocol === 'https:' || (loopback && url.protocol === 'http:'))) {
    fail('Use an HTTPS gateway URL, or HTTP on loopback, without credentials or query parameters.');
  }
  async function request(path, body) {
    if (!token) fail('MIN_AGENT_TOKEN is required.', 'unauthorized');
    const response = await fetch(url.href.replace(/\/$/, '') + path, {
      method: body ? 'POST' : 'GET',
      headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
      body: body && JSON.stringify(body),
      redirect: 'error', signal: AbortSignal.timeout(30000),
    });
    const result = await response.json().catch(() => null);
    if (!response.ok || result?.ok !== true) {
      fail(result?.message || `Gateway returned HTTP ${response.status}.`,
        result?.error || 'gateway_error', result?.candidates ? { candidates: result.candidates } : {});
    }
    return result;
  }
  return {
    source: url.origin,
    catalog: async () => (await request('/tools')).tools,
    call: (name, args) => request('/invoke', { name, arguments: args }),
  };
}

function inputFor(schema, args) {
  if (args[0] === '--json') {
    if (args.length !== 2) fail('Pass only --json OBJECT or --json - for stdin.');
    let input;
    try {
      input = JSON.parse(args[1] === '-' ? readFileSync(0, 'utf8') : args[1]);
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
  if (!tool) fail(`Action ${name} is unavailable for this connection. See min-agent catalog.`, 'unavailable');
  if (command === 'describe' && !rest.length) return { ok: true, source: client.source, tool };
  if (!alias && command !== 'call' && command !== tool.app && command !== tool.kind) {
    fail(`${name} is a ${tool.kind} action for ${tool.app || 'this connection'}.`);
  }
  const input = inputFor(tool.inputSchema, rest);
  return { ...await client.call(name, input), source: client.source };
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
      const client = remoteClient(process.env.MIN_AGENT_URL || 'https://min-cloud-production.up.railway.app', process.env.MIN_AGENT_TOKEN);
      console.log(JSON.stringify(await runAction(client, argv), null, 2));
    } catch (error) {
      reportError(error);
    }
  }
}
