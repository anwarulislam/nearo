"use strict";

const sections = {
  Overview: "home",
  Messages: "message",
  Calls: "call",
  Photos: "image",
  Contacts: "users",
  Notifications: "bell",
  Files: "folder",
  Commands: "terminal",
};
const $ = (id) => document.getElementById(id);
const esc = (value) =>
  String(value ?? "").replace(
    /[&<>"']/g,
    (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c])
  );
const icon = (name) => `<svg aria-hidden="true" viewBox="0 0 24 24"><use href="#i-${esc(name)}"></use></svg>`;
const desktop = location.protocol === "nearo:" && window.webkit?.messageHandlers.workspace;
const initialToken = desktop ? "" : location.hash.slice(1);
if (initialToken) {
  localStorage.setItem("nearo.session", initialToken);
  history.replaceState(null, "", location.pathname);
}
const token = desktop ? "" : localStorage.getItem("nearo.session") || "";
const state = {
  page: "Overview",
  device: "",
  thread: "",
  contact: "",
  album: "All",
  search: "",
  tab: "General",
  limit: 100,
  selection: new Set(),
};
const drafts = new Map();
let snapshot = {},
  d = {},
  info = {},
  revision = 0,
  lastView = "",
  openedThread = "";
const theme = matchMedia("(prefers-color-scheme: light)");
const macWorkspace = window.nearoMac === true;
document.documentElement.classList.toggle("mac-workspace", macWorkspace);
let windowAppearance;
function appearance() {
  const mode = snapshot.appearance || "system";
  if (macWorkspace && windowAppearance !== mode) {
    windowAppearance = mode;
    window.ipc.postMessage(JSON.stringify({name: "windowAppearance", value: mode}));
  }
  const systemLight = desktop && typeof snapshot.systemDark === "boolean" ? !snapshot.systemDark : theme.matches;
  const light = snapshot.appearance === "light" || (snapshot.appearance !== "dark" && systemLight);
  document.body.classList.toggle("light", light);
  document.body.classList.toggle("reduce-motion", snapshot.reduceMotion === true);
  const colors = snapshot.themeColors?.[light ? "light" : "dark"];
  if (colors) {
    for (const [property, value] of Object.entries(colors)) {
      document.body.style.setProperty(property, value);
    }
  }
}
theme.addEventListener("change", appearance);
appearance();

document.addEventListener("pointermove", (event) => {
  const surface = event.target.closest(".native-quick button")?.querySelector(".quick-icon");
  if (!surface || event.pointerType === "touch") return;
  const bounds = surface.getBoundingClientRect();
  surface.style.setProperty("--shine-x", ((event.clientX - bounds.left) / bounds.width) * 100 + "%");
  surface.style.setProperty("--shine-y", ((event.clientY - bounds.top) / bounds.height) * 100 + "%");
});

const button = (title, glyph, action, id = "", style = "", disabled = false) =>
  `<button type="button" class="btn ${style}" data-action="${action}" data-id="${esc(id)}" ${
    disabled ? "disabled" : ""
  }>${glyph ? icon(glyph) : ""}${esc(title)}</button>`;
const ib = (title, glyph, action, disabled = false) =>
  `<button type="button" class="iconbtn" title="${esc(title)}" aria-label="${esc(
    title
  )}" data-action="${action}" ${disabled ? "disabled" : ""}>${icon(glyph)}</button>`;
const go = (page) => `<button class="textbtn" data-page="${page}">Show All ${icon("chevron")}</button>`;
const dot = (online) => `<span class="dot ${online ? "" : "offline"}"></span>`;
const empty = (text) => `<div class="panel-empty">${esc(text)}</div>`;
const group = (title, content, page = "") =>
  `<section><div class="section-head"><h2>${esc(title)}</h2>${
    page ? go(page) : ""
  }</div><div class="card grouped">${content}</div></section>`;
const head = (title, subtitle, control = "") =>
  `<div class="page-head"><div><h1>${esc(title)}</h1><p class="sub">${esc(
    subtitle
  )}</p></div>${control}</div>`;
const date = (stamp) =>
  stamp
    ? new Date(stamp * 1000).toLocaleString([], {
        month: "short",
        day: "numeric",
        hour: "numeric",
        minute: "2-digit",
      })
    : "";
const messageTime = (stamp) => stamp ? new Date(stamp * 1000).toLocaleTimeString([], {hour: "numeric", minute: "2-digit"}) : "";
function relativeTime(stamp) {
  const elapsed = Math.max(0, Date.now() / 1000 - stamp);
  const [unit, seconds] = elapsed < 60 ? ["second", 1] : elapsed < 3600 ? ["minute", 60] :
    elapsed < 86400 ? ["hour", 3600] : ["day", 86400];
  return new Intl.RelativeTimeFormat(undefined, {numeric: "auto"}).format(-Math.floor(elapsed / seconds), unit);
}
const imagePath = (kind, id, extra = "") =>
  "/api/image?" + new URLSearchParams({ device: d.id, kind, id, v: extra });
const img = (path, alt = "") => `<img data-image="${esc(path)}" alt="${esc(alt)}">`;
const avatar = (p) =>
  `<span class="avatar">${
    p.photo
      ? img(imagePath("contact", p.id))
      : esc(
          (p.name || "?")
            .trim()
            .split(/\s+/)
            .slice(0, 2)
            .map((w) => w[0])
            .join("")
            .toUpperCase()
        )
  }</span>`;
const search = (placeholder) =>
  `<label class="search">${icon("search")}<input id="search" placeholder="${esc(
    placeholder
  )}" aria-label="${esc(placeholder)}"></label>`;
const match = (...values) => values.join(" ").toLocaleLowerCase().includes(state.search.toLocaleLowerCase());
const hasPage = (page) => !snapshot.pages || snapshot.pages.includes(page);
const available = (page) => hasPage(page) && (
  d.online || page === "Overview" || (page === "Calls" && (d.calls || d.canSyncCalls)) || (page === "Contacts" && d.contacts) || (page === "Photos" && d.photos));

async function api(path, options = {}) {
  if (desktop) {
    const url = new URL(path, location.href);
    const result = await desktop.postMessage({path: url.pathname, query: Object.fromEntries(url.searchParams), body: options.body ?? ""});
    if (url.pathname === "/api/image") {
      const bytes = Uint8Array.from(atob(result), c => c.charCodeAt(0));
      return new Response(bytes, {headers: {"Content-Type": bytes[0] === 137 ? "image/png" : "image/jpeg"}});
    }
    return new Response(result, {headers: {"Content-Type": "application/json"}});
  }
  const res = await fetch(path, {
    ...options,
    cache: "no-store",
    headers: { Authorization: "Bearer " + token, ...options.headers },
  });
  if (!res.ok) {
    const body = await res.json().catch(() => ({}));
    const error = new Error(body.error || "Nearo couldn’t complete the request.");
    error.status = res.status;
    throw error;
  }
  return res;
}
let nextDesktopRequest = 0;
const desktopRequests = new Map();
window.nearoReply = (id,error) => {
  const request=desktopRequests.get(id);
  if (!request) return;
  desktopRequests.delete(id);
  if(error) request.reject(new Error(error)); else request.resolve();
};
async function act(name, args = {}) {
  const target = snapshot.devices?.find(phone => phone.id === (args.device || d.id));
  if (target?.online) args = {generation:target.generation, pairing:target.pairing, ...args};
  if (window.nearoApp && (!snapshot.demo || ["openBrowser","openCredit"].includes(name)) && ((name==="setting" && ["method","adb","shortcuts","awayLock","login","mount","notificationsPermission","accessibilityPermission","finderPermission"].includes(args.id)) || ["saveCommand","deleteCommand","duplicateCommand","receiveFolder","openBrowser","openCredit"].includes(name))) {
    const ticket=++nextDesktopRequest;
    return new Promise((resolve,reject)=>{
      desktopRequests.set(ticket,{resolve,reject});
      window.ipc.postMessage(JSON.stringify({name,device:d.id,...args,ticket}));
    });
  }
  await api("/api/action", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ name, device: d.id, ...args }),
  });
}
async function run(name, args = {}, message = "") {
  await act(name, args);
  if (message) toast(message);
  await refresh();
}
let timer;
function toast(message) {
  $("toast").textContent = message;
  $("toast").classList.add("show");
  clearTimeout(timer);
  timer = setTimeout(() => $("toast").classList.remove("show"), 3500);
}
function replace(el, html) {
  if (el._markup !== html) {
    el.innerHTML = html;
    el._markup = html;
  }
}
function resetSelection() {
  state.thread = state.contact = state.search = "";
  state.selection.clear();
  state.album = "All";
  state.limit = 100;
  openedThread = "";
}
function navigate(page, device = state.device, notifyMac = true) {
  if (desktop && notifyMac) {
    act("desktopSelection", {device, value: page, id: page === "Settings" ? state.tab.toLowerCase() : ""}).catch(error => toast(error.message));
  }
  if (device !== state.device) resetSelection();
  if (page === "Photos" && snapshot.platform && d.online) act("refreshPhotos", {device}).catch(error => toast(error.message));
  state.page = page;
  state.device = device;
  state.search = "";
  state.limit = 100;
  $("sidebar").classList.remove("open");
  syncSidebar();
  refresh();
}
const compactSidebar = matchMedia("(max-width:800px)");
function syncSidebar() {
  const sidebar = $("sidebar");
  const expanded = compactSidebar.matches ? sidebar.classList.contains("open") :
    !document.querySelector(".app").classList.contains("sidebar-collapsed");
  sidebar.inert = !expanded;
  for (const toggle of document.querySelectorAll('[data-action="toggleMacSidebar"],[data-action="collapse"],[data-action="sidebar"]')) {
    toggle.setAttribute("aria-controls", "sidebar");
    toggle.setAttribute("aria-expanded", String(expanded));
  }
}
compactSidebar.addEventListener("change", syncSidebar);
function sidebar() {
  const devices = snapshot.devices || [];
  const rows = (list) =>
    list
      .map(
        (p) =>
          `<button class="device ${p.id === d.id ? "active" : ""}" data-device="${esc(
            p.id
          )}"><span class="device-symbol">${icon(
            ["desktop", "laptop"].includes(p.type) ? "monitor" : "phone"
          )}</span><span class="device-info"><b>${esc(p.name)}</b><small>${dot(p.online)}${esc(
            macWorkspace && p.online && p.battery != null && p.statusLine === p.status ? p.status + " · " + p.battery + "%" : p.statusLine
          )}</small></span>${
            p.id === d.id ? '<span class="check">' + icon("check") + "</span>" : ""
          }</button>`
      )
      .join("");
  const nearby = devices.filter((p) => p.status === "Nearby");
  return `<div class="sidebar-header"><div class="brand"><img src="/nearo-logo.png" width="30" height="30" alt=""><strong>Nearo</strong></div>${ib(
    "Hide sidebar",
    "sidebar",
    "collapse"
  )}</div>
        <div class="device-list"><div class="section-label">My devices</div>${rows(devices.filter((p) => p.status !== "Nearby"))}
        ${
          d.id && d.status !== "Nearby"
            ? `<div class="navgroup"><div class="section-label">${esc(d.name)}</div>${Object.entries(sections).filter(([page]) => hasPage(page))
                .map(
                  ([name, glyph]) =>
                    `<button class="nav ${state.page === name ? "active" : ""}" data-page="${name}" ${
                      available(name) ? "" : "disabled"
                    }>${icon(glyph)}<span>${name}</span>${
                      name === "Notifications" && d.notifications
                        ? `<small class="count">${d.notifications}</small>`
                        : ["Photos", "Calls"].includes(name) ? '<small class="nav-beta">Beta</small>' : ""
                    }</button>`
                )
                .join("")}</div>`
            : ""
        }
        ${nearby.length ? '<div class="section-label mt">Nearby</div>' + rows(nearby) : ""}
        </div><div class="sidebar-bottom"><button class="nav" data-action="connect">${icon(
          "plus"
        )}<span>Connect a device</span></button><button class="nav ${
    state.page === "Settings" ? "active" : ""
  }" data-page="Settings">${icon("settings")}<span>Settings</span></button></div>`;
}
const searchPrompts = { Contacts: "Search contacts", Messages: "Search conversations", Photos: "Search photos", Calls: "Search calls" };
function toolbar() {
  const prompt = d.id && available(state.page) && searchPrompts[state.page];
  if (macWorkspace) {
    const settings = state.page === "Settings";
    const title = settings || d.id ? state.page : "Devices";
    const actions = d.id && !settings
      ? ib("Ring phone", "bell", "ring", !d.online) +
        ib("Share clipboard", "clipboard", "clipboard", !d.online) +
        ib("Send files", "send", "sendFiles", !d.online)
      : "";
    return `<div class="mac-toggle glass">${ib("Toggle sidebar", "sidebar", "toggleMacSidebar")}${settings ? ib("Back", "chevron", "back") : ""}</div>
      <div class="crumb"><div class="window-title"><b>${esc(title)}</b>
      ${d.id && !settings ? `<small>${dot(d.online)}${esc(d.name)}</small>` : ""}</div></div>
      <div class="top-actions">${prompt && !settings ? search(prompt) : ""}
      ${settings ? "" : `<div class="glass">${actions}${ib("Settings", "settings", "settings")}</div>`}</div>`;
  }
  return `<div class="crumb">${state.page === "Settings" ? ib("Back", "chevron", "back") : ""}<button class="iconbtn mobile-toggle" data-action="sidebar" aria-label="Show sidebar">${icon(
    "sidebar"
  )}</button><button class="iconbtn expand-sidebar" data-action="collapse" aria-label="Show sidebar">${icon(
    "sidebar"
  )}</button><div class="window-title"><b>${esc(state.page)}</b><small>${d.id && state.page !== "Settings" ? `<span class="device-status" role="img" aria-label="${esc(d.status)}" title="${esc(d.status)}">${dot(d.online)}</span>` : ""}${esc(
    state.page === "Settings" ? "Nearo" : d.name || "Devices"
  )}</small></div></div>
        <div class="top-actions">${prompt ? search(prompt) : ""}${
          d.id && state.page !== "Settings"
            ? `${ib("Ring phone", "bell", "ring", !d.online)}${ib(
                "Share clipboard",
                "clipboard",
                "clipboard",
                !d.online
              )}${ib("Send files", "send", "sendFiles", !d.online)}<span class="toolbar-sep"></span>`
            : ""
        }${ib("Settings", "settings", "settings")}</div>`;
}
function badge(n) {
  const chat = ["messages", "whatsapp"].includes((n.app || "").toLowerCase()),
    sun = (n.app || "").toLowerCase().includes("weather");
  return `<span class="notiicon ${chat ? "chat" : sun ? "sun" : ""}">${
    n.image ? img(imagePath("notice", n.id, n.date)) : icon(chat ? "message" : sun ? "sun" : "bell")
  }</span>`;
}
function notice(n, full) {
  return `<div class="${full ? "card notification-card" : "notirow"}">${badge(
    n
  )}<div class="body grow"><small class="appname">${esc(n.app)}</small><h3>${esc(n.title)}</h3><p>${esc(
    n.body
  )}</p><div class="notify-actions">
        ${n.code ? button("Copy Code " + n.code, "clipboard", "copy", n.code) : ""}${
    full && n.reply ? button("Reply", "message", "reply", n.id) : ""
  }${
    full && n.dismiss ? button("Dismiss", "close", "dismiss", n.id) : ""
  }</div></div><time class="meta">${esc(macWorkspace ? (full ? relativeTime(n.date) : messageTime(n.date)) : date(n.date))}</time></div>`;
}
const drop = () => macWorkspace
  ? `<button class="drop" data-action="sendFiles">${icon("upload")}<b>Drop files here or <span>browse</span></b><p>Send directly to ${esc(d.name)} · No cloud required</p></button>`
  : `<button class="drop" data-action="sendFiles">${icon(
    "upload"
  )}<b>Choose files to send</b><p>Browse this computer and send directly to ${esc(d.name)}</p></button>`;
