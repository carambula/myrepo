/**
 * Shared agent protocol for the min apps suite.
 *
 * Apps: mov (WatchedIt), pod (PodLink), vid (YourTube),
 *       cyc (Cyclismo), spin (SpinMin), fit (fit min timers).
 *
 * Scopes are granted per connection. Write always implies read
 * for the same app. Destructive tools still require write and
 * always emit an undo record.
 */

export const AGENT_TOKEN_PREFIX = 'minagt_';

export const APPS = {
  mov: {
    id: 'mov',
    name: 'mov min',
    product: 'WatchedIt',
    description: 'Movie tracking — watched, saved, and listened titles',
  },
  pod: {
    id: 'pod',
    name: 'pod min',
    product: 'PodLink',
    description: 'Podcasts — followed shows and listening history',
  },
  vid: {
    id: 'vid',
    name: 'vid min',
    product: 'YourTube',
    description: 'Videos — channel subscriptions and watch state',
  },
  cyc: {
    id: 'cyc',
    name: 'cyc min',
    product: 'Cyclismo',
    description: 'Cycling races — saved, watched, and listened',
  },
  spin: {
    id: 'spin',
    name: 'spin min',
    product: 'SpinMin',
    description: 'Bikes, rides, and tire-pressure calculations',
  },
  fit: {
    id: 'fit',
    name: 'fit min',
    product: 'fit min',
    description: 'Interval timers — list, create, and start',
  },
};

export const APP_IDS = Object.keys(APPS);

export function readScope(appId) {
  return `${appId}.read`;
}

export function writeScope(appId) {
  return `${appId}.write`;
}

export const META_SCOPES = {
  undo: 'undo',
  audit: 'audit',
};

export function allScopes({ write = true, apps = APP_IDS } = {}) {
  if (!Array.isArray(apps) || !apps.length || typeof write !== 'boolean') {
    throw new AgentError('invalid_input', 'Supply a nonempty apps array and a boolean write permission.');
  }
  const scopes = write ? [META_SCOPES.undo, META_SCOPES.audit] : [META_SCOPES.audit];
  for (const appId of new Set(apps)) {
    assertAppId(appId);
    scopes.push(readScope(appId));
    if (write) scopes.push(writeScope(appId));
  }
  return scopes;
}

export function expandScopes(scopes) {
  const set = new Set(scopes);
  for (const appId of APP_IDS) {
    if (set.has(writeScope(appId))) set.add(readScope(appId));
  }
  return [...set];
}

export function isWriteTool(tool) {
  return tool.kind === 'write';
}

export const UNDO_TTL_MS = 7 * 24 * 60 * 60 * 1000;

export const APP_FIELDS = {
  mov: ['movies'], pod: ['podcasts', 'listeningHistory'],
  vid: ['channels', 'watchState'], cyc: ['races'],
  spin: ['bikes', 'rides'], fit: ['timers', 'activeTimerId'],
};

const timerFields = {
  title: { type: 'string' },
  reps: { type: 'integer', minimum: 1, maximum: 100 },
  workSeconds: { type: 'integer', minimum: 1 },
  restSeconds: { type: 'integer', minimum: 1 },
  intervalType: { type: 'string', enum: ['fixed', 'ladder', 'pyramid', 'wave'] },
};
const bikeFields = {
  name: { type: 'string' },
  tireWidthMM: { type: 'number', exclusiveMinimum: 0 },
  bikeType: { type: 'string', enum: ['road', 'gravel', 'mountain', 'mountainXC', 'mountainTrail', 'mountainEnduro', 'fat'] },
  bikeWeightKg: { type: 'number', exclusiveMinimum: 0 },
  notes: { type: 'string' },
};
const rideFields = {
  distanceKm: { type: 'number', exclusiveMinimum: 0 },
  date: { type: 'string', description: 'ISO-8601 date. Defaults to now.' },
  bikeId: { type: ['string', 'null'] },
  notes: { type: 'string' },
};

