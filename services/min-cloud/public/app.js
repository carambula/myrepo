const toastEl = document.getElementById("toast");
const tokenKey = "mincloud.token";

let toastTimer;
const toast = (message) => {
  clearTimeout(toastTimer);
  toastEl.textContent = message;
  toastEl.classList.remove("hidden");
  toastTimer = setTimeout(() => toastEl.classList.add("hidden"), 2400);
};

const token = () => localStorage.getItem(tokenKey);

const api = async (path, options = {}) => {
  const headers = { "Content-Type": "application/json", ...(options.headers || {}) };
  if (token()) {
    headers.Authorization = `Bearer ${token()}`;
  }
  let response;
  try {
    response = await fetch(path, { ...options, headers });
  } catch {
    throw new Error("Server unreachable. Try again.");
  }
  const data = await response.json().catch(() => ({}));
  if (!response.ok) {
    throw Object.assign(new Error(data.message || data.error || "Request failed"), { status: response.status });
  }
  return data;
};

const posterUrl = (path) =>
  path ? `https://image.tmdb.org/t/p/w342${path}` : "";

const renderMovies = (movies) => {
  const root = document.getElementById("browse-movies");
  root.innerHTML = movies
    .map((movie) => {
      const services = (movie.streamingServices || [])
        .slice(0, 3)
        .map((service) => service.name)
        .join("   ");
      return `
        <article class="card">
          ${movie.posterPath ? `<img class="poster" src="${posterUrl(movie.posterPath)}" alt="" />` : ""}
          <h3>${movie.title}</h3>
          <div class="meta">${[movie.year, (movie.genres || [])[0]].filter(Boolean).join("   ")}</div>
          <p class="meta">${services}</p>
        </article>
      `;
    })
    .join("");
};

const renderPodcasts = (podcasts) => {
  const root = document.getElementById("browse-podcasts");
  root.innerHTML = podcasts
    .map(
      (podcast) => `
        <article class="card">
          ${podcast.artworkUrl600 || podcast.artworkUrl ? `<img class="art" src="${podcast.artworkUrl600 || podcast.artworkUrl}" alt="" />` : ""}
          <h3>${podcast.title}</h3>
          <div class="meta">${[podcast.author, (podcast.categories || [])[0]].filter(Boolean).join("   ")}</div>
        </article>
      `
    )
    .join("");
};

const agentPath = "/v1/agent/connections";
const pairingPath = "/v1/agent/pairings";
const agentList = document.getElementById("agentList");
const snapshotForm = document.getElementById("snapshotForm");
const el = id => document.getElementById(id);
const appNames = { mov: "mov min", pod: "pod min", vid: "vid min", cyc: "cyc min", spin: "spin min", fit: "fit min" };
// Changes to these reach your devices. The other four are a copy in Min Cloud.
const syncedApps = ["mov", "pod"];
const levelNames = { read: "read", write: "read and write" };
const separator = "   ";

// Session calls say what went wrong in plain words, never a bare "Unauthorized".
const agentApi = async (path, options) => {
  try {
    return await api(path, options);
  } catch (error) {
    if (error.status === 401) throw new Error("Signed out of Min Cloud. Sign in again.");
    throw error;
  }
};

const dayLabel = value => new Date(value).toLocaleDateString(undefined, { month: "short", day: "numeric" });
const lastUsedLabel = value => {
  if (!value) return "Not used yet";
  const date = new Date(value);
  const today = date.toDateString() === new Date().toDateString();
  return `Last used ${today ? date.toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" }) : dayLabel(date)}`;
};
const accessLabel = access => Object.entries(access || {})
  .map(([app, level]) => `${appNames[app] || app} ${levelNames[level] || level}`).join(separator);

