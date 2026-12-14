import { randomUUID } from 'node:crypto';
import { isDeepStrictEqual } from 'node:util';
import { AgentError, APP_FIELDS } from './agent-protocol.js';

const identifiers = { listeningHistory: 'episodeID', channels: 'channelID', watchState: 'videoID', races: 'raceId' };

/** @returns {{ movies: Record<string, any>[], podcasts: Record<string, any>[], listeningHistory: object[], [key: string]: unknown }} */
export function emptyLibrary() {
  return Object.fromEntries(Object.values(APP_FIELDS).flat().map(key => [key, key === 'activeTimerId' ? null : []]));
}

// A device exports one app at a time. Never drop other apps when importing.
export function importSnapshot(library, data, apps = Object.keys(APP_FIELDS)) {
  const allowed = apps.flatMap(app => APP_FIELDS[app]);
  if (!data || typeof data !== 'object' || Array.isArray(data) || !Object.keys(data).length) {
    throw new AgentError('invalid_input', 'Expected a library snapshot.');
  }
  const result = { ...library };
  for (const [key, rows] of Object.entries(data)) {
    if (!allowed.includes(key)) throw new AgentError('invalid_input', `Unexpected collection: ${key}.`);
    if (key === 'activeTimerId') {
      result.activeTimerId = rows;
      continue;
    }
    if (!Array.isArray(rows)) throw new AgentError('invalid_input', `Expected an array for ${key}.`);
    const ids = new Set();
    result[key] = rows.map(row => {
      // Older fit min exports did not include an id.
      if (key === 'timers' && row?.title && !row.id) row = { ...row, id: randomUUID() };
      const id = row?.[identifiers[key] ?? 'id'];
      if (typeof id !== 'string' || !id.trim() || ids.has(id)) {
        throw new AgentError('invalid_input', `Missing or duplicate identifier in ${key}.`);
      }
      ids.add(id);
      return row;
    });
  }
  if (data.timers && !Object.hasOwn(data, 'activeTimerId')) result.activeTimerId = null;
  if (result.activeTimerId != null && !result.timers.some(timer => timer.id === result.activeTimerId)) {
    throw new AgentError('invalid_input', 'Unknown active timer.');
  }
  return result;
}

function normalize(value) {
  const text = String(value || '').trim().toLowerCase();
  return text
    .replace(/[^\p{L}\p{N}]+/gu, ' ')
    .trim() || text;
}

function includesQuery(haystack, query) {
  if (!query) return true;
  return normalize(haystack).includes(normalize(query));
}

function slugId(prefix, title) {
  const slug = normalize(title).replace(/\s+/g, '-') || 'item';
  return `${prefix}-${slug}`;
}

function page(key, items, { limit = 50, offset = 0 }) {
  const rows = items.slice(offset, offset + limit);
  return { [key]: rows, total: items.length, nextOffset: offset + rows.length < items.length ? offset + rows.length : null };
}

function edit(library, key, { id, ...patch }, remove = false) {
  const entity = key.slice(0, -1);
  const items = library[key];
  const item = uniqueMatch(items, row => row.id === id, entity);
  if (key === 'bikes' && remove && library.rides.some(ride => ride.bikeId === id)) {
    throw new AgentError('conflict', 'Reassign or remove this bike’s rides first.', 409);
  }
  const before = { [key]: [{ ...item }] };
  if (remove) items.splice(items.indexOf(item), 1);
  else Object.assign(item, patch);
  return {
    result: remove ? { deleted: item } : { [entity]: item },
    before, after: { [key]: remove ? [] : [{ ...item }] },
    summary: `${remove ? 'Deleted' : 'Updated'} ${entity} ${id}`,
  };
}

function checkBike(library, { bikeId }) {
  if (bikeId) uniqueMatch(library.bikes, bike => bike.id === bikeId, 'bike');
}

function requireOne(input, keys) {
  const found = keys.find((key) => input[key] != null && String(input[key]).trim() !== '');
  if (!found) {
    throw new AgentError('invalid_input', `Provide ${keys.join(' or ')}.`);
  }
}