const nullable = (type, extra = {}) => ({ type: [type, 'null'], ...extra });
const listFields = {
  description: nullable('string'),
  isRanked: { type: 'boolean', description: 'Whether ranks mean something. Defaults to false.' },
  seriesId: nullable('string', { description: 'Groups yearly or repeated lists, e.g. big-picture-underseen.' }),
  editionLabel: nullable('string', { description: 'This list within its series, e.g. 2026.' }),
  sourceUrl: nullable('string', { description: 'Where the list came from, an http or https link.' }),
};
const entryFilm = {
  movieId: { type: 'string', description: 'Movie id from a read. Best when known.' },
  tmdbId: { type: 'integer', minimum: 1 },
  title: { type: 'string', description: 'With year, matched only when exactly one film fits.' },
  year: nullable('integer'),
};
const entryDetails = {
  rank: nullable('integer', { minimum: 1, description: 'Rank within its picker and category.' }),
  position: { type: 'number', description: 'Display order. Defaults to the end.' },
  picker: nullable('string', { description: 'Who picked it.' }),
  category: nullable('string', { description: 'e.g. underseen.' }),
  note: nullable('string'),
  sourceTitle: nullable('string'),
  sourceUrl: nullable('string'),
};
const listEntries = {
  type: 'array', minItems: 1, maxItems: 2000,
  description: 'Each needs movieId, tmdbId, or title with year. A film may repeat under another picker or category.',
  items: { type: 'object', properties: { ...entryFilm, ...entryDetails }, additionalProperties: false },
};
const listId = { type: 'string', description: 'List id from list_movie_lists.' };

/** Lists live in the Min Cloud account only, so a local gateway must not offer these. */
const movieListTools = [
  action('mov', 'read', 'list_movie_lists', 'List the custom movie lists in this account, with entry and unmatched counts.', {}),
  action('mov', 'read', 'get_movie_list', 'Get one custom movie list with its entries in order.', {
    id: listId, limit: { type: 'integer', minimum: 1, maximum: 500, default: 200 },
  }, ['id']),
  action('mov', 'write', 'create_movie_list',
    'Create a private movie list, with its entries, in one step. Films that cannot be identified are kept and returned in unmatched. Reversible via undo.', {
      title: { type: 'string' }, ...listFields, entries: listEntries,
      idempotencyKey: { type: 'string', description: 'Send the same key when retrying, so a retry cannot make a second list.' },
    }, ['title']),
  action('mov', 'write', 'add_movie_list_entries', 'Add films to a list. Ones already there are skipped and returned in duplicates. Reversible via undo.',
    { id: listId, entries: listEntries }, ['id', 'entries']),
  action('mov', 'write', 'update_movie_list',
    'Edit a list, and edit, remove or reorder its entries, as one change. Give an unmatched entry a movieId or tmdbId to identify it. Reversible via undo.', {
      id: listId, title: { type: 'string' }, ...listFields,
      entries: {
        type: 'array', minItems: 1, maxItems: 2000, description: 'Entries to change, by entry id, with only the changed fields.',
        items: {
          type: 'object', properties: { id: { type: 'string' }, ...entryFilm, ...entryDetails },
          required: ['id'], additionalProperties: false,
        },
      },
      removeEntryIds: { type: 'array', minItems: 1, maxItems: 2000, items: { type: 'string' } },
      entryOrder: { type: 'array', minItems: 1, maxItems: 2000, items: { type: 'string' }, description: 'Entry ids in display order. Any left out follow in their current order.' },
    }, ['id']),
  action('mov', 'write', 'delete_movie_list', 'Delete a list. Requires confirm=true. Reversible via undo.',
    { id: listId, confirm: { type: 'boolean' } }, ['id', 'confirm']),
].map(tool => ({ ...tool, cloudOnly: true }));

function action(app, kind, name, description, properties, required = []) {
  return {
    app, name, kind, description, scopes: [`${app}.${kind}`],
    inputSchema: { type: 'object', properties, required, additionalProperties: false },
  };
}

function editActions(app, entity, fields) {
  const id = { type: 'string' };
  return [
    action(app, 'write', `update_${entity}`, `Edit a ${entity} by id. Supply at least one changed field.`,
      { id, ...fields }, ['id']),
    action(app, 'write', `delete_${entity}`, `Delete a ${entity} by id. Requires confirm=true.`,
      { id, confirm: { type: 'boolean' } }, ['id', 'confirm']),
  ];
}

