(function () {
    "use strict";

    let initialized = false;

    function initDependencyGraph() {
        if (initialized) return;
        const data = window.dependencyGraphData;
        const host = document.querySelector("[data-dependency-graph]");
        if (!data || !host) return;
        initialized = true;

    const NS = "http://www.w3.org/2000/svg";
    const ROOT = 0;
    const PAD = 14;
    const HEADER = 38;
    const NODE_GAP = 20;
    const RANK_GAP = 70;
    const groups = new Map();
    const files = new Map();
    const externals = new Map();
    const initialFiles = new Map();
    const initialExternals = new Map();
    const collapsed = new Set();

    let svg = null;
    let layers = null;
    let view = { x: 0, y: 0, w: 1200, h: 800 };
    let drag = null;
    let panning = null;
    let renderQueued = false;
    let structMode = "auto";
    let lastStructZoom = false;
    let selectedTarget = null;
    const hasDiff = Boolean(data.diff && data.diff.enabled);
    let showRemoved = hasDiff;
    let scopeDepth = Infinity;
    let maxHop = 0;
    const filesByPath = new Map();
    const hopDist = new Map();

    data.groups.forEach(function (group) {
        const entry = Object.assign({}, group, { children: [], directFiles: [] });
        groups.set(group.id, entry);
    });
    data.groups.forEach(function (group) {
        if (group.parent === null || group.parent === undefined) return;
        const parent = groups.get(group.parent);
        if (parent) parent.children.push(groups.get(group.id));
    });
    data.nodes.forEach(function (node) {
        const entry = Object.assign({}, node);
        files.set(node.id, entry);
        filesByPath.set(node.path, entry);
        const group = groups.get(node.group);
        if (group) group.directFiles.push(entry);
        initialFiles.set(node.id, { x: node.x, y: node.y });
    });
    data.externals.forEach(function (node) {
        const entry = Object.assign({}, node);
        externals.set(node.id, entry);
        initialExternals.set(node.id, { x: node.x, y: node.y });
    });

    // Add ghost nodes for removed files referenced by diff so removed imports stay visible.
    if (hasDiff) {
        const removedPaths = new Set();
        (data.diff.removedFiles || []).forEach(function (p) { removedPaths.add(p); });
        (data.diff.removedFileEdges || []).forEach(function (re) {
            if (!filesByPath.has(re.from)) removedPaths.add(re.from);
            if (!filesByPath.has(re.to)) removedPaths.add(re.to);
        });
        let nextGhostId = -1;
        function findGroupForPath(path) {
            let bestId = ROOT;
            let bestLen = -1;
            groups.forEach(function (g) {
                if (g.id === ROOT || !g.path) return;
                const prefix = g.path.endsWith("/") ? g.path : g.path + "/";
                if (path.indexOf(prefix) === 0 && g.path.length > bestLen) {
                    bestId = g.id;
                    bestLen = g.path.length;
                }
            });
            return bestId;
        }
        removedPaths.forEach(function (path) {
            if (filesByPath.has(path)) return;
            const slash = path.lastIndexOf("/");
            const label = slash >= 0 ? path.slice(slash + 1) : path;
            const groupId = findGroupForPath(path);
            const ghost = {
                id: nextGhostId--,
                path: path,
                label: label,
                group: groupId,
                w: Math.max(120, Math.round(label.length * 6.5) + 34),
                h: 30,
                x: 0,
                y: 0,
                diff: "removed",
                isGhost: true,
                functions: 0,
                debt: 0,
                structs: []
            };
            files.set(ghost.id, ghost);
            filesByPath.set(path, ghost);
            initialFiles.set(ghost.id, { x: 0, y: 0 });
            const grp = groups.get(groupId);
            if (grp) grp.directFiles.push(ghost);
        });

        // Compute undirected hop distance from changed files and changed import endpoints.
        const adj = new Map();
        files.forEach(function (f) { adj.set(f.id, []); });
        data.edges.forEach(function (edge) {
            if (adj.has(edge.from) && adj.has(edge.to)) {
                adj.get(edge.from).push(edge.to);
                adj.get(edge.to).push(edge.from);
            }
        });
        (data.diff.removedFileEdges || []).forEach(function (re) {
            const from = filesByPath.get(re.from);
            const to = filesByPath.get(re.to);
            if (from && to && adj.has(from.id) && adj.has(to.id)) {
                adj.get(from.id).push(to.id);
                adj.get(to.id).push(from.id);
            }
        });

        const seeds = new Set();
        files.forEach(function (f) {
            if (f.diff === "added" || f.diff === "modified" || f.diff === "removed") {
                seeds.add(f.id);
            }
        });
        data.edges.forEach(function (edge) {
            if (edge.diff === "added") {
                if (files.has(edge.from)) seeds.add(edge.from);
                if (files.has(edge.to)) seeds.add(edge.to);
            }
        });
        (data.diff.removedFileEdges || []).forEach(function (re) {
            const from = filesByPath.get(re.from);
            const to = filesByPath.get(re.to);
            if (from) seeds.add(from.id);
            if (to) seeds.add(to.id);
        });

        const queue = [];
        seeds.forEach(function (id) {
            hopDist.set(id, 0);
            queue.push(id);
        });
        let qi = 0;
        while (qi < queue.length) {
            const cur = queue[qi++];
            const d = hopDist.get(cur);
            if (d > maxHop) maxHop = d;
            const neighbors = adj.get(cur) || [];
            neighbors.forEach(function (next) {
                if (!hopDist.has(next)) {
                    hopDist.set(next, d + 1);
                    queue.push(next);
                }
            });
        }
        if (seeds.size > 0) {
            scopeDepth = 0;
        }
    }

    function fileInScope(file) {
        if (!file) return false;
        if (file.isGhost && !showRemoved) return false;
        if (!hasDiff || scopeDepth === Infinity) return true;
        const d = hopDist.get(file.id);
        return d !== undefined && d <= scopeDepth;
    }

    function externalInScope(extId) {
        if (!hasDiff || scopeDepth === Infinity) return true;
        for (let i = 0; i < data.externalEdges.length; i += 1) {
            const edge = data.externalEdges[i];
            if (edge.to === extId && fileInScope(files.get(edge.from))) return true;
        }
        return false;
    }

    function groupVisibleFileCount(group) {
        let count = 0;
        group.directFiles.forEach(function (f) {
            if (fileInScope(f)) count += 1;
        });
        group.children.forEach(function (child) {
            count += groupVisibleFileCount(child);
        });
        return count;
    }

    function element(name, attrs) {
        const node = document.createElementNS(NS, name);
        if (attrs) {
            Object.keys(attrs).forEach(function (key) { node.setAttribute(key, attrs[key]); });
        }
        return node;
    }

    function text(content, attrs) {
        const node = element("text", attrs);
        node.textContent = content;
        return node;
    }

    function title(content) {
        const node = element("title");
        node.textContent = content;
        return node;
    }

    function groupOf(file) {
        return groups.get(file.group);
    }

    function ancestors(group) {
        const chain = [];
        let current = group;
        while (current) {
            chain.push(current);
            current = current.parent === null || current.parent === undefined ? null : groups.get(current.parent);
        }
        return chain;
    }

    function hiddenByAncestor(group) {
        let current = group.parent === null || group.parent === undefined ? null : groups.get(group.parent);
        while (current) {
            if (collapsed.has(current.id)) return true;
            current = current.parent === null || current.parent === undefined ? null : groups.get(current.parent);
        }
        return false;
    }

    function collapsedAncestor(group) {
        const chain = ancestors(group);
        let chosen = null;
        chain.forEach(function (entry) {
            if (collapsed.has(entry.id)) chosen = entry.id;
        });
        return chosen;
    }

    function visibleFile(file) {
        if (!fileInScope(file)) return false;
        const group = groupOf(file);
        return !group || collapsedAncestor(group) === null;
    }

    function groupVisible(group) {
        return group.id !== ROOT && groupVisibleFileCount(group) > 0 && !hiddenByAncestor(group);
    }

    function expandedGroups() {
        const out = [];
        groups.forEach(function (group) {
            if (groupVisible(group) && !collapsed.has(group.id)) out.push(group);
        });
        return out;
    }

    function collapsedGroups() {
        const out = [];
        groups.forEach(function (group) {
            if (groupVisible(group) && collapsed.has(group.id)) out.push(group);
        });
        return out;
    }

    function allFiles(group, out) {
        group.directFiles.forEach(function (file) { out.push(file); });
        group.children.forEach(function (child) { allFiles(child, out); });
        return out;
    }

    function groupFiles(group) {
        return allFiles(group, []);
    }

    function updateBounds() {
        const ordered = Array.from(groups.values()).sort(function (a, b) { return b.id - a.id; });
        ordered.forEach(function (group) {
            if (group.id === ROOT) return;
            if (collapsed.has(group.id) && group.collapsedBox) {
                group.bounds = group.collapsedBox;
                return;
            }
            let minX = Infinity;
            let minY = Infinity;
            let maxX = -Infinity;
            let maxY = -Infinity;
            function add(box) {
                if (!box || box.w <= 0 || box.h <= 0) return;
                minX = Math.min(minX, box.x);
                minY = Math.min(minY, box.y);
                maxX = Math.max(maxX, box.x + box.w);
                maxY = Math.max(maxY, box.y + box.h);
            }
            group.directFiles.forEach(function (file) {
                if (fileInScope(file)) add(file);
            });
            group.children.forEach(function (child) {
                if (groupVisibleFileCount(child) > 0 && child.bounds) add(child.bounds);
            });
            if (minX === Infinity) {
                group.bounds = null;
                return;
            }
            group.bounds = {
                x: minX - PAD,
                y: minY - HEADER,
                w: maxX - minX + PAD * 2,
                h: maxY - minY + HEADER + PAD
            };
        });
    }

    function summarySize(group) {
        return {
            w: Math.max(150, group.name.length * 7 + 54),
            h: 50
        };
    }

    function summaryBox(group) {
        if (group.collapsedBox) return group.collapsedBox;
        if (!group.bounds) return null;
        const size = summarySize(group);
        return {
            x: group.bounds.x + (group.bounds.w - size.w) / 2,
            y: group.bounds.y + (group.bounds.h - size.h) / 2,
            w: size.w,
            h: size.h
        };
    }

    function fileBox(file) {
        return { x: file.x, y: file.y, w: file.w, h: file.h };
    }

    function externalBox(node) {
        return { x: node.x, y: node.y, w: node.w, h: node.h };
    }

    function endpoint(file) {
        const group = groupOf(file);
        if (!group) return "f:" + file.id;
        const id = collapsedAncestor(group);
        return id === null ? "f:" + file.id : "g:" + id;
    }

    function endpointBox(key) {
        if (key.indexOf("f:") === 0) {
            const file = files.get(Number(key.slice(2)));
            return file ? fileBox(file) : null;
        }
        if (key.indexOf("g:") === 0) {
            const group = groups.get(Number(key.slice(2)));
            return group ? summaryBox(group) : null;
        }
        const node = externals.get(Number(key.slice(2)));
        return node ? externalBox(node) : null;
    }

    function addEdge(map, from, to, cycle, generated, external, added) {
        if (!from || !to || from === to) return;
        const key = from + "|" + to;
        let edge = map.get(key);
        if (!edge) {
            edge = { from: from, to: to, count: 0, cycle: false, generated: true, external: Boolean(external), added: false };
            map.set(key, edge);
        }
        edge.count += 1;
        if (cycle) edge.cycle = true;
        if (!generated) edge.generated = false;
        if (added) edge.added = true;
    }

    function aggregateEdges() {
        const map = new Map();
        data.edges.forEach(function (edge) {
            const from = files.get(edge.from);
            const to = files.get(edge.to);
            if (!from || !to || !fileInScope(from) || !fileInScope(to)) return;
            addEdge(map, endpoint(from), endpoint(to), edge.cycle, edge.generated, false, edge.diff === "added");
        });
        data.externalEdges.forEach(function (edge) {
            const from = files.get(edge.from);
            if (!from || !fileInScope(from) || !externalInScope(edge.to)) return;
            addEdge(map, endpoint(from), "x:" + edge.to, false, false, true, false);
        });
        return Array.from(map.values());
    }

    function contentBounds() {
        let minX = Infinity;
        let minY = Infinity;
        let maxX = -Infinity;
        let maxY = -Infinity;
        function add(box) {
            if (!box || box.w <= 0 || box.h <= 0) return;
            minX = Math.min(minX, box.x);
            minY = Math.min(minY, box.y);
            maxX = Math.max(maxX, box.x + box.w);
            maxY = Math.max(maxY, box.y + box.h);
        }
        files.forEach(function (file) { if (visibleFile(file)) add(fileBox(file)); });
        collapsedGroups().forEach(function (group) { add(summaryBox(group)); });
        expandedGroups().forEach(function (group) { add(group.bounds); });
        externals.forEach(function (node) { if (externalInScope(node.id)) add(externalBox(node)); });
        if (minX === Infinity) return { x: 0, y: 0, w: 1000, h: 700 };
        return { x: minX, y: minY, w: maxX - minX, h: maxY - minY };
    }

    function screenScale() {
        const rect = host.getBoundingClientRect();
        const cw = rect.width > 0 ? rect.width : 1200;
        const ch = rect.height > 0 ? rect.height : 800;
        return Math.min(cw / Math.max(1, view.w), ch / Math.max(1, view.h));
    }

    function isZoomedForStructs() {
        return screenScale() >= 1.15;
    }

    function shouldShowStructs(file) {
        if (!file.structs || file.structs.length === 0) return false;
        if (structMode === "off") return false;
        if (structMode === "always") return true;
        return isZoomedForStructs();
    }

    function applyView() {
        if (!svg) return;
        svg.setAttribute("viewBox", view.x + " " + view.y + " " + view.w + " " + view.h);
        const zoomed = isZoomedForStructs();
        if (structMode === "auto" && zoomed !== lastStructZoom) {
            lastStructZoom = zoomed;
            scheduleRender();
        }
    }

    function fitAll() {
        const box = contentBounds();
        const rect = host.getBoundingClientRect();
        const pad = 60;
        const cw = rect.width > 0 ? rect.width : 1200;
        const ch = rect.height > 0 ? rect.height : 800;
        const scale = Math.min(cw / Math.max(1, box.w + pad * 2), ch / Math.max(1, box.h + pad * 2));
        view = {
            x: box.x + box.w / 2 - cw / scale / 2,
            y: box.y + box.h / 2 - ch / scale / 2,
            w: cw / scale,
            h: ch / scale
        };
        applyView();
    }

    function fitHeight() {
        const box = contentBounds();
        const rect = host.getBoundingClientRect();
        const pad = 60;
        const cw = rect.width > 0 ? rect.width : 1200;
        const ch = rect.height > 0 ? rect.height : 800;
        const h = Math.max(120, box.h + pad * 2);
        const w = h * (cw / ch);
        view = {
            x: w > box.w + pad * 2 ? box.x + box.w / 2 - w / 2 : box.x - pad,
            y: box.y - pad,
            w: w,
            h: h
        };
        applyView();
    }

    function zoomAt(px, py, factor) {
        const minW = 40;
        const maxW = 40000;
        const w = Math.max(minW, Math.min(maxW, view.w * factor));
        const k = w / view.w;
        view.x = px - (px - view.x) * k;
        view.y = py - (py - view.y) * k;
        view.w = w;
        view.h *= k;
        applyView();
    }

    function clientPoint(event) {
        const rect = host.getBoundingClientRect();
        const scale = Math.min(rect.width / view.w, rect.height / view.h) || 1;
        const ox = (rect.width - view.w * scale) / 2;
        const oy = (rect.height - view.h * scale) / 2;
        return {
            x: view.x + (event.clientX - rect.left - ox) / scale,
            y: view.y + (event.clientY - rect.top - oy) / scale
        };
    }

    function edgePoint(box, toward) {
        const cx = box.x + box.w / 2;
        const cy = box.y + box.h / 2;
        const dx = toward.x - cx;
        const dy = toward.y - cy;
        if (dx === 0 && dy === 0) return { x: cx, y: cy };
        const sx = dx === 0 ? Infinity : (box.w / 2) / Math.abs(dx);
        const sy = dy === 0 ? Infinity : (box.h / 2) / Math.abs(dy);
        const s = Math.min(sx, sy);
        return { x: cx + dx * s, y: cy + dy * s };
    }

    function edgePath(fromBox, toBox) {
        const a = edgePoint(fromBox, { x: toBox.x + toBox.w / 2, y: toBox.y + toBox.h / 2 });
        const b = edgePoint(toBox, { x: fromBox.x + fromBox.w / 2, y: fromBox.y + fromBox.h / 2 });
        const dx = b.x - a.x;
        const dy = b.y - a.y;
        let c1;
        let c2;
        if (Math.abs(dx) >= Math.abs(dy)) {
            c1 = { x: a.x + dx * 0.42, y: a.y };
            c2 = { x: b.x - dx * 0.42, y: b.y };
        } else {
            c1 = { x: a.x, y: a.y + dy * 0.42 };
            c2 = { x: b.x, y: b.y - dy * 0.42 };
        }
        return "M" + a.x + "," + a.y + " C" + c1.x + "," + c1.y + " " + c2.x + "," + c2.y + " " + b.x + "," + b.y;
    }

    function marker(kind) {
        return "url(#dg-arrow-" + kind + ")";
    }

    function installDefs() {
        const defs = element("defs");
        const colors = {
            normal: "#5b6b7c",
            cycle: "#d93025",
            generated: "#8c959f",
            external: "#e37400",
            added: "#1a7f37",
            removed: "#d93025"
        };
        Object.keys(colors).forEach(function (kind) {
            const markerNode = element("marker", {
                id: "dg-arrow-" + kind,
                viewBox: "0 0 10 10",
                refX: "9",
                refY: "5",
                markerWidth: "7",
                markerHeight: "7",
                orient: "auto-start-reverse"
            });
            const path = element("path", { d: "M0,0 L10,5 L0,10 z", fill: colors[kind] });
            markerNode.appendChild(path);
            defs.appendChild(markerNode);
        });
        svg.appendChild(defs);
    }

    function ensureSvg() {
        if (svg) return;
        svg = element("svg", { preserveAspectRatio: "xMidYMid meet" });
        installDefs();
        layers = {
            backgrounds: element("g"),
            edges: element("g"),
            nodes: element("g"),
            headers: element("g")
        };
        svg.appendChild(layers.backgrounds);
        svg.appendChild(layers.edges);
        svg.appendChild(layers.nodes);
        svg.appendChild(layers.headers);
        host.appendChild(svg);
        svg.addEventListener("wheel", onWheel, { passive: false });
        svg.addEventListener("pointerdown", onPointerDown);
        svg.addEventListener("pointermove", onPointerMove);
        svg.addEventListener("pointerup", onPointerUp);
        svg.addEventListener("pointercancel", onPointerUp);
        svg.addEventListener("keydown", onKeyDown);
    }

    function groupStyle(group) {
        if (group.cycle) return { fill: "#fffafa", stroke: "#d93025", dash: null, width: 1.6, text: "#a52714" };
        if (group.generated) return { fill: "#f6f8fa", stroke: "#8c959f", dash: "5 4", width: 1.2, text: "#57606a" };
        return { fill: "#fcfaff", stroke: "#d8c2f5", dash: null, width: 1.2, text: "#5b3a8f" };
    }

    function renderBackgrounds() {
        expandedGroups().forEach(function (group) {
            if (!group.bounds) return;
            const style = groupStyle(group);
            const rect = element("rect", {
                x: group.bounds.x,
                y: group.bounds.y,
                width: group.bounds.w,
                height: group.bounds.h,
                rx: 10,
                fill: style.fill,
                "fill-opacity": "0.55",
                stroke: style.stroke,
                "stroke-width": style.width
            });
            if (style.dash) rect.setAttribute("stroke-dasharray", style.dash);
            layers.backgrounds.appendChild(rect);
        });
    }

    function renderEdges() {
        aggregateEdges().forEach(function (edge) {
            const fromBox = endpointBox(edge.from);
            const toBox = endpointBox(edge.to);
            if (!fromBox || !toBox) return;
            let kind = "normal";
            let dash = null;
            if (edge.external) {
                kind = "external";
                dash = "5 4";
            } else if (edge.cycle) {
                kind = "cycle";
            } else if (edge.added) {
                kind = "added";
            } else if (edge.generated) {
                kind = "generated";
                dash = "4 3";
            }
            let stroke = "#5b6b7c";
            if (kind === "cycle") stroke = "#d93025";
            else if (kind === "added") stroke = "#1a7f37";
            else if (kind === "generated") stroke = "#8c959f";
            else if (kind === "external") stroke = "#e37400";
            const dimmed = hasDiff && !edge.added && kind !== "cycle";
            const path = element("path", {
                d: edgePath(fromBox, toBox),
                fill: "none",
                stroke: stroke,
                "stroke-width": kind === "cycle" || kind === "added" ? "1.9" : "1.1",
                "stroke-opacity": dimmed ? (scopeDepth === 0 ? "0.26" : "0.42") : "0.88",
                "marker-end": marker(kind),
                class: "graph-edge"
            });
            if (dash) path.setAttribute("stroke-dasharray", dash);
            path.appendChild(title(edge.count + (edge.count === 1 ? " import" : " imports")));
            layers.edges.appendChild(path);
            if (edge.count > 1) {
                const a = edgePoint(fromBox, { x: toBox.x + toBox.w / 2, y: toBox.y + toBox.h / 2 });
                const b = edgePoint(toBox, { x: fromBox.x + fromBox.w / 2, y: fromBox.y + fromBox.h / 2 });
                const label = text(String(edge.count), {
                    x: (a.x + b.x) / 2,
                    y: (a.y + b.y) / 2 - 4,
                    "text-anchor": "middle",
                    "font-size": "9",
                    fill: "#57606a",
                    stroke: "#fff",
                    "stroke-width": "3",
                    "paint-order": "stroke"
                });
                layers.edges.appendChild(label);
            }
        });
        if (showRemoved && data.diff && data.diff.removedFileEdges) {
            data.diff.removedFileEdges.forEach(function (re) {
                const from = filesByPath.get(re.from);
                const to = filesByPath.get(re.to);
                if (!from || !to || !fileInScope(from) || !fileInScope(to)) return;
                const fromBox = endpointBox(endpoint(from));
                const toBox = endpointBox(endpoint(to));
                if (!fromBox || !toBox) return;
                const path = element("path", {
                    d: edgePath(fromBox, toBox),
                    fill: "none",
                    stroke: "#d93025",
                    "stroke-width": "1.8",
                    "stroke-dasharray": "4 3",
                    "stroke-opacity": "0.85",
                    "marker-end": marker("removed"),
                    class: "graph-edge"
                });
                path.appendChild(title("Removed import: " + re.from + " -> " + re.to));
                layers.edges.appendChild(path);
            });
        }
    }

    function renderFile(file) {
        if (!visibleFile(file)) return;
        const isSelected = selectedTarget && selectedTarget.kind === "file" && selectedTarget.id === file.id;
        const isChanged = file.diff === "added" || file.diff === "modified" || file.diff === "removed";
        const hop = hopDist.get(file.id);
        const contextFade = hasDiff && !isChanged && hop !== undefined && hop > 0;
        const node = element("g", {
            class: "graph-node graph-file",
            "data-drag-kind": "file",
            "data-drag-id": String(file.id),
            opacity: contextFade ? "0.72" : "1"
        });
        let fill = file.generated ? "#f6f8fa" : file.cycle ? "#fbe9e7" : "#f3e8fd";
        let stroke = file.generated ? "#8c959f" : file.cycle ? "#d93025" : "#8250df";
        let sw = file.cycle ? "1.6" : "1";
        if (file.diff === "added") {
            fill = "#dafbe1";
            stroke = "#1a7f37";
            sw = "1.8";
        } else if (file.diff === "modified") {
            fill = "#fff8c5";
            stroke = "#9a6700";
            sw = "1.5";
        } else if (file.diff === "removed") {
            fill = "#ffebe9";
            stroke = "#d93025";
            sw = "1.6";
        }
        if (isSelected) {
            stroke = "#8250df";
            sw = "2.4";
        }
        const rect = element("rect", {
            x: file.x,
            y: file.y,
            width: file.w,
            height: file.h,
            rx: 6,
            fill: fill,
            stroke: stroke,
            "stroke-width": sw
        });
        if (file.generated || file.diff === "removed") rect.setAttribute("stroke-dasharray", "4 3");
        node.appendChild(rect);
        const prefix = file.diff === "added" ? "+ " : file.diff === "modified" ? "~ " : file.diff === "removed" ? "− " : "";
        node.appendChild(text(prefix + file.label, {
            x: file.x + file.w / 2,
            y: file.y + file.h / 2 + 1,
            "text-anchor": "middle",
            "dominant-baseline": "middle",
            "font-size": "10",
            "font-weight": file.diff && file.diff !== "unchanged" ? "700" : "400",
            fill: "#1f2328"
        }));
        const structCount = file.structs ? file.structs.length : 0;
        node.appendChild(title(file.path + "\n" + file.functions + " functions · " + structCount + " structs · " + file.debt + " min debt\nClick to inspect structs"));

        if (shouldShowStructs(file)) {
            const shown = file.structs.slice(0, 4);
            const rowH = 14;
            const extra = file.structs.length > 4 ? 1 : 0;
            const drawerH = (shown.length + extra) * rowH + 6;
            const drawer = element("rect", {
                x: file.x + 2,
                y: file.y + file.h + 2,
                width: Math.max(file.w - 4, 148),
                height: drawerH,
                rx: 4,
                fill: "#ffffff",
                stroke: "#d8dee4",
                "stroke-width": "0.9"
            });
            node.appendChild(drawer);
            shown.forEach(function (st, idx) {
                const ry = file.y + file.h + 13 + idx * rowH;
                const badge = st.hasDeinit ? "●" : st.hasInit ? "○" : "▪";
                const label = badge + " " + st.name + " (" + st.fields.length + ")";
                const stText = text(label, {
                    x: file.x + 8,
                    y: ry,
                    "font-size": "8.5",
                    "font-family": "ui-monospace,SFMono-Regular,Menlo,monospace",
                    fill: "#1f2328",
                    "data-struct-name": st.name,
                    style: "pointer-events:all;cursor:pointer"
                });
                node.appendChild(stText);
            });
            if (extra) {
                node.appendChild(text("+" + (file.structs.length - 4) + " more structs…", {
                    x: file.x + 8,
                    y: file.y + file.h + 13 + shown.length * rowH,
                    "font-size": "8",
                    fill: "#6a737d"
                }));
            }
        }
        layers.nodes.appendChild(node);
    }

    function renderGroupHeader(group) {
        if (!group.bounds || group.id === ROOT) return;
        const style = groupStyle(group);
        const header = element("g", {
            class: "graph-header",
            "data-drag-kind": "group",
            "data-drag-id": String(group.id),
            tabindex: "0",
            role: "button"
        });
        const hit = element("rect", {
            x: group.bounds.x + 6,
            y: group.bounds.y + 4,
            width: group.bounds.w - 12,
            height: 32,
            fill: "transparent"
        });
        header.appendChild(hit);
        header.appendChild(text(group.name, {
            x: group.bounds.x + 14,
            y: group.bounds.y + 18,
            "font-size": "11.5",
            "font-weight": "700",
            fill: style.text
        }));
        const gStructs = groupStructs(group);
        const visCount = groupVisibleFileCount(group);
        const countText = hasDiff && scopeDepth !== Infinity && visCount !== group.fileCount
            ? visCount + "/" + group.fileCount + " files"
            : visCount + (visCount === 1 ? " file" : " files");
        header.appendChild(text(group.kind + " · " + countText + (gStructs.length ? " · " + gStructs.length + " structs" : ""), {
            x: group.bounds.x + 14,
            y: group.bounds.y + 31,
            "font-size": "9",
            fill: "#6a737d"
        }));
        if (gStructs.length > 0 && group.bounds.w > 130) {
            const btnX = group.bounds.x + group.bounds.w - 78;
            const btnY = group.bounds.y + 9;
            const badge = element("g", {
                "data-inspect-group": String(group.id),
                style: "cursor:pointer"
            });
            badge.appendChild(element("rect", {
                x: btnX,
                y: btnY,
                width: 48,
                height: 18,
                rx: 9,
                fill: "#f3e8fd",
                stroke: "#8250df",
                "stroke-width": "0.9"
            }));
            badge.appendChild(text("Structs", {
                x: btnX + 24,
                y: btnY + 12,
                "text-anchor": "middle",
                "font-size": "9",
                "font-weight": "600",
                fill: "#5b3a8f"
            }));
            header.appendChild(badge);
        }
        header.appendChild(text("−", {
            x: group.bounds.x + group.bounds.w - 18,
            y: group.bounds.y + 20,
            "text-anchor": "middle",
            "font-size": "15",
            fill: style.text
        }));
        header.appendChild(title("Collapse " + group.name));
        layers.headers.appendChild(header);
    }

    function renderCollapsed(group) {
        const box = summaryBox(group);
        if (!box) return;
        const style = groupStyle(group);
        const node = element("g", {
            class: "graph-node graph-group",
            "data-drag-kind": "group",
            "data-drag-id": String(group.id),
            tabindex: "0",
            role: "button"
        });
        const rect = element("rect", {
            x: box.x,
            y: box.y,
            width: box.w,
            height: box.h,
            rx: 8,
            fill: style.fill,
            stroke: style.stroke,
            "stroke-width": style.width
        });
        if (style.dash) rect.setAttribute("stroke-dasharray", style.dash);
        node.appendChild(rect);
        node.appendChild(text(group.name, {
            x: box.x + box.w / 2,
            y: box.y + 19,
            "text-anchor": "middle",
            "font-size": "11",
            "font-weight": "700",
            fill: style.text
        }));
        const visCount = groupVisibleFileCount(group);
        const countText = hasDiff && scopeDepth !== Infinity && visCount !== group.fileCount
            ? visCount + "/" + group.fileCount + " files"
            : visCount + (visCount === 1 ? " file" : " files");
        node.appendChild(text(countText + " · " + group.kind, {
            x: box.x + box.w / 2,
            y: box.y + 35,
            "text-anchor": "middle",
            "font-size": "9",
            fill: "#6a737d"
        }));
        node.appendChild(title("Expand " + group.name));
        layers.nodes.appendChild(node);
    }

    function renderExternal(node) {
        if (!externalInScope(node.id)) return;
        const group = element("g", {
            class: "graph-node graph-external",
            "data-drag-kind": "external",
            "data-drag-id": String(node.id)
        });
        group.appendChild(element("rect", {
            x: node.x,
            y: node.y,
            width: node.w,
            height: node.h,
            rx: 5,
            fill: "#fff3cd",
            stroke: "#e37400",
            "stroke-width": "1",
            "stroke-dasharray": "4 3"
        }));
        group.appendChild(text(node.label, {
            x: node.x + node.w / 2,
            y: node.y + node.h / 2 + 1,
            "text-anchor": "middle",
            "dominant-baseline": "middle",
            "font-size": "9.5",
            fill: "#5c3a00"
        }));
        group.appendChild(title("Unresolved module import: " + node.label));
        layers.nodes.appendChild(group);
    }

    function itemForFile(group, file, fileItems, groupItems) {
        if (file.group === group.id) return fileItems.get(file.id);
        let current = groups.get(file.group);
        while (current && current.parent !== group.id) {
            current = current.parent === null || current.parent === undefined ? null : groups.get(current.parent);
        }
        if (!current) return null;
        return groupItems.get(current.id);
    }

    function buildItemEdges(group, items, fileItems, groupItems, externalItems) {
        const map = new Map();
        function add(from, to, cycle, generated, external) {
            if (from === null || to === null || from === to) return;
            const key = from + "|" + to;
            let edge = map.get(key);
            if (!edge) {
                edge = { from: from, to: to, count: 0, cycle: false, generated: true, external: Boolean(external) };
                map.set(key, edge);
            }
            edge.count += 1;
            if (cycle) edge.cycle = true;
            if (!generated) edge.generated = false;
        }
        data.edges.forEach(function (edge) {
            const fromFile = files.get(edge.from);
            const toFile = files.get(edge.to);
            if (!fromFile || !toFile || !fileInScope(fromFile) || !fileInScope(toFile)) return;
            add(
                itemForFile(group, fromFile, fileItems, groupItems),
                itemForFile(group, toFile, fileItems, groupItems),
                edge.cycle,
                edge.generated,
                false
            );
        });
        if (showRemoved && data.diff && data.diff.removedFileEdges) {
            data.diff.removedFileEdges.forEach(function (re) {
                const fromFile = filesByPath.get(re.from);
                const toFile = filesByPath.get(re.to);
                if (!fromFile || !toFile || !fileInScope(fromFile) || !fileInScope(toFile)) return;
                add(
                    itemForFile(group, fromFile, fileItems, groupItems),
                    itemForFile(group, toFile, fileItems, groupItems),
                    false,
                    false,
                    false
                );
            });
        }
        if (group.id === ROOT) {
            data.externalEdges.forEach(function (edge) {
                const fromFile = files.get(edge.from);
                if (!fromFile || !fileInScope(fromFile) || !externalInScope(edge.to)) return;
                add(
                    itemForFile(group, fromFile, fileItems, groupItems),
                    externalItems.get(edge.to),
                    false,
                    false,
                    true
                );
            });
        }
        return Array.from(map.values());
    }

    function layeredLayout(items, edges) {
        const n = items.length;
        if (n === 0) return;

        const adjacency = Array.from({ length: n }, function () { return []; });
        edges.forEach(function (edge, index) {
            if (edge.from !== edge.to) adjacency[edge.from].push({ to: edge.to, index: index });
        });

        const state = new Array(n).fill(0);
        const feedback = new Set();
        function visit(node) {
            state[node] = 1;
            adjacency[node].forEach(function (link) {
                if (state[link.to] === 0) {
                    visit(link.to);
                } else if (state[link.to] === 1) {
                    feedback.add(link.index);
                }
            });
            state[node] = 2;
        }
        for (let i = 0; i < n; i += 1) {
            if (state[i] === 0) visit(i);
        }

        const forward = edges.filter(function (edge, index) {
            return !feedback.has(index) && edge.from !== edge.to;
        });
        const out = Array.from({ length: n }, function () { return []; });
        const indegree = new Array(n).fill(0);
        forward.forEach(function (edge) {
            out[edge.from].push(edge);
            indegree[edge.to] += 1;
        });

        const queue = [];
        for (let i = 0; i < n; i += 1) {
            if (indegree[i] === 0) queue.push(i);
        }
        const rank = new Array(n).fill(0);
        let head = 0;
        while (head < queue.length) {
            const node = queue[head];
            head += 1;
            out[node].forEach(function (edge) {
                rank[edge.to] = Math.max(rank[edge.to], rank[node] + 1);
                indegree[edge.to] -= 1;
                if (indegree[edge.to] === 0) queue.push(edge.to);
            });
        }

        const maxRank = rank.reduce(function (max, value) { return Math.max(max, value); }, 0);
        const layerNodes = Array.from({ length: maxRank + 1 }, function () { return []; });
        rank.forEach(function (value, node) { layerNodes[value].push(node); });

        const position = new Array(n).fill(0);
        layerNodes.forEach(function (layer) {
            layer.forEach(function (node, index) { position[node] = index; });
        });

        const neighbors = Array.from({ length: n }, function () { return []; });
        edges.forEach(function (edge) {
            if (edge.from === edge.to) return;
            neighbors[edge.from].push({ node: edge.to, weight: Math.max(1, edge.count) });
            neighbors[edge.to].push({ node: edge.from, weight: Math.max(1, edge.count) });
        });

        function reorder(layerIndex, neighborRank) {
            const layer = layerNodes[layerIndex];
            const barycenter = new Map();
            layer.forEach(function (node) {
                let sum = 0;
                let weight = 0;
                neighbors[node].forEach(function (neighbor) {
                    if (rank[neighbor.node] !== neighborRank) return;
                    sum += position[neighbor.node] * neighbor.weight;
                    weight += neighbor.weight;
                });
                barycenter.set(node, weight > 0 ? sum / weight : position[node]);
            });
            layer.sort(function (a, b) {
                const delta = barycenter.get(a) - barycenter.get(b);
                if (delta !== 0) return delta;
                return position[a] - position[b];
            });
            layer.forEach(function (node, index) { position[node] = index; });
        }

        for (let iteration = 0; iteration < 8; iteration += 1) {
            for (let r = 1; r < layerNodes.length; r += 1) reorder(r, r - 1);
            for (let r = layerNodes.length - 2; r >= 0; r -= 1) reorder(r, r + 1);
        }

        const rankWidths = layerNodes.map(function (layer) {
            return layer.reduce(function (max, node) { return Math.max(max, items[node].w); }, 0);
        });
        const rankX = [];
        let x = 0;
        rankWidths.forEach(function (width, r) {
            rankX[r] = x;
            x += width + RANK_GAP;
        });
        const rankHeights = layerNodes.map(function (layer) {
            return layer.reduce(function (sum, node, index) {
                return sum + items[node].h + (index === 0 ? 0 : NODE_GAP);
            }, 0);
        });
        const maxHeight = rankHeights.reduce(function (max, value) { return Math.max(max, value); }, 0);
        layerNodes.forEach(function (layer, r) {
            let y = (maxHeight - rankHeights[r]) / 2;
            layer.forEach(function (node) {
                const item = items[node];
                item.x = rankX[r] + (rankWidths[r] - item.w) / 2;
                item.y = y;
                y += item.h + NODE_GAP;
            });
        });
    }

    function measureGroup(group) {
        if (group.id !== ROOT && collapsed.has(group.id)) {
            const size = summarySize(group);
            group.measuredW = size.w;
            group.measuredH = size.h;
            group.layoutItems = null;
            return;
        }

        const items = [];
        const fileItems = new Map();
        const groupItems = new Map();
        const externalItems = new Map();
        group.directFiles.forEach(function (file) {
            if (!fileInScope(file)) return;
            const index = items.length;
            items.push({ kind: "file", file: file, w: file.w, h: file.h });
            fileItems.set(file.id, index);
        });
        group.children.forEach(function (child) {
            if (groupVisibleFileCount(child) === 0) return;
            measureGroup(child);
            const index = items.length;
            items.push({ kind: "group", group: child, w: child.measuredW, h: child.measuredH });
            groupItems.set(child.id, index);
        });
        if (group.id === ROOT) {
            externals.forEach(function (node) {
                if (!externalInScope(node.id)) return;
                const index = items.length;
                items.push({ kind: "external", node: node, w: node.w, h: node.h });
                externalItems.set(node.id, index);
            });
        }

        const edges = buildItemEdges(group, items, fileItems, groupItems, externalItems);
        layeredLayout(items, edges);

        let maxX = 0;
        let maxY = 0;
        items.forEach(function (item) {
            maxX = Math.max(maxX, item.x + item.w);
            maxY = Math.max(maxY, item.y + item.h);
        });
        group.layoutItems = items;
        group.measuredW = group.id === ROOT ? maxX : maxX + PAD * 2;
        group.measuredH = group.id === ROOT ? maxY : maxY + HEADER + PAD;
    }

    function placeGroup(group, absX, absY) {
        if (group.id !== ROOT && collapsed.has(group.id)) {
            const box = { x: absX, y: absY, w: group.measuredW, h: group.measuredH };
            group.collapsedBox = box;
            group.bounds = box;
            return;
        }

        group.collapsedBox = null;
        if (group.id !== ROOT) {
            group.bounds = { x: absX, y: absY, w: group.measuredW, h: group.measuredH };
        }
        const contentX = group.id === ROOT ? absX : absX + PAD;
        const contentY = group.id === ROOT ? absY : absY + HEADER;
        (group.layoutItems || []).forEach(function (item) {
            if (item.kind === "file") {
                item.file.x = contentX + item.x;
                item.file.y = contentY + item.y;
            } else if (item.kind === "group") {
                placeGroup(item.group, contentX + item.x, contentY + item.y);
            } else if (item.kind === "external") {
                item.node.x = contentX + item.x;
                item.node.y = contentY + item.y;
            }
        });
    }

    function autoLayout(fitAllMode) {
        measureGroup(groups.get(ROOT));
        placeGroup(groups.get(ROOT), 0, 0);
        render();
        if (fitAllMode) {
            fitAll();
        } else {
            fitHeight();
        }
    }

    function render() {
        ensureSvg();
        updateBounds();
        layers.backgrounds.replaceChildren();
        layers.edges.replaceChildren();
        layers.nodes.replaceChildren();
        layers.headers.replaceChildren();
        renderBackgrounds();
        renderEdges();
        files.forEach(renderFile);
        collapsedGroups().forEach(renderCollapsed);
        externals.forEach(renderExternal);
        expandedGroups().forEach(renderGroupHeader);
        applyView();
    }

    function scheduleRender() {
        if (renderQueued) return;
        renderQueued = true;
        requestAnimationFrame(function () {
            renderQueued = false;
            render();
        });
    }

    function toggleGroup(id) {
        if (collapsed.has(id)) {
            collapsed.delete(id);
        } else {
            collapsed.add(id);
        }
        autoLayout(false);
    }

    function allGroups() {
        const out = [];
        groups.forEach(function (group) {
            if (group.id !== ROOT && groupVisibleFileCount(group) > 0) out.push(group);
        });
        return out;
    }

    function resetLayout() {
        files.forEach(function (file) {
            const start = initialFiles.get(file.id);
            file.x = start.x;
            file.y = start.y;
        });
        externals.forEach(function (node) {
            const start = initialExternals.get(node.id);
            node.x = start.x;
            node.y = start.y;
        });
        collapsed.clear();
        groups.forEach(function (group) {
            group.collapsedBox = null;
            group.layoutItems = null;
        });
        render();
        fitHeight();
    }

    function startDrag(target, event) {
        const kind = target.getAttribute("data-drag-kind");
        const id = Number(target.getAttribute("data-drag-id"));
        const point = clientPoint(event);
        const entry = { kind: kind, id: id, sx: point.x, sy: point.y, moved: false, files: [], externals: [] };
        if (kind === "file") {
            const file = files.get(id);
            if (file) entry.files.push({ node: file, x: file.x, y: file.y });
        } else if (kind === "external") {
            const node = externals.get(id);
            if (node) entry.externals.push({ node: node, x: node.x, y: node.y });
        } else if (kind === "group") {
            const group = groups.get(id);
            if (group && collapsed.has(id) && group.collapsedBox) {
                entry.collapsedGroup = group;
                entry.collapsedStart = { x: group.collapsedBox.x, y: group.collapsedBox.y };
            } else if (group) {
                groupFiles(group).forEach(function (file) { entry.files.push({ node: file, x: file.x, y: file.y }); });
            }
        }
        return entry;
    }

    function groupStructs(group) {
        const out = [];
        groupFiles(group).forEach(function (file) {
            (file.structs || []).forEach(function (st) {
                out.push({ file: file, st: st });
            });
        });
        return out;
    }

    function escapeHtml(str) {
        return String(str)
            .replace(/&/g, "&amp;")
            .replace(/</g, "&lt;")
            .replace(/>/g, "&gt;")
            .replace(/"/g, "&quot;");
    }

    function focusBoxInView(box) {
        if (!box || box.w <= 0 || box.h <= 0) return;
        const pad = Math.max(box.w, box.h, 140) * 0.45;
        const rect = host.getBoundingClientRect();
        const cw = rect.width > 0 ? rect.width : 1200;
        const ch = rect.height > 0 ? rect.height : 800;
        const aspect = cw / ch;
        let w = box.w + pad * 2;
        let h = box.h + pad * 2;
        if (w / h < aspect) w = h * aspect;
        else h = w / aspect;
        view = {
            x: box.x + box.w / 2 - w / 2,
            y: box.y + box.h / 2 - h / 2,
            w: w,
            h: h
        };
        applyView();
    }

    function contractPill(change) {
        const map = {
            added: ["green", "+ added"],
            removed: ["red", "− removed"],
            retyped: ["orange", "± retyped"],
            "default": ["purple", "± default"],
            changed: ["orange", "± signature"]
        };
        const entry = map[change] || ["", change];
        return '<span class="pill ' + entry[0] + '">' + entry[1] + '</span>';
    }

    function renderStructCardHtml(file, st, highlightName) {
        const isHi = highlightName && st.name === highlightName;
        const contract = st.contract || null;
        const fieldMarks = {};
        if (contract && contract.fields) {
            contract.fields.forEach(function (f) {
                if (f.change !== "removed") fieldMarks[f.member] = f;
            });
        }
        const contractChanged = contract && (contract.kind !== "modified" || (contract.fields && contract.fields.length) || (contract.methods && contract.methods.length) || contract.init !== "unchanged" || contract.deinit !== "unchanged");
        let html = '<details class="struct-card' + (contractChanged ? ' has-contract' : '') + '" open' + (isHi ? ' style="border-color:#8250df;box-shadow:0 0 0 2px rgba(130,80,223,0.18)"' : '') + ' data-struct-card="' + escapeHtml(st.name) + '">';
        html += '<summary class="struct-card-head"><span class="mono">' + escapeHtml(st.name) + '</span><span>';
        if (contractChanged) {
            html += '<span class="pill purple">' + (contract.kind === "added" ? "+ new struct" : contract.kind === "removed" ? "− removed struct" : "± contract changed") + '</span>';
        }
        if (st.hasInit) html += '<span class="pill green">init</span>';
        if (st.hasDeinit) html += '<span class="pill purple">deinit</span>';
        html += '</span></summary>';
        if (contract) {
            html += '<div class="struct-contract">';
            (contract.fields || []).forEach(function (f) {
                html += '<div class="struct-contract-row">' + contractPill(f.change) + ' <span class="mono">' + escapeHtml(f.member) + '</span> <span class="muted">' + escapeHtml(f.before || "—") + ' → ' + escapeHtml(f.after || "—") + '</span></div>';
            });
            (contract.methods || []).forEach(function (f) {
                html += '<div class="struct-contract-row">' + contractPill(f.change) + ' <span class="mono">' + escapeHtml(f.member) + '</span> <span class="muted">' + escapeHtml(f.before || "—") + ' → ' + escapeHtml(f.after || "—") + '</span></div>';
            });
            if (contract.init !== "unchanged") html += '<div class="struct-contract-row"><span class="pill ' + (contract.init === "added" ? "green" : "red") + '">' + (contract.init === "added" ? "+ init" : "− init") + '</span></div>';
            if (contract.deinit !== "unchanged") html += '<div class="struct-contract-row"><span class="pill ' + (contract.deinit === "added" ? "green" : "red") + '">' + (contract.deinit === "added" ? "+ deinit" : "− deinit") + '</span></div>';
            html += '</div>';
        }
        html += '<div class="struct-fields">';
        if (!st.fields || st.fields.length === 0) {
            html += '<div class="struct-field"><span class="muted">No fields</span></div>';
        } else {
            st.fields.forEach(function (f) {
                const mark = fieldMarks[f.name];
                const markClass = mark ? (mark.change === "added" ? " added" : " changed") : "";
                html += '<div class="struct-field' + markClass + '"><div><span class="struct-field-name mono">' + escapeHtml(f.name) + '</span> <span class="struct-field-type mono">: ' + escapeHtml(f.type) + '</span>' + (mark ? ' ' + contractPill(mark.change) : '') + '</div>';
                html += '<div class="struct-field-meta">';
                if (f.isAllocator) html += '<span class="pill blue">alloc</span>';
                if (f.isIo) html += '<span class="pill orange">io</span>';
                if (f.isPointer) html += '<span class="pill">ptr</span>';
                if (f.isSlice) html += '<span class="pill">slice</span>';
                if (f.reads || f.writes) html += '<span>' + f.reads + 'R/' + f.writes + 'W</span>';
                html += '</div></div>';
            });
        }
        if (contract && contract.fields) {
            contract.fields.forEach(function (f) {
                if (f.change !== "removed") return;
                html += '<div class="struct-field removed"><div><span class="struct-field-name mono">' + escapeHtml(f.member) + '</span> <span class="struct-field-type mono">' + escapeHtml(f.before || "") + '</span></div>';
                html += '<div class="struct-field-meta"><span class="pill red">− removed</span></div></div>';
            });
        }
        html += '</div></details>';
        return html;
    }

    function openInspector(target) {
        const shellEl = host.closest(".graph-shell") || host.parentElement;
        if (!shellEl) return;
        const stage = shellEl.querySelector("[data-graph-stage]");
        const panel = shellEl.querySelector("[data-struct-inspector]");
        if (!panel) return;

        selectedTarget = target;
        let titleText = "";
        let subtitleText = "";
        let items = [];
        let extraBtn = "";
        let focusFn = null;

        if (target.kind === "file") {
            const file = files.get(target.id);
            if (!file) return;
            titleText = file.label;
            subtitleText = file.path + " · " + (file.structs ? file.structs.length : 0) + " structs";
            items = (file.structs || []).map(function (st) { return { file: file, st: st }; });
            const grp = groupOf(file);
            if (grp && grp.id !== ROOT) {
                extraBtn = '<button type="button" class="struct-inspector-close" data-inspector-group="' + grp.id + '">Module: ' + escapeHtml(grp.name) + '</button>';
            }
            focusFn = function () { focusBoxInView(fileBox(file)); };
        } else if (target.kind === "group") {
            const group = groups.get(target.id);
            if (!group) return;
            titleText = group.name;
            items = groupStructs(group);
            subtitleText = group.kind + " · " + group.fileCount + " files · " + items.length + " structs";
            focusFn = function () { if (group.bounds) focusBoxInView(group.bounds); };
        }

        let html = '<div class="struct-inspector-head"><div><h3>' + escapeHtml(titleText) + '</h3><div class="muted" style="font-size:11px">' + escapeHtml(subtitleText) + '</div></div>';
        html += '<div style="display:flex;gap:4px;flex-wrap:wrap">' + extraBtn + '<button type="button" class="struct-inspector-close" data-inspector-focus>Zoom</button><button type="button" class="struct-inspector-close" data-inspector-close>Close</button></div></div>';
        if (items.length === 0) {
            html += '<p class="muted" style="font-size:12px">No structs or containers declared here.</p>';
        } else {
            let lastFileId = null;
            items.forEach(function (entry) {
                if (target.kind === "group" && entry.file.id !== lastFileId) {
                    lastFileId = entry.file.id;
                    html += '<div class="muted mono" style="font-size:11px;margin:8px 0 4px">' + escapeHtml(entry.file.path) + '</div>';
                }
                html += renderStructCardHtml(entry.file, entry.st, target.structName);
            });
        }
        panel.innerHTML = html;
        panel.hidden = false;
        if (stage) stage.classList.add("has-inspector");

        const closeBtn = panel.querySelector("[data-inspector-close]");
        if (closeBtn) closeBtn.addEventListener("click", closeInspector);
        const focusBtn = panel.querySelector("[data-inspector-focus]");
        if (focusBtn && focusFn) focusBtn.addEventListener("click", focusFn);
        const modBtn = panel.querySelector("[data-inspector-group]");
        if (modBtn) {
            modBtn.addEventListener("click", function () {
                openInspector({ kind: "group", id: Number(modBtn.getAttribute("data-inspector-group")) });
            });
        }
        if (target.structName) {
            const cardEl = panel.querySelector('[data-struct-card="' + target.structName.replace(/"/g, '\\"') + '"]');
            if (cardEl) cardEl.scrollIntoView({ block: "nearest" });
        }
        scheduleRender();
    }

    function closeInspector() {
        const shellEl = host.closest(".graph-shell") || host.parentElement;
        if (!shellEl) return;
        const stage = shellEl.querySelector("[data-graph-stage]");
        const panel = shellEl.querySelector("[data-struct-inspector]");
        selectedTarget = null;
        if (panel) panel.hidden = true;
        if (stage) stage.classList.remove("has-inspector");
        scheduleRender();
    }

    function onPointerDown(event) {
        if (event.button !== 0) return;
        const inspectGroup = event.target.closest("[data-inspect-group]");
        if (inspectGroup) {
            event.preventDefault();
            openInspector({ kind: "group", id: Number(inspectGroup.getAttribute("data-inspect-group")) });
            return;
        }
        const target = event.target.closest("[data-drag-kind]");
        if (target) {
            event.preventDefault();
            const structEl = event.target.closest("[data-struct-name]");
            drag = startDrag(target, event);
            if (structEl) drag.structName = structEl.getAttribute("data-struct-name");
            svg.setPointerCapture(event.pointerId);
            return;
        }
        panning = { sx: event.clientX, sy: event.clientY, x: view.x, y: view.y };
        event.preventDefault();
        svg.setPointerCapture(event.pointerId);
    }

    function onPointerMove(event) {
        if (drag) {
            const point = clientPoint(event);
            const dx = point.x - drag.sx;
            const dy = point.y - drag.sy;
            if (!drag.moved && Math.abs(dx) + Math.abs(dy) < 3) return;
            drag.moved = true;
            host.classList.add("dragging");
            drag.files.forEach(function (entry) {
                entry.node.x = entry.x + dx;
                entry.node.y = entry.y + dy;
            });
            drag.externals.forEach(function (entry) {
                entry.node.x = entry.x + dx;
                entry.node.y = entry.y + dy;
            });
            if (drag.collapsedGroup) {
                drag.collapsedGroup.collapsedBox = {
                    x: drag.collapsedStart.x + dx,
                    y: drag.collapsedStart.y + dy,
                    w: drag.collapsedGroup.measuredW,
                    h: drag.collapsedGroup.measuredH
                };
                drag.collapsedGroup.bounds = drag.collapsedGroup.collapsedBox;
            }
            scheduleRender();
            return;
        }
        if (!panning) return;
        const rect = host.getBoundingClientRect();
        const scale = Math.min(rect.width / view.w, rect.height / view.h) || 1;
        view.x = panning.x - (event.clientX - panning.sx) / scale;
        view.y = panning.y - (event.clientY - panning.sy) / scale;
        applyView();
    }

    function onPointerUp(event) {
        if (drag) {
            if (!drag.moved) {
                if (drag.kind === "group") toggleGroup(drag.id);
                else if (drag.kind === "file") openInspector({ kind: "file", id: drag.id, structName: drag.structName || null });
            }
            drag = null;
        }
        panning = null;
        host.classList.remove("dragging");
        try { svg.releasePointerCapture(event.pointerId); } catch (_) {}
    }

    function onKeyDown(event) {
        if (event.key !== "Enter" && event.key !== " ") return;
        const target = event.target.closest("[data-drag-kind='group']");
        if (!target) return;
        event.preventDefault();
        toggleGroup(Number(target.getAttribute("data-drag-id")));
    }

    function onWheel(event) {
        event.preventDefault();
        const point = clientPoint(event);
        zoomAt(point.x, point.y, event.deltaY < 0 ? 0.82 : 1.22);
    }

    function updateScopeUi() {
        const shellEl = host.closest(".graph-shell") || host.parentElement;
        if (!shellEl) return;
        let visFiles = 0;
        let totalFiles = 0;
        files.forEach(function (f) {
            if (f.isGhost && !showRemoved) return;
            totalFiles += 1;
            if (fileInScope(f)) visFiles += 1;
        });
        const labelEl = shellEl.querySelector("[data-graph-scope-label]");
        if (labelEl) {
            if (scopeDepth === Infinity) {
                labelEl.textContent = "All (" + visFiles + "/" + totalFiles + ")";
            } else if (scopeDepth === 0) {
                labelEl.textContent = "Changes only (" + visFiles + "/" + totalFiles + ")";
            } else {
                labelEl.textContent = "+" + scopeDepth + (scopeDepth === 1 ? " hop" : " hops") + " (" + visFiles + "/" + totalFiles + ")";
            }
        }
        const lessBtn = shellEl.querySelector('[data-graph-command="scope-less"]');
        const moreBtn = shellEl.querySelector('[data-graph-command="scope-more"]');
        const allBtn = shellEl.querySelector('[data-graph-command="scope-all"]');
        const remBtn = shellEl.querySelector('[data-graph-command="toggle-removed"]');
        if (lessBtn) lessBtn.disabled = scopeDepth === 0;
        if (moreBtn) moreBtn.disabled = scopeDepth === Infinity;
        if (allBtn) {
            allBtn.classList.toggle("active", scopeDepth === Infinity);
            allBtn.textContent = scopeDepth === Infinity ? "Changes only" : "All";
        }
        if (remBtn) remBtn.classList.toggle("active", showRemoved);
    }

    function countAtDepth(depth) {
        let n = 0;
        files.forEach(function (f) {
            if (f.isGhost && !showRemoved) return;
            if (depth === Infinity) { n += 1; return; }
            const d = hopDist.get(f.id);
            if (d !== undefined && d <= depth) n += 1;
        });
        return n;
    }

    function command(action) {
        if (action === "zoom-in" || action === "zoom-out") {
            const cx = view.x + view.w / 2;
            const cy = view.y + view.h / 2;
            zoomAt(cx, cy, action === "zoom-in" ? 0.72 : 1.38);
        } else if (action === "fit") {
            fitAll();
        } else if (action === "layout") {
            autoLayout(false);
        } else if (action === "reset") {
            resetLayout();
        } else if (action === "collapse") {
            allGroups().forEach(function (group) { collapsed.add(group.id); });
            autoLayout(true);
        } else if (action === "expand") {
            collapsed.clear();
            autoLayout(false);
        } else if (action === "toggle-structs") {
            structMode = structMode === "auto" ? "always" : structMode === "always" ? "off" : "auto";
            const shellEl = host.closest(".graph-shell") || host.parentElement;
            const btn = shellEl ? shellEl.querySelector('[data-graph-command="toggle-structs"]') : null;
            if (btn) {
                btn.textContent = structMode === "auto" ? "Structs: Auto" : structMode === "always" ? "Structs: On" : "Structs: Off";
                btn.classList.toggle("active", structMode === "always");
            }
            scheduleRender();
        } else if (action === "toggle-removed") {
            showRemoved = !showRemoved;
            updateScopeUi();
            autoLayout(true);
        } else if (action === "scope-less") {
            if (scopeDepth === Infinity) {
                const total = countAtDepth(Infinity);
                let next = maxHop;
                while (next > 0 && countAtDepth(next) >= total) next -= 1;
                scopeDepth = next;
            } else if (scopeDepth > 0) {
                scopeDepth -= 1;
            }
            updateScopeUi();
            autoLayout(true);
        } else if (action === "scope-more") {
            if (scopeDepth !== Infinity) {
                const total = countAtDepth(Infinity);
                const next = scopeDepth + 1;
                if (next > maxHop || countAtDepth(next) >= total) {
                    scopeDepth = Infinity;
                } else {
                    scopeDepth = next;
                }
            }
            updateScopeUi();
            autoLayout(true);
        } else if (action === "scope-all") {
            scopeDepth = scopeDepth === Infinity ? 0 : Infinity;
            updateScopeUi();
            autoLayout(true);
        }
    }

    const shell = host.closest(".graph-shell") || host.parentElement;
    if (shell) {
        shell.querySelectorAll("[data-graph-command]").forEach(function (button) {
            button.addEventListener("click", function () {
                command(button.getAttribute("data-graph-command"));
            });
        });
    }

    updateScopeUi();
    autoLayout(hasDiff && scopeDepth !== Infinity);
    }

    window.__zdependsInitGraph = initDependencyGraph;
    if (window.dependencyGraphData && !document.querySelector("[data-dep-views]")) {
        initDependencyGraph();
    }
})();
