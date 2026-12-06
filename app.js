"use strict";

// Renders the catalog from assets.json. All text goes in through textContent and every URL is checked,
// so an entry in the data file can't inject markup or a javascript: link.
(() => {
  const $ = (sel) => document.querySelector(sel);
  const grid = $("#grid");
  const status = $("#status");
  const search = $("#search");
  const formatSelect = $("#format");
  const featureSelect = $("#feature");
  const resetButton = $("#reset");
  const empty = $("#empty");
  const dialog = $("#details");
  const dialogBody = $("#details-body");
  let assets = [];

  const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

  function el(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text != null) node.textContent = text;
    return node;
  }

  /** http(s) only; relative paths resolve against this page. Returns null for anything else. */
  function safeUrl(value) {
    try {
      const url = new URL(value, location.href);
      return url.protocol === "https:" || url.protocol === "http:" ? url.href : null;
    } catch {
      return null;
    }
  }

  function monthLabel(value) {
    const [year, month] = String(value || "").split("-").map(Number);
    return year && month ? `${MONTHS[month - 1]} ${year}` : "";
  }

  function linkButton(link, primary) {
    const href = safeUrl(link.url);
    if (!href) return null;
    const a = el("a", `button sm ${primary ? "primary" : "secondary"}`, link.label);
    a.href = href;
    a.target = "_blank";
    a.rel = "noopener";
    a.setAttribute("aria-label", `${link.label} (opens in a new tab)`);
    return a;
  }

  /** Screenshot when the asset has one; otherwise a cover that shows how the asset runs. */
  function visual(asset, index = 0) {
    const image = asset.images[index];
    if (image) {
      const img = el("img");
      img.src = image.src;
      img.alt = image.alt || "";
      img.loading = "lazy";
      img.decoding = "async";
      return img;
    }
    const cover = el("div", "cover");
    cover.append(el("span", "cover-label", `${asset.format} · how it runs`));
    const flow = el("ol", "flow");
    for (const step of asset.steps) {
      const li = el("li");
      li.append(el("span", null, step));
      flow.append(li);
    }
    cover.append(flow, el("span", "cover-time", asset.time));
    return cover;
  }

  function card(asset) {
    const article = el("article", "card");
    article.dataset.format = asset.format;

    const frame = el("div", "visual");
    frame.append(visual(asset));
    if (asset.images.length > 1) frame.append(el("span", "count", `${asset.images.length} screens`));
    frame.addEventListener("click", () => openDetails(asset));

    const body = el("div", "body");
    const meta = el("div", "meta");
    meta.append(el("span", "pill", asset.format), el("span", null, asset.industry));

    const title = el("h3");
    const titleButton = el("button", null, asset.title);
    titleButton.type = "button";
    titleButton.addEventListener("click", () => openDetails(asset));
    title.append(titleButton);

    const chips = el("div", "chips");
    for (const feature of asset.features.slice(0, 4)) {
      const chip = el("button", "chip", feature);
      chip.type = "button";
      chip.title = `Show assets that use ${feature}`;
      chip.addEventListener("click", () => {
        featureSelect.value = feature;
        render();
      });
      chips.append(chip);
    }
    if (asset.features.length > 4) chips.append(el("span", "chip more", `+${asset.features.length - 4}`));

    const actions = el("div", "actions");
    asset.links.forEach((link, i) => {
      const a = linkButton(link, i === 0);
      if (a) actions.append(a);
    });
    const more = el("button", "link-button details-link", "Details");
    more.type = "button";
    more.addEventListener("click", () => openDetails(asset));
    actions.append(more);

    body.append(meta, title, el("p", "summary", asset.summary), chips, actions);
    article.append(frame, body);
    return article;
  }

  function openDetails(asset) {
    dialogBody.replaceChildren();
    const wrapper = el("div", "details-grid details-body");
    wrapper.dataset.format = asset.format;

    const gallery = el("div", "gallery");
    const main = el("div", "gallery-main");
    const caption = el("p", "gallery-caption");
    const show = (i) => {
      main.replaceChildren(visual(asset, i));
      caption.textContent = asset.images[i]?.alt ?? "";
      thumbs.querySelectorAll("button").forEach((b, n) => b.setAttribute("aria-current", String(n === i)));
    };
    const thumbs = el("div", "thumbs");
    if (asset.images.length > 1) {
      asset.images.forEach((image, i) => {
        const b = el("button");
        b.type = "button";
        b.setAttribute("aria-label", `Screen ${i + 1}: ${image.alt}`);
        const img = el("img");
        img.src = image.src;
        img.alt = "";
        b.append(img);
        b.addEventListener("click", () => show(i));
        thumbs.append(b);
      });
    }
    gallery.append(main, caption, thumbs);

    const text = el("div", "details-text");
    const meta = el("div", "meta");
    meta.append(el("span", "pill", asset.format), el("span", null, asset.industry));
    const heading = el("h2", null, asset.title);
    heading.id = "details-title";

    const facts = el("dl", "facts");
    for (const [label, value] of [["Time", asset.time], ["Updated", monthLabel(asset.updated)]]) {
      if (!value) continue;
      facts.append(el("dt", null, label), el("dd", null, value));
    }

    const chips = el("div", "chips");
    for (const feature of asset.features) chips.append(el("span", "chip", feature));

    const steps = el("ol", "steps-list");
    for (const step of asset.steps) steps.append(el("li", null, step));

    const actions = el("div", "actions");
    asset.links.forEach((link, i) => {
      const a = linkButton(link, i === 0);
      if (a) actions.append(a);
    });

    text.append(meta, heading, el("p", "summary", asset.summary), facts,
      el("h3", null, "Snowflake features"), chips, el("h3", null, "How it runs"), steps, actions);
    wrapper.append(gallery, text);
    dialogBody.append(wrapper);
    show(0);

    history.replaceState(null, "", `#${asset.id}`);
    if (!dialog.open) dialog.showModal();
  }

  function closeDetails() {
    dialog.close();
  }

  dialog.addEventListener("close", () => {
    if (location.hash) history.replaceState(null, "", location.pathname + location.search);
  });
  dialog.addEventListener("click", (e) => {
    if (e.target === dialog) closeDetails();
  });
  $("#details-close").addEventListener("click", closeDetails);

  function matches(asset, query) {
    if (!query) return true;
    const haystack = [asset.title, asset.summary, asset.industry, asset.format, ...asset.features, ...asset.steps]
      .join(" ")
      .toLowerCase();
    return query.split(/\s+/).every((word) => haystack.includes(word));
  }

  function render() {
    const query = search.value.trim().toLowerCase();
    const format = formatSelect.value;
    const feature = featureSelect.value;
    const shown = assets.filter(
      (a) => matches(a, query) && (!format || a.format === format) && (!feature || a.features.includes(feature)),
    );
    grid.replaceChildren(...shown.map(card));
    const filtered = Boolean(query || format || feature);
    resetButton.hidden = !filtered;
    empty.hidden = shown.length > 0;
    status.textContent = filtered
      ? `${shown.length} of ${assets.length} assets match`
      : `${assets.length} assets, newest first`;
  }

  function reset() {
    search.value = "";
    formatSelect.value = "";
    featureSelect.value = "";
    render();
    search.focus();
  }

  function buildFilters() {
    const formats = [...new Set(assets.map((a) => a.format))];
    for (const f of formats) {
      const n = assets.filter((a) => a.format === f).length;
      formatSelect.append(new Option(`${f} (${n})`, f));
    }
    const counts = new Map();
    for (const a of assets) for (const f of a.features) counts.set(f, (counts.get(f) || 0) + 1);
    const features = [...counts].sort((x, y) => y[1] - x[1] || x[0].localeCompare(y[0]));
    for (const [f, n] of features) featureSelect.append(new Option(`${f} (${n})`, f));

    const stats = $("#hero-stats");
    for (const [label, value] of [["Assets", assets.length], ["Formats", formats.length], ["Features", counts.size]]) {
      const item = el("div");
      item.append(el("dt", null, label), el("dd", null, String(value)));
      stats.append(item);
    }
  }

  function valid(entry) {
    return (
      entry && typeof entry.id === "string" && typeof entry.title === "string" && typeof entry.format === "string" &&
      typeof entry.summary === "string" && Array.isArray(entry.features) && Array.isArray(entry.links)
    );
  }

  async function load() {
    try {
      const res = await fetch("assets.json", { cache: "no-cache" });
      if (!res.ok) throw new Error(`assets.json returned ${res.status}`);
      const data = await res.json();
      assets = data.filter(valid).map((a) => ({
        steps: [], images: [], industry: "", time: "", updated: "", ...a,
      }));
      assets.sort((a, b) => String(b.updated).localeCompare(String(a.updated)));
    } catch (e) {
      console.error(e);
      status.hidden = true;
      $("#load-error").hidden = false;
      return;
    }
    buildFilters();
    search.addEventListener("input", render);
    formatSelect.addEventListener("change", render);
    featureSelect.addEventListener("change", render);
    resetButton.addEventListener("click", reset);
    $("#reset-empty").addEventListener("click", reset);
    render();

    const linked = assets.find((a) => `#${a.id}` === location.hash);
    if (linked) openDetails(linked);
  }

  load();
})();