export const TOOLS = [
  ...APP_IDS.map(app => action(app, 'read', `export_${app}_library`,
    `Export the complete ${APPS[app].name} library as JSON, including unselected items.`, {})),
  {
    name: 'whoami',
    app: null,
    kind: 'read',
    scopes: [],
    description: 'Show the connected agent identity, granted scopes, and available apps.',
    inputSchema: { type: 'object', properties: {}, additionalProperties: false },
  },
  {
    name: 'list_capabilities',
    app: null,
    kind: 'read',
    scopes: [],
    description: 'List tools this connection is allowed to call, grouped by app.',
    inputSchema: { type: 'object', properties: {}, additionalProperties: false },
  },
  {
    name: 'undo',
    app: null,
    kind: 'write',
    scopes: [META_SCOPES.undo],
    description:
      'Reverse a previous write. Pass undoId, or omit it to undo the most recent unused write from this connection.',
    inputSchema: {
      type: 'object',
      properties: {
        undoId: { type: 'string', description: 'Undo record id from a previous write.' },
      },
      additionalProperties: false,
    },
  },
  {
    name: 'list_undo_history',
    app: null,
    kind: 'read',
    scopes: [META_SCOPES.undo],
    description: 'List recent reversible writes and whether they have already been undone.',
    inputSchema: {
      type: 'object',
      properties: {
        limit: { type: 'integer', minimum: 1, maximum: 100, default: 20 },
      },
      additionalProperties: false,
    },
  },
  {
    name: 'list_audit_log',
    app: null,
    kind: 'read',
    scopes: [META_SCOPES.audit],
    description: 'Read the recent agent action log (tokens are never recorded).',
    inputSchema: {
      type: 'object',
      properties: {
        limit: { type: 'integer', minimum: 1, maximum: 100, default: 25 },
        app: { type: 'string', enum: APP_IDS },
      },
      additionalProperties: false,
    },
  },

  // mov min
  ...movieListTools,
  {
    name: 'list_movies',
    app: 'mov',
    kind: 'read',
    scopes: [readScope('mov')],
    description:
      'List movies in the user library. Filter by saved, watched, rewatched, listened, owned, or want (saved and not owned). Defaults to saved + rewatched + owned.',
    inputSchema: {
      type: 'object',
      properties: {
        saved: { type: 'boolean' },
        watched: { type: 'boolean' },
        rewatched: { type: 'boolean' },
        listened: { type: 'boolean' },
        owned: { type: 'boolean' },
        want: { type: 'boolean', description: 'Saved and not owned.' },
        query: { type: 'string', description: 'Optional title or id search.' },
        limit: { type: 'integer', minimum: 1, maximum: 200, default: 50 },
      },
      additionalProperties: false,
    },
  },
  {
    name: 'search_movies',
    app: 'mov',
    kind: 'read',
    scopes: [readScope('mov')],
    description: 'Search known movies in this library by title, year, or id.',
    inputSchema: {
      type: 'object',
      properties: {
        query: { type: 'string' },
        limit: { type: 'integer', minimum: 1, maximum: 50, default: 10 },
      },
      required: ['query'],
      additionalProperties: false,
    },
  },
  {
    name: 'get_movie',
    app: 'mov',
    kind: 'read',
    scopes: [readScope('mov')],
    description: 'Get one movie by id, TMDB id, or exact title.',
    inputSchema: {
      type: 'object',
      properties: {
        id: { type: 'string' },
        title: { type: 'string' },
        year: { type: 'integer' },
      },
      additionalProperties: false,
    },
  },
  {
    name: 'set_movie_saved',
    app: 'mov',
    kind: 'write',
    scopes: [writeScope('mov')],
    description: 'Save or unsave a movie (watchlist bookmark). Reversible via undo.',
    inputSchema: {
      type: 'object',
      properties: {
        id: { type: 'string' },
        title: { type: 'string' },
        year: { type: 'integer' },
        saved: { type: 'boolean' },
      },
      required: ['saved'],
      additionalProperties: false,
    },
  },
  {
    name: 'set_movie_rewatched',
    app: 'mov',
    kind: 'write',
    scopes: [writeScope('mov')],
    description: 'Mark a movie as rewatched (the watched signal in mov min). Reversible via undo.',
    inputSchema: {
      type: 'object',
      properties: {
        id: { type: 'string' },
        title: { type: 'string' },
        year: { type: 'integer' },
        rewatched: { type: 'boolean' },
      },
      required: ['rewatched'],
      additionalProperties: false,
    },
  },
  {
    name: 'set_movie_owned',
    app: 'mov',
    kind: 'write',
    scopes: [writeScope('mov')],
    description: 'Mark a disc as owned. Want is derived as saved and not owned. Reversible via undo.',
    inputSchema: {
      type: 'object',
      properties: {
        id: { type: 'string' },
        title: { type: 'string' },
        year: { type: 'integer' },
        owned: { type: 'boolean' },
      },
      required: ['owned'],
      additionalProperties: false,
    },
  },
  {
    name: 'set_movie_listened',
    app: 'mov',
    kind: 'write',
    scopes: [writeScope('mov')],
    description: 'Mark the associated podcast episode as listened. Reversible via undo.',
    inputSchema: {
      type: 'object',
      properties: {
        id: { type: 'string' },
        title: { type: 'string' },
        year: { type: 'integer' },
        listened: { type: 'boolean' },
      },
      required: ['listened'],
      additionalProperties: false,
    },
  },
  {
    name: 'upsert_movie',
    app: 'mov',
    kind: 'write',
    scopes: [writeScope('mov')],
    description:
      'Add or update a library movie. Supply its id and title for edits. Set rating or notes to null to clear.',
    inputSchema: {
      type: 'object',
      properties: {
        id: { type: 'string' },
        title: { type: 'string' },
        year: { type: 'integer', minimum: 1, maximum: 9999 },
        tmdbId: { type: 'integer', minimum: 1, maximum: 2147483647 },
        overview: { type: 'string' },
        saved: { type: 'boolean' },
        watched: { type: 'boolean' },
        rating: { type: ['integer', 'null'], minimum: 1, maximum: 10 },
        notes: { type: ['string', 'null'] },
        rewatched: { type: 'boolean' },
        listened: { type: 'boolean' },
        owned: { type: 'boolean' },
      },
      required: ['title'],
      additionalProperties: false,
    },
  },

  // pod min
  action('pod', 'write', 'update_podcast', 'Update notifications or playback for a library podcast.',
    { id: { type: 'string' }, notificationsEnabled: { type: 'boolean' }, playback: { type: 'object' } }, ['id']),
  {
    name: 'list_podcasts',
    app: 'pod',
    kind: 'read',
    scopes: [readScope('pod')],
    description: 'List followed podcasts.',
    inputSchema: {
      type: 'object',
      properties: {
        query: { type: 'string' },
        limit: { type: 'integer', minimum: 1, maximum: 200, default: 50 },
      },
      additionalProperties: false,
    },
  },
  {
    name: 'list_listening_history',
    app: 'pod',
    kind: 'read',
    scopes: [readScope('pod')],
    description: 'List recent listening history (played and in-progress episodes).',
    inputSchema: {
      type: 'object',
      properties: {
        query: { type: 'string' },
        limit: { type: 'integer', minimum: 1, maximum: 100, default: 25 },
      },
      additionalProperties: false,
    },
  },
  {
    name: 'search_podcasts',
    app: 'pod',
    kind: 'read',
    scopes: [readScope('pod')],
    description: 'Search followed shows and any locally known catalog entries.',
    inputSchema: {
      type: 'object',
      properties: {
        query: { type: 'string' },
        limit: { type: 'integer', minimum: 1, maximum: 25, default: 8 },
      },
      required: ['query'],
      additionalProperties: false,
    },
  },
  {
    name: 'follow_podcast',
    app: 'pod',
    kind: 'write',
    scopes: [writeScope('pod')],
    description: 'Follow a podcast by id, title, or RSS feed URL. Reversible via undo.',
    inputSchema: {
      type: 'object',
      properties: {
        id: { type: 'string' },
        title: { type: 'string' },
        author: { type: 'string' },
        feedURL: { type: 'string' },
        artworkURL: { type: 'string' },
      },
      additionalProperties: false,
    },
  },
  {
    name: 'unfollow_podcast',
    app: 'pod',
    kind: 'write',
    scopes: [writeScope('pod')],
    description: 'Unfollow a podcast. Reversible via undo.',
    inputSchema: {
      type: 'object',
      properties: {
        id: { type: 'string' },
        title: { type: 'string' },
        feedURL: { type: 'string' },
      },
      additionalProperties: false,
    },
  },
  {
    name: 'record_podcast_listen',
    app: 'pod',
    kind: 'write',
    scopes: [writeScope('pod')],
    description: 'Record that an episode was listened to (or update progress). Reversible via undo.',
    inputSchema: {
      type: 'object',
      properties: {
        episodeID: { type: 'string' },
        podcastID: { type: 'string' },
        episodeTitle: { type: 'string' },
        podcastTitle: { type: 'string' },
        feedURL: { type: 'string' },
        duration: { type: 'number', minimum: 0 },
        playbackPosition: { type: 'number', minimum: 0 },
        isPlayed: { type: 'boolean' },
      },
      required: ['episodeTitle'],
      additionalProperties: false,
    },
  },

  // vid min
  action('vid', 'read', 'list_video_watch_state', 'List video progress and completion by id, channel, or title.',
    { videoID: { type: 'string' }, channelID: { type: 'string' }, query: { type: 'string' },
      limit: { type: 'integer', minimum: 1, maximum: 200, default: 50 } }),
  {
    name: 'list_video_subscriptions',
    app: 'vid',
    kind: 'read',
    scopes: [readScope('vid')],
    description: 'List subscribed YouTube channels.',
    inputSchema: {
      type: 'object',
      properties: {
        query: { type: 'string' },
        limit: { type: 'integer', minimum: 1, maximum: 200, default: 50 },
      },
      additionalProperties: false,
    },
  },
  {
    name: 'subscribe_channel',
    app: 'vid',
    kind: 'write',
    scopes: [writeScope('vid')],
    description: 'Subscribe to a channel by id or title. Reversible via undo.',
    inputSchema: {
      type: 'object',
      properties: {
        channelID: { type: 'string' },
        title: { type: 'string' },
        thumbnailURL: { type: 'string' },
      },
      additionalProperties: false,
    },
  },
  {
    name: 'unsubscribe_channel',
    app: 'vid',
    kind: 'write',
    scopes: [writeScope('vid')],
    description: 'Unsubscribe from a channel. Reversible via undo.',
    inputSchema: {
      type: 'object',
      properties: {
        channelID: { type: 'string' },
        title: { type: 'string' },
      },
      additionalProperties: false,
    },
  },
  {
    name: 'set_video_watch_state',
    app: 'vid',
    kind: 'write',
    scopes: [writeScope('vid')],
    description: 'Mark a video watched/completed or update progress. Reversible via undo.',
    inputSchema: {
      type: 'object',
      properties: {
        videoID: { type: 'string' },
        title: { type: 'string' },
        channelID: { type: 'string' },
        progressSeconds: { type: 'number', minimum: 0 },
        isCompleted: { type: 'boolean' },
      },
      additionalProperties: false,
    },
  },

  // cyc min
  {
    name: 'list_races',
    app: 'cyc',
    kind: 'read',
    scopes: [readScope('cyc')],
    description: 'List races, optionally filtered to saved / watched / listened.',
    inputSchema: {
      type: 'object',
      properties: {
        saved: { type: 'boolean' },
        watched: { type: 'boolean' },
        listened: { type: 'boolean' },
        query: { type: 'string' },
        limit: { type: 'integer', minimum: 1, maximum: 200, default: 50 },
      },
      additionalProperties: false,
    },
  },
  {
    name: 'set_race_status',
    app: 'cyc',
    kind: 'write',
    scopes: [writeScope('cyc')],
    description: 'Set saved, watched, or listened status for a race. Reversible via undo.',
    inputSchema: {
      type: 'object',
      properties: {
        raceId: { type: 'string' },
        name: { type: 'string' },
        saved: { type: 'boolean' },
        watched: { type: 'boolean' },
        listened: { type: 'boolean' },
      },
      additionalProperties: false,
    },
  },

  // spin min
  action('spin', 'write', 'create_bike', 'Create a named bike with its tire width and type.',
    bikeFields, ['name', 'bikeType', 'tireWidthMM']),
  ...editActions('spin', 'bike', bikeFields),
  ...editActions('spin', 'ride', rideFields),
  {
    name: 'list_bikes',
    app: 'spin',
    kind: 'read',
    scopes: [readScope('spin')],
    description: 'List saved bikes.',
    inputSchema: {
      type: 'object',
      properties: {
        query: { type: 'string' },
      },
      additionalProperties: false,
    },
  },
  {
    name: 'list_rides',
    app: 'spin',
    kind: 'read',
    scopes: [readScope('spin')],
    description: 'List recent logged rides.',
    inputSchema: {
      type: 'object',
      properties: {
        limit: { type: 'integer', minimum: 1, maximum: 100, default: 20 },
      },
      additionalProperties: false,
    },
  },
  {
    name: 'log_ride',
    app: 'spin',
    kind: 'write',
    scopes: [writeScope('spin')],
    description: 'Log a ride (distance, date, optional bike). Reversible via undo.',
    inputSchema: {
      type: 'object',
      properties: rideFields,
      required: ['distanceKm'],
      additionalProperties: false,
    },
  },
  {
    name: 'calculate_tire_pressure',
    app: 'spin',
    kind: 'read',
    scopes: [readScope('spin')],
    description: 'Calculate recommended front/rear tire pressure without writing data.',
    inputSchema: {
      type: 'object',
      properties: {
        riderWeightKg: { type: 'number', exclusiveMinimum: 0 },
        bikeType: { type: 'string', enum: ['road', 'gravel', 'mountain', 'fat'] },
        tireWidthMM: { type: 'number', exclusiveMinimum: 0 },
        terrain: { type: 'string', enum: ['smooth', 'mixed', 'rough', 'technical'] },
      },
      required: ['riderWeightKg', 'tireWidthMM'],
      additionalProperties: false,
    },
  },

  // fit min
  action('fit', 'write', 'update_timer', 'Edit a timer by id. Supply at least one changed field.',
    { id: { type: 'string' }, ...timerFields }, ['id']),
  action('fit', 'write', 'stop_timer', 'Clear the active timer.', {}),
  {
    name: 'list_timers',
    app: 'fit',
    kind: 'read',
    scopes: [readScope('fit')],
    description: 'List saved interval timers.',
    inputSchema: {
      type: 'object',
      properties: {
        query: { type: 'string' },
      },
      additionalProperties: false,
    },
  },
  {
    name: 'create_timer',
    app: 'fit',
    kind: 'write',
    scopes: [writeScope('fit')],
    description: 'Create an interval timer. Reversible via undo.',
    inputSchema: {
      type: 'object',
      properties: timerFields,
      additionalProperties: false,
    },
  },
  {
    name: 'start_timer',
    app: 'fit',
    kind: 'write',
    scopes: [writeScope('fit')],
    description: 'Mark a saved timer active by id or title. Does not start a device timer.',
    inputSchema: {
      type: 'object',
      properties: {
        id: { type: 'string' },
        title: { type: 'string' },
      },
      additionalProperties: false,
    },
  },
  {
    name: 'delete_timer',
    app: 'fit',
    kind: 'write',
    scopes: [writeScope('fit')],
    description:
      'Delete a timer. Requires confirm=true. Reversible via undo within 7 days.',
    inputSchema: {
      type: 'object',
      properties: {
        id: { type: 'string' },
        title: { type: 'string' },
        confirm: { type: 'boolean' },
      },
      required: ['confirm'],
      additionalProperties: false,
    },
  },
];

