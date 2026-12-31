import { toNodeHandler } from "@modelcontextprotocol/node";
import { createMcpHandler, Server, type Tool } from "@modelcontextprotocol/server";
import { AgentHttpError, invokeForToken } from "./agent.js";
import { APPS, toolsForScopes } from "./agent-protocol.js";

// The same actions, limits, audit log and undo as /invoke, offered over MCP.

const INSTRUCTIONS = [
  "Min Cloud holds one person's min app libraries: movies (mov min), podcasts (pod min) and more.",
  "Read first and use the stable ids reads return. Change only what the person asked for.",
  "Writes return an undoId; pass it to undo to reverse one.",
  "storage \"snapshot\" means a copy of a device's library. snapshot.refreshedAt says how old it is; null means no copy has arrived, so do not report the library as empty.",
  "For create_movie_list, give each film a tmdbId or a title with year, and tell the person about anything returned in unmatched."
].join(" ");

type Action = { name: string; app: string | null; kind: string; description: string; inputSchema: Record<string, any> };

/** Some assistants reject a choice at the top of a schema, so it is said in words. The server still checks it. */
function describe(action: Action): Tool {
  const { anyOf, ...inputSchema } = action.inputSchema;
  const choices = (anyOf ?? []).map((choice: { required: string[] }) => choice.required[0]);
  const app = action.app ? (APPS as Record<string, { name: string }>)[action.app].name : null;
  return {
    name: action.name,
    description: [app && `${app}:`, action.description, choices.length && `Give ${choices.join(" or ")}.`].filter(Boolean).join(" "),
    inputSchema: inputSchema as Tool["inputSchema"],
    annotations: {
      readOnlyHint: action.kind === "read",
      destructiveHint: action.name.startsWith("delete_"),
      openWorldHint: false
    }
  };
}

const reply = (value: unknown, isError = false) => ({
  content: [{ type: "text" as const, text: JSON.stringify(value) }],
  ...(isError ? { isError } : {})
});

const handler = createMcpHandler(({ authInfo }) => {
  const server = new Server({ name: "min-cloud", version: "1.0.0" }, { capabilities: { tools: {} }, instructions: INSTRUCTIONS });
  const token = authInfo?.token ?? null;
  // tools/list already says what list_capabilities would.
  const tools = (toolsForScopes(authInfo?.scopes ?? []) as Action[]).filter(tool => tool.name !== "list_capabilities").map(describe);
  server.setRequestHandler("tools/list", async () => ({ tools }));
  server.setRequestHandler("tools/call", async ({ params }) => {
    try {
      return reply(await invokeForToken(token, params.name, (params.arguments ?? {}) as Record<string, unknown>));
    } catch (error) {
      if (!(error instanceof AgentHttpError)) {
        console.error("MCP tool failed", error);
        return reply({ error: "error", message: "Unexpected error in Min Cloud." }, true);
      }
      const failure: Record<string, any> = error.toJSON();
      if (failure.reason === "wrong_app") {
        failure.hint = "To change access, remove this connector in the assistant, add it again and choose different access.";
      }
      return reply(failure, true);
    }
  });
  return server;
});

export const serveMcp = toNodeHandler(handler, { onerror: error => console.error("MCP request failed", error) });
