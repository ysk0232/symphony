defmodule SymphonyElixir.OpenAI.RateLimitProbe do
  @moduledoc """
  Fetches OpenAI response rate-limit headers without storing credentials.
  """

  @default_base_url "https://api.openai.com"
  @models_probe_path "/v1/models"
  @embedding_probe_path "/v1/embeddings"
  @embedding_probe_model "text-embedding-3-small"
  @timeout_ms 10_000

  @spec probe(map(), keyword()) :: {:ok, map()} | {:error, {atom(), term()}}
  def probe(params, opts \\ []) when is_map(params) do
    with {:ok, api_key} <- required_string(params, "api_key") do
      base_url = opts[:base_url] || @default_base_url
      timeout_ms = opts[:timeout_ms] || @timeout_ms
      req_options = opts[:req_options] || []

      headers =
        [
          {"accept", "application/json"},
          {"authorization", "Bearer #{api_key}"}
        ] ++ optional_openai_headers(params)

      case Req.get(
             [
               url: base_url <> @models_probe_path,
               headers: headers,
               receive_timeout: timeout_ms,
               retry: false
             ] ++ req_options
           ) do
        {:ok, %Req.Response{status: status, headers: response_headers}} when status in 200..299 ->
          payload = payload_from_headers(response_headers, status: status, source: "GET #{@models_probe_path}")

          if rate_limit_payload?(payload) do
            {:ok, payload}
          else
            embedding_probe(base_url, headers, timeout_ms, payload, req_options)
          end

        {:ok, %Req.Response{status: status, headers: response_headers, body: body}} ->
          rate_limited_payload(response_headers, status, "GET #{@models_probe_path}") ||
            {:error, {:openai_error, status, openai_error_details(response_headers, body)}}

        {:error, reason} ->
          {:error, {:request_failed, request_error_message(reason)}}
      end
    end
  end

  @spec payload_from_headers(map() | [{binary(), binary()}], keyword()) :: map()
  def payload_from_headers(headers, opts \\ []) do
    %{
      "limit_id" => "openai-api-response-headers",
      "limit_name" => "OpenAI response headers",
      "source" => opts[:source] || "GET #{@models_probe_path}",
      "status" => opts[:status],
      "request_id" => header_value(headers, "x-request-id"),
      "probed_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "requests" =>
        compact_map(%{
          "limit" => parse_integer(header_value(headers, "x-ratelimit-limit-requests")),
          "remaining" => parse_integer(header_value(headers, "x-ratelimit-remaining-requests")),
          "reset_at" => header_value(headers, "x-ratelimit-reset-requests")
        }),
      "tokens" =>
        compact_map(%{
          "limit" => parse_integer(header_value(headers, "x-ratelimit-limit-tokens")),
          "remaining" => parse_integer(header_value(headers, "x-ratelimit-remaining-tokens")),
          "reset_at" => header_value(headers, "x-ratelimit-reset-tokens")
        })
    }
    |> compact_map()
  end

  defp embedding_probe(base_url, headers, timeout_ms, models_payload, req_options) do
    case Req.post(
           [
             url: base_url <> @embedding_probe_path,
             headers: [{"content-type", "application/json"} | headers],
             json: %{model: @embedding_probe_model, input: "symphony-rate-limit-probe"},
             receive_timeout: timeout_ms,
             retry: false
           ] ++ req_options
         ) do
      {:ok, %Req.Response{status: status, headers: response_headers}} when status in 200..299 ->
        payload =
          payload_from_headers(response_headers,
            status: status,
            source: "POST #{@embedding_probe_path} #{@embedding_probe_model}"
          )

        {:ok,
         payload
         |> Map.put("fallback_from", Map.get(models_payload, "source"))
         |> Map.put("probe_note", "GET /v1/models did not return rate-limit headers.")}

      {:ok, %Req.Response{status: status, headers: response_headers, body: body}} ->
        rate_limited_payload(response_headers, status, "POST #{@embedding_probe_path} #{@embedding_probe_model}") ||
          {:error,
           {:openai_error, status,
            response_headers
            |> openai_error_details(body)
            |> Map.put("probe_stage", "POST #{@embedding_probe_path} #{@embedding_probe_model}")
            |> Map.put("fallback_from", Map.get(models_payload, "source"))
            |> Map.put("fallback_reason", "GET #{@models_probe_path} did not return rate-limit headers.")}}

      {:error, reason} ->
        {:error, {:request_failed, request_error_message(reason)}}
    end
  end

  defp rate_limit_payload?(payload) when is_map(payload) do
    ["requests", "tokens"]
    |> Enum.any?(fn key ->
      bucket = Map.get(payload, key)
      is_map(bucket) and (Map.has_key?(bucket, "remaining") or Map.has_key?(bucket, "limit"))
    end)
  end

  defp rate_limited_payload(response_headers, 429, source) do
    payload = payload_from_headers(response_headers, status: 429, source: source)

    if rate_limit_payload?(payload) do
      {:ok, Map.put(payload, "probe_warning", "OpenAI request was rate limited.")}
    end
  end

  defp rate_limited_payload(_response_headers, _status, _source), do: nil

  defp optional_openai_headers(params) do
    []
    |> maybe_header("openai-organization", optional_string(params, "organization"))
    |> maybe_header("openai-project", optional_string(params, "project"))
  end

  defp maybe_header(headers, _name, nil), do: headers
  defp maybe_header(headers, name, value), do: headers ++ [{name, value}]

  defp required_string(params, key) do
    case optional_string(params, key) do
      nil -> {:error, {:missing_required, key}}
      value -> {:ok, value}
    end
  end

  defp optional_string(params, key) do
    value = Map.get(params, key) || Map.get(params, String.to_atom(key))

    if is_binary(value) do
      value = String.trim(value)
      if value == "", do: nil, else: value
    end
  end

  defp request_id(headers), do: header_value(headers, "x-request-id")

  defp openai_error_details(headers, body) do
    %{
      "request_id" => request_id(headers),
      "retry_after" => header_value(headers, "retry-after")
    }
    |> Map.merge(openai_body_error(body))
    |> compact_map()
  end

  defp openai_body_error(%{"error" => error}) when is_map(error), do: body_error_fields(error)
  defp openai_body_error(%{error: error}) when is_map(error), do: body_error_fields(error)

  defp openai_body_error(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> openai_body_error(decoded)
      _ -> %{}
    end
  end

  defp openai_body_error(_body), do: %{}

  defp body_error_fields(error) do
    %{
      "openai_code" => map_value(error, ["code", :code]),
      "openai_type" => map_value(error, ["type", :type]),
      "detail" => map_value(error, ["message", :message])
    }
  end

  defp map_value(map, keys) do
    Enum.find_value(keys, fn key -> Map.get(map, key) end)
  end

  defp request_error_message(%{message: message}) when is_binary(message), do: message
  defp request_error_message(reason), do: inspect(reason)

  defp header_value(headers, name) when is_map(headers) do
    downcased = String.downcase(name)

    headers
    |> Enum.find_value(fn {key, value} ->
      if String.downcase(to_string(key)) == downcased, do: normalize_header_value(value)
    end)
  end

  defp header_value(headers, name) when is_list(headers) do
    downcased = String.downcase(name)

    Enum.find_value(headers, fn {key, value} ->
      if String.downcase(to_string(key)) == downcased, do: normalize_header_value(value)
    end)
  end

  defp header_value(_headers, _name), do: nil

  defp normalize_header_value([value | _rest]), do: normalize_header_value(value)
  defp normalize_header_value(value) when is_binary(value), do: value
  defp normalize_header_value(value) when is_integer(value), do: Integer.to_string(value)
  defp normalize_header_value(_value), do: nil

  defp parse_integer(nil), do: nil

  defp parse_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} -> number
      _ -> nil
    end
  end

  defp compact_map(map) when is_map(map) do
    map
    |> Enum.reject(fn {_key, value} -> is_nil(value) or value == %{} end)
    |> Map.new()
  end
end