async function refreshAgents() {
  const session = token();
  try {
    const { connections } = await agentApi(agentPath);
    if (session !== token()) return;
    agentList.replaceChildren();
    if (!connections.length) {
      const empty = document.createElement("p");
      empty.className = "meta";
      empty.textContent = "No agents connected.";
      agentList.append(empty);
    }
    for (const connection of connections) {
      const row = document.createElement("div");
      row.className = "row";
      const label = document.createElement("div");
      const name = document.createElement("strong");
      name.textContent = connection.name;
      const when = document.createElement("div");
      when.className = "meta agent-meta";
      when.textContent = [`Connected ${dayLabel(connection.created_at)}`, lastUsedLabel(connection.last_used_at)].join(separator);
      const access = document.createElement("div");
      access.className = "meta agent-meta";
      access.textContent = accessLabel(connection.access);
      label.append(name, when, access);
      const revoke = document.createElement("button");
      revoke.className = "secondary";
      revoke.textContent = "Revoke";
      revoke.onclick = async () => {
        if (!confirm(`Revoke ${connection.name}? It stops working right away.`)) return;
        try {
          await agentApi(`${agentPath}/${connection.id}`, { method: "DELETE" });
          toast(`${connection.name} revoked`);
        } catch (error) {
          toast(error.message);
        }
        await refreshAgents();
      };
      row.append(label, revoke);
      agentList.append(row);
    }
  } catch (error) {
    toast(error.message);
  }
}

// "Last used" changes while this page sits open next to the agent's terminal.
let agentRefreshTimers = [];
const refreshAgentsSoon = () => {
  agentRefreshTimers.forEach(clearTimeout);
  agentRefreshTimers = [3000, 10000].map(delay => setTimeout(refreshAgents, delay));
};
document.addEventListener("visibilitychange", () => {
  if (!document.hidden && token()) refreshAgents();
});
window.addEventListener("focus", () => {
  if (token()) refreshAgents();
});

// Pairing: show a code, wait for the agent to claim it, then approve per app.
let pairing = null;
let pairingTimer;
const waitingLabel = expiresAt => ["Waiting for your agent", `${timeLeft(expiresAt)} left`].join(separator);
setInterval(() => {
  if (pairing?.expiresAt && !pairing.claimed && !pairing.failures) {
    el("pairWaiting").textContent = waitingLabel(pairing.expiresAt);
  }
}, 1000);

const showPairingStep = step => {
  el("agentPairing").classList.toggle("hidden", !step);
  el("agentConnect").classList.toggle("hidden", Boolean(step));
  for (const id of ["pairCode", "pairApprove", "pairEnded"]) el(id).classList.toggle("hidden", id !== step);
};

const stopPairing = () => {
  clearTimeout(pairingTimer);
  pairing = null;
  showPairingStep(null);
};

const endPairing = message => {
  clearTimeout(pairingTimer);
  pairing = null;
  el("pairEndedMessage").textContent = message;
  showPairingStep("pairEnded");
};

const timeLeft = expiresAt => {
  const seconds = Math.max(0, Math.round((new Date(expiresAt) - Date.now()) / 1000));
  return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, "0")}`;
};

function showApproval(current) {
  const { name, checkNumber, requested } = current.agent;
  el("pairWho").textContent = `${name} wants access`;
  el("pairCheck").textContent = checkNumber;
  const replaces = el("pairReplaces");
  replaces.classList.toggle("hidden", !current.replaces);
  if (current.replaces) {
    replaces.textContent = `This replaces the ${current.replaces.name} connected ${dayLabel(current.replaces.created_at)}. The old one stops working.`;
  }
  const grants = el("pairGrants");
  grants.replaceChildren();
  for (const [app, asked] of Object.entries(requested)) {
    const levels = asked === "write" && syncedApps.includes(app) ? ["write", "read"] : ["read"];
    const row = document.createElement("label");
    row.className = "pair-grant";
    const select = document.createElement("select");
    select.name = app;
    for (const level of [...levels, "none"]) {
      const option = document.createElement("option");
      option.value = level;
      option.textContent = level === "none" ? "No access" : level === "write" ? "Read and write" : "Read only";
      select.append(option);
    }
    row.append(appNames[app] || app, select);
    grants.append(row);
  }
  showPairingStep("pairApprove");
}

async function pollPairing() {
  const watching = pairing;
  if (!watching) return;
  try {
    const current = await agentApi(`${pairingPath}/${watching.id}`);
    if (pairing !== watching) return;
    watching.failures = 0;
    if (current.status === "waiting") {
      watching.expiresAt = current.expiresAt;
      el("pairWaiting").textContent = waitingLabel(current.expiresAt);
    } else if (current.status === "claimed") {
      if (!watching.claimed) showApproval(current);
      watching.claimed = true;
    } else if (current.status === "approved") {
      stopPairing();
      toast(`${current.agent.name} connected`);
      refreshAgentsSoon();
      return refreshAgents();
    } else if (current.status === "expired") {
      return endPairing(watching.claimed ? "That request expired before it was approved." : "That code expired. Codes last 10 minutes.");
    } else {
      return stopPairing();
    }
  } catch (error) {
    if (pairing !== watching) return;
    watching.failures = (watching.failures || 0) + 1;
    if (error.message.startsWith("Signed out") || watching.failures >= 5) return endPairing(error.message);
    el("pairWaiting").textContent = error.message;
  }
  pairingTimer = setTimeout(pollPairing, 2000);
}

async function startPairing() {
  const button = el("agentConnect");
  button.disabled = true;
  try {
    const started = await agentApi(pairingPath, { method: "POST" });
    pairing = { id: started.id, expiresAt: started.expiresAt };
    el("pairCodeValue").textContent = started.code;
    el("pairCommand").textContent = `node min-agent.mjs connect ${location.origin}/connect#${started.code}`;
    el("pairWaiting").textContent = waitingLabel(started.expiresAt);
    showPairingStep("pairCode");
    pairingTimer = setTimeout(pollPairing, 2000);
  } catch (error) {
    toast(error.message);
  } finally {
    button.disabled = false;
  }
}