function uniqueMatch(items, matcher, label) {
  const matches = items.filter(matcher);
  if (matches.length === 1) return matches[0];
  if (matches.length === 0) {
    throw new AgentError('not_found', `No ${label} matched.`, 404);
  }
  throw new AgentError('ambiguous', `Multiple ${label}s matched. Be more specific.`, 409, {
    candidates: matches.slice(0, 8),
  });
}

function movieMatches(movie, input) {
  if (input.id) return movie.id === input.id || String(movie.tmdbId ?? '') === String(input.id);
  if (input.title) {
    const titleHit = normalize(movie.title) === normalize(input.title)
      || normalize(movie.title).includes(normalize(input.title));
    if (!titleHit) return false;
    if (input.year != null && movie.year != null && Number(movie.year) !== Number(input.year)) {
      return false;
    }
    return true;
  }
  return false;
}

function findMovie(library, input) {
  requireOne(input, ['id', 'title']);
  return uniqueMatch(library.movies, (movie) => movieMatches(movie, input), 'movie');
}

function podcastMatches(podcast, input) {
  if (input.id) return podcast.id === input.id;
  if (input.feedURL) return podcast.feedURL === input.feedURL;
  if (input.title && (normalize(podcast.title) === normalize(input.title)
    || normalize(podcast.title).includes(normalize(input.title)))) {
    return true;
  }
  return false;
}