function overview() {
  const t = info.threads?.[0],
    media = info.media || {};
  const quick = [
    ["Ring", "bell", "ring"],
    ["Clipboard", "clipboard", "clipboard"],
    ["Send Files", "send", "sendFiles"],
    ...(macWorkspace || d.canInput ? [["Remote Input", "monitor", "remoteWindow"]] : []),
    ...(!snapshot.platform || snapshot.platform === "macos" ? [["Phone Drive", "drive", info.drive === "Mounted" ? "finder" : "files"]] : []),
  ];
  return `<div class="overview-native"><section class="device-summary"><div class="device-art" aria-hidden="true"><div class="mac-phone"><div class="mac-screen"><span class="camera-dot"></span><span class="phone-time"></span><div class="wallpaper-shape one"></div><div class="wallpaper-shape two"></div>${info.wallpaper ? img(imagePath("wallpaper", "", info.wallpaper)) : ""}<div class="phone-home"></div></div></div></div>
        <div class="device-description"><div class="hero-kicker">${dot(d.online)}${esc(
    d.status
  )}</div><h1>${esc(d.name)}</h1><p class="device-caption">${
    d.type === "phone" ? "Android phone" : esc(d.type)
  }</p><div class="status-line">${
    d.battery != null
      ? `<span class="status-chip"><span class="green">${icon("battery")}</span><b>${d.battery}%</b></span>`
      : ""
  }
        <span class="status-chip">${icon("wifi")}${esc(d.connection)}</span>${
    d.network ? `<span class="status-chip">${icon("signal")}${esc(d.network)}</span>` : ""
  }</div><div class="meta">${esc(macWorkspace ? (d.connection === "Wi-Fi" ? "Connected over your local network" : "Connected over " + d.connection) : d.statusLine)}</div></div>${button(
    "Device Settings…",
    "settings",
    "deviceSettings",
    "",
    "device-settings"
  )}</section>
        <div class="quick native-quick">${quick
          .map(
            ([label, glyph, action]) =>
              `<button data-action="${action}" ${action === "remoteWindow" && !macWorkspace && !d.canInput ? "disabled" : ""}><span class="quick-icon">${icon(
                glyph
              )}</span><span>${label}</span></button>`
          )
          .join("")}</div>
        <div class="overview-grid"><div class="stack">${group(
          "Notifications",
          info.notices?.slice(0, 3).map((n) => notice(n, false)).join("") || empty("All caught up"),
          "Notifications"
        )}
        ${group(
          "Recent Messages",
          t
            ? `<button class="message-preview" data-action="thread" data-id="${esc(
                t.id
              )}"><span class="minirow">${avatar(t)}<span class="grow"><b>${esc(t.name)}</b><small>${esc(
                t.snippet
              )}</small></span>${icon("chevron")}</span></button>`
            : empty("No recent messages"),
          "Messages"
        )}</div>
        <div class="stack">${group(
          "File Transfer",
          '<div class="transfer-drop">' + drop() + "</div>",
          "Files"
        )}${group(
    "On Your Phone",
    ["Contacts", "Photos", "Commands"].filter(hasPage)
      .map(
        (p) =>
          `<button class="library-row" data-page="${p}"><span class="tile-icon ${sections[p]}">${icon(
            sections[p]
          )}</span><span class="grow"><b>${p}</b><small>${
            d[p.toLowerCase()] ?? 0
          } ${p.toLowerCase()}</small></span>${icon("chevron")}</button>`
      )
      .join("")
  )}</div></div>
        <div class="overview-foot">${icon("shield")} Your devices communicate directly over the local network.</div>
        ${
          media.title
            ? group(
                "Now Playing",
                `<div class="pad">${media.artwork ? img(imagePath("artwork",media.artwork)) : ""}<b>${esc(media.title)}</b><p class="readout">${esc(
                  [media.artist, media.album].filter(Boolean).join(" · ")
                )}</p><div class="actionrow mt">${button("Previous", null, "previous")}${button(
                  media.playing ? "Pause" : "Play",
                  "play",
                  "playPause"
                )}${button("Next", null, "next")}${
                  media.canSetVolume
                    ? `<label>Volume <input type="range" id="volume" min="0" max="1" step=".01" value="${Number(
                        media.volume
                      )}"></label>`
                    : ""
                }</div></div>`
              )
            : ""
        }
        <div class="actionrow mt">${button("Ping", "signal", "ping")}${
    d.canLock ? button("Lock phone", "lock", "lock") : ""
  }${button("Unpair…", "link", "unpair")}</div></div>`;
}
function deviceState() {
  if (!d.id && macWorkspace) {
    return `<section class="pairing-guide">
      <header><img class="workspace-brand" src="/nearo-logo.png" alt="Nearo" width="72" height="72"><h1>Connect Your Android Phone</h1>
      <p>Nearo works with the free KDE Connect app.</p></header>
      <ol><li>Install KDE Connect on your phone<div class="stores">
      <button data-action="getKdeConnect" data-id="play">Google Play</button>
      <button data-action="getKdeConnect" data-id="fdroid">F-Droid</button></div></li>
      <li>Join the same Wi-Fi network as this Mac</li>
      <li>In KDE Connect, tap “${esc(snapshot.computerName)}” and request pairing</li></ol>
      <footer><div><span class="discovery-spinner" aria-hidden="true"></span>Looking for devices…</div>
      <button data-action="connect">Phone not showing up? Connect by Address…</button></footer></section>`;
  }
  if (macWorkspace && d.id) {
    const nearby = d.status === "Nearby";
    const glyph = ["desktop", "laptop"].includes(d.type) ? "monitor" : "phone";
    const controls = nearby
      ? d.awaiting
        ? `<div class="verification"><span class="discovery-spinner"></span>${d.pairCode ? `<small>Verification Code</small><strong>${esc(d.pairCode)}</strong>` : ""}<p>Confirm the code and accept the request on ${esc(d.name)} to finish pairing.</p></div>`
        : button("Pair", null, "pair", "", "primary")
      : `<p>Open KDE Connect on ${esc(d.name)} and make sure it’s on the same Wi-Fi as this Mac, or that both are connected to Tailscale. It reconnects automatically.</p>
        ${d.contacts ? `<button class="btn" data-page="Contacts">View Synced Contacts (${esc(d.contacts)})</button>` : ""}
        ${d.photos ? `<button class="btn" data-page="Photos">View Cached Photos (${esc(d.photos)})</button>` : ""}
        <div class="actionrow">${button("Look Again", null, "discover")}${button("Connect by Address…", null, "connect")}</div>
        ${button("Unpair…", null, "unpair", "", "unpair-link")}`;
    return `<section class="device-state">${icon(glyph)}<header><h1>${esc(d.name)}</h1>
      <p>${esc(nearby ? "Nearby on your network" : d.statusLine)}</p></header>${controls}
      ${nearby ? `<p>Pairing lets this Mac and ${esc(d.name)} share notifications, messages, files and the clipboard. Data stays on your local network and is encrypted.</p>` : ""}</section>`;
  }
  if (!d.id)
    return (
      head(
        "Connect your Android phone",
        "Open KDE Connect on your phone and request pairing on the same network."
      ) + button("Look for devices", "refresh", "discover")
    );
  return (
    head(d.name, d.statusLine) +
    `<div class="card pad"><p>${
      d.status === "Nearby"
        ? "Pair this device to share messages, files and notifications."
        : "Open KDE Connect and reconnect the phone to use device actions."
    }</p><div class="actionrow mt">
        ${
          d.status === "Nearby"
            ? d.awaiting
              ? esc("Waiting for phone… " + d.pairCode)
              : button("Pair", "link", "pair", "", "primary")
            : button("Unpair…", "link", "unpair")
        }
        ${button("Look again", "refresh", "discover")}${button(
      "Connect by address",
      "plus",
      "connect"
    )}</div></div>`
  );
}
const listRow = (p, active, action, sub) =>
  `<button class="person ${active ? "active" : ""}" aria-pressed="${active}" data-action="${action}" data-id="${esc(p.id)}">${avatar(
    p
  )}<span class="grow"><span class="person-title"><b>${esc(p.name)}</b>${macWorkspace && p.date ? `<time>${esc(new Date(p.date * 1000).toDateString() === new Date().toDateString() ? messageTime(p.date) : new Date(p.date * 1000).toLocaleDateString([], {month:"short",day:"numeric"}))}</time>` : ""}</span><small>${esc(sub)}</small></span>${active ? `<span class="check">${icon("check")}</span>` : ""}</button>`;
