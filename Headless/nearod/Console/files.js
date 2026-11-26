"use strict";
const phoneFiles = (() => {
    const el = id => document.getElementById(id);
    const storage = el("storage"), entries = el("entries"), viewer = el("viewer"), large = el("large-photo");
    let device, path = "", files = [], shown = 0, folderRequest, displayRequest, displayURL;
    let observer, queue = [], thumbnailReads = 0;
    const thumbnailURLs = new Set();

    async function read(route, path, signal, thumbnail = false) {
        const query = new URLSearchParams({ device: device.id, path });
        if (thumbnail) query.set("size", "thumbnail");
        const reply = await fetch(route + "?" + query, { headers, signal });
        if (!reply.ok) throw Error((await reply.json()).error);
        return reply;
    }
    function clearPreview() {
        displayRequest?.abort();
        large.removeAttribute("src");
        if (displayURL) URL.revokeObjectURL(displayURL);
        displayURL = null;
    }
    function reset() {
        if (viewer.open) viewer.close();
        clearPreview();
        folderRequest?.abort();
        observer?.disconnect();
        queue = [];
        entries.replaceChildren();
        for (const url of thumbnailURLs) URL.revokeObjectURL(url);
        thumbnailURLs.clear();
        el("more").hidden = true;
    }
    async function preview(file, small) {
        clearPreview();
        displayRequest = new AbortController();
        const { signal } = displayRequest;
        el("photo-name").textContent = file.name;
        el("preview-status").textContent = "Loading preview…";
        const showThumbnail = () => {
            if (!signal.aborted && !displayURL && small.naturalWidth) large.src = small.src;
        };
        showThumbnail();
        if (!small.naturalWidth) small.addEventListener("load", showThumbnail, { once: true, signal });
        large.alt = file.name;
        viewer.showModal();
        try {
            const blob = await (await read("/api/v1/photos/preview", file.path, signal)).blob();
            if (signal.aborted) return;
            displayURL = URL.createObjectURL(blob);
            large.src = displayURL;
            el("preview-status").textContent = "";
        } catch (error) { if (!signal.aborted) el("preview-status").textContent = error.message; }
    }
    function loadThumbnails() {
        while (thumbnailReads < 2 && queue.length) {
            const image = queue.shift();
            const { signal } = folderRequest;
            thumbnailReads++;
            (async () => {
                try {
                    const blob = await (await read("/api/v1/photos/preview", image.dataset.path, signal, true)).blob();
                    if (!signal.aborted && image.isConnected) {
                        const url = URL.createObjectURL(blob);
                        thumbnailURLs.add(url);
                        image.src = url;
                    }
                } catch { /* The filename still opens the display preview. */ }
                finally { thumbnailReads--; loadThumbnails(); }
            })();
        }
    }
    function showMore() {
        for (const file of files.slice(shown, shown + 40)) {
            const row = document.createElement(file.directory || file.photo ? "button" : "div");
            row.className = "entry";
            const kind = document.createElement("small");
            kind.textContent = file.directory ? "Folder" : file.photo ? "Photo" : "File";
            if (file.directory) row.onclick = () => browse(file.path);
            if (file.photo) {
                const image = document.createElement("img");
                image.alt = "";
                image.dataset.path = file.path;
                row.append(image);
                observer.observe(image);
                row.onclick = () => preview(file, image);
            }
            row.append(kind, file.name);
            entries.append(row);
        }
        shown = Math.min(shown + 40, files.length);
        el("more").hidden = shown >= files.length;
    }
    async function browse(next) {
        reset();
        path = next;
        folderRequest = new AbortController();
        const { signal } = folderRequest;
        storage.hidden = false;
        el("location").textContent = path || "Shared storage";
        el("storage-device").textContent = device.name;
        el("up").hidden = !path;
        el("storage-status").textContent = "Reading folder…";
        try {
            const result = await (await read("/api/v1/files", path, signal)).json();
            if (signal.aborted) return;
            files = result; shown = 0;
            el("storage-status").textContent = files.length ? "" : "This folder is empty.";
            observer = new IntersectionObserver(changes => {
                if (signal.aborted) return;
                for (const change of changes) if (change.isIntersecting) {
                    observer.unobserve(change.target);
                    queue.push(change.target);
                }
                loadThumbnails();
            });
            showMore();
        } catch (error) { if (!signal.aborted) el("storage-status").textContent = error.message; }
    }
    el("up").onclick = () => browse(path.split("/").slice(0, -1).join("/"));
    el("more").onclick = showMore;
    el("dismiss").onclick = () => viewer.close();
    viewer.onclose = () => { if (!viewer.open) clearPreview(); };
    return {
        open(peer) { device = peer; browse(""); },
        reconcile(peers) {
            if (device && !peers.some(p => p.id === device.id && p.status === "Connected")) {
                reset(); device = null; storage.hidden = true;
            }
        }
    };
})();
