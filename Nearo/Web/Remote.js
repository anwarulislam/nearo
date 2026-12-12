"use strict";

// Both the Mac window and the portable dialog use the same controls.
function remoteControls(root, send, lock) {
  root.classList.add("remote-controls");
  root.innerHTML = `
    <header><b>Remote Input</b><span class="remote-device"></span></header>
    <div class="remote-card">
      <div class="remote-symbol">
        <svg viewBox="0 0 32 32" aria-hidden="true"><rect x="7" y="2" width="18" height="28" rx="9"/><path d="M16 7v6"/></svg>
        <svg viewBox="0 0 32 32" aria-hidden="true"><path d="M10 3l18 15-10 1-4 10zM2 11h5m-5 6h6m-4 6h5"/></svg>
      </div>
      <button class="remote-lock"><svg viewBox="0 0 24 24" aria-hidden="true"><rect x="5" y="10" width="14" height="11" rx="3"/><path d="M8 10V7a4 4 0 1 1 8 0v3"/></svg>Lock input</button>
      <strong class="remote-title" hidden></strong>
      <div class="remote-unlock" hidden><kbd></kbd> Unlock input</div>
      <span class="remote-hint"></span>
    </div>
    <div class="remote-composer" hidden>
      <svg viewBox="0 0 24 24" aria-hidden="true"><rect x="1" y="5" width="22" height="14" rx="3"/><path d="M5 9h14M5 12h14" stroke-dasharray="1 3"/><path d="M8 15h8"/></svg>
      <input aria-label="Text to send" placeholder="Text to send">
      <button disabled>↑ Send</button>
    </div>
    <div class="remote-error" role="alert"></div>
    <div class="remote-actions">
      <button data-click="singleclick">Left click</button><button data-click="middleclick">Middle click</button>
      <button data-click="rightclick">Right click</button><button aria-expanded="false">⌃ Text</button>
    </div>`;
  const find = selector => root.querySelector(selector);
  const composer = find(".remote-composer"), input = find("input"), submit = composer.querySelector("button");
  const text = find("[aria-expanded]"), pad = find(".remote-lock"), error = find(".remote-error");
  let locked = false, available = false, phone = {}, shortcut = "";
  function compose(show) {
    composer.hidden = !show;
    text.setAttribute("aria-expanded", String(show));
    text.textContent = show ? "⌄ Text" : "⌃ Text";
    if (show) input.focus();
  }
  function update() {
    root.classList.toggle("locked",locked);
    find(".remote-device").textContent = phone.name || "Device";
    find(".remote-title").textContent = "Controlling " + phone.name;
    find(".remote-title").hidden = find(".remote-unlock").hidden = !locked;
    find("kbd").textContent = shortcut;
    find(".remote-hint").textContent = !phone.online ? "Reconnect your device to resume control." :
      !available ? "Enable remote input on your device in KDE Connect." :
      locked ? "Or click the left and right mouse buttons together." :
      "Use your " + (document.body.classList.contains("remote-window") ? "Mac " : "") + "keyboard and pointer to control this device.";
    pad.hidden = locked || !available;
    root.querySelectorAll(".remote-actions button").forEach(button => button.disabled = locked || !available);
    input.disabled = !available;
    submit.disabled = !available || !input.value;
  }
  pad.onclick = () => { compose(false); error.textContent = ""; lock(); };
  text.onclick = () => compose(composer.hidden);
  for (const click of root.querySelectorAll("[data-click]")) {
    click.onclick = () => send({[click.dataset.click]:true}).catch(err => error.textContent = err.message);
  }
  input.oninput = () => submit.disabled = !input.value || !available;
  input.onkeydown = event => {
    if (event.key === "Enter" && !event.isComposing) submit.click();
  };
  submit.onclick = async () => {
    const value = input.value;
    if (!value || !available || input.readOnly) return;
    input.readOnly = true;
    try {
      await send({key:value});
      input.value = error.textContent = "";
    } catch (err) { error.textContent = err.message; }
    finally { input.readOnly = false; input.focus(); update(); }
  };
  return {
    device(next, keys) { phone = next; available = phone.online && phone.canInput; shortcut = keys; update(); },
    capture(value) { locked = value; update(); },
    problem(message) { error.textContent = message; }
  };
}

if (location.pathname === "/remote") {
  const bridge = window.webkit.messageHandlers.remote;
  const token = location.hash.slice(1);
  history.replaceState(null,"",location.pathname + location.search);
  const device = new URLSearchParams(location.search).get("device");
  const headers = {Authorization:"Bearer " + token, "Content-Type":"application/json"};
  let phone = {}, modifier, key, locked = false;
  const release = () => bridge.postMessage({action:"release"});
  const controls = remoteControls(document.getElementById("remote"), send, () => {
    bridge.postMessage({action:"lock",modifier,key,phone:["phone","tablet"].includes(phone.type)});
  });
  async function send(packet) {
    const body = JSON.stringify({name:"remoteInput",device,generation:phone.generation,pairing:phone.pairing,text:JSON.stringify(packet)});
    const response = await fetch("/api/action",{method:"POST",headers,body,signal:AbortSignal.timeout(3000)});
    if (!response.ok) throw Error("Reconnect your phone to resume control.");
  }
  let queue = Promise.resolve(), movement;
  window.remoteEvent = packet => {
    if ("locked" in packet) {
      locked = packet.locked;
      controls.capture(locked);
      return;
    }
    if (packet.error) { controls.problem(packet.error); return; }
    const move = "dx" in packet && !packet.scroll;
    if (move && movement) {
      movement.dx += packet.dx;
      movement.dy += packet.dy;
      return;
    }
    movement = move ? packet : null;
    const session = phone.generation, pairing = phone.pairing;
    queue = queue.then(async () => {
      if (movement === packet) movement = null;
      if (session === phone.generation && pairing === phone.pairing && phone.online) await send(packet);
    }).catch(err => { release(); controls.problem(err.message); });
  };
  async function refreshRemote() {
    try {
      const response = await fetch("/api/state?" + new URLSearchParams({device,page:"Overview"}),{headers,signal:AbortSignal.timeout(4000)});
      if (!response.ok) throw Error();
      const state = await response.json();
      const next = state.devices.find(item => item.id === device) || {name:phone.name};
      if (locked && (!next.online || !next.canInput || next.generation !== phone.generation || next.pairing !== phone.pairing)) release();
      phone = next;
      if (!locked) { modifier = state.unlockModifier || "Alt"; key = state.unlockKey || "X"; }
      const symbol = {Alt:"⌥",Control:"⌃",Meta:"⌘","Control-Alt":"⌃⌥","Meta-Shift":"⇧⌘"}[modifier];
      controls.device(phone, symbol + " " + key);
      const light = state.appearance === "light" || (state.appearance === "system" && matchMedia("(prefers-color-scheme: light)").matches);
      document.body.classList.toggle("light",light);
      for (const [name,value] of Object.entries(state.themeColors[light ? "light" : "dark"])) {
        document.body.style.setProperty(name,value);
      }
    } catch {
      release();
      phone = {name:phone.name};
      controls.device(phone,"");
    }
    setTimeout(refreshRemote,1000);
  }
  refreshRemote();
}
