defmodule SymphonyElixirWeb.DashboardLive do
  @moduledoc """
  Live observability dashboard for Symphony.
  """

  use Phoenix.LiveView, layout: {SymphonyElixirWeb.Layouts, :app}

  alias SymphonyElixirWeb.{Endpoint, ObservabilityPubSub, Presenter}
  @runtime_tick_ms 1_000

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:payload, load_payload())
      |> assign(:now, DateTime.utc_now())

    if connected?(socket) do
      :ok = ObservabilityPubSub.subscribe()
      schedule_runtime_tick()
    end

    {:ok, socket}
  end

  @impl true
  def handle_info(:runtime_tick, socket) do
    schedule_runtime_tick()
    {:noreply, assign(socket, :now, DateTime.utc_now())}
  end

  @impl true
  def handle_info(:observability_updated, socket) do
    {:noreply,
     socket
     |> assign(:payload, load_payload())
     |> assign(:now, DateTime.utc_now())}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <section class="dashboard-shell">
      <header class="hero-card">
        <div class="hero-grid">
          <div>
            <p class="eyebrow">
              Symphony Observability
            </p>
            <h1 class="hero-title">
              Operations Dashboard
            </h1>
            <p class="hero-copy">
              Current state, retry pressure, token usage, and orchestration health for the active Symphony runtime.
            </p>
          </div>

          <div class="status-stack">
            <span class="status-badge status-badge-live">
              <span class="status-badge-dot"></span>
              Live
            </span>
            <span class="status-badge status-badge-offline">
              <span class="status-badge-dot"></span>
              Offline
            </span>
          </div>
        </div>
      </header>

      <%= if @payload[:error] do %>
        <section class="error-card">
          <h2 class="error-title">
            Snapshot unavailable
          </h2>
          <p class="error-copy">
            <strong><%= @payload.error.code %>:</strong> <%= @payload.error.message %>
          </p>
        </section>
      <% else %>
        <section class="metric-grid">
          <article class="metric-card">
            <p class="metric-label">Running</p>
            <p class="metric-value numeric"><%= @payload.counts.running %></p>
            <p class="metric-detail">Active issue sessions in the current runtime.</p>
          </article>

          <article class="metric-card">
            <p class="metric-label">Retrying</p>
            <p class="metric-value numeric"><%= @payload.counts.retrying %></p>
            <p class="metric-detail">Issues waiting for the next retry window.</p>
          </article>

          <article class="metric-card">
            <p class="metric-label">Total tokens</p>
            <p class="metric-value numeric"><%= format_int(@payload.codex_totals.total_tokens) %></p>
            <p class="metric-detail numeric">
              In <%= format_int(@payload.codex_totals.input_tokens) %> / Out <%= format_int(@payload.codex_totals.output_tokens) %>
            </p>
          </article>

          <article class="metric-card">
            <p class="metric-label">Runtime</p>
            <p class="metric-value numeric"><%= format_runtime_seconds(total_runtime_seconds(@payload, @now)) %></p>
            <p class="metric-detail">Total Codex runtime across completed and active sessions.</p>
          </article>
        </section>

        <section class="section-card">
          <div class="section-header">
            <div>
              <h2 class="section-title">Rate limits</h2>
              <p class="section-copy">OpenAI remaining rate-limit snapshot from the latest Codex update.</p>
            </div>
          </div>

          <div id="rate-limit-grid" class="rate-limit-grid" data-rate-limit-grid phx-update="ignore">
            <article :for={entry <- rate_limit_summary(@payload.rate_limits)} class={["rate-limit-card", entry.status_class]}>
              <p class="rate-limit-label"><%= entry.label %></p>
              <p class="rate-limit-value numeric"><%= entry.value %></p>
              <%= if entry.percent do %>
                <div
                  class="rate-limit-bar"
                  role="meter"
                  aria-valuemin="0"
                  aria-valuemax="100"
                  aria-valuenow={entry.percent}
                  aria-label={"#{entry.label} remaining"}
                >
                  <span class="rate-limit-bar-fill" style={"width: #{entry.percent}%"}></span>
                </div>
                <p class="rate-limit-percent numeric"><%= entry.percent %>% remaining</p>
              <% end %>
              <p class="rate-limit-detail"><%= entry.detail %></p>
            </article>
          </div>

          <div
            id="openai-auth-panel"
            class="openai-auth-panel"
            data-openai-auth-panel
            phx-update="ignore"
          >
            <div class="openai-auth-fields">
              <p class="openai-auth-note">
                OPENAI_API_KEY はサーバーの .env または環境変数から読み込みます。
              </p>
            </div>
            <div class="openai-auth-actions">
              <button
                type="button"
                data-openai-fetch-rate-limits
                onclick="window.SymphonyOpenAI&&window.SymphonyOpenAI.fetchRateLimitsFromButton(this)"
              >
                取得
              </button>
              <button
                type="button"
                class="secondary"
                data-openai-clear-auth
                onclick="window.SymphonyOpenAI&&window.SymphonyOpenAI.clearAuthFromButton(this)"
              >
                表示クリア
              </button>
              <span class="openai-auth-status" data-openai-auth-status>未取得</span>
            </div>
          </div>

          <pre class="code-panel"><%= pretty_value(@payload.rate_limits) %></pre>
        </section>

        <section class="section-card">
          <div class="section-header">
            <div>
              <h2 class="section-title">Running sessions</h2>
              <p class="section-copy">Active issues, last known agent activity, and token usage.</p>
            </div>
          </div>

          <%= if @payload.running == [] do %>
            <p class="empty-state">No active sessions.</p>
          <% else %>
            <div class="table-wrap">
              <table class="data-table data-table-running">
                <colgroup>
                  <col style="width: 12rem;" />
                  <col style="width: 18rem;" />
                  <col style="width: 8rem;" />
                  <col style="width: 7.5rem;" />
                  <col style="width: 8.5rem;" />
                  <col />
                  <col style="width: 10rem;" />
                </colgroup>
                <thead>
                  <tr>
                    <th>Issue</th>
                    <th>Title</th>
                    <th>State</th>
                    <th>Session</th>
                    <th>Runtime / turns</th>
                    <th>Codex update</th>
                    <th>Tokens</th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={entry <- @payload.running}>
                    <td>
                      <div class="issue-stack">
                        <span class="issue-id"><%= entry.issue_identifier %></span>
                        <a class="issue-link" href={"/api/v1/#{entry.issue_identifier}"}>JSON details</a>
                      </div>
                    </td>
                    <td>
                      <span class="issue-title" title={entry.issue_title || "n/a"}>
                        <%= entry.issue_title || "n/a" %>
                      </span>
                    </td>
                    <td>
                      <span class={state_badge_class(entry.state)}>
                        <%= entry.state %>
                      </span>
                    </td>
                    <td>
                      <div class="session-stack">
                        <%= if entry.session_id do %>
                          <button
                            type="button"
                            class="subtle-button"
                            data-label="Copy ID"
                            data-copy={entry.session_id}
                            onclick="navigator.clipboard.writeText(this.dataset.copy); this.textContent = 'Copied'; clearTimeout(this._copyTimer); this._copyTimer = setTimeout(() => { this.textContent = this.dataset.label }, 1200);"
                          >
                            Copy ID
                          </button>
                        <% else %>
                          <span class="muted">n/a</span>
                        <% end %>
                      </div>
                    </td>
                    <td class="numeric"><%= format_runtime_and_turns(entry.started_at, entry.turn_count, @now) %></td>
                    <td>
                      <div class="detail-stack">
                        <span
                          class="event-text"
                          title={entry.last_message || to_string(entry.last_event || "n/a")}
                        ><%= entry.last_message || to_string(entry.last_event || "n/a") %></span>
                        <span class="muted event-meta">
                          <%= entry.last_event || "n/a" %>
                          <%= if entry.last_event_at do %>
                            · <span class="mono numeric"><%= entry.last_event_at %></span>
                          <% end %>
                        </span>
                      </div>
                    </td>
                    <td>
                      <div class="token-stack numeric">
                        <span>Total: <%= format_int(entry.tokens.total_tokens) %></span>
                        <span class="muted">In <%= format_int(entry.tokens.input_tokens) %> / Out <%= format_int(entry.tokens.output_tokens) %></span>
                      </div>
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          <% end %>
        </section>

        <section class="section-card">
          <div class="section-header">
            <div>
              <h2 class="section-title">Retry queue</h2>
              <p class="section-copy">Issues waiting for the next retry window.</p>
            </div>
          </div>

          <%= if @payload.retrying == [] do %>
            <p class="empty-state">No issues are currently backing off.</p>
          <% else %>
            <div class="table-wrap">
              <table class="data-table" style="min-width: 680px;">
                <thead>
                  <tr>
                    <th>Issue</th>
                    <th>Attempt</th>
                    <th>Due at</th>
                    <th>Error</th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={entry <- @payload.retrying}>
                    <td>
                      <div class="issue-stack">
                        <span class="issue-id"><%= entry.issue_identifier %></span>
                        <a class="issue-link" href={"/api/v1/#{entry.issue_identifier}"}>JSON details</a>
                      </div>
                    </td>
                    <td><%= entry.attempt %></td>
                    <td class="mono"><%= entry.due_at || "n/a" %></td>
                    <td><%= entry.error || "n/a" %></td>
                  </tr>
                </tbody>
              </table>
            </div>
          <% end %>
        </section>
      <% end %>
    </section>
    """
  end

  defp load_payload do
    Presenter.state_payload(orchestrator(), snapshot_timeout_ms())
  end

  defp orchestrator do
    Endpoint.config(:orchestrator) || SymphonyElixir.Orchestrator
  end

  defp snapshot_timeout_ms do
    Endpoint.config(:snapshot_timeout_ms) || 15_000
  end

  defp completed_runtime_seconds(payload) do
    payload.codex_totals.seconds_running || 0
  end

  defp total_runtime_seconds(payload, now) do
    completed_runtime_seconds(payload) +
      Enum.reduce(payload.running, 0, fn entry, total ->
        total + runtime_seconds_from_started_at(entry.started_at, now)
      end)
  end

  defp format_runtime_and_turns(started_at, turn_count, now)
       when is_integer(turn_count) and turn_count > 0 do
    "#{format_runtime_seconds(runtime_seconds_from_started_at(started_at, now))} / #{turn_count}"
  end

  defp format_runtime_and_turns(started_at, _turn_count, now),
    do: format_runtime_seconds(runtime_seconds_from_started_at(started_at, now))

  defp format_runtime_seconds(seconds) when is_number(seconds) do
    whole_seconds = max(trunc(seconds), 0)
    mins = div(whole_seconds, 60)
    secs = rem(whole_seconds, 60)
    "#{mins}m #{secs}s"
  end

  defp runtime_seconds_from_started_at(%DateTime{} = started_at, %DateTime{} = now) do
    DateTime.diff(now, started_at, :second)
  end

  defp runtime_seconds_from_started_at(started_at, %DateTime{} = now)
       when is_binary(started_at) do
    case DateTime.from_iso8601(started_at) do
      {:ok, parsed, _offset} -> runtime_seconds_from_started_at(parsed, now)
      _ -> 0
    end
  end

  defp runtime_seconds_from_started_at(_started_at, _now), do: 0

  defp format_int(value) when is_integer(value) do
    value
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/.{3}(?=.)/, "\\0,")
    |> String.reverse()
  end

  defp format_int(_value), do: "n/a"

  defp rate_limit_summary(nil) do
    [
      %{
        label: "OpenAI remaining",
        value: "unavailable",
        percent: nil,
        detail: "No Codex rate-limit update has been received yet.",
        status_class: "rate-limit-card-muted"
      }
    ]
  end

  defp rate_limit_summary(rate_limits) when is_map(rate_limits) do
    [
      %{
        label: "OpenAI limit",
        value: map_value(rate_limits, ["limit_id", :limit_id, "limit_name", :limit_name]) || "current",
        detail: "Latest upstream bucket reported by Codex.",
        percent: nil,
        status_class: nil
      },
      rate_limit_bucket_summary(
        "Requests remaining",
        map_value(rate_limits, ["requests", :requests])
      ),
      rate_limit_bucket_summary(
        "Tokens remaining",
        map_value(rate_limits, ["tokens", :tokens])
      ),
      rate_limit_bucket_summary(
        "Primary remaining",
        map_value(rate_limits, ["primary", :primary])
      ),
      rate_limit_bucket_summary(
        "Secondary remaining",
        map_value(rate_limits, ["secondary", :secondary])
      ),
      rate_limit_credits_summary(map_value(rate_limits, ["credits", :credits]))
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp rate_limit_summary(_rate_limits), do: rate_limit_summary(nil)

  defp rate_limit_bucket_summary(_label, nil), do: nil

  defp rate_limit_bucket_summary(label, bucket) when is_map(bucket) do
    remaining = map_value(bucket, ["remaining", :remaining])
    limit = map_value(bucket, ["limit", :limit])

    reset =
      map_value(bucket, [
        "reset_in_seconds",
        :reset_in_seconds,
        "resetInSeconds",
        :resetInSeconds,
        "reset_at",
        :reset_at,
        "resetAt",
        :resetAt
      ])

    %{
      label: label,
      value: format_rate_limit_remaining(remaining, limit),
      percent: rate_limit_percent(remaining, limit),
      detail: format_rate_limit_reset(reset),
      status_class: rate_limit_status_class(remaining)
    }
  end

  defp rate_limit_bucket_summary(label, bucket) do
    %{
      label: label,
      value: to_string(bucket),
      percent: nil,
      detail: "Raw rate-limit bucket.",
      status_class: nil
    }
  end

  defp rate_limit_credits_summary(nil), do: nil

  defp rate_limit_credits_summary(credits) when is_map(credits) do
    unlimited = map_value(credits, ["unlimited", :unlimited]) == true
    balance = map_value(credits, ["balance", :balance, "remaining", :remaining])

    %{
      label: "Credits",
      value: format_credits(unlimited, balance),
      percent: nil,
      detail: "Credit availability reported by Codex.",
      status_class: nil
    }
  end

  defp rate_limit_credits_summary(credits) do
    %{
      label: "Credits",
      value: to_string(credits),
      percent: nil,
      detail: "Raw credit bucket.",
      status_class: nil
    }
  end

  defp format_rate_limit_remaining(remaining, limit) do
    cond do
      integer_like?(remaining) and integer_like?(limit) ->
        "#{format_number(remaining)} / #{format_number(limit)}"

      integer_like?(remaining) ->
        format_number(remaining)

      is_binary(remaining) ->
        remaining

      integer_like?(limit) ->
        "limit #{format_number(limit)}"

      true ->
        "n/a"
    end
  end

  defp format_rate_limit_reset(nil), do: "Reset time unavailable."

  defp format_rate_limit_reset(reset) when is_integer(reset),
    do: "Resets in #{format_number(reset)}s."

  defp format_rate_limit_reset(reset) when is_binary(reset), do: "Resets at #{reset}."
  defp format_rate_limit_reset(reset), do: "Reset #{to_string(reset)}."

  defp rate_limit_status_class(remaining) do
    cond do
      integer_like?(remaining) and to_integer(remaining) <= 0 -> "rate-limit-card-danger"
      integer_like?(remaining) and to_integer(remaining) <= 5 -> "rate-limit-card-warning"
      true -> nil
    end
  end

  defp rate_limit_percent(remaining, limit) do
    if integer_like?(remaining) and integer_like?(limit) and to_integer(limit) > 0 do
      remaining
      |> to_integer()
      |> then(&Float.round(&1 * 100 / to_integer(limit), 1))
      |> min(100.0)
      |> max(0.0)
    end
  end

  defp format_credits(true, _balance), do: "unlimited"
  defp format_credits(_unlimited, balance) when is_number(balance), do: to_string(balance)
  defp format_credits(_unlimited, balance) when is_binary(balance), do: balance
  defp format_credits(_unlimited, _balance), do: "n/a"

  defp map_value(map, keys) when is_map(map) and is_list(keys) do
    Enum.find_value(keys, fn key -> Map.get(map, key) end)
  end

  defp integer_like?(value) when is_integer(value), do: true
  defp integer_like?(value) when is_binary(value), do: Regex.match?(~r/^\d+$/, value)
  defp integer_like?(_value), do: false

  defp to_integer(value) when is_integer(value), do: value
  defp to_integer(value) when is_binary(value), do: String.to_integer(value)

  defp format_number(value) when is_integer(value), do: format_int(value)

  defp format_number(value) when is_binary(value),
    do: value |> String.to_integer() |> format_int()

  defp state_badge_class(state) do
    base = "state-badge"
    normalized = state |> to_string() |> String.downcase()

    cond do
      String.contains?(normalized, ["progress", "running", "active"]) ->
        "#{base} state-badge-active"

      String.contains?(normalized, ["blocked", "error", "failed"]) ->
        "#{base} state-badge-danger"

      String.contains?(normalized, ["todo", "queued", "pending", "retry"]) ->
        "#{base} state-badge-warning"

      true ->
        base
    end
  end

  defp schedule_runtime_tick do
    Process.send_after(self(), :runtime_tick, @runtime_tick_ms)
  end

  defp pretty_value(nil), do: "n/a"
  defp pretty_value(value), do: inspect(value, pretty: true, limit: :infinity)
end