el("agentConnect").addEventListener("click", startPairing);
el("pairRetry").addEventListener("click", startPairing);
el("pairCopy").addEventListener("click", async () => {
  try {
    await navigator.clipboard.writeText(el("pairCommand").textContent);
    toast("Command copied");
  } catch {
    toast("Select the command and copy it.");
  }
});

// Cancel a code nobody used, or deny a request. Either way the code is dead.
const decline = async () => {
  const current = pairing;
  stopPairing();
  if (!current) return;
  try {
    await agentApi(`${pairingPath}/${current.id}/deny`, { method: "POST" });
    if (current.claimed) toast("Denied");
  } catch (error) {
    toast(error.message);
  }
};
el("pairCancel").addEventListener("click", decline);
el("pairDeny").addEventListener("click", decline);

el("pairApprove").addEventListener("submit", async event => {
  event.preventDefault();
  const current = pairing;
  if (!current) return;
  const grants = Object.fromEntries(new FormData(event.target));
  if (!Object.values(grants).some(level => level !== "none")) return toast("Choose at least one app, or deny.");
  const button = el("pairApproveButton");
  button.disabled = true;
  clearTimeout(pairingTimer);
  try {
    const approved = await agentApi(`${pairingPath}/${current.id}/approve`, { method: "POST", body: JSON.stringify({ grants }) });
    stopPairing();
    toast(approved.replaced ? `${approved.agent.name} reconnected` : `${approved.agent.name} connected`);
    refreshAgentsSoon();
    await refreshAgents();
  } catch (error) {
    toast(error.message);
    if (pairing === current) pairingTimer = setTimeout(pollPairing, 2000);
  } finally {
    button.disabled = false;
  }
});

snapshotForm.addEventListener("submit", async event => {
  event.preventDefault();
  const data = new FormData(snapshotForm);
  try {
    const library = JSON.parse(data.get("library"));
    if (!confirm(`Replace the ${data.get("app")} min snapshot and expire its previous undo history?`)) return;
    await api(`/v1/agent/snapshots/${data.get("app")}`, { method: "PUT", body: JSON.stringify(library) });
    snapshotForm.reset();
    toast("Snapshot imported");
  } catch (error) {
    toast(error instanceof SyntaxError ? "Invalid library JSON." : error.message);
  }
});