export const toolHandlers = {
  ...Object.fromEntries(Object.entries(APP_FIELDS).map(([app, fields]) => [
    `export_${app}_library`, library => ({
      library: Object.fromEntries(fields.map(key => [key, library[key]])),
    }),
  ])),

  list_movies(library, input = {}) {
    const { saved, watched, rewatched, listened, owned, want, query } = input;
    const hasFilter = saved != null || watched != null || rewatched != null || listened != null || owned != null || want != null || query;
    let items = library.movies;
    if (!hasFilter) {
      items = items.filter((movie) => movie.isSaved || movie.isRewatched || movie.isOwnedDisc);
    }
    if (saved != null) items = items.filter((movie) => movie.isSaved === saved);
    if (watched != null) items = items.filter(movie => movie.isWatched === watched);
    if (rewatched != null) items = items.filter((movie) => movie.isRewatched === rewatched);
    if (listened != null) items = items.filter((movie) => movie.isListened === listened);
    if (owned != null) items = items.filter((movie) => movie.isOwnedDisc === owned);
    if (want != null) items = items.filter((movie) => (movie.isSaved && !movie.isOwnedDisc) === want);
    if (query) {
      items = items.filter((movie) => includesQuery(`${movie.title} ${movie.year ?? ''} ${movie.id}`, query));
    }
    return page('movies', items, input);
  },

  search_movies(library, input = {}) {
    const { query, limit = 10 } = input;
    const items = library.movies.filter((movie) =>
      includesQuery(`${movie.title} ${movie.year ?? ''} ${movie.id} ${movie.overview ?? ''}`, query)
    );
    return page('movies', items, { ...input, limit });
  },

  get_movie(library, input = {}) {
    return { movie: findMovie(library, input) };
  },

  set_movie_saved(library, input = {}) {
    const movie = findMovie(library, input);
    const before = { ...movie };
    movie.isSaved = Boolean(input.saved);
    return {
      result: { movie },
      before: { movies: [before] },
      after: { movies: [{ ...movie }] },
      summary: input.saved ? `Saved ${movie.title}` : `Removed ${movie.title} from saved`,
    };
  },

  set_movie_rewatched(library, input = {}) {
    const movie = findMovie(library, input);
    const before = { ...movie };
    movie.isRewatched = Boolean(input.rewatched);
    return {
      result: { movie },
      before: { movies: [before] },
      after: { movies: [{ ...movie }] },
      summary: input.rewatched ? `Marked ${movie.title} rewatched` : `Cleared rewatched on ${movie.title}`,
    };
  },

  set_movie_listened(library, input = {}) {
    const movie = findMovie(library, input);
    const before = { ...movie };
    movie.isListened = Boolean(input.listened);
    return {
      result: { movie },
      before: { movies: [before] },
      after: { movies: [{ ...movie }] },
      summary: input.listened ? `Marked ${movie.title} listened` : `Cleared listened on ${movie.title}`,
    };
  },

  set_movie_owned(library, input = {}) {
    const movie = findMovie(library, input);
    const before = { ...movie };
    movie.isOwnedDisc = Boolean(input.owned);
    return {
      result: { movie },
      before: { movies: [before] },
      after: { movies: [{ ...movie }] },
      summary: input.owned ? `Marked ${movie.title} owned` : `Cleared owned on ${movie.title}`,
    };
  },

  upsert_movie(library, input = {}) {
    const matches = library.movies.filter(movie => {
      if (input.id) return movie.id === input.id;
      if (input.tmdbId != null) return movie.tmdbId === input.tmdbId;
      return normalize(movie.title) === normalize(input.title) && (input.year == null || movie.year === input.year);
    });
    const existing = matches.length && uniqueMatch(matches, () => true, 'movie');
    if (existing) {
      const before = { ...existing };
      existing.title = input.title;
      if (input.overview != null) existing.overview = input.overview;
      if (input.year != null) existing.year = input.year;
      if (input.tmdbId != null) existing.tmdbId = input.tmdbId;
      if (input.saved != null) existing.isSaved = Boolean(input.saved);
      if (input.watched != null) existing.isWatched = input.watched;
      if ('rating' in input) existing.rating = input.rating;
      if ('notes' in input) existing.notes = input.notes;
      if (input.rewatched != null) existing.isRewatched = Boolean(input.rewatched);
      if (input.listened != null) existing.isListened = Boolean(input.listened);
      if (input.owned != null) existing.isOwnedDisc = Boolean(input.owned);
      return {
        result: { movie: existing, created: false },
        before: { movies: [before] },
        after: { movies: [{ ...existing }] },
        summary: `Updated ${existing.title}`,
      };
    }
    const movie = {
      id: input.id || (input.tmdbId ? `tmdb-${input.tmdbId}` : `mov-${randomUUID()}`),
      title: input.title,
      year: input.year ?? null,
      tmdbId: input.tmdbId ?? null,
      overview: input.overview ?? '',
      isSaved: input.saved ?? true,
      isWatched: input.watched ?? false,
      notes: input.notes ?? null,
      rating: input.rating ?? null,
      isRewatched: input.rewatched ?? false,
      isListened: input.listened ?? false,
      isOwnedDisc: input.owned ?? false,
    };
    if (library.movies.some(item => item.id === movie.id)) {
      throw new AgentError('conflict', 'Movie id already exists. Supply that id to edit it.', 409);
    }
    library.movies.push(movie);
    return {
      result: { movie, created: true },
      before: { movies: [] },
      after: { movies: [{ ...movie }] },
      summary: `Added ${movie.title}`,
    };
  },

  update_podcast: (library, input) => edit(library, 'podcasts', input),

  list_podcasts(library, input = {}) {
    let items = library.podcasts.filter((podcast) => podcast.isFollowed !== false);
    if (input.query) {
      items = items.filter((podcast) =>
        includesQuery(`${podcast.title} ${podcast.author ?? ''} ${podcast.feedURL ?? ''}`, input.query)
      );
    }
    return page('podcasts', items, input);
  },

  list_listening_history(library, input = {}) {
    let items = [...library.listeningHistory].sort((a, b) =>
      String(b.lastListenedAt || '').localeCompare(String(a.lastListenedAt || ''))
    );
    if (input.query) {
      items = items.filter((entry) =>
        includesQuery(`${entry.episodeTitle} ${entry.podcastTitle}`, input.query)
      );
    }
    return page('history', items, { limit: 25, ...input });
  },

  search_podcasts(library, input = {}) {
    const items = library.podcasts.filter((podcast) =>
      includesQuery(`${podcast.title} ${podcast.author ?? ''}`, input.query)
    );
    return page('podcasts', items, { limit: 8, ...input });
  },

  follow_podcast(library, input = {}) {
    requireOne(input, ['id', 'title', 'feedURL']);
    const matches = library.podcasts.filter(podcast => podcastMatches(podcast, input));
    const existing = matches.length && uniqueMatch(matches, () => true, 'podcast');
    if (existing) {
      const before = { ...existing };
      existing.isFollowed = true;
      return {
        result: { podcast: existing, created: false },
        before: { podcasts: [before] },
        after: { podcasts: [{ ...existing }] },
        summary: `Followed ${existing.title}`,
      };
    }
    const podcast = {
      id: input.id || `pod-${randomUUID()}`,
      title: input.title || input.feedURL || 'Podcast',
      author: input.author || '',
      feedURL: input.feedURL || '',
      artworkURL: input.artworkURL || null,
      notificationsEnabled: false,
      playback: {},
      isFollowed: true,
    };
    library.podcasts.push(podcast);
    return {
      result: { podcast, created: true },
      before: { podcasts: [] },
      after: { podcasts: [{ ...podcast }] },
      summary: `Added ${podcast.title}`,
    };
  },

  unfollow_podcast(library, input = {}) {
    requireOne(input, ['id', 'title', 'feedURL']);
    const podcast = uniqueMatch(library.podcasts, (item) => podcastMatches(item, input), 'podcast');
    const before = { ...podcast };
    podcast.isFollowed = false;
    return {
      result: { podcast },
      before: { podcasts: [before] },
      after: { podcasts: [{ ...podcast }] },
      summary: `Unfollowed ${podcast.title}`,
    };
  },

  record_podcast_listen(library, input = {}) {
    const episodeID = input.episodeID || slugId('ep',
      [input.podcastID || input.podcastTitle, input.episodeTitle].filter(Boolean).join(' '));
    const existing = library.listeningHistory.find((entry) => entry.episodeID === episodeID);
    const incoming = {
      episodeID,
      podcastID: input.podcastID ?? existing?.podcastID ?? '',
      episodeTitle: input.episodeTitle,
      podcastTitle: input.podcastTitle ?? existing?.podcastTitle ?? '',
      feedURL: input.feedURL ?? existing?.feedURL ?? '',
      duration: input.duration ?? existing?.duration ?? 0,
      playbackPosition: input.playbackPosition ?? existing?.playbackPosition ?? 0,
      isPlayed: input.isPlayed ?? (input.playbackPosition == null ? true : existing?.isPlayed ?? false),
      lastListenedAt: new Date().toISOString(),
    };
    if (existing) {
      const before = { ...existing };
      Object.assign(existing, incoming);
      return {
        result: { entry: existing },
        before: { listeningHistory: [before] },
        after: { listeningHistory: [{ ...existing }] },
        summary: `Updated listen for ${incoming.episodeTitle}`,
      };
    }
    library.listeningHistory.push(incoming);
    return {
      result: { entry: incoming },
      before: { listeningHistory: [] },
      after: { listeningHistory: [{ ...incoming }] },
      summary: `Recorded listen for ${incoming.episodeTitle}`,
    };
  },

  list_video_subscriptions(library, input = {}) {
    let items = library.channels.filter((channel) => channel.isUserSubscribed !== false);
    if (input.query) {
      items = items.filter((channel) => includesQuery(`${channel.title} ${channel.channelID}`, input.query));
    }
    return page('channels', items, input);
  },

  list_video_watch_state(library, input = {}) {
    const items = library.watchState.filter(item =>
      (!input.videoID || input.videoID === item.videoID)
      && (!input.channelID || input.channelID === item.channelID)
      && includesQuery(`${item.videoID} ${item.title ?? ''}`, input.query));
    return page('watchState', items, input);
  },

  subscribe_channel(library, input = {}) {
    requireOne(input, ['channelID', 'title']);
    const matches = library.channels.filter(channel => input.channelID
      ? channel.channelID === input.channelID : normalize(channel.title) === normalize(input.title));
    const existing = matches.length && uniqueMatch(matches, () => true, 'channel');
    if (existing) {
      const before = { ...existing };
      existing.isUserSubscribed = true;
      return {
        result: { channel: existing },
        before: { channels: [before] },
        after: { channels: [{ ...existing }] },
        summary: `Subscribed to ${existing.title}`,
      };
    }
    const channel = {
      channelID: input.channelID || slugId('yt', input.title),
      title: input.title || input.channelID,
      thumbnailURL: input.thumbnailURL || '',
      isUserSubscribed: true,
    };
    library.channels.push(channel);
    return {
      result: { channel, created: true },
      before: { channels: [] },
      after: { channels: [{ ...channel }] },
      summary: `Subscribed to ${channel.title}`,
    };
  },

  unsubscribe_channel(library, input = {}) {
    requireOne(input, ['channelID', 'title']);
    const channel = uniqueMatch(
      library.channels,
      (item) =>
        input.channelID ? item.channelID === input.channelID : normalize(item.title).includes(normalize(input.title)),
      'channel'
    );
    const before = { ...channel };
    channel.isUserSubscribed = false;
    return {
      result: { channel },
      before: { channels: [before] },
      after: { channels: [{ ...channel }] },
      summary: `Unsubscribed from ${channel.title}`,
    };
  },

  set_video_watch_state(library, input = {}) {
    requireOne(input, ['videoID', 'title']);
    const videoID = input.videoID || slugId('vid', input.title);
    const existing = library.watchState.find((item) => item.videoID === videoID);
    const incoming = {
      videoID,
      title: input.title || existing?.title || videoID,
      channelID: input.channelID || existing?.channelID || '',
      progressSeconds: input.progressSeconds ?? existing?.progressSeconds ?? 0,
      isCompleted: input.isCompleted ?? (input.progressSeconds == null ? true : existing?.isCompleted ?? false),
      lastWatchedAt: new Date().toISOString(),
    };
    if (existing) {
      const before = { ...existing };
      Object.assign(existing, incoming);
      return {
        result: { watchState: existing },
        before: { watchState: [before] },
        after: { watchState: [{ ...existing }] },
        summary: `Updated watch state for ${incoming.title}`,
      };
    }
    library.watchState.push(incoming);
    return {
      result: { watchState: incoming },
      before: { watchState: [] },
      after: { watchState: [{ ...incoming }] },
      summary: `Recorded watch state for ${incoming.title}`,
    };
  },

  list_races(library, input = {}) {
    let items = library.races;
    const hasStatusFilter = input.saved != null || input.watched != null || input.listened != null;
    if (!hasStatusFilter && !input.query) {
      items = items.filter((race) => race.isSaved || race.isWatched || race.isListened);
    }
    if (input.saved != null) items = items.filter((race) => race.isSaved === input.saved);
    if (input.watched != null) items = items.filter((race) => race.isWatched === input.watched);
    if (input.listened != null) items = items.filter((race) => race.isListened === input.listened);
    if (input.query) {
      items = items.filter((race) => includesQuery(`${race.name} ${race.raceId} ${race.series ?? ''}`, input.query));
    }
    return page('races', items, input);
  },

  set_race_status(library, input = {}) {
    requireOne(input, ['raceId', 'name']);
    requireOne(input, ['saved', 'watched', 'listened']);
    const matches = library.races.filter(item => input.raceId
      ? item.raceId === input.raceId : normalize(item.name) === normalize(input.name));
    let race = matches.length && uniqueMatch(matches, () => true, 'race');
    const before = race ? { ...race } : null;
    if (!race) {
      race = {
        raceId: input.raceId || slugId('race', input.name),
        name: input.name || input.raceId,
        series: '',
        isSaved: false,
        isWatched: false,
        isListened: false,
      };
      library.races.push(race);
    }
    if (input.saved != null) race.isSaved = Boolean(input.saved);
    if (input.watched != null) race.isWatched = Boolean(input.watched);
    if (input.listened != null) race.isListened = Boolean(input.listened);
    return {
      result: { race },
      before: { races: before ? [before] : [] },
      after: { races: [{ ...race }] },
      summary: `Updated ${race.name}`,
    };
  },

  list_bikes(library, input = {}) {
    let items = library.bikes;
    if (input.query) {
      items = items.filter((bike) => includesQuery(`${bike.name} ${bike.id}`, input.query));
    }
    return { bikes: items };
  },

  create_bike(library, input) {
    const bike = { ...input, id: randomUUID() };
    library.bikes.push(bike);
    return {
      result: { bike }, before: { bikes: [] }, after: { bikes: [bike] },
      summary: `Created bike ${bike.name}`,
    };
  },

  update_bike: (library, input) => edit(library, 'bikes', input),
  delete_bike: (library, input) => edit(library, 'bikes', input, true),
  update_ride(library, input) {
    checkBike(library, input);
    return edit(library, 'rides', input);
  },
  delete_ride: (library, input) => edit(library, 'rides', input, true),

  list_rides(library, input = {}) {
    const items = [...library.rides].sort((a, b) => String(b.date || '').localeCompare(String(a.date || '')));
    return page('rides', items, { limit: 20, ...input });
  },

  log_ride(library, input = {}) {
    checkBike(library, input);
    const ride = {
      id: randomUUID(),
      distanceKm: Number(input.distanceKm),
      date: input.date || new Date().toISOString(),
      bikeId: input.bikeId || null,
      notes: input.notes || '',
    };
    library.rides.push(ride);
    return {
      result: { ride },
      before: { rides: [] },
      after: { rides: [{ ...ride }] },
      summary: `Logged ${ride.distanceKm} km ride`,
    };
  },

  calculate_tire_pressure(_library, input = {}) {
    const weight = Number(input.riderWeightKg);
    const width = Number(input.tireWidthMM);
    const terrain = input.terrain || 'mixed';
    const bikeType = input.bikeType || 'road';
    const terrainMul = { smooth: 1, mixed: 0.95, rough: 0.9, technical: 0.7 }[terrain] ?? 0.95;
    const split = { road: 0.48, gravel: 0.47, mountain: 0.465, fat: 0.45 }[bikeType] ?? 0.48;
    const base = (weight * 0.7) / Math.max(width / 25, 0.6);
    const front = Math.round(base * split * terrainMul * 10) / 10;
    const rear = Math.round(base * (1 - split) * terrainMul * 10) / 10;
    return {
      result: {
        bikeType,
        terrain,
        frontPsi: front,
        rearPsi: rear,
        note: 'Estimate only. Confirm against tire and rim manufacturer limits.',
      },
    };
  },

  list_timers(library, input = {}) {
    let items = library.timers;
    if (input.query) {
      items = items.filter((timer) => includesQuery(`${timer.title} ${timer.id}`, input.query));
    }
    return { timers: items, activeTimerId: library.activeTimerId };
  },

  create_timer(library, input = {}) {
    const timer = {
      id: randomUUID(),
      title: input.title || `${input.reps || 3} × ${input.workSeconds || 45}s`,
      reps: input.reps ?? 3,
      workSeconds: input.workSeconds ?? 45,
      restSeconds: input.restSeconds ?? 15,
      intervalType: input.intervalType || 'fixed',
      completedCount: 0,
    };
    library.timers.push(timer);
    return {
      result: { timer },
      before: { timers: [] },
      after: { timers: [{ ...timer }] },
      summary: `Created timer ${timer.title}`,
    };
  },

  update_timer: (library, input) => edit(library, 'timers', input),

  stop_timer(library) {
    const previous = library.activeTimerId;
    if (!previous) throw new AgentError('not_found', 'No active timer.', 404);
    library.activeTimerId = null;
    return {
      result: { stopped: true }, summary: 'Stopped timer',
      before: { activeTimerId: previous }, after: { activeTimerId: null },
    };
  },

  start_timer(library, input = {}) {
    requireOne(input, ['id', 'title']);
    const timer = uniqueMatch(
      library.timers,
      (item) =>
        input.id ? item.id === input.id : normalize(item.title).includes(normalize(input.title)),
      'timer'
    );
    const previous = library.activeTimerId;
    library.activeTimerId = timer.id;
    return {
      result: { timer, started: true },
      before: { activeTimerId: previous },
      after: { activeTimerId: timer.id },
      summary: `Started ${timer.title}`,
    };
  },

  delete_timer(library, input = {}) {
    if (input.confirm !== true) {
      throw new AgentError(
        'confirmation_required',
        'Deleting a timer requires confirm=true. The delete stays undoable for 7 days.'
      );
    }
    requireOne(input, ['id', 'title']);
    const timer = uniqueMatch(library.timers, item => input.id
      ? item.id === input.id : normalize(item.title) === normalize(input.title), 'timer');
    library.timers.splice(library.timers.indexOf(timer), 1);
    const previousActive = library.activeTimerId;
    if (library.activeTimerId === timer.id) library.activeTimerId = null;
    return {
      result: { deleted: timer },
      before: { timers: [timer], activeTimerId: previousActive },
      after: { timers: [], activeTimerId: library.activeTimerId },
      summary: `Deleted timer ${timer.title}`,
    };
  },
};