// Keep identifier alternatives discoverable by clients as well as validated.
const selectors = {
  get_movie: ['id', 'title'], set_movie_saved: ['id', 'title'], set_movie_owned: ['id', 'title'],
  set_movie_rewatched: ['id', 'title'], set_movie_listened: ['id', 'title'],
  follow_podcast: ['id', 'title', 'feedURL'], unfollow_podcast: ['id', 'title', 'feedURL'],
  subscribe_channel: ['channelID', 'title'], unsubscribe_channel: ['channelID', 'title'],
  set_video_watch_state: ['videoID', 'title'], set_race_status: ['raceId', 'name'],
  start_timer: ['id', 'title'], delete_timer: ['id', 'title'],
};
for (const tool of TOOLS) {
  const fields = tool.inputSchema.properties;
  if (Object.hasOwn(selectors, tool.name)) {
    tool.inputSchema.anyOf = selectors[tool.name].map(key => ({ required: [key] }));
  }
  if (tool.name.startsWith('update_')) tool.inputSchema.minProperties = 2;
  if (tool.name.startsWith('delete_')) fields.confirm.const = true;
  if (fields.limit && tool.app) fields.offset = { type: 'integer', minimum: 0, default: 0 };
}

function validateObject({ properties, required = [] }, input, path, fail) {
  for (const key of required) {
    if (!Object.hasOwn(input, key)) fail(`Missing ${path}${key}.`);
  }
  for (const [key, value] of Object.entries(input)) {
    if (!Object.hasOwn(properties, key)) fail(`Unknown field: ${path}${key}.`);
    validateValue(properties[key], value, path + key, fail);
  }
}