function messages() {
  const threads = info.threads || [];
  if (macWorkspace && !threads.length) {
    return `<section class="device-state">${icon("message")}<h1>No Conversations</h1>
      <p>Text messages sync from ${esc(d.name)}. Make sure KDE Connect has SMS permission on the phone.</p>
      <div class="actionrow">${button("New Message", null, "newSMS")}${button("Sync Messages", null, "refreshMessages")}</div></section>`;
  }
  const t = threads.find((t) => t.id === info.thread);
  const list = threads.filter((t) => match(t.name, t.snippet, ...t.addresses));
  const sims = info.sims || [];
  return `<div class="split"><div class="listpane"><div class="list-top"><span class="list-title">Conversations</span>${ib("New message", "edit", "newSMS")}${macWorkspace && t ? "" : ib(
    "Sync messages",
    "refresh",
    "refreshMessages"
  )}</div><div class="list-scroll">${
    list.map((p) => listRow(p, p.id === t?.id, "thread", p.snippet)).join("") || empty("No conversations")
  }</div></div>
        <div class="detail">${
          t
            ? `<div class="detail-head">${avatar(t)}<div class="grow"><b>${esc(t.name)}</b><br><small>${esc(
                t.addresses.join(", ")
              )} · SMS</small></div>${macWorkspace ? `<details class="pane-options"><summary aria-label="Conversation options">${icon("more")}</summary><div>
          ${button("Copy number", "clipboard", "copy", t.addresses.join(", "))}${button("Sync Messages", "refresh", "refreshMessages")}</div></details>` :
          button("Copy", "clipboard", "copy", t.addresses.join(", "))}</div>
        <div id="chatlog" class="chatlog"><div class="day">${button(
          "Load earlier messages",
          null,
          "earlier",
          t.id
        )}</div>${(info.messages || [])
                .map(
                  (m, i, messages) =>
                    `${macWorkspace && (!i || new Date(messages[i-1].date * 1000).toDateString() !== new Date(m.date * 1000).toDateString()) ? `<div class="day">${esc(new Date(m.date * 1000).toLocaleDateString([], {dateStyle:"full"}))}</div>` : ""}<div class="bubble ${m.out ? "me" : ""}">${esc(m.text)}${
                      m.attachments ? `<small>${m.attachments} attachment(s)</small>` : ""
                    }<small>${esc(macWorkspace ? messageTime(m.date) : date(m.date))}</small></div>`
                )
                .join("")}</div>
        <form class="composer" id="sms"><input id="draft" name="text" aria-label="Message" placeholder="${macWorkspace ? "Text Message" : "Type a message…"}" value="${esc(
          drafts.get(draftKey()) || ""
        )}" required>${
                sims.length > 1
                  ? `<select name="sim" aria-label="SIM">${sims
                      .map(
                        (s) =>
                          `<option value="${esc(s.id)}" ${s.id === info.defaultSIM ? "selected" : ""}>${esc(
                            s.name
                          )}</option>`
                      )
                      .join("")}</select>`
                  : ""
              }<button class="btn primary" aria-label="Send message">${icon("send")}</button></form>`
            : empty("Choose a conversation or start a new message.")
        }</div></div>`;
}
function calls() {
  const rows = (info.calls || []).filter((c) => match(c.caller, c.number, c.kind)).map((call) => {
    const subtitle = call.number && call.caller !== call.number ? call.kind + " · " + call.number : call.kind;
    return `<div class="transfer"><span class="tile-icon ${call.kind.toLowerCase().includes("missed") ? "missed" : ""}">${icon("call")}</span><div class="grow"><b>${esc(
      call.caller
    )}</b><small>${esc(subtitle)}</small></div><small>${esc(date(call.date))}</small></div>`;
  });
  const status = info.syncing ? "Reading call history over Bluetooth…" : info.syncMessage || "Recent calls on " + d.name;
  return head("Calls", status, snapshot.platform && snapshot.platform!=="macos" ? "" : button("Sync calls", "refresh", "syncCalls", "", "", !d.online || info.syncing)) +
    `<div class="card grouped">${rows.join("") || empty(
      state.search ? "No matching calls" : snapshot.platform ? "Calls appear here when your paired phone reports them." : "Allow contact and call history sharing for this Mac in your phone’s Bluetooth settings."
    )}</div>`;
}

