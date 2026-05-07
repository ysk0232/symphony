defmodule SymphonyElixirWeb.ObservabilityApiController do
  @moduledoc """
  JSON API for Symphony observability data.
  """

  use Phoenix.Controller, formats: [:json]

  alias Plug.Conn
  alias SymphonyElixir.OpenAI.Credentials
  alias SymphonyElixir.OpenAI.RateLimitProbe
  alias SymphonyElixirWeb.{Endpoint, Presenter}

  @spec state(Conn.t(), map()) :: Conn.t()
  def state(conn, _params) do
    json(conn, Presenter.state_payload(orchestrator(), snapshot_timeout_ms()))
  end

  @spec issue(Conn.t(), map()) :: Conn.t()
  def issue(conn, %{"issue_identifier" => issue_identifier}) do
    case Presenter.issue_payload(issue_identifier, orchestrator(), snapshot_timeout_ms()) do
      {:ok, payload} ->
        json(conn, payload)

      {:error, :issue_not_found} ->
        error_response(conn, 404, "issue_not_found", "Issue not found")
    end
  end

  @spec refresh(Conn.t(), map()) :: Conn.t()
  def refresh(conn, _params) do
    case Presenter.refresh_payload(orchestrator()) do
      {:ok, payload} ->
        conn
        |> put_status(202)
        |> json(payload)

      {:error, :unavailable} ->
        error_response(conn, 503, "orchestrator_unavailable", "Orchestrator is unavailable")
    end
  end

  @spec openai_rate_limit_probe(Conn.t(), map()) :: Conn.t()
  def openai_rate_limit_probe(conn, params) do
    probe_params = openai_probe_params(params)

    case RateLimitProbe.probe(probe_params, base_url: openai_base_url(probe_params)) do
      {:ok, payload} ->
        json(conn, %{rate_limits: payload})

      {:error, {:missing_required, "api_key"}} ->
        error_response(conn, 400, "missing_api_key", "Set OPENAI_API_KEY in .env or the process environment")

      {:error, {:openai_error, status, details}} ->
        conn
        |> put_status(openai_error_status(status))
        |> json(%{
          error:
            %{
              code: "openai_request_failed",
              message: openai_error_message(status),
              openai_status: status
            }
            |> Map.merge(details)
        })

      {:error, {:request_failed, message}} ->
        error_response(conn, 502, "openai_request_failed", message)
    end
  end

  @spec method_not_allowed(Conn.t(), map()) :: Conn.t()
  def method_not_allowed(conn, _params) do
    error_response(conn, 405, "method_not_allowed", "Method not allowed")
  end

  @spec not_found(Conn.t(), map()) :: Conn.t()
  def not_found(conn, _params) do
    error_response(conn, 404, "not_found", "Route not found")
  end

  defp error_response(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{error: %{code: code, message: message}})
  end

  defp orchestrator do
    Endpoint.config(:orchestrator) || SymphonyElixir.Orchestrator
  end

  defp snapshot_timeout_ms do
    Endpoint.config(:snapshot_timeout_ms) || 15_000
  end

  defp openai_probe_params(params) do
    env_params = Credentials.from_environment(env_paths: openai_env_paths())

    env_params
    |> maybe_put_request_value("organization", params)
    |> maybe_put_request_value("project", params)
  end

  defp maybe_put_request_value(params, key, request_params) do
    case optional_string(request_params, key) do
      nil -> params
      value -> Map.put(params, key, value)
    end
  end

  defp optional_string(params, key) do
    value = Map.get(params, key) || Map.get(params, String.to_atom(key))

    if is_binary(value) do
      value = String.trim(value)
      if value == "", do: nil, else: value
    end
  end

  defp openai_env_paths do
    Endpoint.config(:openai_env_paths) || Endpoint.config(:openai_env_path) || Credentials.default_env_paths()
  end

  defp openai_base_url(probe_params) do
    (Endpoint.config(:openai_base_url) || Map.get(probe_params, "base_url") || "https://api.openai.com")
    |> String.trim_trailing("/")
  end

  defp openai_error_status(status) when status in 400..499, do: status
  defp openai_error_status(_status), do: 502

  defp openai_error_message(401), do: "OpenAI authentication failed"
  defp openai_error_message(403), do: "OpenAI credentials are not authorized for this request"
  defp openai_error_message(429), do: "OpenAI request was rate limited"
  defp openai_error_message(_status), do: "OpenAI request failed"
end