function validateValue(field, value, path, fail) {
  const types = [field.type].flat();
  if (value === null && types.includes('null')) return;
  const valid = types.some(type => {
    if (type === 'integer') return Number.isSafeInteger(value);
    if (type === 'number') return Number.isFinite(value);
    if (type === 'array') return Array.isArray(value);
    if (type === 'object') return value !== null && typeof value === 'object' && !Array.isArray(value);
    return typeof value === type;
  });
  if (!valid || (typeof value === 'string' && path !== 'notes' && !value.trim())
      || (field.enum && !field.enum.includes(value))
      || (field.minimum != null && value < field.minimum)
      || (field.maximum != null && value > field.maximum)
      || (field.exclusiveMinimum != null && value <= field.exclusiveMinimum)
      || (field.minItems != null && value.length < field.minItems)
      || (field.maxItems != null && value.length > field.maxItems)) {
    fail(`Invalid ${path}. Expected ${types.join(' or ')} within the documented limits.`);
  }
  if (field.items) value.forEach((item, index) => validateValue(field.items, item, `${path}[${index}]`, fail));
  else if (field.properties) validateObject(field, value, `${path}.`, fail);
}

/** Validate the JSON Schema vocabulary used by the action catalog. */
export function validateInput(tool, input) {
  const fail = message => { throw new AgentError('invalid_input', message); };
  if (!input || typeof input !== 'object' || Array.isArray(input)) fail('Expected an object.');
  if (tool.inputSchema.anyOf && !selectors[tool.name].some(key => Object.hasOwn(input, key))) {
    fail(`Provide ${selectors[tool.name].join(' or ')}.`);
  }
  validateObject(tool.inputSchema, input, '', fail);
  if (Object.keys(input).length < tool.inputSchema.minProperties) fail('Supply a change.');
  if (input.date && !Number.isFinite(Date.parse(input.date))) fail('Invalid date.');
  if (tool.name.startsWith('delete_') && input.confirm !== true) {
    throw new AgentError('confirmation_required', 'Deletion requires confirm=true.');
  }
}

