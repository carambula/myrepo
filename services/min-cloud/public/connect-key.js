const el = id => document.getElementById(id);
const sessionKey = "mincloud.token";
const levels = { write: "Read and write", read: "Read only", none: "No access" };
const asked = (new URLSearchParams(location.search).get("service") || "").replace(/\s+/g, " ").trim().slice(0, 80);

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
  const session = localStorage.getItem(sessionKey);
  let response;
  try {
    response = await fetch(path, {
      method: body ? "POST" : "GET",
      headers: { "Content-Type": "application/json", ...(session ? { Authorization: `Bearer ${session}` } : {}) },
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
  show("create", false);
  show("done", false);
  show("signIn");
  heading("Connect an agent", "Sign in to Min Cloud to make a token for your agent.");
  el("email").focus();
}

function askToCreate(user) {
  show("signIn", false);
  show("done", false);
  show("create");
  heading("Connect an agent", "Choose what it can use, then give it the token.");
  el("who").textContent = `Signed in as ${user.email}`;
}

async function resume() {
  if (!localStorage.getItem(sessionKey)) return askToSignIn();
  try {
    askToCreate((await api("/v1/me")).user);
  } catch (error) {
    if (error.status !== 401) throw error;
    localStorage.removeItem(sessionKey);
    askToSignIn();
  }
}

async function signIn(path) {
  if (!el("signIn").reportValidity()) return;
  problem("signInError");
  busy("signIn", true);
  try {
    const { user, session } = await api(path, { email: el("email").value.trim(), password: el("password").value });
    localStorage.setItem(sessionKey, session.token);
    el("password").value = "";
    askToCreate(user);
  } catch (error) {
    problem("signInError", error.status === 400 ? "Enter your email and a password of at least 8 characters." : error.message);
  } finally {
    busy("signIn", false);
  }
}

async function copy(text, button, label) {
  try {
    await navigator.clipboard.writeText(text);
    button.textContent = "Copied";
  } catch {
    el("token").focus();
    el("token").select();
    button.textContent = "Select and copy the token above";
  }
  setTimeout(() => { button.textContent = label; }, 2500);
}

function finish({ token, connection, replaced }) {
  show("create", false);
  show("done");
  heading(`${connection.name} can connect`, "Give it this token.");
  el("doneNote").textContent = replaced
    ? `This replaced the earlier ${connection.name}. Its old token no longer works.`
    : `${connection.name} is listed under Agent Access, where you can revoke it.`;
  el("token").value = token;
  el("doneHow").textContent = `Your agent sends it as "Authorization: Bearer" to ${location.origin}. Its instructions are at ${location.origin}/agent.`;
  const message = `Here is your Min Cloud token. Keep it secret and do not repeat it back.\n\n${token}\n\nRead ${location.origin}/agent for how to use it.`;
  el("copyMessage").onclick = () => copy(message, el("copyMessage"), "Copy message for your agent");
  el("copyToken").onclick = () => copy(token, el("copyToken"), "Copy token only");
}

el("signIn").addEventListener("submit", event => {
  event.preventDefault();
  signIn("/v1/auth/login");
});
el("createButton").addEventListener("click", () => signIn("/v1/auth/register"));
el("switch").addEventListener("click", () => {
  localStorage.removeItem(sessionKey);
  askToSignIn();
});
el("grants").addEventListener("change", () => problem("createError"));
el("create").addEventListener("submit", async event => {
  event.preventDefault();
  const grants = Object.fromEntries([...el("grants").querySelectorAll("select")].map(select => [select.name, select.value]));
  if (Object.values(grants).every(level => level === "none")) return problem("createError", "Choose at least one app.");
  problem("createError");
  busy("create", true);
  try {
    finish(await api("/v1/agent/keys", { name: el("name").value, grants }));
  } catch (error) {
    if (error.status === 401) {
      localStorage.removeItem(sessionKey);
      askToSignIn();
      problem("signInError", "You were signed out. Sign in again.");
    } else problem("createError", error.message);
  } finally {
    busy("create", false);
  }
});

function render(options) {
  el("name").value = asked || "Agent";
  for (const app of options.apps) {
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
    // Nothing was asked for, so start from reading only.
    select.value = "read";
    row.append(text, select);
    el("grants").append(row);
  }
}

(async () => {
  try {
    render(await api("/v1/agent/keys/options"));
    await resume();
  } catch (error) {
    heading("Can't connect", error.message);
  }
})();
