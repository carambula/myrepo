#!/usr/bin/env node
import { realpathSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { main as remoteMain, reportError, runAction, usage } from '../../../services/min-cloud/public/min-agent.mjs';
import { createConnection, mcpConfigSnippet, redactConnection } from './auth.js';
import { AgentGateway } from './gateway.js';
import { createAgentHttpServer } from './http.js';
import { createMcpServer } from './mcp.js';
import { AgentError, allScopes, toolsForScopes } from './protocol.js';
import { FileStore, defaultHomeDir } from './store.js';

function printHelp() {
  console.log(`${usage}

Workspace only (local store, unless MIN_AGENT_URL is set for actions):
  min-agent init [--name NAME] [--read-only] [--apps mov,pod,fit]
  min-agent connections
  min-agent revoke <connection-id>
  min-agent mcp
  min-agent serve [--host 127.0.0.1] [--port 4732]
  min-agent import-library <file.json>
  min-agent export-library

Environment:
  MIN_AGENT_TOKEN   Bearer token for mcp and actions
  MIN_AGENT_HOME    State directory (default ~/.min-apps/agent)
`);
}

function argValue(args, flag, fallback) {
  const index = args.indexOf(flag);
  if (index === -1) return fallback;
  return args[index + 1];
}

function store() {
  return new FileStore(defaultHomeDir());
}

function requireToken() {
  const token = process.env.MIN_AGENT_TOKEN;
  if (!token) throw new AgentError('unauthorized', 'MIN_AGENT_TOKEN is required.', 401);
  return token;
}

async function main(argv = process.argv.slice(2)) {
  const [command, ...args] = argv;
  if (!command || command === 'help' || command === '--help') {
    printHelp();
    return;
  }

  // Min Cloud, or any gateway in MIN_AGENT_URL, uses the same path as the standalone CLI.
  if (process.env.MIN_AGENT_URL || command === 'connect' || command === 'status') {
    console.log(JSON.stringify(await remoteMain(argv), null, 2));
    return;
  }

  if (process.env.MIN_AGENT_TOKEN && ['init', 'connections', 'revoke', 'import-library', 'export-library'].includes(command)) {
    throw new AgentError('forbidden', 'Owner command unavailable in agent mode. Use catalog for scoped actions.', 403);
  }

  if (command === 'init') {
    const { values } = parseArgs({ args, options: {
      name: { type: 'string', default: 'Local agent' },
      apps: { type: 'string' }, 'read-only': { type: 'boolean' },
    } });
    const file = store();
    const { connection, token } = createConnection({
      name: values.name,
      scopes: allScopes({ write: !values['read-only'], apps: values.apps?.split(',').map(item => item.trim()) }),
    });
    file.state.connections.push(connection);
    file.persist();
    console.log(JSON.stringify({
      connection: redactConnection(connection),
      token,
      warning: 'Copy this token now. It is stored as a hash and cannot be shown again.',
      mcp: mcpConfigSnippet({
        token,
        command: 'node',
        args: [fileURLToPath(import.meta.url), 'mcp'],
      }),
    }, null, 2));
    return;
  }

  if (command === 'connections') {
    const file = store();
    console.log(JSON.stringify(file.state.connections.map(redactConnection), null, 2));
    return;
  }

  if (command === 'revoke') {
    const id = args[0];
    const file = store();
    const connection = file.state.connections.find((item) => item.id === id);
    if (!connection) {
      throw new AgentError('not_found', 'Connection not found.', 404);
    }
    connection.revokedAt = new Date().toISOString();
    file.persist();
    console.log(JSON.stringify({ revoked: redactConnection(connection) }, null, 2));
    return;
  }

  if (command === 'mcp') {
    const gateway = new AgentGateway(store());
    createMcpServer({ gateway, token: requireToken() });
    return;
  }

  if (command === 'serve') {
    const gateway = new AgentGateway(store());
    const host = argValue(args, '--host', '127.0.0.1');
    const port = Number(argValue(args, '--port', '4732'));
    const http = createAgentHttpServer(gateway, { host, port });
    const info = await http.listen();
    console.log(JSON.stringify({ ok: true, ...info }, null, 2));
    return;
  }

  if (command === 'import-library') {
    const filePath = args[0];
    const { readFileSync } = await import('node:fs');
    const library = JSON.parse(readFileSync(filePath, 'utf8'));
    const file = store();
    file.replaceLibrary(library.library || library);
    console.log(JSON.stringify({ ok: true, imported: Object.keys(library.library || library) }, null, 2));
    return;
  }

  if (command === 'export-library') {
    const file = store();
    console.log(JSON.stringify(file.state.library, null, 2));
    return;
  }

  const token = requireToken();
  const gateway = new AgentGateway(store());
  const client = {
    source: 'local',
    catalog: () => toolsForScopes(gateway.authenticate(token).scopes),
    call: (name, input) => gateway.call(token, name, input),
  };
  console.log(JSON.stringify(await runAction(client, argv), null, 2));
}

const invoked = process.argv[1] && fileURLToPath(import.meta.url) === realpathSync(process.argv[1]);
if (invoked) {
  main().catch(reportError);
}

export { main, allScopes };