function contacts() {
  const list = (info.contacts || []).filter((c) => match(c.name, ...c.numbers, ...c.emails));
  const c = list.find((c) => c.id === state.contact) || list[0];
  return `<div class="split"><div class="listpane"><div class="list-top"><span class="list-title" aria-live="polite">${state.search ? list.length + (list.length === 1 ? " match" : " matches") : macWorkspace ? list.length + (list.length === 1 ? " contact" : " contacts") : "Contacts"}</span>${ib(
    "Sync contacts",
    "refresh",
    "refreshContacts",
    !d.online
  )}</div><div class="list-scroll">${
    list
      .slice(0, state.limit)
      .map((p) => listRow(p, p.id === c?.id, "contact", p.numbers[0] || p.emails[0] || ""))
      .join("") || empty("No contacts")
  }${more(list)}</div></div>
        <div class="detail"><div class="detail-head"><b>Contact details</b></div>${
          c
            ? `<div class="contact-body"><div class="contact-hero">${avatar(c)}<h2>${esc(
                c.name
              )}</h2><p>${esc(c.numbers[0])}</p><div class="contact-actions">${
                c.numbers[0]
                  ? button("Message", "message", "newSMS", c.numbers[0], "primary", !d.online) +
                    button("Copy number", "clipboard", "copy", c.numbers[0])
                  : ""
              }</div></div>
        <section class="contact-fields"><h2>Phone Numbers</h2><div class="card pad">${
          c.numbers
            .map(
              (n) =>
                `<div class="data-row">${icon("call")}<span class="grow">${esc(n)}</span>${button(
                  "Copy",
                  "clipboard",
                  "copy",
                  n
                )}${button("Message", "message", "newSMS", n, "", !d.online)}</div>`
            )
            .join("") || empty("No numbers")
        }
        </div></section>${c.emails.length ? '<section class="contact-fields"><h2>Email</h2><div class="card pad">' : ""}${c.emails
          .map(
            (e) =>
              `<div class="data-row"><span class="grow">${esc(e)}</span>${button(
                "Copy",
                "clipboard",
                "copy",
                e
              )}<a class="btn" href="mailto:${encodeURIComponent(e)}">Mail</a></div>`
          )
          .join("")}${c.emails.length ? "</div></section>" : ""}<div class="contact-footer"><small>Synced from ${esc(d.name)}</small>${button("Sync Contacts", null, "refreshContacts", "", "", !d.online)}</div></div>`
            : empty("No contact selected")
        }</div></div>`;
}
function more(list) {
  return list.length > state.limit ? button("Show more", null, "more") : "";
}
function photos() {
  const all = info.photos || [];
  const albums = ["All", ...new Set(all.map((p) => p.album).filter(Boolean))];
  const list = all.filter(
    (p) => (state.album === "All" || p.album === state.album) && match(p.name, p.album)
  );
  return (
    head(
      "Photos",
      "Photos and albums on " + d.name,
      button("Refresh", "refresh", "refreshPhotos", "", "", !d.online || info.loading)
    ) +
    `<div class="toolbar"><div class="filters">${albums
      .map(
        (f) =>
          `<button class="filter ${state.album === f ? "active" : ""}" data-action="album" data-id="${esc(
            f
          )}">${esc(f)}</button>`
      )
      .join("")}</div><span class="push"></span>${button(
      state.selection.size ? "Download (" + state.selection.size + ")" : "Download",
      "download",
      "saveSelection",
      "",
      "primary",
      !state.selection.size || !d.online
    )}</div>
        <p class="meta">${info.loading ? "Scanning…" : info.problem ? esc(info.problem) : list.length + (macWorkspace ? " Photos" : " photos")}${macWorkspace ? '<span class="sort-label">Recently added</span>' : ""}</p><div class="gallery">${list
      .slice(0, state.limit)
      .map(
        (p) =>
          `<div class="gallery-item"><button class="photo ${
            state.selection.has(p.id) ? "selected" : ""
          }" data-action="preview" data-id="${esc(p.id)}"><span class="thumb">${img(
            imagePath("thumb", p.id, p.revision),
            p.name
          )}</span><div class="photo-info"><b>${esc(p.name)}</b><small>${esc(p.album)} · ${esc(
            p.size
          )}</small></div></button><button class="selectbox" data-action="selectPhoto" data-id="${esc(
            p.id
          )}" aria-label="Select ${esc(p.name)}" role="checkbox" aria-checked="${state.selection.has(
            p.id
          )}">${state.selection.has(p.id) ? icon("check") : ""}</button></div>`
      )
      .join("")}</div>${list.length ? more(list) : macWorkspace && !info.loading && !info.problem && !state.search
          ? `<div class="photo-empty">${icon("image")}<h2>No Photos Found</h2><p>Make sure ${esc(d.name)} is connected and mounted, and has photos stored in DCIM, Pictures, or Downloads.</p>${button("Scan for Photos", null, "refreshPhotos", "", "primary", !d.online)}</div>`
          : empty("No photos found")}`
  );
}
function files() {
  if (macWorkspace) {
    const mounted = info.drive === "Mounted";
    const mounting = info.drive === "Mounting";
    const rows = (info.transfers || []).map(t => {
      const percent = /^(\d{1,3})%$/.exec(t.status);
      return `<div class="transfer"><span class="tile-icon">${icon("file")}</span><div class="grow"><b>${esc(t.name)}</b>
        ${percent ? `<progress max="100" value="${Math.min(Number(percent[1]),100)}"></progress>` : ""}
        <small>${["outgoing", "Sent"].includes(t.direction) ? "To" : "From"} ${esc(d.name)} · ${esc(t.size)}</small></div>
        <small>${esc(t.status)}</small></div>`;
    }).join("");
    return head("Files", "Send files and browse phone storage.", button("Choose files", "plus", "sendFiles", "", "primary", !d.online)) +
      `<div class="page-list"><section class="card pad phone-drive"><div class="section-head"><h2>Phone drive</h2><small>${dot(mounted)}${esc(mounted ? "Mounted in Finder" : info.drive || "Not mounted")}</small></div>
        <div class="drive"><span class="tile-icon">${icon("drive")}</span><div><b>${esc(d.name)} storage</b><p>${esc(info.driveError || (mounted ? d.name + "’s storage is a drive in Finder’s sidebar. Ejecting stops it until you mount it again." : "Mount the phone to browse its storage in Finder."))}</p></div></div>
        <div class="actionrow">${mounted ? button("Eject", null, "eject") + button("Show in Finder", null, "finder") : button(mounting ? "Mounting…" : "Mount drive", null, "mount", "", "", mounting || !d.online)}</div></section>
        ${group("Send to phone", '<div class="transfer-drop">' + drop() + '</div>')}
        <section><div class="section-head"><h2>Transfer activity</h2>${button("Open downloads", "folder", "downloads")}</div>
        <div class="card grouped">${rows || empty("Nothing sent or received yet.")}</div></section></div>`;
  }
  if (snapshot.platform) {
    const rows = (info.transfers || []).map(t =>
      `<div class="transfer"><span class="tile-icon">${icon("file")}</span><div class="grow"><b>${esc(t.name)}</b><small>${esc(t.size)} · ${esc(t.direction)}</small></div><small>${esc(t.status)}</small></div>`);
    return head("Files", "Send files and review received transfers.", button("Choose files", "plus", "sendFiles", "", "primary", !d.online)) +
      (snapshot.platform==="macos" && d.online ? group("Phone drive",info.drive==="Mounted" ? button("Show in Finder","folder","finder") + button("Eject","close","eject") : button(info.drive==="Mounting"?"Mounting…":"Mount drive","drive","mount","","",info.drive==="Mounting")) : "") +
      group("Transfer activity", rows.join("") || empty("No transfers yet"));
  }
  const mounted = info.drive === "Mounted";
  const actions = mounted
    ? button("Show in Finder", "folder", "finder", "", "primary") + button("Eject", "close", "eject")
    : button(
        info.drive === "Turned off" ? "Turn on phone drives" : "Mount drive",
        "drive",
        "mount",
        "",
        "primary",
        info.drive === "Mounting"
      );
  return (
    head(
      "Files",
      "Send files and browse phone storage.",
      button("Choose files", "plus", "sendFiles", "", "primary")
    ) +
    `<div class="page-list">${group(
      "Phone drive",
      `<div class="pad"><div class="drive"><span class="tile-icon">${icon("drive")}</span><div><h3>${esc(
        d.name
      )} storage</h3><p>${esc(
        info.driveError || info.drive
      )}</p></div></div><div class="actionrow">${actions}</div></div>`
    )}
        ${group("Send to phone", '<div class="transfer-drop">' + drop() + "</div>")}${group(
      "Transfer activity",
      '<div class="pad">' +
        button("Open Downloads", "folder", "downloads") +
        (info.transfers
          ?.map(
            (t) =>
              `<div class="transfer"><span class="tile-icon">${icon("file")}</span><div class="grow"><b>${esc(
                t.name
              )}</b><small>${esc(t.size)} · ${esc(t.direction)}</small></div><small>${esc(t.status)}</small>${
                t.reveal ? button("Reveal", "folder", "reveal", t.id) : ""
              }</div>`
          )
          .join("") || empty("No transfers yet")) +
        "</div>"
    )}</div>`
  );
}
function commands() {
  return (
    head(
      "Commands",
      "Run commands on your Mac from " + d.name + ".",
      window.nearoApp ? button("Add Command…", "plus", "editCommand", "", "primary") : ""
    ) +
    group(
      "On This Mac",
      (info.commands || [])
        .map(
          (c) =>
            `<div class="command"><span class="tile-icon">${icon(
              "terminal"
            )}</span><div class="command-info"><b>${esc(c.name)}</b><code>${esc(c.code)}</code></div>${button(
              "Run",
              "play",
              "run",
              c.id
            )}${(window.nearoApp ? button("Options", "more", "commandOptions", c.id) : "")}</div>`
        )
        .join("") || empty("No commands yet")
    ) +
    '<p class="help-text">Commands run with your user permissions. Only add commands you trust.</p><div class="mt">' +
    (info.shortcuts != null ? group("Shortcuts", toggle("Show my Mac shortcuts on the phone", "shortcuts", info.shortcuts)) : "") +
    "</div>"
  );
}
function notifications() {
  return (
    head(
      "Notifications",
      d.notifications + " notifications on " + d.name,
      button("Clear all", "trash", "clear", "", "", !info.notices?.some((n) => n.dismiss))
    ) +
    `<div class="notifications-list">${
      info.notices?.map((n) => notice(n, true)).join("") || empty("You’re all caught up")
    }</div>`
  );
}

function pref(title, control) {
  return `<div class="pref"><span>${esc(title)}</span>${control}</div>`;
}
function toggle(title, key, value, device = "", detail = "") {
  const row = pref(
    title,
    `<button class="toggle ${value ? "on" : ""}" role="switch" aria-checked="${Boolean(
      value
    )}" aria-label="${esc(title)}" data-action="toggle" data-id="${esc(key)}" data-target="${esc(
      device
    )}" data-value="${!value}"></button>`
  );
  return detail ? row.replace("</span>", `<small>${esc(detail)}</small></span>`) : row;
}
function selectPref(title, key, value, values, device = "") {
  return pref(
    title,
    `<select aria-label="${esc(title)}" data-pref="${key}" data-target="${esc(device)}">${values
      .map((v) => `<option value="${esc(v)}" ${v === value ? "selected" : ""}>${esc(v)}</option>`)
      .join("")}</select>`
  );
}
function macGeneralSettings(s) {
  return group(
          "This Mac",
          pref("Name", button(s.mac, "edit", "renameMac")) +
            [
              ["Open at Login", "login"],
              ["Reduce motion", "reduceMotion"],
              ["Copy verification codes automatically", "copyCodes"],
              ["Show calls in a floating card", "callCard"],
              ["Pause media during calls", "pauseCalls"],
              ["Lock this Mac when your phone leaves", "awayLock"],
            ]
              .map(([label, key]) => toggle(label, key, s[key]))
              .join("")
        ) +
        group(
          "Web access",
          desktop
            ? toggle("Enable browser access", "web", s.webEnabled) +
              (s.webEnabled ? pref("Private browser workspace", button("Open in browser", "link", "openBrowser")) +
                toggle("Use Apache address", "apache", s.apache) : "")
            : pref("Domain", esc(s.webDomain)) + pref("Loopback IP", esc(s.webIP)) +
              pref("Available on this Mac", button("Turn off web access", null, "stopWeb"))
        ) +
        group(
          "Connections",
          toggle("Find devices over Tailscale", "tailscale", s.tailscale) +
            pref("Tailscale status", esc(s.tailscaleStatus)) +
            toggle("Enable Bluetooth", "bluetooth", s.bluetooth) +
            pref("Bluetooth status", esc(s.bluetoothStatus))
        ) +
        group(
          "Identity",
          pref("Device ID", `<span class="mono">${esc(s.identity)}</span>`) +
            pref("Certificate", `<span class="mono">${esc(s.fingerprint)}</span>`) +
            pref("Listening on", esc(s.port))
        );
}
const settingLinks = {
  author: ["Anwarul Islam", "https://github.com/anwarulislam"],
  website: ["anwar.bd", "https://anwar.bd"],
  source: ["github.com/anwarulislam/Nearo", "https://github.com/anwarulislam/Nearo"],
  issues: ["Report an issue", "https://github.com/anwarulislam/Nearo/issues"],
};
function formGroup(rows, heading = "", footer = "", trailing = "") {
  return `<section class="form-section">${heading ? `<div class="section-head"><h2>${heading}</h2>${trailing}</div>` : ""}
    <div class="card grouped">${rows}</div>${footer ? `<p class="form-footnote">${esc(footer)}</p>` : ""}</section>`;
}
function aboutSettings(s) {
  const links = [["Author","author"],["Website","website"],["Source Code","source"],["Found a bug?","issues"]]
    .map(([label,id]) => {
      const [text, url] = settingLinks[id];
      return pref(label, `<a href="${url}" target="_blank" rel="noopener noreferrer" data-credit="${id}">${text}</a>`);
    }).join("");
  const version = String(s.version).startsWith("Version ") ? s.version : `Version ${s.version}${s.build ? " (" + s.build + ")" : ""}`;
  const checked = snapshot.availableUpdate ? `Nearo ${snapshot.availableUpdate} is available.` :
    s.lastChecked ? `Last checked ${relativeTime(s.lastChecked)}.` : "Not checked yet.";
  const updates = snapshot.platform === "macos" || !snapshot.platform ? formGroup(
    toggle("Check for updates automatically", "autoUpdate", s.autoUpdate) +
    `<div class="pref"><div>Software update<small>${esc(checked)}</small></div>${button("Check Now",null,snapshot.platform ? "checkMacUpdate" : "permission",snapshot.platform ? "" : "checkUpdate")}</div>`) : "";
  return formGroup(`<div class="about-heading"><img src="/app-icon.png" alt="" width="72" height="72"><strong>Nearo</strong><small>${esc(version)}</small></div>`) +
    updates + formGroup(links) + formGroup('<p class="about-description">Nearo is a lightweight desktop companion for Android built on the KDE Connect protocol. It is an independent open-source project and isn’t affiliated with KDE.</p>');
}
function choice(title, key, value, choices, device = "") {
  return `<select aria-label="${esc(title)}" data-pref="${key}" data-target="${esc(device)}">${Object.entries(choices).map(([id,name]) =>
    `<option value="${esc(id)}" ${value === id ? "selected" : ""}>${esc(name)}</option>`).join("")}</select>`;
}
function macForm(s) {
  const deviceTitle = p => icon("phone") + esc(p.name);
  switch (state.tab) {
    case "General": {
      const switches = [
        ["Open at Login", "login", ""],
        ["Reduce motion", "reduceMotion", "Turns off Nearo’s animations, such as the drop highlight and list changes."],
        ["Copy verification codes automatically", "copyCodes", "When a notification from your phone contains a sign-in code, Nearo puts it on the clipboard."],
        ["Show calls in a floating card", "callCard", "Incoming calls appear in a card at the top right that stays until the phone stops ringing, then becomes a small pill while you’re on the call."],
        ["Pause media during calls", "pauseCalls", "Pauses what’s playing on this Mac while your phone rings or you’re on a call, and resumes it afterwards."],
        ["Lock this Mac when your phone leaves", "awayLock", "Locks the screen when your phone has been disconnected for half a minute, such as when you walk away with it."]
      ];
      const modifiers = {Alt:"Option", Control:"Control", Meta:"Command", "Control-Alt":"Control–Option", "Meta-Shift":"Command–Shift"};
      const bytes = String(s.fingerprint || "").replaceAll(":","").match(/[a-f0-9]{2}/gi) || [];
      const cert = bytes.length === 32 ? [0,8,16,24].map(i => bytes.slice(i,i+8).join(" ").toUpperCase()).join("<br>") : esc(s.fingerprint);
      return formGroup(pref("Name", `<input id="computer-name" aria-label="Name" type="text" maxlength="128" value="${esc(s.mac)}">`), "This Mac", "Shown on your phone in KDE Connect. Press Return to save.") +
        formGroup(switches.map(([title,key,detail]) => toggle(title,key,s[key],"",detail)).join("")) +
        formGroup(pref("Unlock shortcut", `<div class="row-controls">${choice("Modifier","unlockModifier",snapshot.unlockModifier,modifiers)}${choice("Key","unlockKey",snapshot.unlockKey,Object.fromEntries(Array.from("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789",v=>[v,v])))}</div>`), "Remote Input") +
        formGroup(pref("Loopback IP", esc(location.origin)) + pref("Available only on this Mac while Nearo is running.", `<div class="row-controls">${button("Copy private link",null,"copyWebLink")}${button("Open in Browser",null,"openBrowser")}</div>`), "Web access") +
        formGroup(toggle("Find devices over Tailscale","tailscale",s.tailscale) + pref("Status",esc(s.tailscaleStatus || "Checking…")), "Tailscale", "Connects to your phone from anywhere when both devices are on your Tailscale network. Nearo only contacts Android and iOS devices signed in to your own Tailscale account.") +
        formGroup(pref("Status", "Device transport unavailable") + pref("Call history", "Bluetooth phone book"), "Bluetooth (Beta)", "Paired phones can share call history over Bluetooth. Use Wi-Fi or Tailscale for the device connection.") +
        formGroup(toggle("Share Apple Shortcuts with paired phones","shortcuts",s.shortcuts),"Commands") +
        formGroup(pref("Device ID", `<code>${esc(s.identity)}</code>`) + pref("Certificate", `<code>${cert}</code>`) + pref("Listening on", `Port ${esc(s.port)}`), "Identity");
    }
    case "Devices":
      return s.paired.map(p => formGroup(toggle("Share clipboard","deviceClipboard",p.clipboard,p.id) +
        toggle("Show phone notifications","deviceNotifications",p.notifications,p.id) +
        pref("Download folder", `<div class="row-controls"><span class="folder-path" title="${esc(p.receiveFolder || "~/Downloads/Nearo")}">${esc(p.receiveFolder || "~/Downloads/Nearo")}</span>${button("Choose…",null,"receiveFolder",p.id)}${p.receiveFolder ? button("Reset",null,"resetFolder",p.id) : ""}</div>`) +
        (p.paired ? pref("Paired",esc(new Date(p.paired*1000).toLocaleDateString(undefined,{dateStyle:"medium"}))) : "") +
        (p.lastSeen ? pref("Last connected",esc(relativeTime(p.lastSeen))) : ""),
        deviceTitle(p),"",button("Unpair…",null,"unpair",p.id))).join("") ||
        formGroup('<p class="about-description">No paired devices. Pair from KDE Connect on your phone, or from the Nearo window.</p>');
    case "Files":
      return formGroup(toggle("Mount phones as drives","mount",s.mount),"","While a paired phone is connected, it appears in Finder as a drive named after it. Files are read from the phone as you open them, so videos play right away.") +
        (s.mount ? s.paired.map(p => formGroup(pref("Access files using",choice("Access files using","method",p.method,{sftp:"KDE Connect (SFTP)", adb:"ADB (wireless debugging)"},p.id)) +
          (p.method==="adb" ? pref("Wireless debugging address",button(p.adb || "Set address…",null,"adb",p.id)) +
            '<p class="about-description">Use the address and port in Developer options › Wireless debugging on your phone. Update the address when wireless debugging restarts. ADB requires Android platform tools on this Mac.</p>' +
            (s.adbInstalled === false ? '<p class="about-description">adb isn’t installed.</p>' : "") : "") +
          (p.driveError ? pref("Drive",esc(p.driveError)) : "") +
          `<div class="pref row-end">${button("Show in Finder",null,"settingsFinder",p.id,"",!p.mounted)}</div>`,deviceTitle(p))).join("") : "");
    case "Permissions": {
      const perm = (title,detail,glyph,allowed,label,id,denied=false) => `<div class="permission-row">${icon(glyph)}<div>${esc(title)} <span class="permission-state ${allowed ? "allowed" : ""}" aria-label="${allowed ? "Allowed" : denied ? "Off" : "Not allowed"}">${allowed ? icon("check") : denied ? "Off" : "Not allowed"}</span><small>${esc(detail)}</small></div>${label ? button(label,null,"permission",id) : ""}</div>`;
      const n = s.notificationStatus;
      return formGroup(perm("Notifications","Show phone notifications and let you reply from banners.","bell",n==="allowed",n==="needed" ? "Allow" : "Open Settings…","notificationsPermission",n==="denied") +
        perm("Accessibility","Let your phone move the pointer, type and click as a remote trackpad and presenter.","pointer",s.accessibility,s.accessibility ? "" : "Allow…","accessibilityPermission") +
        perm("Finder menu","Right-click files in Finder to send them to your phone.","menu",s.finderMenu,s.finderMenu ? "" : "Turn On…","finderPermission"),
        "","Nearo talks to your devices directly, over your local network or Tailscale. Nothing is sent to a server.") +
        formGroup(pref("Laser pointer",button("Show Test Pointer",null,"testPointer")),"Presenter");
    }
  }
}

