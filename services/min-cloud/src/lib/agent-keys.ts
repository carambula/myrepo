import { randomBytes } from "node:crypto";
import { withTransaction } from "../db.js";
import { mostAccess } from "./agent-library.js";
import {
  AGENT_TOKEN_PREFIX, APPS, APP_IDS, AgentError, grantsForScopes, scopesForGrants
} from "./agent-protocol.js";
import { hashToken } from "./passwords.js";

// For agents that can only send web requests: the signed-in person makes a token on
// /connect/api-key and gives it to the agent. Agents that can run a command pair with
// a code instead, and assistants with connectors sign in through /mcp.

const DEFAULT_NAME = "Agent";

export const keyName = (value: unknown) =>
  (typeof value === "string" ? value : "").replace(/[\u0000-\u001f\u007f]/g, " ").replace(/\s+/g, " ").trim().slice(0, 80)
  || DEFAULT_NAME;

/** What the page offers: every app, with write only where a change reaches the person's library. */
export const keyOptions = () => ({
  tokenPrefix: AGENT_TOKEN_PREFIX,
  apps: APP_IDS.map(id => ({
    id,
    name: (APPS as Record<string, { name: string }>)[id].name,
    description: (APPS as Record<string, { description: string }>)[id].description,
    most: mostAccess(id)
  }))
});

/**
 * Make a connection and return its token once. Only the hash is kept, so it cannot be shown again.
 * A connection with the same name is replaced, as it is when an agent reconnects with a code.
 */
export async function createKey(userId: string, input: { name?: unknown; grants?: unknown }) {
  const name = keyName(input.name);
  const scopes = scopesForGrants(input.grants);
  for (const [app, level] of Object.entries(grantsForScopes(scopes))) {
    if (level === "write" && mostAccess(app) !== "write") {
      throw new AgentError(
        "forbidden",
        `${(APPS as Record<string, { name: string }>)[app].name} can only be read. Changes there would not reach your device.`,
        403
      );
    }
  }
  const token = `${AGENT_TOKEN_PREFIX}${randomBytes(32).toString("base64url")}`;
  const id = randomBytes(8).toString("hex");
  return withTransaction(async db => {
    await db.query("SELECT id FROM users WHERE id = $1 FOR UPDATE", [userId]);
    const replaced = await db.query(
      `UPDATE agent_connections SET revoked_at = NOW(), revoked_reason = 'replaced'
       WHERE user_id = $1 AND lower(name) = lower($2) AND revoked_at IS NULL`, [userId, name]
    );
    const created = await db.query(
      `INSERT INTO agent_connections (id, user_id, name, token_hash, scopes) VALUES ($1, $2, $3, $4, $5)
       RETURNING id, name, scopes, created_at`,
      [id, userId, name, hashToken(token), scopes]
    );
    const row = created.rows[0];
    return {
      token,
      connection: { id: row.id, name: row.name, scopes: row.scopes, access: grantsForScopes(row.scopes), created_at: row.created_at },
      replaced: replaced.rowCount ?? 0
    };
  });
}

/** The page an agent is sent to first. Plain text, written to the agent. */
export const agentGuide = (base: string) => `# Min Cloud agent guide

You are an AI agent acting for a person on their min apps: mov min (movies), pod min
(podcasts), vid min (videos), cyc min (cycling races), spin min (bikes and rides) and
fit min (interval timers). Use only what is described here. Do not invent data.

Base URL: ${base}

## Get a token

You need a token that starts with \`${AGENT_TOKEN_PREFIX}\`. If you do not have one, ask your person to open:

${base}/connect/api-key

They sign in, choose which apps you may use, and the page shows a token. They give it to you.

- Never ask for their email or password, and never sign in for them.
- The token is a secret. Do not repeat it back, log it, or put it in anything you publish.
- If your runtime has a secret store, keep it there. A token works until your person revokes it.

Two other ways to connect, if your runtime supports them:

- A connector: add \`${base}/mcp\` as a custom connector (MCP server). Your person signs in when asked.
- A command line: \`curl -fsSLO ${base}/min-agent.mjs\`, then \`node min-agent.mjs connect CODE\` with a code
  your person gets in any min app under Settings, Agent Access.

## Send the token

Every call needs:

\`\`\`
Authorization: Bearer ${AGENT_TOKEN_PREFIX}…
Content-Type: application/json
\`\`\`

## Start here

1. \`GET ${base}/v1/whoami\` says whose account this is, which apps you may use, and how fresh each copy is.
2. \`GET ${base}/tools\` lists the actions your token allows, with their inputs.
3. \`POST ${base}/invoke\` runs one:

\`\`\`
{ "name": "list_movies", "arguments": { "query": "Heat" } }
\`\`\`

\`GET ${base}/agent.json\` is the full catalog and needs no token.

## When a call fails

The reply is JSON with \`error\`, \`message\`, \`reason\` and often \`hint\`. Tell your person the \`message\` as
written; it says what failed and what to do next.

- \`token_missing\`: you sent no token. Send the header above.
- \`token_unknown\`: this server does not know the token. Ask for a new one.
- \`revoked\` or \`replaced\`: your person ended this connection. Ask for a new token.
- \`wrong_app\`: the token is not allowed that app or that change. The message lists what is granted.

## Rules

- Read first, pick a stable id from the result, and change only what your person asked for.
- A change returns an \`undoId\`. Keep it: the \`undo\` action with that id reverts the change for 7 days.
- After a timeout, check \`list_audit_log\` and the current state before trying a change again.
- mov min and pod min are the person's real library. vid, cyc, spin and fit min are copies the app
  sends from the device when it is opened. Each read carries \`snapshot.refreshedAt\`. When it is
  \`null\`, no copy has arrived: pass on the \`note\` and never report the library as empty.
- You cannot sign in, make or revoke tokens, or change the account. Those stay with your person.
`;