export function applyUndoPatch(library, patch, side) {
  if (!patch) return;
  if (patch.movies) applyCollection(library.movies, patch.movies, 'id', side);
  if (patch.podcasts) applyCollection(library.podcasts, patch.podcasts, 'id', side);
  if (patch.listeningHistory) applyCollection(library.listeningHistory, patch.listeningHistory, 'episodeID', side);
  if (patch.channels) applyCollection(library.channels, patch.channels, 'channelID', side);
  if (patch.watchState) applyCollection(library.watchState, patch.watchState, 'videoID', side);
  if (patch.races) applyCollection(library.races, patch.races, 'raceId', side);
  if (patch.bikes) applyCollection(library.bikes, patch.bikes, 'id', side);
  if (patch.rides) applyCollection(library.rides, patch.rides, 'id', side);
  if (patch.timers) applyCollection(library.timers, patch.timers, 'id', side);
  if (Object.prototype.hasOwnProperty.call(patch, 'activeTimerId')) {
    library.activeTimerId = side === 'before' ? patch.activeTimerId : patch.activeTimerId;
  }
}

function applyCollection(collection, records, idKey, side) {
  for (const record of records) {
    const index = collection.findIndex((item) => item[idKey] === record[idKey]);
    if (side === 'before') {
      if (index >= 0) collection[index] = { ...record };
      else collection.push({ ...record });
    } else if (side === 'clear-after') {
      if (index >= 0 && records.length === 0) {
        // no-op
      }
    }
  }
}