export function toolByName(name) {
  return TOOLS.find((tool) => tool.name === name) ?? null;
}

export function toolsForScopes(scopes) {
  const granted = new Set(expandScopes(scopes));
  const canWrite = APP_IDS.some(app => granted.has(writeScope(app)));
  return TOOLS.filter(tool => (tool.kind !== 'write' || canWrite)
    && tool.scopes.every(scope => granted.has(scope)));
}

export function assertAppId(appId) {
  if (!APP_IDS.includes(appId)) {
    throw new AgentError('unknown_app', `Unknown app "${appId}".`);
  }
}

export class AgentError extends Error {
  constructor(code, message, status = 400, extras = {}) {
    super(message);
    this.name = 'AgentError';
    this.code = code;
    this.status = status;
    this.extras = extras;
  }

  toJSON() {
    return { error: this.code, message: this.message, ...this.extras };
  }
}

/** Per-app access for a scope list, e.g. { mov: 'write', pod: 'read' }. */
export function grantsForScopes(scopes) {
  const granted = new Set(expandScopes(scopes ?? []));
  const grants = {};
  for (const appId of APP_IDS) {
    if (granted.has(writeScope(appId))) grants[appId] = 'write';
    else if (granted.has(readScope(appId))) grants[appId] = 'read';
  }
  return grants;
}

