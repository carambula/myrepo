import { randomBytes } from "node:crypto";
import { withTransaction } from "../db.js";
import { mostAccess } from "./agent-library.js";
import {
  AGENT_TOKEN_PREFIX, APPS, APP_IDS, AgentError, TOOLS, grantsForScopes, scopesForGrants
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

type Tool = { name: string; kind: string; app?: string; description: string; scopes: string[]; inputSchema: unknown };

/** The public guide an agent fetches first, laid out like Cadence's /agent. */
export function agentGuide(base: string) {
  const tools = TOOLS as unknown as Tool[];
  const lines = [
    "# Min Cloud agent API",
    "",
    "You are an AI agent acting on a human's Min Cloud account for their min apps:",
    "mov min (movies), pod min (podcasts), vid min (videos), cyc min (cycling races),",
    "spin min (bikes and rides) and fit min (interval timers).",
    `The human gives you a token that starts with \`${AGENT_TOKEN_PREFIX}\`. Use only the`,
    "endpoints below. Do not invent movies, shows, races, rides, or timers.",
    "",
    `Base URL: ${base}`,
    "",
    "## Auth",
    "",
    "Every action call needs:",
    "",
    "```",
    `Authorization: Bearer ${AGENT_TOKEN_PREFIX}…`,
    "Content-Type: application/json",
    "```",
    "",
    "The token cannot sign in, make or revoke tokens, or change the account.",
    "Those stay with the human.",
    "",
    "## Start here",
    "",
    `1. \`GET ${base}/agent.json\` — full action catalog (this file's machine form).`,
    `2. \`POST ${base}/agent/whoami\` — \`{ user_id, name, scopes, access, snapshots }\`.`,
    `3. \`POST ${base}/agent/actions/{name}\` with a JSON object body (\`{}\` is valid).`,
    "",
    "If you were given a `/connect/api-key` link, open it in a browser. The human",
    `signs in or pastes a \`${AGENT_TOKEN_PREFIX}\` token. The page shows the secret — copy it.`,
    "**Do not look up a credential in a vault by name.**",
    "A \"credential not found\" error means you skipped the token. Call Min Cloud with:",
    "",
    "```",
    `Authorization: Bearer ${AGENT_TOKEN_PREFIX}…`,
    "```",
    "",
    "If you opened the connect page as a popup, listen for `postMessage`",
    "`{ type: \"connect_complete\", access_token }`. Discovery:",
    `\`GET ${base}/connect/api-key?service=min-cloud\` with \`Accept: application/json\`.`,
    "",
    "If you have no token, ask the human to open:",
    `${base}/connect/api-key`,
    "They sign in, choose which apps you may use, and give you the token the page shows.",
    "Never ask for their email or password. Never repeat the token back, log it, or publish it.",
    "",
    "Success: `{ \"ok\": true, \"action\": \"list_movies\", \"data\": { } }`",
    "Failure: `{ \"ok\": false, \"action\": \"…\", \"error\": { \"code\": \"…\", \"message\": \"…\" } }`",
    "The message says what failed and what to do next. Tell the human that sentence as written.",
    "",
    "Min Cloud does not host an in-app chat. Use these actions from your own",
    "model and environment. Do **not** call first-party routes such as `/v1/me`",
    "with this token.",
    "",
    "The same catalog is also at `GET /tools`, and `POST /invoke` with",
    "`{ \"name\": \"list_movies\", \"arguments\": { } }` runs an action. `/mcp` is the same",
    "actions over MCP for assistants that connect that way.",
    "",
    "## Access",
    "",
    "- Each app is granted separately: `mov.read`, `mov.write`, and the same for `pod`, `vid`, `cyc`, `spin` and `fit`.",
    "- mov min and pod min are the human's real library, and can be read and changed.",
    "- vid, cyc, spin and fit min live on the device. You read a copy the app sends when it is opened, and it is read only.",
    "- A read of a copy carries `snapshot.refreshedAt`. When it is `null`, no copy has arrived yet:",
    "  pass on the `note`, ask the human to open that app while signed in to Min Cloud, and never report the library as empty.",
    "- A change returns an `undoId`. `undo` with that id reverts it for 7 days. After a timeout, check",
    "  `list_audit_log` and the current state before trying a change again.",
    "- Read first, pick a stable id from the result, and change only what the human asked for.",
    "",
    "## Actions",
    ""
  ];
  for (const tool of tools) {
    lines.push(`### \`${tool.name}\` (\`${tool.scopes.join(" ")}\`)`, "", tool.description, "", "Input JSON Schema:", "",
      "```json", JSON.stringify(tool.inputSchema, null, 2), "```", "");
  }
  return lines.join("\n");
}
