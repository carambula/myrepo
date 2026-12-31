// The shared contract ships inside Min Cloud's standalone Docker build context.
import * as shared from '../../../services/min-cloud/src/lib/agent-protocol.js';

export * from '../../../services/min-cloud/src/lib/agent-protocol.js';

// Some actions work on data only a Min Cloud account has. Leave them out of the local
// gateway's catalog instead of offering something it cannot do.
export const TOOLS = shared.TOOLS.filter(tool => !tool.cloudOnly);
export const toolByName = name => TOOLS.find(tool => tool.name === name) ?? null;
export const toolsForScopes = scopes => shared.toolsForScopes(scopes).filter(tool => !tool.cloudOnly);
