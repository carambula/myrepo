/* Collect a minagt_ token and hand it to the agent as access_token. Same handshake as Cadence. */
(() => {
  const TOKEN_PREFIX = "minagt_";
  const sessionKey = "mincloud.token";
  const params = new URLSearchParams(location.search);
  const service = (params.get("service") || "min-cloud").trim();
  const rawSpec = params.get("spec");
  let spec = {};
  let badSpec = false;
  const state = params.get("state") || params.get("client_state") || "";
  const redirectUri = params.get("redirect_uri") || params.get("redirect_url") || params.get("return_to") || "";
  const targetOrigin = safeOrigin(params.get("origin") || params.get("client_origin"));
  const levels = { write: "read and write", read: "read only", none: "no access" };

  const $ = id => document.getElementById(id);
  const show = (id, visible = true) => $(id).classList.toggle("hidden", !visible);
  const problem = (id, message) => {
    $(id).textContent = message || "";
    show(id, Boolean(message));
  };

  let pendingToken = "";
  let pendingWho = null;

  try {
    spec = decodeSpec(rawSpec);
  } catch {
    badSpec = true;
  }

  const connector = spec && spec.connector && typeof spec.connector === "object" ? spec.connector : spec || {};
  const tokenField = proxyField(connector);
  const connectorName = String(connector.name || "custom.min-cloud");

  if (badSpec) problem("specWarn", "This connect link has an invalid spec. You can still paste a minagt_ token.");
  else if (listedHosts(connector).length && !hostsMatch(connector)) {
    problem("specWarn", `This connector spec lists ${listedHosts(connector).join(", ")}, but you are on ${location.hostname}. Connecting still talks to this Min Cloud host.`);
  }

  async function api(path, body, token = localStorage.getItem(sessionKey)) {
    let response;
    try {
      response = await fetch(path, {
        method: body ? "POST" : "GET",
        headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) },
        body: body && JSON.stringify(body)
      });
    } catch {
      throw new Error("Couldn't reach Min Cloud. Check your connection and try again.");
    }
    const data = await response.json().catch(() => ({}));
    if (!response.ok) {
      const message = data.message || data.error;
      throw Object.assign(new Error(typeof message === "string" ? message : "Something went wrong. Try again."), { status: response.status });
    }
    return data;
  }

  function busy(form, on) {
    for (const button of $(form).querySelectorAll("button")) button.disabled = on;
  }

  async function loadSession() {
    if (!localStorage.getItem(sessionKey)) return showSignIn();
    try {
      const { user } = await api("/v1/me");
      $("who").textContent = user.email;
      show("signIn", false);
      show("create");
    } catch {
      localStorage.removeItem(sessionKey);
      showSignIn();
    }
  }

  function showSignIn() {
    show("create", false);
    show("signIn");
  }

  async function signIn(path) {
    if (!$("signIn").reportValidity()) return;
    problem("signInError");
    busy("signIn", true);
    try {
      const { session } = await api(path, { email: $("email").value.trim(), password: $("password").value }, null);
      localStorage.setItem(sessionKey, session.token);
      $("password").value = "";
      await loadSession();
    } catch (error) {
      problem("signInError", error.message);
    } finally {
      busy("signIn", false);
    }
  }

  $("signIn").addEventListener("submit", event => {
    event.preventDefault();
    signIn("/v1/auth/login");
  });
  $("createButton").addEventListener("click", () => signIn("/v1/auth/register"));
  $("switch").addEventListener("click", () => {
    localStorage.removeItem(sessionKey);
    showSignIn();
    $("email").focus();
  });

  $("grants").addEventListener("change", () => problem("createError"));
  $("create").addEventListener("submit", async event => {
    event.preventDefault();
    problem("createError");
    const grants = Object.fromEntries([...$("grants").querySelectorAll("input[type=checkbox]")]
      .map(box => [box.name, box.checked ? box.value : "none"]));
    if (Object.values(grants).every(level => level === "none")) return problem("createError", "Choose at least one app.");
    if (!localStorage.getItem(sessionKey)) return problem("createError", "Sign in on this page first, then create a token.");
    busy("create", true);
    try {
      const made = await api("/v1/agent/keys", { name: $("name").value, grants });
      finish(made.token, made.connection);
    } catch (error) {
      if (error.status === 401) {
        localStorage.removeItem(sessionKey);
        showSignIn();
        problem("signInError", "You were signed out. Sign in again.");
      } else problem("createError", error.message);
      busy("create", false);
    }
  });

  $("paste").addEventListener("submit", async event => {
    event.preventDefault();
    problem("pasteError");
    const token = $("accessToken").value.trim();
    if (!token.startsWith(TOKEN_PREFIX)) return problem("pasteError", "Paste a Min Cloud agent token that starts with minagt_.");
    busy("paste", true);
    try {
      finish(token, await api("/v1/agent/keys/check", {}, token));
    } catch (error) {
      problem("pasteError", error.message || "That token was rejected.");
    } finally {
      busy("paste", false);
    }
  });

  $("copyToken").addEventListener("click", async () => {
    if (!$("token").value) return;
    try {
      await navigator.clipboard.writeText($("token").value);
      $("copyToken").textContent = "Copied";
    } catch {
      $("token").focus();
      $("token").select();
    }
    setTimeout(() => { $("copyToken").textContent = "Copy token"; }, 2500);
  });

  window.addEventListener("message", event => {
    if (!pendingToken) return;
    const data = event.data;
    const kind = data && (data.type || data.event || data.action);
    if (kind === "connect_request" || kind === "request_credential" || kind === "request_token" || data === "ready") {
      deliver(pendingToken, pendingWho);
    }
  });

  function finish(token, who) {
    pendingToken = token;
    pendingWho = who;
    deliver(token, who);

    for (const id of ["signIn", "create", "paste", "alsoApp"]) show(id, false);
    $("token").value = token;
    $("doneMsg").textContent = hasOpener()
      ? "Token sent. Copy it too if your agent still says credential not found."
      : "Token is ready. Copy it and send it to your agent.";
    show("done");
    $("token").focus();
    $("token").select();

    if (redirectUri && isSafeRedirect(redirectUri, connector)) {
      const dest = new URL(redirectUri, location.origin);
      const hash = new URLSearchParams();
      hash.set(tokenField, token);
      hash.set("token_type", "Bearer");
      if (state) hash.set("state", state);
      dest.hash = hash.toString();
      location.assign(dest.toString());
    }
  }

  function deliver(token, who) {
    const credentials = { access_token: token, token, api_key: token, token_type: "Bearer" };
    credentials[tokenField] = token;
    const payload = {
      type: "connect_complete",
      status: "success",
      service,
      connector: connectorName,
      user: who && { name: who.name, access: who.access },
      ...credentials
    };
    const messages = [
      payload,
      { type: "authorization_response", response: credentials, state: state || undefined },
      { type: "credential", status: "found", ...credentials },
      { type: "cursor:connector:success", credential: credentials, service, connector: connectorName },
      { source: "min-cloud-connect", event: "connected", ...credentials }
    ];
    const targets = [];
    if (window.opener && !window.opener.closed) targets.push(window.opener);
    if (window.parent && window.parent !== window) targets.push(window.parent);
    for (const message of messages) {
      for (const target of targets) {
        try { target.postMessage(message, targetOrigin || "*"); } catch { /* the opener may be gone */ }
        if (targetOrigin && targetOrigin !== "*") {
          try { target.postMessage(message, "*"); } catch { /* same */ }
        }
      }
      try {
        const channel = new BroadcastChannel("min-cloud-connect");
        channel.postMessage(message);
        channel.close();
      } catch { /* BroadcastChannel is optional */ }
    }
    nativeDeliver(payload);
  }

  function nativeDeliver(payload) {
    const handlers = window.webkit && window.webkit.messageHandlers;
    if (handlers) {
      for (const name of ["connect", "credential", "auth", "completion", "oauth"]) {
        try { if (handlers[name]) handlers[name].postMessage(payload); } catch { /* no native host */ }
      }
    }
    if (window.ReactNativeWebView) {
      try { window.ReactNativeWebView.postMessage(JSON.stringify(payload)); } catch { /* no native host */ }
    }
  }

  function hasOpener() {
    try {
      return Boolean((window.opener && !window.opener.closed) || (window.parent && window.parent !== window));
    } catch {
      return false;
    }
  }

  function decodeSpec(raw) {
    const text = String(raw || "").trim();
    if (!text) return {};
    const padded = text + "=".repeat((4 - (text.length % 4)) % 4);
    for (const body of [padded, padded.replace(/-/g, "+").replace(/_/g, "/")]) {
      try {
        const json = JSON.parse(atob(body));
        if (json && typeof json === "object") return json;
      } catch { /* try the next alphabet */ }
    }
    throw new Error("invalid spec");
  }

  function proxyField(conn) {
    const proxies = conn && conn.token_proxy;
    return Array.isArray(proxies) && proxies[0] && proxies[0].field ? String(proxies[0].field) : "access_token";
  }

  function listedHosts(conn) {
    return ((conn && conn.hosts) || []).map(host => String(host).split(":")[0].toLowerCase()).filter(Boolean);
  }

  function hostsMatch(conn) {
    const allowed = listedHosts(conn);
    return !allowed.length || allowed.includes(location.hostname.toLowerCase());
  }

  function isSafeRedirect(url, conn) {
    try {
      const dest = new URL(url, location.origin);
      if (dest.protocol !== "https:" && dest.protocol !== "http:") return false;
      const host = dest.hostname.toLowerCase();
      if (dest.protocol === "http:" && host !== "localhost" && host !== "127.0.0.1") return false;
      return host === location.hostname.toLowerCase() || listedHosts(conn).includes(host);
    } catch {
      return false;
    }
  }

  function safeOrigin(raw) {
    try {
      const parsed = new URL(String(raw || "").trim());
      return parsed.protocol === "https:" || parsed.protocol === "http:" ? parsed.origin : "";
    } catch {
      return "";
    }
  }

  function render(options) {
    const asked = service && service !== "min-cloud" && service !== "min" ? service : "";
    const named = connectorName.startsWith("custom.") ? connectorName.slice(7) : connectorName;
    $("name").value = asked || (named && named !== "min-cloud" ? named : "Min Cloud agent");
    for (const app of options.apps) {
      const row = document.createElement("label");
      row.className = "pair-grant key-grant";
      const box = document.createElement("input");
      box.type = "checkbox";
      box.name = app.id;
      box.value = app.most;
      box.checked = true;
      const text = document.createElement("span");
      text.textContent = `${app.name} (${levels[app.most]})`;
      text.title = app.description;
      row.append(box, text);
      $("grants").append(row);
    }
  }

  (async () => {
    try {
      render(await api("/v1/agent/keys/options", undefined, null));
      await loadSession();
    } catch (error) {
      problem("specWarn", error.message);
    }
  })();
})();