/** Scopes for a per-app choice. Apps set to anything but read or write are left out. */
export function scopesForGrants(grants) {
  if (!grants || typeof grants !== 'object' || Array.isArray(grants)) {
    throw new AgentError('invalid_input', 'Choose read or write for at least one app.');
  }
  const reads = [];
  const writes = [];
  for (const [appId, level] of Object.entries(grants)) {
    assertAppId(appId);
    if (level !== 'read' && level !== 'write') continue;
    reads.push(readScope(appId));
    if (level === 'write') writes.push(writeScope(appId));
  }
  if (!reads.length) throw new AgentError('invalid_input', 'Choose read or write for at least one app.');
  return [...(writes.length ? [META_SCOPES.undo] : []), META_SCOPES.audit, ...reads, ...writes];
}

/** "mov min (read and write), pod min (read)" */
export function accessSummary(scopes) {
  const parts = Object.entries(grantsForScopes(scopes))
    .map(([appId, level]) => `${APPS[appId].name} (${level === 'write' ? 'read and write' : 'read'})`);
  return parts.length ? parts.join(', ') : 'nothing';
}

/** What an agent is told when it reads a device-only app whose device has sent nothing yet. */
export const snapshotMissingNote = appId =>
  `Min Cloud has no copy of ${APPS[appId].name} yet. The app sends one when it is opened on a device signed in to Min Cloud.`;

const dayLabel = value => {
  const date = new Date(value);
  return Number.isNaN(date.getTime()) ? 'an earlier date'
    : date.toLocaleDateString('en-US', { month: 'short', day: 'numeric', timeZone: 'UTC' });
};
const NEW_CODE = 'Get a new code in any min app under Agent Access, then run min-agent connect CODE.';

/**
 * Every connection failure, in plain words, with the next step. The server, the
 * CLI and the apps all show these sentences; keep machine codes stable and put
 * the specific cause in `reason`.
 */
