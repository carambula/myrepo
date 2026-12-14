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
  const response = await fetch(path, { ...options, headers });
  const data = await response.json().catch(() => ({}));
  if (!response.ok) {
    throw new Error(data.message || data.error || "Request failed");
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
const agentList = document.getElementById("agentList");
const agentValue = document.getElementById("agentValue");
const agentForm = document.getElementById("agentForm");
const snapshotForm = document.getElementById("snapshotForm");

const hideAgentToken = () => {
  agentValue.value = "";
  agentValue.type = "password";
  document.getElementById("agentSecret").classList.add("hidden");
};
document.getElementById("agentDone").addEventListener("click", hideAgentToken);
document.getElementById("agentCopy").addEventListener("click", async () => {
  try {
    await navigator.clipboard.writeText(agentValue.value);
    toast("Token copied");
  } catch {
    agentValue.type = "text";
    agentValue.select();
    toast("Copy the selected token manually.");
  }
});

async function refreshAgents() {
  const session = token();
  try {
    const { connections } = await api(agentPath);
    if (session !== token()) return;
    agentList.replaceChildren();
    for (const connection of connections.filter(item => !item.revoked_at)) {
      const row = document.createElement("div");
      row.className = "row";
      const label = document.createElement("div");
      label.textContent = connection.name;
      const access = document.createElement("div");
      access.className = "meta";
      access.textContent = connection.scopes.filter(scope => scope.includes(".")).join("   ");
      label.append(access);
      const revoke = document.createElement("button");
      revoke.className = "secondary";
      revoke.textContent = "Revoke";
      revoke.onclick = async () => {
        if (!confirm(`Revoke access for ${connection.name}?`)) return;
        try {
          await api(`${agentPath}/${connection.id}`, { method: "DELETE" });
          hideAgentToken();
          toast("Connection revoked");
          await refreshAgents();
        } catch (error) {
          toast(error.message);
        }
      };
      row.append(label, revoke);
      agentList.append(row);
    }
  } catch (error) {
    toast(error.message);
  }
}

agentForm.addEventListener("submit", async event => {
  event.preventDefault();
  const data = new FormData(agentForm);
  const apps = data.getAll("apps");
  if (!apps.length) return toast("Choose at least one app.");
  const session = token();
  const button = agentForm.querySelector("button");
  button.disabled = true;
  try {
    const result = await api(agentPath, {
      method: "POST",
      body: JSON.stringify({ apps, name: data.get("name"), write: data.get("permission") === "write" })
    });
    if (session !== token()) return;
    agentForm.reset();
    agentValue.value = result.token;
    document.getElementById("agentSecret").classList.remove("hidden");
    agentValue.select();
    await refreshAgents();
  } catch (error) {
    toast(error.message);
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
    hideAgentToken();
    agentList.replaceChildren();
    agentForm.reset();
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