function settings() {
  const s = snapshot.settings;
  if (!s) return empty("Loading settings…");
  const tabs = {General:"settings", Themes:"palette", Devices:"phone"};
  if (macWorkspace || !snapshot.platform) Object.assign(tabs,{Files:"folder", Permissions:"hand"});
  tabs.About = "info";
  let body = macWorkspace ? macForm(s) : undefined;
  if (body === undefined) switch (state.tab) {
    case "General":
      if (snapshot.platform) {
        body = group("This computer", pref("Name", button(s.mac, "edit", "renameMac")) +
          toggle("Reduce motion", "reduceMotion", s.reduceMotion) + toggle("Find devices over Tailscale", "tailscale", s.tailscale)) +
          group("Identity", pref("Device ID", esc(s.identity)) + pref("Certificate", esc(s.fingerprint)) + pref("Listening on", esc(s.port)));
        body += group("Notifications",toggle("Copy verification codes automatically","copyCodes",s.copyCodes));
        if (snapshot.platform==="macos" && window.nearoApp) body += group("This Mac",toggle("Open at login","login",s.login) + toggle("Lock this Mac when your phone leaves","awayLock",s.awayLock) + toggle("Mount connected phones in Finder","mount",s.mount) + toggle("Share Apple Shortcuts with paired phones","shortcuts",s.shortcuts) + toggle("Show incoming calls in a floating card","callCard",s.callCard) + toggle("Pause media during calls","pauseCalls",s.pauseCalls));
        body += group("Remote Input",
          selectPref("Release pointer modifier", "unlockModifier", snapshot.unlockModifier, ["Alt", "Control", "Meta", "Control-Alt", "Meta-Shift"]) +
          selectPref("Release pointer key", "unlockKey", snapshot.unlockKey, Array.from("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")));
        if (window.nearoApp) body += group("Browser workspace",button("Open in browser","link","openBrowser"));
        break;
      }
      body = macGeneralSettings(s);
      break;
    case "Themes": {
      const tiles = snapshot.themeOptions.map((name) => {
        const palette = snapshot.themePalettes[name];
        const swatches = ["light", "dark"].map((mode) => {
          const colors = palette[mode];
          return `<span aria-hidden="true" class="theme-sample sample-${mode}" style="--canvas:${colors["--bg"]};--rail:${colors["--side"]};--ink:${colors["--blue"]};--surface:${colors["--panel"]}"></span>`;
        }).join("");
        const selected = name === snapshot.theme;
        return `<button class="theme-choice" data-action="theme" data-id="${esc(name)}" aria-pressed="${selected}">${swatches}<span>${esc(name)}${selected ? icon("check") : ""}</span></button>`;
      }).join("");
      const picker = `<div class="appearance-choices" role="radiogroup" aria-label="Appearance">${["system", "light", "dark"].map(value =>
          `<label><input type="radio" name="appearance" data-pref="appearance" value="${value}" ${snapshot.appearance === value ? "checked" : ""}>${value[0].toUpperCase() + value.slice(1)}</label>`
        ).join("")}</div>`;
      body = (macWorkspace ? `<div class="theme-appearance">Appearance ${picker}</div>` : group("Appearance",pref("Appearance",picker))) +
        `<div class="theme-gallery">${tiles}</div>`;
      break;
    }
    case "Devices":
      body =
        s.paired
          .map((p) =>
            group(
              p.name,
              toggle("Share clipboard", "deviceClipboard", p.clipboard, p.id) +
                (window.nearoApp ? selectPref("Storage connection","method",p.method || "sftp",["sftp","adb"],p.id) +
                  (p.method==="adb" ? pref("Wireless debugging address",button(p.adb||"Set address",null,"adb",p.id)) : "") : "") +
                toggle("Show phone notifications", "deviceNotifications", p.notifications, p.id) +
                ((window.nearoApp || desktop) ? pref("Receive files in", esc(p.receiveFolder || "Downloads/Nearo") + button("Choose folder…", "folder", "receiveFolder", p.id) +
                  (p.customFolder || p.receiveFolder ? button("Reset", null, "resetFolder", p.id) : "")) : "") +
                (p.paired ? pref("Paired", esc(date(p.paired))) : "") +
                pref("Pairing", button("Unpair…", "link", "unpair", p.id))
            )
          )
          .join("") || empty("No paired devices");
      break;
    case "Files":
      body =
        group("Phone drives", toggle("Mount phones as drives", "mount", s.mount)) +
        s.paired
          .map((p) =>
            group(
              p.name,
              selectPref("Access files using", "method", p.method, ["sftp", "adb"], p.id) +
                (p.method === "adb"
                  ? pref("Wireless debugging address", button(p.adb || "Set address", null, "adb", p.id))
                  : "") +
                (p.driveError ? empty(p.driveError) : "")
            )
          )
          .join("");
      break;
    case "Permissions":
      body =
        group(
          "Permissions",
          pref(
            "Notifications",
            button(
              s.notifications ? "Open settings…" : "Allow…",
              "bell",
              "permission",
              "notificationsPermission"
            )
          ) +
            pref(
              "Accessibility",
              s.accessibility
                ? "Allowed"
                : button("Allow…", "settings", "permission", "accessibilityPermission")
            ) +
            (snapshot.platform === "macos" ? pref("Finder menu", (s.finderMenu ? "Enabled · " : "") +
              button("Open settings…", "settings", "permission", "finderPermission")) : "")
        );
      if (!snapshot.platform) body += group("Presenter", pref("Laser pointer", button("Show test pointer", null, "permission", "pointer")));
      break;
    case "About":
      body = aboutSettings(s);
      break;
    default: body = "";
  }
  return `<section class="settings">${head("Settings", snapshot.platform ? "Nearo on this computer" : "Nearo on this Mac")}<div class="filters settings-tabs">${Object.entries(tabs)
    .map(
      ([tab, glyph]) =>
        `<button class="filter ${
          tab === state.tab ? "active" : ""
        }" data-action="tab" aria-current="${tab === state.tab ? "page" : "false"}" data-id="${tab}">${icon(glyph)}${tab}</button>`
    )
    .join("")}</div><div class="page-list" data-tab="${state.tab}">${body}</div></section>`;
}

const views = {
  Overview: overview,
  Messages: messages,
  Calls: calls,
  Contacts: contacts,
  Photos: photos,
  Notifications: notifications,
  Files: files,
  Commands: commands,
  Settings: settings,
};
const draftKey = () => JSON.stringify([d.id, info.thread]);
const menuBridge = location.pathname === "/menu" && window.webkit?.messageHandlers.nearoMenu;
let menuPage = "controls";
if (menuBridge) document.body.classList.add("status-menu");
function showMenuPage(page) {
  menuBridge.postMessage({action:"transition",page});
}
function renderMenu() {
  const control = (name, glyph, action, subtitle = "", compact = false) =>
    `<button class="menu-pill ${compact ? "compact" : ""}" title="${esc(name)}" aria-label="${esc(name)}" data-action="${action}"><span>${icon(glyph)}</span>${compact ? "" : `<strong>${esc(name)}${subtitle ? `<small>${esc(subtitle)}</small>` : ""}</strong>`}</button>`;
  const content = $("content");
  let html = "";
  const media = info.media || {};
  const transport = () => '<div class="menu-transport">' + [
    ["Previous","previous","previous"],[media.playing ? "Pause" : "Play",media.playing ? "pause" : "play","playPause"],["Next","next","next"]
  ].map(([label,glyph,cmd])=>ib(label,glyph,cmd,!media.player)).join("") + '</div>';
  const nearby = snapshot.devices.filter(p => p.status === "Nearby");
  const pair = snapshot.request;
  if (pair) html += `<section><b>Pair with ${esc(pair.name)}?</b><p>Verification code ${esc(pair.code)}</p>${button("Accept","check","acceptPair",pair.id)} ${button("Decline","close","declinePair",pair.id)}</section>`;
  const detailHeader = title => `<header class="menu-detail-head"><b>${title}</b>${ib("Back","chevron","menuBack")}</header>`;
  const artwork = () => `<span class="menu-art">${media.artwork ? img(imagePath("artwork",media.artwork)) : icon("note")}</span>`;
  if (menuPage === "devices") {
    const rows = snapshot.devices.map(phone => {
      const active = phone.id === d.id && phone.online;
      const offline = !phone.online && phone.status !== "Nearby";
      const attr = phone.status === "Nearby" ? `data-action="menuPair" data-id="${esc(phone.id)}"` : `data-menu-device="${esc(phone.id)}"`;
      const label = active ? icon("check") : phone.awaiting ? esc(phone.pairCode) : offline ? "Offline" : phone.status === "Nearby" ? "Pair" : "";
      return `<button class="menu-device-row" ${attr} ${offline || phone.awaiting ? "disabled" : ""}><span class="device-disc ${active ? "current" : ""}">${icon("phone")}</span><span>${esc(phone.name)}</span><small>${label}</small></button>`;
    }).join("");
    const details = [d.online && d.battery != null ? d.battery + "% battery" : "", d.online ? d.network : ""].filter(Boolean);
    html += `<section>${detailHeader("Devices")}<hr>${rows || '<small>Open KDE Connect on your phone to pair.</small>'}
      ${details.length ? `<hr><small>${esc(details.join(" · "))}</small>` : ""}
      <hr><button class="menu-device-row" data-action="menuBrowser">${icon("link")}Open Nearo on Web</button></section>`;
  } else if (menuPage === "media" && d.online) {
    const length = Number(media.length) || 0, pos = Number(media.pos) || 0;
    const clock = ms => ms > 0 || length ? Math.floor(Math.max(ms,0)/60000) + ":" + String(Math.floor(Math.max(ms,0)/1000)%60).padStart(2,"0") : "–:––";
    html += `<section class="menu-media-detail">${detailHeader("Now Playing")}
      <div class="menu-track">${artwork()}<div><strong>${esc(media.title || "Not Playing")}</strong><small>${esc(media.artist || d.name)}</small></div></div>
      <input aria-label="Playback position" type="range" id="menu-seek" min="0" max="${length}" value="${pos}" ${media.canSeek && length ? "" : "disabled"}>
      <div class="menu-times"><small>${clock(pos)}</small><small>${length ? "−" : ""}${clock(length-pos)}</small></div>
      ${transport()}<hr><div class="menu-volume">${icon("volume")}<input aria-label="Volume" type="range" id="volume" min="0" max="1" step="0.01" value="${Number(media.volume)||0}" ${media.canSetVolume ? "" : "disabled"}>${icon("volume")}</div></section>`;
  } else {
    if (d.id && d.status !== "Nearby") {
      html += `<div class="menu-pill menu-header"><button class="menu-phone" data-action="menuWorkspace" aria-label="Open ${esc(d.name)} in Nearo">${icon("phone")}</button><button class="menu-title" data-action="menuDevices" aria-label="Switch device"><strong>${esc(d.name)}</strong>
        <small>${dot(d.online)} ${esc(d.status)} ${d.battery!=null ? icon("battery")+" "+esc(d.battery)+"%" : ""} ${esc(d.network)}</small></button></div>`;
    } else html += control("No Devices","phone","menuDevices","Open KDE Connect on your phone to pair.");
    if (d.online) {
      html += `<div class="menu-grid">${control("Ring " + d.name,"bell","ring","",true)}${control("Clipboard","clipboard","menuClipboard","",true)}${control("Send Files","send","sendFiles")}<div class="media-tile"><button data-action="menuMedia" aria-label="Now Playing">${artwork()}<strong>${esc(media.title || "Not Playing")}</strong><small>${esc(media.artist)}</small></button>${transport()}</div></div>`;
      if (d.canLock) html += control("Lock","lock","lock");
    }
    if (nearby.length) html += `<section class="menu-nearby"><small>Nearby</small>${nearby.map(p=>`<div>${icon("phone")}<span>${esc(p.name)}</span>${p.awaiting ? esc(p.pairCode) : button("Pair",null,"menuPair",p.id)}</div>`).join("")}</section>`;
    if (snapshot.availableUpdate) html += control("Update to Nearo " + snapshot.availableUpdate + "…","download","checkMacUpdate");
    html += `<div class="menu-footer">${control("Open Nearo","monitor","menuWorkspace")}${control("Settings","settings","menuSettings","",true)}${control("Quit Nearo","power","menuQuit","",true)}</div>`;
  }
  replace(content, html);
  watchImages();
  reportMenuLayout();
}
function reportMenuLayout() {
  const content = $("content");
  const surfaces = Array.from(content.querySelectorAll(".menu-pill,.media-tile,section"), el => {
    const {x,y,width:w,height:h} = el.getBoundingClientRect();
    return {x,y,w,h,r:parseFloat(getComputedStyle(el).borderTopLeftRadius)};
  });
  menuBridge.postMessage({action:"resize",height:content.scrollHeight,surfaces,reduceMotion:snapshot.reduceMotion === true,phones:snapshot.devices.filter(p=>p.online).map(({id,name,generation})=>({id,name,generation}))});
}
if (menuBridge) window.addEventListener("scroll", reportMenuLayout, {passive:true});
function render() {
  appearance();
  if (menuBridge) { renderMenu(); return; }
  replace($("sidebar"), sidebar());
  const activeSearch = document.activeElement?.id === "search" ? document.activeElement : null;
  const selection = activeSearch && [activeSearch.selectionStart, activeSearch.selectionEnd];
  replace($("topbar"), toolbar());
  syncSidebar();
  const input = $("search");
  if (input && input.value !== state.search) input.value = state.search;
  if (input && activeSearch && activeSearch !== input) {
    input.focus({ preventScroll: true });
    input.setSelectionRange(...selection);
  }
  const content = $("content");
  content.dataset.view = state.page;
  const key = [state.device, state.page, info.thread].join("/");
  const focused = content.contains(document.activeElement) ? document.activeElement : null;
  const focus = focused?.id;
  const editingName = focus === "computer-name" ? focused.value : null;
  const settingsList = content.querySelector(".settings .page-list");
  const settingsScroll = settingsList?.dataset.tab === state.tab ? settingsList.scrollTop : 0;
  const caret =
    focus && typeof focused.selectionStart === "number"
      ? [focused.selectionStart, focused.selectionEnd]
      : null;
  const log = $("chatlog"),
    atBottom = !log || log.scrollHeight - log.scrollTop - log.clientHeight < 4;
  const oldChat = log?.scrollTop || 0,
    listScroll = content.querySelector(".list-scroll")?.scrollTop || 0;
  let html =
    state.page === "Settings" || (d.id && (d.online || (state.page !== "Overview" && available(state.page))))
      ? views[state.page]()
      : deviceState();
  if (snapshot.request) {
    const r = snapshot.request;
    html =
      `<div class="card pad"><h2>Pair with ${esc(r.name)}?</h2><p>Verification code: ${esc(
        r.code || r.fingerprint
      )}</p><div class="actionrow">${button("Accept", "check", "acceptPair", r.id, "primary")}${button(
        "Decline",
        "close",
        "declinePair",
        r.id
      )}</div></div>` + html;
  }
  html = '<div class="wrap">' + html + "</div>";
  if (content._markup !== html) {
    replace(content, html);
    if (lastView !== key) content.scrollTop = 0;
    const newSettingsList = content.querySelector(".settings .page-list");
    if (newSettingsList && lastView === key) newSettingsList.scrollTop = settingsScroll;
    const list = content.querySelector(".list-scroll");
    if (list && lastView === key) list.scrollTop = listScroll;
    if (focus && lastView === key && $(focus)) {
      if (editingName !== null) $(focus).value = editingName;
      $(focus).focus({ preventScroll: true });
      if (caret) $(focus).setSelectionRange(...caret);
    }
    const chat = $("chatlog");
    if (chat) chat.scrollTop = atBottom || lastView !== key ? chat.scrollHeight : oldChat;
    lastView = key;
    watchImages();
  }
  const clock = content.querySelector(".phone-time");
  if (clock) {
    const localTime = macWorkspace ? new Intl.DateTimeFormat(undefined, {hour: "numeric", minute: "2-digit"})
      .formatToParts(new Date()).filter(part => part.type !== "dayPeriod").map(part => part.value).join("").trim() : "";
    clock.textContent = info.phoneTime || localTime;
    const handset = clock.closest(".device-art");
    handset.title = info.handsetHelp || (localTime ? "Local time on this Mac" : "");
    if (clock.textContent) {
      handset.removeAttribute("aria-hidden");
      handset.setAttribute("role", "img");
      handset.setAttribute("aria-label", (info.clockDescription || "Local time on this Mac") + ", " + clock.textContent);
    }
  }
  document.title = state.page + " · Nearo";
}
function disconnected(message) {
  $("modal").close();
  replace($("sidebar"), "");
  replace($("topbar"), "");
  replace($("content"), head(desktop ? "Nearo" : "Nearo web access", message));
  snapshot = {};
  d = {};
  info = {};
  drafts.clear();
  state.selection.clear();
  clearImages();
}
async function refresh() {
  if (!desktop && !token) {
    disconnected("Choose “Open Nearo on Web” in the Nearo menu bar to connect this browser.");
    return;
  }
  const mine = ++revision;
  try {
    const params = new URLSearchParams({ device: state.device, page: state.page, thread: state.thread });
    const next = await (await api("/api/state?" + params)).json();
    if (mine !== revision) return;
    const paired = new Set(next.devices.filter((p) => p.status !== "Nearby").map((p) => p.id));
    for (const key of drafts.keys()) {
      if (!paired.has(JSON.parse(key)[0])) drafts.delete(key);
    }
    const demoStart = !snapshot.demo && next.demo && !menuBridge ? next.initialPage : null;
    snapshot = next;
    if (demoStart && demoStart !== state.page) {
      navigate(demoStart, next.device);
      return;
    }
    if (state.device !== next.device) {
      resetSelection();
      if ($("modal").open) $("modal").close();
    }
    state.device = next.device || "";
    d = next.devices.find((p) => p.id === state.device) || {};
    info = next.detail || {};
    const modal = $("modal");
    if (modal.open && modal.dataset.photoId &&
        !(info.photos || []).some((p) => p.id === modal.dataset.photoId && p.revision === modal.dataset.revision)) modal.close();
    if (state.page !== "Settings" && !available(state.page)) {
      navigate("Overview");
      return;
    }
    if (state.page === "Photos") {
      const ids = new Set((info.photos || []).map((p) => p.id));
      for (const id of state.selection) if (!ids.has(id)) state.selection.delete(id);
    }
    render();
    if (state.page === "Calls" && info.needsSync) await act("loadCalls");
    if (state.page === "Messages" && d.online && info.thread) {
      state.thread = info.thread;
      const threadKey = draftKey();
      if (openedThread !== threadKey) {
        openedThread = threadKey;
        await act("openThread", { id: info.thread });
      }
    }
  } catch (error) {
    if (mine !== revision) return;
    disconnected(
      desktop ? "Waiting for the Nearo service…" : error.status === 401
        ? "This link has expired. Choose “Open Nearo on Web” in the Nearo menu bar to reconnect."
        : "Nearo is unavailable. Check that the app is running and web access is on."
    );
  }
}

// Fetch visible images with the session credential. Photo URLs themselves contain no secret.
const imageCache = new Map();
function clearImages() {
  for (const entry of imageCache.values()) {
    entry.abort.abort();
    if (entry.url) URL.revokeObjectURL(entry.url);
  }
  imageCache.clear();
}
async function loadImage(el) {
  const path = el.dataset.image;
  let entry = imageCache.get(path);
  if (!entry) {
    entry = { abort: new AbortController(), url: null };
    imageCache.set(path, entry);
    entry.promise = api(path, { signal: entry.abort.signal })
      .then((r) => r.blob())
      .then((blob) => {
        if (imageCache.get(path) === entry) entry.url = URL.createObjectURL(blob);
        return entry.url;
      })
      .catch(() => null);
  }
  const url = await entry.promise;
  if (url && el.isConnected) { el.src = url; el.dataset.loaded = path; }
  else if (el.isConnected) el.alt = "Image unavailable";
}
const observer = new IntersectionObserver(
  (entries) => {
    for (const item of entries)
      if (item.isIntersecting) {
        observer.unobserve(item.target);
        loadImage(item.target);
      }
  },
  { rootMargin: "150px" }
);
function watchImages() {
  observer.disconnect();
  const used = new Set();
  for (const el of document.querySelectorAll("[data-image]")) {
    used.add(el.dataset.image);
    if (el.dataset.loaded !== el.dataset.image) observer.observe(el);
  }
  for (const [path, entry] of imageCache)
    if (!used.has(path)) {
      entry.abort.abort();
      if (entry.url) URL.revokeObjectURL(entry.url);
      imageCache.delete(path);
    }
}

const field = (label, name, value = "", area = false) =>
  `<label for="field-${name}">${esc(label)}</label>${
    area
      ? `<textarea id="field-${name}" name="${name}" required>${esc(value)}</textarea>`
      : `<input id="field-${name}" name="${name}" value="${esc(value)}" required>`
  }`;
function dialog(title, body, submit = "", handler = null) {
  const modal = $("modal");
  if (modal.open) modal.close();
  delete modal.dataset.photoId;
  delete modal.dataset.revision;
  modal.innerHTML = `<form><h2>${esc(
    title
  )}</h2>${body}<p class="error" role="alert"></p><div class="modal-actions">${button(
    submit ? "Cancel" : "Close",
    null,
    "close"
  )} ${submit ? `<button class="btn primary" type="submit">${esc(submit)}</button>` : ""}</div></form>`;
  const form = modal.firstElementChild;
  form.onsubmit = async (event) => {
    event.preventDefault();
    if (!handler || form.dataset.busy) return;
    const values = Object.fromEntries(new FormData(form));
    form.dataset.busy = "true";
    form.querySelector("[type=submit]").disabled = true;
    try {
      await handler(values);
      if (modal.firstElementChild === form) modal.close();
    } catch (error) {
      form.querySelector(".error").textContent = error.message;
    } finally {
      delete form.dataset.busy;
      form.querySelector("[type=submit]").disabled = false;
    }
  };
  modal.showModal();
  watchImages();
}
function confirmAction(title, message, name, args = {}) {
  const device = d.id;
  dialog(title, `<p>${esc(message)}</p>`, "Confirm", () => run(name, { device, ...args }));
}
function preview(id) {
  const photos = (info.photos || []).filter(
    (p) => (state.album === "All" || p.album === state.album) && match(p.name, p.album)
  );
  const index = photos.findIndex((p) => p.id === id),
    p = photos[index];
  if (!p) return;
  const thumb = imageCache.get(imagePath("thumb", p.id, p.revision))?.url;
  dialog(
    p.name,
    `<p>${esc(p.album)} · ${esc(p.size)}</p><img class="modal-image" ${thumb ? `src="${esc(thumb)}"` : ""} alt="${esc(p.name)}" data-image="${esc(
      imagePath("preview", p.id, p.revision)
    )}"><div class="actionrow">${button(
      "Previous",
      null,
      "preview",
      photos[index - 1]?.id,
      "",
      index === 0
    )}${button("Next", null, "preview", photos[index + 1]?.id, "", index === photos.length - 1)}${button(
      "Save photo",
      "download",
      "savePhoto",
      p.id, "", !d.online
    )}</div>`
  );
  $("modal").dataset.photoId = p.id;
  $("modal").dataset.revision = p.revision;
}
function remoteInput() {
  const device = d.id, generation = d.generation, pairing = d.pairing;
  const unlockModifier = snapshot.unlockModifier || "Alt";
  const unlockKey = snapshot.unlockKey || "X";
  const modifiers = unlockModifier.split("-");
  const shortcut = modifiers.map(modifier => snapshot.platform === "macos"
    ? ({Alt:"Option", Meta:"Command"}[modifier] || modifier)
    : modifier).join(" + ") + " + " + unlockKey;
  const modal = $("modal");
  delete modal.dataset.photoId;
  delete modal.dataset.revision;
  modal.innerHTML = '<div id="remote"></div><button class="remote-close" data-action="close" aria-label="Close">×</button>';
  const controls = remoteControls($("remote"),send,async () => {
    try { await modal.requestPointerLock(); }
    catch { controls.problem("Pointer capture is unavailable in this window."); }
  });

  controls.device(d,shortcut);
  modal.showModal();
  async function send(body) {
    await act("remoteInput",{device,generation,pairing,text:JSON.stringify(body)});
  }
  const report = body => send(body).catch(error => {
    if (document.pointerLockElement === modal) document.exitPointerLock();
    controls.problem(error.message);
  });
  const listeners = new AbortController(), options = {signal:listeners.signal};
  let dx=0, dy=0, timer=0, dragging=false;
  const locked = () => document.pointerLockElement === modal;
  function finishCapture() {
    clearTimeout(timer);
    timer = dx = dy = 0;
    if (dragging) report({singlerelease:true});
    dragging = false;
    report({});
  }
  const release = () => { if (locked()) document.exitPointerLock(); };
  modal.addEventListener("close",()=>{ if (locked()) finishCapture(); release(); listeners.abort(); },{once:true});
  document.addEventListener("pointerlockchange",()=>{
    controls.capture(locked());
    if (!locked()) finishCapture();
  },options);
  document.addEventListener("pointerlockerror",()=>controls.problem("Pointer capture is unavailable in this window."),options);
  window.addEventListener("blur",release,options);
  document.addEventListener("mousemove", e=>{
    if (!locked()) return;
    if ((e.buttons & 1) && !dragging) {
      dragging = true;
      report({singlehold:true});
    }
    dx+=e.movementX; dy+=e.movementY;
    if (!timer) timer=setTimeout(()=>{ if (locked() && (dx || dy)) report({dx,dy}); dx=dy=timer=0; },24);
  },options);
  document.addEventListener("mousedown",e=>{
    if (!locked()) return;
    e.preventDefault();
    if ((e.buttons & 3) === 3) release();
  },options);
  document.addEventListener("mouseup",e=>{
    if (!locked()) return;
    const key=[dragging ? "singlerelease" : "singleclick","middleclick","rightclick"][e.button];
    if (e.button === 0) dragging = false;
    if (key) {e.preventDefault();report({[key]:true});}
  },options);
  modal.addEventListener("contextmenu",e=>e.preventDefault(),options);
  modal.addEventListener("wheel",e=>{if (locked()) { e.preventDefault();report({scroll:true,dx:e.deltaX,dy:e.deltaY}); }},{...options,passive:false});
  const special = {Backspace:1,Tab:2,Enter:12,ArrowLeft:4,ArrowUp:5,ArrowRight:6,ArrowDown:7,PageUp:8,PageDown:9,Home:10,End:11,Delete:13};
  document.addEventListener("keydown",e=>{
    if (!locked()) return;
    e.preventDefault();
    const code = /^(?:Key|Digit|Numpad)([A-Z0-9])$/.exec(e.code)?.[1];
    if (e.key === "Escape" || (
      code === unlockKey && e.altKey === modifiers.includes("Alt") &&
      e.ctrlKey === modifiers.includes("Control") && e.metaKey === modifiers.includes("Meta") &&
      e.shiftKey === modifiers.includes("Shift")
    )) { release(); return; }
    const specialKey = e.code === "NumpadEnter" ? 12 : special[e.key];
    const text = (e.altKey || e.ctrlKey || e.metaKey) && code ? code.toLowerCase() : e.key;
    const key = specialKey ? {specialKey} : text.length === 1 ? {key:text} : null;
    if (key) report({...key,ctrl:e.ctrlKey,alt:e.altKey,shift:e.shiftKey,super:e.metaKey});
  },options);
}
async function uploadFiles(files, phone) {
  const {id: device, generation, pairing} = phone;
  for (const file of Array.from(files)) {
    const query = new URLSearchParams({device, name: file.name, generation, pairing});
    await api("/api/upload?" + query, {method: "POST", body: file});
  }
  await refresh();
}

async function action(name, id, el) {
  const device = d.id;
  const setting = (key, value, extra = {}) => run("setting", { id: key, value, ...extra });
  switch (name) {
    case "testPointer":
      window.ipc.postMessage(JSON.stringify({name})); return;
    case "copyWebLink":
      await navigator.clipboard.writeText(location.origin + "/#" + token);
      toast("Private link copied"); return;
    case "settingsFinder":
      await run("finder",{device:id}); return;
    case "getKdeConnect":
      if (macWorkspace) window.ipc.postMessage(JSON.stringify({name, store: id}));
      return;
    case "checkMacUpdate": {
      if (snapshot.demo) { toast("Open your regular workspace to check for updates."); return; }
      const res=await api("/api/action",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({name:"checkUpdate"})});
      const update=await res.json();
      await refresh();
      if (!update.available) {toast("Nearo is up to date");return;}
      dialog("Nearo " + update.available, "<p>Install this update and relaunch Nearo?</p>", "Install and relaunch",()=>act("installUpdate",{value:update.available}));
      return;
    }
    case "menuBack": case "menuDevices": case "menuMedia":
      showMenuPage({menuBack:"controls",menuDevices:"devices",menuMedia:"media"}[name]); return;
    case "menuWorkspace": case "menuSettings": case "menuQuit": case "menuBrowser":
      menuBridge.postMessage({action:{menuWorkspace:"workspace",menuSettings:"settings",menuQuit:"quit",menuBrowser:"browser"}[name],device}); return;
    case "menuPair": await run("pair",{device:id}); return;
    case "menuClipboard": await run("sendClipboard",{device}); return;
    case "sendFiles":
      if (snapshot.platform) {
        const picker = document.createElement("input");
        const phone = d;
        picker.type = "file"; picker.multiple = true;
        picker.addEventListener("change", async () => {
          try {
            await uploadFiles(picker.files, phone);
          } catch (error) { toast(error.message); }
        }, {once: true});
        picker.click();
      } else { await run("sendFiles", {device}, "Request sent to Nearo"); }
      return;
    case "receiveFolder":
    case "resetFolder":
      if (desktop) await run(name, {device: id});
      else if (window.nearoApp) {
        if (name === "resetFolder") await run("receiveFolder",{device:id,value:""});
        else if (macWorkspace && !snapshot.demo) await run("receiveFolder",{device:id,choose:true});
        else dialog("Receive files in",field("Folder path","folder",snapshot.settings.paired.find(p=>p.id===id)?.receiveFolder || ""), "Save",
          v=>run("receiveFolder",{device:id,value:v.folder.trim()}));
      }
      return;
    case "openBrowser":
      if (window.nearoApp || desktop) await act(name);return;
    case "remoteWindow":
      if (desktop) await act(name);
      else if (macWorkspace) window.ipc.postMessage(JSON.stringify({name,device}));
      else remoteInput();
      return;
    case "back":
      navigate("Overview");
      return;
    case "toggleMacSidebar":
    case "collapse":
    case "sidebar":
      if (compactSidebar.matches) $("sidebar").classList.toggle("open");
      else document.querySelector(".app").classList.toggle("sidebar-collapsed");
      syncSidebar();
      if ($("sidebar").inert && $("sidebar").contains(el)) {
        document.querySelector("#topbar [aria-expanded=false]:not([disabled]):is(.expand-sidebar, [data-action=toggleMacSidebar])")?.focus();
      }
      return;
    case "close":
      $("modal").close();
      return;
    case "settings":
      navigate("Settings");
      return;
    case "deviceSettings":
      state.tab = "Devices";
      navigate("Settings");
      return;
    case "files":
      navigate("Files");
      return;
    case "theme":
      await run("setting", { id: "theme", value: id });
      return;
    case "tab":
      state.tab = id;
      if (desktop) await act("desktopSelection", {id: state.tab.toLowerCase()});
      render();
      return;
    case "more":
      state.limit += 100;
      render();
      return;
    case "contact":
      state.contact = id;
      render();
      return;
    case "thread":
      state.thread = id;
      navigate("Messages");
      return;
    case "album":
      state.album = id;
      state.limit = 100;
      render();
      return;
    case "selectPhoto":
      if (state.selection.has(id)) state.selection.delete(id);
      else state.selection.add(id);
      render();
      return;
    case "preview":
      preview(id);
      return;
    case "saveSelection": {
      let count = 0;
      for (const photo of [...state.selection]) {
        await act("savePhoto", { device, id: photo, value: info.photos?.find(p => p.id === photo)?.revision });
        state.selection.delete(photo);
        count++;
        render();
      }
      toast(count + " photos saved");
      return;
    }
    case "savePhoto":
      await run("savePhoto", { device, id, value: info.photos?.find(p => p.id === id)?.revision }, "Photo saved");
      return;
    case "copy":
      if (desktop) {
        await act("copyText", { text: id });
      } else if (navigator.clipboard) {
        await navigator.clipboard.writeText(id);
      } else {
        const field = document.createElement("textarea");
        field.value = id;
        document.body.append(field);
        field.select();
        const copied = document.execCommand("copy");
        field.remove();
        if (!copied) throw new Error("The browser couldn’t copy this text.");
      }
      toast("Copied");
      return;
    case "newSMS": {
      dialog(
        "New message",
        `<label for="field-number">Name or phone number</label><input id="field-number" name="number" list="recipient-contacts" value="${esc(id)}" required><datalist id="recipient-contacts"></datalist>` +
          field("Message", "text", "", true) +
          ((info.sims || []).length > 1
            ? `<label for="new-sim">SIM</label><select id="new-sim" name="sim">${info.sims
                .map((s) => `<option value="${esc(s.id)}">${esc(s.name)}</option>`)
                .join("")}</select>`
            : ""),
        "Send",
        async (v) => {
          await run(
            "sms",
            { device, addresses: [v.number.trim()], text: v.text, sim: v.sim },
            "Message sent to phone"
          );
        }
      );
      const contacts = $("recipient-contacts");
      const query = new URLSearchParams({ page: "Contacts", device });
      const result = await (await api("/api/state?" + query)).json();
      if (result.device === device && contacts.isConnected) {
        contacts.innerHTML = (result.detail?.contacts || []).flatMap(person =>
          person.numbers.map(number => `<option value="${esc(number)}" label="${esc(person.name)}"></option>`)
        ).join("");
      }
      return;
    }
    case "clipboard":
      dialog("Share clipboard", field("Text to send to " + d.name, "text", "", true), "Send to phone", (v) =>
        run("clipboard", { device, text: v.text }, "Clipboard shared")
      );
      return;
    case "reply":
      dialog("Reply to notification", field("Reply", "text", "", true), "Send", (v) =>
        run("reply", { device, id, text: v.text }, "Reply sent to phone")
      );
      return;
    case "connect":
      dialog(macWorkspace ? "Connect by Address" : "Connect a device", macWorkspace
        ? '<p>Use your phone’s Wi-Fi IP address (Settings › About phone › Status), or its Tailscale address or name to connect from anywhere.</p><input name="text" aria-label="Address" placeholder="192.168.1.45 or phone.tailnet.ts.net" required autofocus>'
        : field("IP address or hostname", "text"), "Connect", (v) =>
        run("connect", { text: v.text.trim() })
      );
      return;
    case "unpair":
      confirmAction("Unpair device?", "You’ll need to pair again to reconnect.", "unpair", {
        device: id || device,
      });
      return;
    case "clear":
      confirmAction(
        "Clear notifications?",
        "Dismiss all dismissible notifications on " + d.name + "?",
        "clear"
      );
      return;
    case "acceptPair":
    case "declinePair": {
      const pair = snapshot.request;
      if (pair?.id === id) await run(name, { id, device: id, text: pair.code, value: pair.fingerprint });
      return;
    }
    case "commandOptions":
      dialog(
        "Command options",
        '<div class="actionrow">' +
          button("Edit", "edit", "editCommand", id) +
          button("Duplicate", "clipboard", "duplicateCommand", id) +
          button("Delete", "trash", "deleteCommand", id) +
          "</div>"
      );
      return;
    case "editCommand": {
      const c = info.commands?.find((c) => c.id === id);
      dialog(
        id ? "Edit command" : "Add command",
        field("Name", "name", c?.name) + field("Shell command", "code", c?.code, true),
        "Save",
        (v) => run("saveCommand", { device, id, text: v.name.trim(), value: v.code.trim() })
      );
      return;
    }
    case "deleteCommand":
      confirmAction("Delete command?", "Remove this command from Nearo?", "deleteCommand", { id });
      return;
    case "duplicateCommand":
      await run(name, { id });
      $("modal").close();
      return;
    case "run":
      await run("run", { id }, "Command requested");
      return;
    case "renameMac":
      dialog(snapshot.platform ? "Name this computer" : "Name this Mac", field("Name", "text", snapshot.settings.mac), "Save", (v) =>
        setting("mac", "", { text: v.text })
      );
      return;
    case "adb":
      dialog(
        "Wireless debugging",
        field("Address", "text", snapshot.settings.paired.find((p) => p.id === id)?.adb),
        "Save",
        (v) => setting("adb", v.text.trim(), { device: id, text: v.text.trim() })
      );
      return;
    case "toggle":
      await setting(id, el.dataset.value, { device: el.dataset.target || device });
      return;
    case "permission":
      await setting(id, "");
      return;
    case "stopWeb":
      dialog(
        "Turn off web access?",
        "<p>You can enable it again in Nearo Settings on this Mac.</p>",
        "Turn off",
        async () => {
          await act("stopWeb");
          disconnected("Web access is off. You can enable it again in Nearo Settings.");
        }
      );
      return;
    default:
      if (
        [
          "ring",
          "ping",
          "sendFiles",
          "lock",
          "pair",
          "discover",
          "refreshPhotos",
          "syncCalls",
          "refreshContacts",
          "refreshMessages",
          "earlier",
          "dismiss",
          "mount",
          "eject",
          "finder",
          "downloads",
          "reveal",
          "playPause",
          "previous",
          "next",
        ].includes(name)
      ) {
        await run(
          name,
          { id },
          ["ring", "ping", "sendFiles", "lock"].includes(name) ? "Request sent to Nearo" : ""
        );
      }
  }
}
document.addEventListener("mousedown", (event) => {
  if (macWorkspace && event.button === 0 && event.target.closest("#topbar") &&
      !event.target.closest("button, input, label")) {
    window.ipc.postMessage(JSON.stringify({name: "windowDrag"}));
  }
});
document.addEventListener("click", async (e) => {
  const credit = e.target.closest("[data-credit]");
  if (credit && window.nearoApp) {
    e.preventDefault();
    try { await act("openCredit",{id:credit.dataset.credit}); } catch(err) { toast(err.message); }
    return;
  }
  const phone = e.target.closest("[data-menu-device]");
  if (phone && !phone.disabled && menuBridge) {
    const id=phone.dataset.menuDevice;
    if (snapshot.devices.some(p=>p.id===id && p.online)) {
      try { await act("selectDevice",{device:id}); } catch(err) { toast(err.message); return; }
    }
    showMenuPage("controls"); navigate("Overview",id); return;
  }
  const el = e.target.closest("[data-action],[data-page],[data-device]");
  if (!el || el.disabled || el.dataset.busy) return;
  if (el.dataset.page) {
    navigate(el.dataset.page);
    return;
  }
  if (el.dataset.device) {
    navigate("Overview", el.dataset.device);
    return;
  }
  el.dataset.busy = "true";
  try {
    await action(el.dataset.action, el.dataset.id || "", el);
  } catch (error) {
    toast(error.message);
  } finally {
    delete el.dataset.busy;
  }
});
document.addEventListener("keydown", (event) => {
  if (event.target.id === "computer-name" && event.key === "Enter" && !event.isComposing) {
    event.preventDefault();
    const input = event.target;
    run("setting",{id:"mac",text:input.value.trim()}).then(() => input.blur()).catch(err => toast(err.message));
    return;
  }
  if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "f" && $("search") && !$("modal").open) {
    event.preventDefault();
    $("search").focus();
    $("search").select();
  }
});
document.addEventListener("input", (e) => {
  if (e.target.id === "search") {
    state.search = e.target.value;
    state.limit = 100;
    render();
  }
  if (e.target.id === "draft") drafts.set(draftKey(), e.target.value);
});
document.addEventListener("change", async (e) => {
  try {
    if (e.target.dataset.pref === "appearance") {
      snapshot.appearance = e.target.value;
      appearance();
    }
    if (e.target.dataset.pref)
      await run("setting", {
        id: e.target.dataset.pref,
        value: e.target.value,
        device: e.target.dataset.target || d.id,
      });
    if (e.target.id === "menu-seek") await run("seek",{text:e.target.value});
    if (e.target.id === "volume") await run("volume", { text: e.target.value });
  } catch (error) {
    toast(error.message);
  }
});
document.addEventListener("submit", async (e) => {
  if (e.target.id !== "sms") return;
  e.preventDefault();
  const form = e.target,
    key = draftKey();
  if (form.dataset.busy) return;
  const values = Object.fromEntries(new FormData(form));
  form.dataset.busy = "true";
  try {
    const thread = info.threads.find((item) => item.id === info.thread);
    await act("sms", { id: thread.id, addresses: thread.addresses, text: values.text, sim: values.sim });
    drafts.delete(key);
    form.reset();
    await refresh();
    toast("Message sent to phone");
  } catch (error) {
    toast(error.message);
  } finally {
    delete form.dataset.busy;
  }
});
$("modal").addEventListener("close", watchImages);
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) refresh();
});
async function poll() {
  if (menuBridge || !document.hidden || !lastView) await refresh();
  setTimeout(poll, 3500);
}
poll();

if (menuBridge) {
  document.addEventListener("keydown", e => { if (e.key !== "Escape") return;
    if (menuPage === "controls") menuBridge.postMessage({action:"hide"});
    else showMenuPage("controls");
  });
}

if (macWorkspace || menuBridge) {
  const canDrop = event => d.online && event.dataTransfer.types.includes("Files") &&
    (menuBridge || (state.page !== "Settings" && event.target.closest("#content") && !$("modal").open));
  document.addEventListener("dragover", event => {
    if (canDrop(event)) event.preventDefault();
  });
  document.addEventListener("drop", async event => {
    if (!canDrop(event)) return;
    event.preventDefault();
    try { await uploadFiles(event.dataTransfer.files, d); }
    catch (error) { toast(error.message); }
  });
}
