defmodule SymphonyElixir.OpenAI.Credentials do
  @moduledoc """
  Resolves OpenAI credentials from process environment and local `.env` files.
  """

  @api_key "OPENAI_API_KEY"
  @organization_keys ["OPENAI_ORGANIZATION_ID", "OPENAI_ORGANIZATION"]
  @project_keys ["OPENAI_PROJECT_ID", "OPENAI_PROJECT"]
  @base_url "OPENAI_BASE_URL"

  @spec from_environment(keyword()) :: map()
  def from_environment(opts \\ []) do
    env_file_values = opts |> Keyword.get(:env_paths, default_env_paths()) |> read_env_files()

    %{
      "api_key" => first_env_value([@api_key], env_file_values),
      "organization" => first_env_value(@organization_keys, env_file_values),
      "project" => first_env_value(@project_keys, env_file_values),
      "base_url" => first_env_value([@base_url], env_file_values)
    }
    |> compact_map()
  end

  @spec default_env_paths() :: [String.t()]
  def default_env_paths do
    cwd = File.cwd!()

    [
      Path.expand(".env", cwd),
      Path.expand("../.env", cwd)
    ]
    |> Enum.uniq()
  end

  @spec read_env_files(nil | false | String.t() | [String.t()]) :: map()
  def read_env_files(nil), do: %{}
  def read_env_files(false), do: %{}
  def read_env_files(path) when is_binary(path), do: read_env_files([path])

  def read_env_files(paths) when is_list(paths) do
    paths
    |> Enum.reduce(%{}, fn path, acc ->
      if File.regular?(path) do
        path
        |> File.read!()
        |> parse_env()
        |> Map.merge(acc)
      else
        acc
      end
    end)
  end

  defp parse_env(contents) do
    contents
    |> String.split(~r/\R/, trim: true)
    |> Enum.reduce(%{}, fn line, acc ->
      case parse_env_line(line) do
        {key, value} -> Map.put(acc, key, value)
        nil -> acc
      end
    end)
  end

  defp parse_env_line(line) do
    line = String.trim(line)

    cond do
      line == "" or String.starts_with?(line, "#") ->
        nil

      true ->
        line
        |> String.replace_prefix("export ", "")
        |> String.split("=", parts: 2)
        |> parse_env_assignment()
    end
  end

  defp parse_env_assignment([key, value]) do
    key = String.trim(key)

    if Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*$/, key) do
      {key, normalize_env_value(value)}
    end
  end

  defp parse_env_assignment(_parts), do: nil

  defp normalize_env_value(value) do
    value = String.trim(value)

    cond do
      quoted?(value, "\"") ->
        value
        |> String.slice(1..-2//1)
        |> String.replace(~S(\"), "\"")
        |> String.replace(~S(\\), "\\")

      quoted?(value, "'") ->
        String.slice(value, 1..-2//1)

      true ->
        strip_inline_comment(value)
    end
  end

  defp quoted?(value, quote) do
    String.starts_with?(value, quote) and String.ends_with?(value, quote) and String.length(value) >= 2
  end

  defp strip_inline_comment(value) do
    value
    |> String.split(" #", parts: 2)
    |> List.first()
    |> String.trim()
  end

  defp first_env_value(keys, env_file_values) do
    Enum.find_value(keys, fn key ->
      System.get_env(key)
      |> present_value()
      |> Kernel.||(Map.get(env_file_values, key) |> present_value())
    end)
  end

  defp present_value(value) when is_binary(value) do
    value = String.trim(value)
    if value == "", do: nil, else: value
  end

  defp present_value(_value), do: nil

  defp compact_map(map) do
    map
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end
end
