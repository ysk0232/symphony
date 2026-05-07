defmodule SymphonyElixir.Workflow do
  @moduledoc """
  Loads workflow configuration and prompt from WORKFLOW.md.
  """

  alias SymphonyElixir.WorkflowStore

  @workflow_file_name "WORKFLOW.md"
  @global_defaults_env_var "SYMPHONY_GLOBAL_WORKFLOW_DEFAULTS"
  @safe_global_default_keys ["hermes"]

  @spec workflow_file_path() :: Path.t()
  def workflow_file_path do
    Application.get_env(:symphony_elixir, :workflow_file_path) ||
      Path.join(File.cwd!(), @workflow_file_name)
  end

  @spec default_global_defaults_file_path() :: Path.t()
  def default_global_defaults_file_path do
    Path.expand("../../#{@workflow_file_name}", __DIR__)
  end

  @spec global_defaults_file_path() :: Path.t() | nil
  def global_defaults_file_path do
    case Application.fetch_env(:symphony_elixir, :global_workflow_defaults_file_path) do
      {:ok, path} -> normalize_optional_path(path)
      :error -> normalize_optional_path(System.get_env(@global_defaults_env_var))
    end
  end

  @spec set_workflow_file_path(Path.t()) :: :ok
  def set_workflow_file_path(path) when is_binary(path) do
    Application.put_env(:symphony_elixir, :workflow_file_path, path)
    maybe_reload_store()
    :ok
  end

  @spec set_global_defaults_file_path(Path.t() | nil) :: :ok
  def set_global_defaults_file_path(path) when is_binary(path) or is_nil(path) do
    Application.put_env(:symphony_elixir, :global_workflow_defaults_file_path, path)
    maybe_reload_store()
    :ok
  end

  @spec clear_workflow_file_path() :: :ok
  def clear_workflow_file_path do
    Application.delete_env(:symphony_elixir, :workflow_file_path)
    maybe_reload_store()
    :ok
  end

  @spec clear_global_defaults_file_path() :: :ok
  def clear_global_defaults_file_path do
    Application.delete_env(:symphony_elixir, :global_workflow_defaults_file_path)
    maybe_reload_store()
    :ok
  end

  @spec dependency_file_paths(Path.t()) :: [Path.t()]
  def dependency_file_paths(path) when is_binary(path) do
    defaults_path = global_defaults_file_path()

    [Path.expand(path), defaults_dependency_path(defaults_path, path)]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @type loaded_workflow :: %{
          config: map(),
          prompt: String.t(),
          prompt_template: String.t()
        }

  @spec current() :: {:ok, loaded_workflow()} | {:error, term()}
  def current do
    case Process.whereis(WorkflowStore) do
      pid when is_pid(pid) ->
        WorkflowStore.current()

      _ ->
        load()
    end
  end

  @spec load() :: {:ok, loaded_workflow()} | {:error, term()}
  def load do
    load(workflow_file_path())
  end

  @spec load(Path.t()) :: {:ok, loaded_workflow()} | {:error, term()}
  def load(path) when is_binary(path) do
    case File.read(path) do
      {:ok, content} ->
        parse(content, path)

      {:error, reason} ->
        {:error, {:missing_workflow_file, path, reason}}
    end
  end

  defp parse(content, path) do
    {front_matter_lines, prompt_lines} = split_front_matter(content)

    case front_matter_yaml_to_map(front_matter_lines) do
      {:ok, front_matter} ->
        case global_defaults_for(path) do
          {:ok, global_defaults} ->
            prompt = Enum.join(prompt_lines, "\n") |> String.trim()

            {:ok,
             %{
               config: deep_merge(global_defaults, front_matter),
               prompt: prompt,
               prompt_template: prompt
             }}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, :workflow_front_matter_not_a_map} ->
        {:error, :workflow_front_matter_not_a_map}

      {:error, reason} ->
        {:error, {:workflow_parse_error, reason}}
    end
  end

  defp split_front_matter(content) do
    lines = String.split(content, ~r/\R/, trim: false)

    case lines do
      ["---" | tail] ->
        {front, rest} = Enum.split_while(tail, &(&1 != "---"))

        case rest do
          ["---" | prompt_lines] -> {front, prompt_lines}
          _ -> {front, []}
        end

      _ ->
        {[], lines}
    end
  end

  defp front_matter_yaml_to_map(lines) do
    yaml = Enum.join(lines, "\n")

    if String.trim(yaml) == "" do
      {:ok, %{}}
    else
      case YamlElixir.read_from_string(yaml) do
        {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
        {:ok, _} -> {:error, :workflow_front_matter_not_a_map}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp global_defaults_for(path) do
    case global_defaults_file_path() do
      nil ->
        {:ok, %{}}

      defaults_path ->
        expanded_defaults_path = Path.expand(defaults_path)

        if same_path?(expanded_defaults_path, path) do
          {:ok, %{}}
        else
          read_global_defaults(expanded_defaults_path)
        end
    end
  end

  defp read_global_defaults(path) do
    case File.read(path) do
      {:ok, content} ->
        {front_matter_lines, _prompt_lines} = split_front_matter(content)

        case front_matter_yaml_to_map(front_matter_lines) do
          {:ok, config} -> {:ok, safe_global_defaults(config)}
          {:error, reason} -> {:error, {:workflow_defaults_parse_error, path, reason}}
        end

      {:error, reason} ->
        {:error, {:missing_workflow_defaults_file, path, reason}}
    end
  end

  defp safe_global_defaults(config) when is_map(config) do
    Map.take(config, @safe_global_default_keys)
  end

  defp deep_merge(left, right) when is_map(left) and is_map(right) do
    Map.merge(left, right, fn _key, left_value, right_value ->
      if is_map(left_value) and is_map(right_value) do
        deep_merge(left_value, right_value)
      else
        right_value
      end
    end)
  end

  defp defaults_dependency_path(nil, _workflow_path), do: nil

  defp defaults_dependency_path(defaults_path, workflow_path) when is_binary(defaults_path) do
    expanded_defaults_path = Path.expand(defaults_path)

    if same_path?(expanded_defaults_path, workflow_path) do
      nil
    else
      expanded_defaults_path
    end
  end

  defp same_path?(left, right) when is_binary(left) and is_binary(right) do
    Path.expand(left) == Path.expand(right)
  end

  defp normalize_optional_path(path) when is_binary(path) do
    if String.trim(path) == "", do: nil, else: path
  end

  defp normalize_optional_path(_path), do: nil

  defp maybe_reload_store do
    if Process.whereis(WorkflowStore) do
      _ = WorkflowStore.force_reload()
    end

    :ok
  end
end