export function revertWrite(library, record) {
  const before = record.before || {};
  const after = record.after || {};

  // Never roll a newer edit (possibly by another connection) back with an old receipt.
  const conflict = () => { throw new AgentError('conflict', 'Library changed since this write.', 409); };
  for (const [key, rows] of Object.entries(after)) {
    if (key === 'activeTimerId') {
      if (library.activeTimerId !== rows) conflict();
      continue;
    }
    const idKey = identifiers[key] ?? 'id';
    for (const row of rows) {
      const current = library[key].find(item => item[idKey] === row[idKey]);
      if (!current || Object.keys(row).some(field => !isDeepStrictEqual(current[field], row[field]))) conflict();
      if (key === 'timers' && !before.timers?.length && library.activeTimerId === row.id) conflict();
      if (key === 'bikes' && !before.bikes?.length && library.rides.some(ride => ride.bikeId === row.id)) conflict();
    }
    if (!rows.length && before[key]?.some(row => library[key].some(item => item[idKey] === row[idKey]))) conflict();
  }

  revertCollection(library.movies, before.movies, after.movies, 'id');
  revertCollection(library.podcasts, before.podcasts, after.podcasts, 'id');
  revertCollection(library.listeningHistory, before.listeningHistory, after.listeningHistory, 'episodeID');
  revertCollection(library.channels, before.channels, after.channels, 'channelID');
  revertCollection(library.watchState, before.watchState, after.watchState, 'videoID');
  revertCollection(library.races, before.races, after.races, 'raceId');
  revertCollection(library.bikes, before.bikes, after.bikes, 'id');
  revertCollection(library.rides, before.rides, after.rides, 'id');
  revertCollection(library.timers, before.timers, after.timers, 'id');

  if (Object.prototype.hasOwnProperty.call(before, 'activeTimerId')
    || Object.prototype.hasOwnProperty.call(after, 'activeTimerId')) {
    library.activeTimerId = before.activeTimerId ?? null;
  }
}

function revertCollection(collection, beforeItems = [], afterItems = [], idKey) {
  const beforeById = new Map((beforeItems || []).map((item) => [item[idKey], item]));
  const afterById = new Map((afterItems || []).map((item) => [item[idKey], item]));

  for (const [id] of afterById) {
    const index = collection.findIndex((item) => item[idKey] === id);
    if (beforeById.has(id)) {
      if (index >= 0) collection[index] = { ...beforeById.get(id) };
      else collection.push({ ...beforeById.get(id) });
    } else if (index >= 0) {
      collection.splice(index, 1);
    }
  }

  for (const [id, item] of beforeById) {
    if (afterById.has(id)) continue;
    const index = collection.findIndex((row) => row[idKey] === id);
    if (index >= 0) collection[index] = { ...item };
    else collection.push({ ...item });
  }
}
