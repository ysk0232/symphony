(function () {
  var storagePrefix = "symphony.openai.";

  function loadStored(key) {
    try {
      return window.sessionStorage.getItem(storagePrefix + key) || "";
    } catch (_error) {
      return "";
    }
  }

  function loadStoredJson(key) {
    var value = loadStored(key);
    if (!value) return null;

    try {
      return JSON.parse(value);
    } catch (_error) {
      return null;
    }
  }

  function storeValue(key, value) {
    try {
      if (value) {
        window.sessionStorage.setItem(storagePrefix + key, value);
      } else {
        window.sessionStorage.removeItem(storagePrefix + key);
      }
    } catch (_error) {}
  }

  function storeJson(key, value) {
    try {
      if (value) {
        window.sessionStorage.setItem(storagePrefix + key, JSON.stringify(value));
      } else {
        window.sessionStorage.removeItem(storagePrefix + key);
      }
    } catch (_error) {}
  }

  function setStatus(panel, text, className) {
    var status = panel.querySelector("[data-openai-auth-status]");
    if (!status) return;
    status.textContent = text;
    status.classList.remove("openai-auth-status-ok", "openai-auth-status-error");
    if (className) status.classList.add(className);
  }

  function formatProbeError(payload) {
    var error = payload && payload.error ? payload.error : {};
    var parts = [];

    if (error.openai_code === "insufficient_quota") {
      parts.push("OpenAI の利用枠または請求設定で制限されています");
    } else if (error.openai_status === 429) {
      parts.push("OpenAI 側でレート制限されています");
    } else if (error.message) {
      parts.push(error.message);
    } else {
      parts.push("取得に失敗しました");
    }

    if (error.openai_code) parts.push("code: " + error.openai_code);
    if (error.openai_type) parts.push("type: " + error.openai_type);
    if (error.retry_after) parts.push("retry-after: " + error.retry_after);
    if (error.probe_stage) parts.push("stage: " + error.probe_stage);
    if (error.fallback_reason) parts.push(error.fallback_reason);
    if (error.detail && error.detail !== error.message) parts.push(error.detail);

    return parts.join(" / ");
  }

  function integerLike(value) {
    return Number.isInteger(value) || (typeof value === "string" && /^\d+$/.test(value));
  }

  function formatNumber(value) {
    return Number.parseInt(value, 10).toLocaleString("en-US");
  }

  function formatRemaining(bucket) {
    if (!bucket || typeof bucket !== "object") return "n/a";
    if (integerLike(bucket.remaining) && integerLike(bucket.limit)) {
      return formatNumber(bucket.remaining) + " / " + formatNumber(bucket.limit);
    }
    if (integerLike(bucket.remaining)) return formatNumber(bucket.remaining);
    if (typeof bucket.remaining === "string") return bucket.remaining;
    if (integerLike(bucket.limit)) return "limit " + formatNumber(bucket.limit);
    return "n/a";
  }

  function resetDetail(bucket) {
    if (!bucket || typeof bucket !== "object") return "Reset time unavailable.";
    if (!bucket.reset_at) return "Reset time unavailable.";
    return "Resets at " + String(bucket.reset_at) + ".";
  }

  function statusClass(bucket) {
    if (!bucket || !integerLike(bucket.remaining)) return "";
    var remaining = Number.parseInt(bucket.remaining, 10);
    if (remaining <= 0) return "rate-limit-card-danger";
    var percent = remainingPercent(bucket);
    if (percent !== null && percent <= 20) return "rate-limit-card-warning";
    if (remaining <= 5) return "rate-limit-card-warning";
    return "";
  }

  function remainingPercent(bucket) {
    if (!bucket || !integerLike(bucket.remaining) || !integerLike(bucket.limit)) return null;
    var limit = Number.parseInt(bucket.limit, 10);
    if (limit <= 0) return null;
    var remaining = Number.parseInt(bucket.remaining, 10);
    return Math.max(0, Math.min(100, Math.round((remaining * 1000) / limit) / 10));
  }

  function rateLimitEntries(rateLimits) {
    if (!rateLimits || typeof rateLimits !== "object") {
      return [
        {
          label: "OpenAI remaining",
          value: "unavailable",
          detail: "No Codex rate-limit update has been received yet.",
          statusClass: "rate-limit-card-muted"
        }
      ];
    }

    var entries = [
      {
        label: "OpenAI limit",
        value: rateLimits.limit_name || rateLimits.limit_id || "current",
        detail: rateLimits.source || "Latest OpenAI rate-limit snapshot.",
        statusClass: ""
      }
    ];

    if (rateLimits.requests) {
      entries.push({
        label: "Requests remaining",
        value: formatRemaining(rateLimits.requests),
        percent: remainingPercent(rateLimits.requests),
        detail: resetDetail(rateLimits.requests),
        statusClass: statusClass(rateLimits.requests)
      });
    }

    if (rateLimits.tokens) {
      entries.push({
        label: "Tokens remaining",
        value: formatRemaining(rateLimits.tokens),
        percent: remainingPercent(rateLimits.tokens),
        detail: resetDetail(rateLimits.tokens),
        statusClass: statusClass(rateLimits.tokens)
      });
    }

    if (rateLimits.primary) {
      entries.push({
        label: "Primary remaining",
        value: formatRemaining(rateLimits.primary),
        percent: remainingPercent(rateLimits.primary),
        detail: resetDetail(rateLimits.primary),
        statusClass: statusClass(rateLimits.primary)
      });
    }

    if (rateLimits.secondary) {
      entries.push({
        label: "Secondary remaining",
        value: formatRemaining(rateLimits.secondary),
        percent: remainingPercent(rateLimits.secondary),
        detail: resetDetail(rateLimits.secondary),
        statusClass: statusClass(rateLimits.secondary)
      });
    }

    if (entries.length === 1) {
      entries.push({
        label: "Headers",
        value: "not returned",
        detail: "OpenAI responded successfully, but no rate-limit headers were present.",
        statusClass: "rate-limit-card-muted"
      });
    }

    return entries;
  }

  function makeCard(entry) {
    var article = document.createElement("article");
    article.className = ["rate-limit-card", entry.statusClass].filter(Boolean).join(" ");

    var label = document.createElement("p");
    label.className = "rate-limit-label";
    label.textContent = entry.label;

    var value = document.createElement("p");
    value.className = "rate-limit-value numeric";
    value.textContent = entry.value;

    var detail = document.createElement("p");
    detail.className = "rate-limit-detail";
    detail.textContent = entry.detail;

    article.append(label, value);

    if (entry.percent !== null && entry.percent !== undefined) {
      var bar = document.createElement("div");
      bar.className = "rate-limit-bar";
      bar.setAttribute("role", "meter");
      bar.setAttribute("aria-valuemin", "0");
      bar.setAttribute("aria-valuemax", "100");
      bar.setAttribute("aria-valuenow", String(entry.percent));
      bar.setAttribute("aria-label", entry.label + " remaining");

      var fill = document.createElement("span");
      fill.className = "rate-limit-bar-fill";
      fill.style.width = Math.max(0, Math.min(100, entry.percent)) + "%";
      bar.append(fill);

      var percent = document.createElement("p");
      percent.className = "rate-limit-percent numeric";
      percent.textContent = entry.percent + "% remaining";
      article.append(bar, percent);
    }

    article.append(detail);
    return article;
  }

  function renderRateLimits(rateLimits, source) {
    var grid = document.querySelector("[data-rate-limit-grid]") || document.querySelector(".rate-limit-grid");
    if (!grid) return;
    var entries = rateLimitEntries(rateLimits);
    var signature = JSON.stringify(entries);
    if (grid.dataset.rateLimitSignature === signature && grid.dataset.rateLimitSource === source) return;
    grid.dataset.rateLimitSource = source || "state";
    grid.dataset.openaiProbeRateLimits = source === "openai-probe" ? "true" : "false";
    grid.dataset.rateLimitSignature = signature;
    grid.replaceChildren.apply(grid, entries.map(makeCard));

    var codePanel = rateLimitSection() && rateLimitSection().querySelector(".code-panel");
    if (codePanel && source === "openai-probe") {
      codePanel.textContent = JSON.stringify(rateLimits, null, 2);
    }
  }

  function rateLimitSection() {
    return Array.prototype.find.call(document.querySelectorAll(".section-card"), function (section) {
      var title = section.querySelector(".section-title");
      return title && title.textContent.trim() === "Rate limits";
    });
  }

  function ensurePanel() {
    var existingPanel = document.querySelector("[data-openai-auth-panel]");
    if (existingPanel) {
      normalizePanel(existingPanel);
      return;
    }

    var section = rateLimitSection();
    if (!section) return;

    var panel = document.createElement("div");
    panel.id = "openai-auth-panel";
    panel.className = "openai-auth-panel";
    panel.dataset.openaiAuthPanel = "true";
    normalizePanel(panel);

    var codePanel = section.querySelector(".code-panel");
    section.insertBefore(panel, codePanel || null);
  }

  function normalizePanel(panel) {
    if (!panel || panel.dataset.openaiEnvPanel === "true") return;

    panel.dataset.openaiEnvPanel = "true";
    panel.innerHTML =
      '<div class="openai-auth-fields">' +
      '<p class="openai-auth-note">OPENAI_API_KEY はサーバーの .env または環境変数から読み込みます。</p>' +
      "</div>" +
      '<div class="openai-auth-actions">' +
      '<button type="button" data-openai-fetch-rate-limits onclick="window.SymphonyOpenAI&&window.SymphonyOpenAI.fetchRateLimitsFromButton(this)">取得</button>' +
      '<button type="button" class="secondary" data-openai-clear-auth onclick="window.SymphonyOpenAI&&window.SymphonyOpenAI.clearAuthFromButton(this)">表示クリア</button>' +
      '<span class="openai-auth-status" data-openai-auth-status>未取得</span>' +
      "</div>";

    storeValue("apiKey", "");
    storeValue("organization", "");
    storeValue("project", "");
  }

  async function fetchRateLimits(panel) {
    if (panel.dataset.openaiFetching === "true") return;

    panel.dataset.openaiFetching = "true";
    setStatus(panel, "取得中", "");

    try {
      var response = await window.fetch("/api/v1/openai/rate-limit-probe", {
        method: "POST",
        headers: {"content-type": "application/json"},
        body: "{}"
      });
      var payload = await response.json();

      if (!response.ok) {
        setStatus(panel, formatProbeError(payload), "openai-auth-status-error");
        return;
      }

      storeJson("rateLimits", payload.rate_limits);
      renderRateLimits(payload.rate_limits, "openai-probe");
      setStatus(panel, "取得済み", "openai-auth-status-ok");
    } catch (_error) {
      setStatus(panel, "取得に失敗しました", "openai-auth-status-error");
    } finally {
      delete panel.dataset.openaiFetching;
    }
  }

  function bindPanel(panel) {
    if (!panel || panel.dataset.openaiBound === "true") return;
    normalizePanel(panel);
    panel.dataset.openaiBound = "true";
  }

  function panelFromButton(button) {
    return button ? button.closest("[data-openai-auth-panel]") : null;
  }

  function clearPanel(panel) {
    if (!panel) return;
    storeValue("apiKey", "");
    storeValue("organization", "");
    storeValue("project", "");
    storeJson("rateLimits", null);
    setStatus(panel, "クリア済み", "");
  }

  window.SymphonyOpenAI = {
    fetchRateLimitsFromButton: function (button) {
      var panel = panelFromButton(button);
      if (panel) fetchRateLimits(panel);
    },
    clearAuthFromButton: function (button) {
      clearPanel(panelFromButton(button));
    }
  };

  document.addEventListener(
    "pointerdown",
    function (event) {
      var fetchButton = event.target.closest("[data-openai-fetch-rate-limits]");
      if (fetchButton) {
        event.preventDefault();
        window.SymphonyOpenAI.fetchRateLimitsFromButton(fetchButton);
        return;
      }

      var clearButton = event.target.closest("[data-openai-clear-auth]");
      if (clearButton) {
        event.preventDefault();
        window.SymphonyOpenAI.clearAuthFromButton(clearButton);
      }
    },
    true
  );

  document.addEventListener(
    "keydown",
    function (event) {
      if (event.key !== "Enter" && event.key !== " ") return;

      var fetchButton = event.target.closest("[data-openai-fetch-rate-limits]");
      if (fetchButton) {
        event.preventDefault();
        window.SymphonyOpenAI.fetchRateLimitsFromButton(fetchButton);
        return;
      }

      var clearButton = event.target.closest("[data-openai-clear-auth]");
      if (clearButton) {
        event.preventDefault();
        window.SymphonyOpenAI.clearAuthFromButton(clearButton);
      }
    },
    true
  );

  function bindAll() {
    ensurePanel();
    document.querySelectorAll("[data-openai-auth-panel]").forEach(bindPanel);
    var storedRateLimits = loadStoredJson("rateLimits");
    if (storedRateLimits) renderRateLimits(storedRateLimits, "openai-probe");
  }

  window.addEventListener("DOMContentLoaded", bindAll);
  document.addEventListener("phx:update", bindAll);
})();