export const FAILURES = {
  unreachable: ({ address }) => ({
    code: 'unreachable', status: 503,
    message: `Couldn't reach Min Cloud at ${address}. Nothing was sent.`,
    hint: 'Check the network and the server address, then try again.',
  }),
  timeout: ({ address }) => ({
    code: 'unreachable', status: 504,
    message: `Min Cloud at ${address} didn't answer in time.`,
    hint: 'If this was a change, run min-agent audit before trying it again.',
  }),
  not_min_cloud: ({ address, status }) => ({
    code: 'gateway_error', status: 502,
    message: `${address} answered, but not as Min Cloud (HTTP ${status}).`,
    hint: 'Check MIN_AGENT_URL, or try again in a minute.',
  }),
  not_connected: () => ({
    code: 'unauthorized', status: 401,
    message: 'No connection saved. Get a code in any min app under Agent Access, then run min-agent connect CODE.',
  }),
  token_missing: () => ({
    code: 'unauthorized', status: 401,
    message: 'No agent token was sent. Get a code in any min app under Agent Access, then run min-agent connect CODE.',
    hint: 'An agent that cannot run the CLI can ask its person for a token at /connect/api-key on this server. /agent explains how.',
  }),
  token_unknown: () => ({
    code: 'unauthorized', status: 401,
    message: "This server doesn't know this token. It may belong to another server or was deleted. Reconnect with a new code.",
    hint: NEW_CODE,
  }),
  session_token: () => ({
    code: 'unauthorized', status: 401,
    message: 'That is an account sign-in, not an agent connection. Agents connect with a code.',
    hint: NEW_CODE,
  }),
  pending_approval: ({ name, checkNumber }) => ({
    code: 'unauthorized', status: 401,
    message: `${name} is waiting for approval. Open Agent Access in any min app and approve it. Check number ${checkNumber}.`,
    hint: 'Run min-agent connect again to keep waiting.',
  }),
  approval_expired: ({ name }) => ({
    code: 'unauthorized', status: 401,
    message: `The request for ${name} expired before it was approved.`,
    hint: NEW_CODE,
  }),
  declined: ({ name }) => ({
    code: 'unauthorized', status: 401,
    message: `${name} was declined in the app.`,
    hint: 'If that was a mistake, get a new code under Agent Access and connect again.',
  }),
  code_invalid: () => ({
    code: 'code_invalid', status: 404,
    message: "That code isn't valid. Check it against the app.",
    hint: NEW_CODE,
  }),
  code_expired: () => ({
    code: 'code_expired', status: 410,
    message: 'That code expired. Codes last 10 minutes.',
    hint: NEW_CODE,
  }),
  code_cancelled: () => ({
    code: 'code_expired', status: 410,
    message: 'That code was cancelled in the app.',
    hint: NEW_CODE,
  }),
  code_used: () => ({
    code: 'code_used', status: 409,
    message: 'That code was already used by another agent.',
    hint: NEW_CODE,
  }),
  rate_limited: () => ({
    code: 'rate_limited', status: 429,
    message: 'Too many wrong codes from this address. Wait 10 minutes, then try again.',
  }),
  revoked: ({ name, at }) => ({
    code: 'revoked', status: 403,
    message: `${name} was revoked on ${dayLabel(at)}.`,
    hint: NEW_CODE,
    extras: { revokedAt: at },
  }),
  replaced: ({ name, at }) => ({
    code: 'revoked', status: 403,
    message: `This token was replaced when ${name} reconnected on ${dayLabel(at)}.`,
    hint: `Use the newer ${name} connection, or connect again. ${NEW_CODE}`,
    extras: { revokedAt: at },
  }),
  wrong_app: ({ name, tool, scopes }) => {
    const verb = tool.kind === 'write' ? 'change' : 'read';
    const target = tool.app ? `${verb} ${APPS[tool.app].name}` : `use ${tool.name}`;
    return {
      code: 'forbidden', status: 403,
      message: `${name} isn't allowed to ${target}. Granted: ${accessSummary(scopes)}.`,
      hint: 'To change access, connect again with a new code and approve it in the app.',
      extras: { granted: grantsForScopes(scopes), ...(tool.app ? { app: tool.app } : {}) },
    };
  },
};

export function failure(reason, details = {}) {
  const { code, status, message, hint, extras } = FAILURES[reason](details);
  return new AgentError(code, message, status, { reason, ...(hint ? { hint } : {}), ...extras });
}
