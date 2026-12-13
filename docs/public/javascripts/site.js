/* Surface preview tabs and copy action on the landing page. */
(() => {
  "use strict";

  function syncTopNav() {
    const path = location.pathname;
    document.querySelectorAll("[data-v2t-nav]").forEach((link) => {
      const key = link.dataset.v2tNav || "";
      const active = Boolean(key) && path.includes("/" + key);
      link.classList.toggle("is-current", active);
      if (active) link.setAttribute("aria-current", "page");
      else link.removeAttribute("aria-current");
    });
  }

  function wire() {
    syncTopNav();
    document.querySelectorAll("[data-v2t-tabs]").forEach((group) => {
      if (group.dataset.wired) return;
      group.dataset.wired = "1";
      const tabs = Array.from(group.querySelectorAll("[data-v2t-tab]"));
      const panels = Array.from(group.querySelectorAll("[data-v2t-panel]"));
      const copyBtn = group.querySelector("[data-v2t-copy]");

      const syncCopy = (activeTab) => {
        if (!copyBtn) return;
        const payload = activeTab.dataset.v2tCopyPayload || "";
        if (!payload) {
          copyBtn.hidden = true;
          return;
        }
        copyBtn.hidden = false;
        copyBtn.dataset.v2tCopy = payload;
        const label = copyBtn.querySelector("[data-v2t-copy-label]");
        if (label) label.textContent = "Copy";
      };

      const activate = (id) => {
        let activeTab = tabs[0];
        tabs.forEach((t) => {
          const on = t.dataset.v2tTab === id;
          t.classList.toggle("is-active", on);
          t.setAttribute("aria-selected", on ? "true" : "false");
          if (on) activeTab = t;
        });
        panels.forEach((p) => {
          p.hidden = p.dataset.v2tPanel !== id;
        });
        syncCopy(activeTab);
      };

      tabs.forEach((btn) => {
        btn.addEventListener("click", () => activate(btn.dataset.v2tTab));
      });

      const initial = tabs.find((t) => t.classList.contains("is-active")) || tabs[0];
      if (initial) syncCopy(initial);
    });

    document.querySelectorAll("[data-v2t-copy]").forEach((btn) => {
      if (btn.dataset.copyWired) return;
      btn.dataset.copyWired = "1";
      btn.addEventListener("click", async () => {
        const text = btn.dataset.v2tCopy || "";
        if (!text) return;
        const label = btn.querySelector("[data-v2t-copy-label]") || btn;
        const orig = label.textContent;
        try {
          await navigator.clipboard.writeText(text);
          label.textContent = "Copied";
          btn.classList.add("is-copied");
          setTimeout(() => {
            label.textContent = orig;
            btn.classList.remove("is-copied");
          }, 1500);
        } catch {}
      });
    });
  }

  if (typeof document$ !== "undefined") {
    document$.subscribe(wire);
  } else if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", wire);
  } else {
    wire();
  }
})();
