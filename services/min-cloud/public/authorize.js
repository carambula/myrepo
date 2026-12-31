const el = id => document.getElementById(id);
const tokenKey = "mincloud.token";
const query = location.search.slice(1);
const levels = { write: "Read and write", read: "Read only", none: "No access" };
let request;

const show = (id, visible = true) => el(id).classList.toggle("hidden", !visible);
const heading = (title, lede) => {
  el("title").textContent = title;
  el("lede").textContent = lede;
};
const problem = (id, message) => {
  el(id).textContent = message || "";
  show(id, Boolean(message));
};

async function api(path, body) {
  const token = localStorage.getItem(tokenKey);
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
  if (!response.ok) throw Object.assign(new Error(data.message || data.error || "Something went wrong. Try again."), { status: response.status });
  return data;
}

function busy(form, on) {
  for (const button of el(form).querySelectorAll("button")) button.disabled = on;
}

function askToSignIn() {
  show("approve", false);
  show("signIn");
  heading(`Connect ${request.name}`, "Sign in to Min Cloud to continue.");
  el("email").focus();
}

function askToApprove(user) {
  show("signIn", false);
  show("approve");
  heading(`${request.name} wants access`, "Choose what it can use.");
  el("who").textContent = `Signed in as ${user.email}`;
}

async function resume() {
  if (!localStorage.getItem(tokenKey)) return askToSignIn();
  try {
    askToApprove((await api("/v1/me")).user);
  } catch (error) {
    if (error.status !== 401) throw error;
    localStorage.removeItem(tokenKey);
    askToSignIn();
  }
}

async function signIn(path) {
  if (!el("signIn").reportValidity()) return;
  problem("signInError");
  busy("signIn", true);
  try {
    const { user, session } = await api(path, { email: el("email").value.trim(), password: el("password").value });
    localStorage.setItem(tokenKey, session.token);
    el("password").value = "";
    askToApprove(user);
  } catch (error) {
    problem("signInError", error.status === 400 ? "Enter your email and a password of at least 8 characters." : error.message);
  } finally {
    busy("signIn", false);
  }
}

async function answer(path, extra, title) {
  problem("approveError");
  busy("approve", true);
  try {
    const { redirect } = await api(path, { query, ...extra });
    show("approve", false);
    heading(title, `Returning you to ${request.name}.`);
    el("returnLink").href = redirect;
    el("returnLink").textContent = `Continue to ${request.name}`;
    show("done");
    location.assign(redirect);
  } catch (error) {
    busy("approve", false);
    if (error.status === 401) {
      localStorage.removeItem(tokenKey);
      askToSignIn();
      problem("signInError", "You were signed out. Sign in again.");
    } else problem("approveError", error.message);
  }
}

el("signIn").addEventListener("submit", event => {
  event.preventDefault();
  signIn("/v1/auth/login");
});
el("createButton").addEventListener("click", () => signIn("/v1/auth/register"));
el("switch").addEventListener("click", () => {
  localStorage.removeItem(tokenKey);
  askToSignIn();
});
el("denyButton").addEventListener("click", () => answer("/oauth/deny", {}, "Access denied"));
el("approve").addEventListener("submit", event => {
  event.preventDefault();
  const grants = Object.fromEntries(new FormData(event.target));
  if (Object.values(grants).every(level => level === "none")) return problem("approveError", "Choose at least one app, or deny.");
  answer("/oauth/approve", { grants }, `${request.name} is connected`);
});

function render() {
  const where = document.createElement("strong");
  where.textContent = request.destination;
  el("destination").append("Access goes to ", where, request.local
    ? ". Approve only if you just started connecting it yourself."
    : ". Approve only if you recognize that address and just started connecting.");
  for (const app of request.apps) {
    const row = document.createElement("label");
    row.className = "pair-grant";
    const text = document.createElement("span");
    text.textContent = app.name;
    const about = document.createElement("small");
    about.textContent = app.description;
    text.append(about);
    const select = document.createElement("select");
    select.name = app.id;
    for (const level of app.most === "write" ? ["write", "read", "none"] : ["read", "none"]) {
      select.append(new Option(levels[level], level));
    }
    row.append(text, select);
    el("grants").append(row);
  }
}

(async () => {
  try {
    request = await api("/oauth/request", { query });
    render();
    await resume();
  } catch (error) {
    heading("Can't connect", `${error.message} Start again from your assistant.`);
  }
})();
