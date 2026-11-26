"use strict";
const token = location.hash.slice(1) || sessionStorage.getItem("nearoToken");
if (location.hash) {
    sessionStorage.setItem("nearoToken", token);
    history.replaceState(null, "", location.pathname);
}
const message = document.querySelector("#message");
const headers = { Authorization: "Bearer " + token, "Content-Type": "application/json" };
let previousState;
async function command(action, device, challenge, text) {
    try {
        const response = await fetch("/api/v1/command", {
            method: "POST", headers, body: JSON.stringify({ action, device, challenge, text })
        });
        const result = await response.json();
        if (!response.ok) throw Error(result.error);
        message.textContent = "Submitted.";
        await refresh();
    } catch (error) { message.textContent = error.message; }
}
function button(label, action, device, challenge) {
    const element = document.createElement("button");
    element.textContent = label;
    element.onclick = () => command(action, device, challenge);
    return element;
}
async function refresh() {
    try {
        const response = await fetch("/api/v1/status", { headers });
        const state = await response.json();
        if (!response.ok) throw Error(state.error);
        const revision = JSON.stringify(state);
        if (revision === previousState) return;
        previousState = revision;
        phoneFiles.reconcile(state.devices);
        document.querySelector("#identity").textContent = "Local device " + state.identity;
        const devices = document.querySelector("#devices");
        devices.replaceChildren();
        if (!state.devices.length) devices.textContent = "No known devices.";
        for (const device of state.devices) {
            const row = document.createElement("li");
            row.append(device.name + " · " + device.status + " ");
            if (device.status === "Connected") {
                row.append(button("Ring", "ring", device.id), " ");
                const send = document.createElement("button");
                send.textContent = "Send text";
                send.onclick = () => {
                    const text = prompt("Text to send to " + device.name);
                    if (text) command("clipboard", device.id, undefined, text);
                };
                const browse = document.createElement("button");
                browse.textContent = "Browse files";
                browse.onclick = () => phoneFiles.open(device);
                row.append(send, " ", browse);
            }
            if (device.status === "Nearby" && !state.challenges.some(c => c.device === device.id))
                row.append(button("Pair", "pair", device.id));
            devices.append(row);
        }
        const requests = document.querySelector("#requests");
        requests.replaceChildren();
        document.querySelector("#pairing").hidden = !state.challenges.length;
        for (const request of state.challenges) {
            const row = document.createElement("li");
            row.append(request.device + " · " + request.code + " ");
            if (request.incoming) row.append(button("Accept", "accept", request.device, request.id),
                                               button("Decline", "decline", request.device, request.id));
            else row.append("Waiting for the peer");
            requests.append(row);
        }
    } catch (error) {
        previousState = null;
        phoneFiles.reconcile([]);
        message.textContent = error.message;
    }
}
async function poll() {
    await refresh();
    setTimeout(poll, 1500);
}
poll();