const refreshAuth = async () => {
  const signedOut = document.getElementById("signedOut");
  const signedIn = document.getElementById("signedIn");
  if (!token()) {
    stopPairing();
    agentList.replaceChildren();
    snapshotForm.reset();
    signedOut.classList.remove("hidden");
    signedIn.classList.add("hidden");
    return;
  }
  try {
    const { user } = await api("/v1/me");
    signedOut.classList.add("hidden");
    signedIn.classList.remove("hidden");
    refreshAgents();
    document.getElementById("accountSummary").innerHTML = `
      <strong>${user.displayName}</strong>
      <div class="meta">@${user.handle}   ${user.email}</div>
    `;
    const feed = await api("/v1/social/feed");
    document.getElementById("socialFeed").innerHTML = (feed.items || [])
      .map(
        (item) =>
          `<div class="row"><div><strong>${item.display_name}</strong><div class="meta">${item.type}   ${item.app}</div></div><div class="meta">${new Date(item.created_at).toLocaleDateString()}</div></div>`
      )
      .join("") || `<p class="meta">No activity yet. Follow someone to fill this feed.</p>`;
  } catch {
    localStorage.removeItem(tokenKey);
    refreshAuth();
  }
};

const showView = (name) => {
  const view = name === "social" || name === "account" ? name : "browse";
  document.querySelectorAll("[data-view]").forEach((section) => {
    const active = section.getAttribute("data-view") === view;
    section.classList.toggle("is-active", active);
    section.hidden = !active;
  });
  document.querySelectorAll("[data-nav]").forEach((link) => {
    link.classList.toggle("is-active", link.getAttribute("data-nav") === view);
  });
};

const viewFromHash = () => {
  const hash = (location.hash || "#browse").replace("#", "");
  showView(hash);
};

document.querySelectorAll("[data-nav]").forEach((link) => {
  link.addEventListener("click", () => {
    showView(link.getAttribute("data-nav"));
  });
});

window.addEventListener("hashchange", viewFromHash);
viewFromHash();

document.querySelectorAll("[data-tab]").forEach((button) => {
  button.addEventListener("click", () => {
    document.querySelectorAll("[data-tab]").forEach((el) => {
      el.classList.remove("is-active");
      el.setAttribute("aria-selected", "false");
    });
    button.classList.add("is-active");
    button.setAttribute("aria-selected", "true");
    const tab = button.getAttribute("data-tab");
    document.getElementById("browse-movies").classList.toggle("hidden", tab !== "movies");
    document.getElementById("browse-podcasts").classList.toggle("hidden", tab !== "podcasts");
  });
});

document.getElementById("authForm").addEventListener("submit", async (event) => {
  event.preventDefault();
  try {
    const body = {
      email: document.getElementById("email").value,
      password: document.getElementById("password").value
    };
    const data = await api("/v1/auth/login", { method: "POST", body: JSON.stringify(body) });
    localStorage.setItem(tokenKey, data.session.token);
    toast("Signed in");
    refreshAuth();
  } catch (error) {
    toast(error.message);
  }
});

document.getElementById("registerBtn").addEventListener("click", async () => {
  try {
    const body = {
      email: document.getElementById("email").value,
      password: document.getElementById("password").value,
      displayName: document.getElementById("displayName").value
    };
    const data = await api("/v1/auth/register", { method: "POST", body: JSON.stringify(body) });
    localStorage.setItem(tokenKey, data.session.token);
    toast("Account created");
    refreshAuth();
  } catch (error) {
    toast(error.message);
  }
});

document.getElementById("logoutBtn").addEventListener("click", async () => {
  try {
    await api("/v1/auth/logout", { method: "POST" });
  } catch {
    // ignore
  }
  localStorage.removeItem(tokenKey);
  refreshAuth();
});

document.getElementById("followForm").addEventListener("submit", async (event) => {
  event.preventDefault();
  try {
    await api("/v1/social/follow", {
      method: "POST",
      body: JSON.stringify({ handle: document.getElementById("followHandle").value })
    });
    toast("Followed");
    refreshAuth();
  } catch (error) {
    toast(error.message);
  }
});

const boot = async () => {
  try {
    const [movies, podcasts] = await Promise.all([api("/v1/mov/catalog?limit=12"), api("/v1/pod/catalog")]);
    renderMovies(movies.movies || []);
    renderPodcasts(podcasts.podcasts || []);
  } catch (error) {
    toast(error.message);
  }
  refreshAuth();
};

boot();
