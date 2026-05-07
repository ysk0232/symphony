defmodule SymphonyElixir.Codex.DynamicTool do
  @moduledoc """
  Executes client-side tool calls requested by Codex app-server turns.
  """

  alias SymphonyElixir.{Config, Linear.Client}

  @linear_graphql_tool "linear_graphql"
  @linear_graphql_description """
  Execute a raw GraphQL query or mutation against Linear using Symphony's configured auth.
  """
  @linear_graphql_input_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["query"],
    "properties" => %{
      "query" => %{
        "type" => "string",
        "description" => "GraphQL query or mutation document to execute against Linear."
      },
      "variables" => %{
        "type" => ["object", "null"],
        "description" => "Optional GraphQL variables object.",
        "additionalProperties" => true
      }
    }
  }

  @hermes_kanban_tool "hermes_kanban_task"
  @hermes_kanban_description """
  Create a Hermes Kanban sidecar tracking task or an explicitly allowed patch-artifact handoff.
  Linear remains the source of truth for issue state, workpad progress, and PR workflow.
  """
  @hermes_kanban_input_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["title", "body"],
    "properties" => %{
      "title" => %{
        "type" => "string",
        "description" => "Short Hermes task title."
      },
      "body" => %{
        "type" => "string",
        "description" => "Task request body. Do not include secrets, credentials, auth files, or raw private logs."
      },
      "target" => %{
        "type" => ["string", "null"],
        "description" => "Target path or workstream. Defaults to the current Symphony workspace."
      },
      "board" => %{
        "type" => ["string", "null"],
        "description" => "Explicit Hermes board slug. Defaults to the target repo or workstream name."
      },
      "mode" => %{
        "type" => ["string", "null"],
        "enum" => ["read-only", "patch-artifact", "write-enabled", nil],
        "description" => "Hermes execution mode. Defaults to read-only. Use patch-artifact for isolated Hermes worktree handoffs."
      },
      "status" => %{
        "type" => ["string", "null"],
        "enum" => ["triage", "ready", nil],
        "description" => "Initial task status. Defaults to workflow hermes.default_status."
      },
      "assignee" => %{
        "type" => ["string", "null"],
        "description" => "Hermes profile name. Required only when status is ready."
      },
      "verify_commands" => %{
        "type" => ["array", "null"],
        "items" => %{"type" => "string"},
        "description" => "Verification commands or acceptance checks to copy into the Hermes task."
      },
      "priority" => %{
        "type" => ["integer", "null"],
        "description" => "Hermes priority tiebreaker. Defaults to 0."
      },
      "idempotency_key" => %{
        "type" => ["string", "null"],
        "description" => "Deduplication key. Defaults to a stable Symphony-derived hash."
      }
    }
  }

  @fallback_board "codex-to-hermes"
  @secret_patterns [
    ~r/sk-[A-Za-z0-9_-]{8,}/,
    ~r/\b(?:bearer|api[_-]?key|token|secret|credential)\s*[:=]\s*\S+/i,
    ~r/\b(?:auth|credentials)\.json\b/i
  ]

  @spec execute(String.t() | nil, term(), keyword()) :: map()
  def execute(tool, arguments, opts \\ []) do
    case tool do
      @linear_graphql_tool ->
        execute_linear_graphql(arguments, opts)

      @hermes_kanban_tool ->
        execute_hermes_kanban_task(arguments, opts)

      other ->
        failure_response(%{
          "error" => %{
            "message" => "Unsupported dynamic tool: #{inspect(other)}.",
            "supportedTools" => supported_tool_names(opts)
          }
        })
    end
  end

  @spec tool_specs(keyword()) :: [map()]
  def tool_specs(opts \\ []) do
    base = [
      %{
        "name" => @linear_graphql_tool,
        "description" => @linear_graphql_description,
        "inputSchema" => @linear_graphql_input_schema
      }
    ]

    if hermes_settings(opts).enabled do
      base ++
        [
          %{
            "name" => @hermes_kanban_tool,
            "description" => @hermes_kanban_description,
            "inputSchema" => @hermes_kanban_input_schema
          }
        ]
    else
      base
    end
  end

  defp execute_linear_graphql(arguments, opts) do
    linear_client = Keyword.get(opts, :linear_client, &Client.graphql/3)

    with {:ok, query, variables} <- normalize_linear_graphql_arguments(arguments),
         {:ok, response} <- linear_client.(query, variables, []) do
      graphql_response(response)
    else
      {:error, reason} ->
        failure_response(tool_error_payload(reason))
    end
  end

  defp execute_hermes_kanban_task(arguments, opts) do
    settings = hermes_settings(opts)

    if settings.enabled do
      with {:ok, request} <- normalize_hermes_arguments(arguments, settings),
           :ok <- validate_hermes_request(request, settings, Keyword.get(opts, :workspace)),
           {:ok, payload} <- create_hermes_task(request, settings, opts) do
        dynamic_tool_response(true, encode_payload(payload))
      else
        {:error, reason} ->
          failure_response(tool_error_payload(reason))
      end
    else
      failure_response(tool_error_payload(:hermes_disabled))
    end
  end

  defp normalize_linear_graphql_arguments(arguments) when is_binary(arguments) do
    case String.trim(arguments) do
      "" -> {:error, :missing_query}
      query -> {:ok, query, %{}}
    end
  end

  defp normalize_linear_graphql_arguments(arguments) when is_map(arguments) do
    case normalize_query(arguments) do
      {:ok, query} ->
        case normalize_variables(arguments) do
          {:ok, variables} ->
            {:ok, query, variables}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp normalize_linear_graphql_arguments(_arguments), do: {:error, :invalid_arguments}

  defp normalize_query(arguments) do
    case Map.get(arguments, "query") || Map.get(arguments, :query) do
      query when is_binary(query) ->
        case String.trim(query) do
          "" -> {:error, :missing_query}
          trimmed -> {:ok, trimmed}
        end

      _ ->
        {:error, :missing_query}
    end
  end

  defp normalize_variables(arguments) do
    case Map.get(arguments, "variables") || Map.get(arguments, :variables) || %{} do
      variables when is_map(variables) -> {:ok, variables}
      _ -> {:error, :invalid_variables}
    end
  end

  defp normalize_hermes_arguments(arguments, settings) when is_map(arguments) do
    with {:ok, title} <- required_string_argument(arguments, "title", :hermes_missing_title),
         {:ok, body} <- required_string_argument(arguments, "body", :hermes_missing_body),
         {:ok, mode} <- optional_string_argument(arguments, "mode", "read-only"),
         {:ok, status} <- optional_string_argument(arguments, "status", settings.default_status),
         {:ok, target} <- optional_string_argument(arguments, "target", nil),
         {:ok, board} <- optional_string_argument(arguments, "board", nil),
         {:ok, assignee} <- optional_string_argument(arguments, "assignee", nil),
         {:ok, idempotency_key} <- optional_string_argument(arguments, "idempotency_key", nil),
         {:ok, verify_commands} <- string_list_argument(arguments, "verify_commands"),
         {:ok, priority} <- integer_argument(arguments, "priority", 0) do
      {:ok,
       %{
         title: title,
         body: body,
         mode: mode,
         status: status,
         target: target,
         board: board,
         assignee: assignee,
         idempotency_key: idempotency_key,
         verify_commands: verify_commands,
         priority: priority
       }}
    end
  end

  defp normalize_hermes_arguments(_arguments, _settings), do: {:error, :hermes_invalid_arguments}

  defp required_string_argument(arguments, key, error) do
    case optional_string_argument(arguments, key, nil) do
      {:ok, value} when is_binary(value) -> {:ok, value}
      {:ok, nil} -> {:error, error}
      other -> other
    end
  end

  defp optional_string_argument(arguments, key, default) do
    case argument_value(arguments, key) do
      nil ->
        {:ok, default}

      value when is_binary(value) ->
        case String.trim(value) do
          "" -> {:ok, default}
          trimmed -> {:ok, trimmed}
        end

      _ ->
        {:error, {:hermes_invalid_string, key}}
    end
  end

  defp string_list_argument(arguments, key) do
    case argument_value(arguments, key) do
      nil ->
        {:ok, []}

      values when is_list(values) ->
        if Enum.all?(values, &is_binary/1) do
          {:ok, values |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))}
        else
          {:error, {:hermes_invalid_string_list, key}}
        end

      _ ->
        {:error, {:hermes_invalid_string_list, key}}
    end
  end

  defp integer_argument(arguments, key, default) do
    case argument_value(arguments, key) do
      nil -> {:ok, default}
      value when is_integer(value) -> {:ok, value}
      _ -> {:error, {:hermes_invalid_integer, key}}
    end
  end

  defp argument_value(arguments, key) do
    Map.get(arguments, key) || Map.get(arguments, String.to_atom(key))
  end

  defp validate_hermes_request(request, settings, workspace) do
    effective_target = request.target || workspace

    cond do
      request.mode not in ["read-only", "patch-artifact", "write-enabled"] ->
        {:error, {:hermes_invalid_mode, request.mode}}

      request.status not in ["triage", "ready"] ->
        {:error, {:hermes_invalid_status, request.status}}

      request.mode == "patch-artifact" and settings.allow_worker_dispatch != true ->
        {:error, :hermes_worker_dispatch_disabled}

      request.mode == "write-enabled" and settings.allow_write_enabled_tasks != true ->
        {:error, :hermes_write_enabled_disabled}

      request.mode == "write-enabled" and same_path?(effective_target, workspace) and
          settings.allow_same_workspace_tasks != true ->
        {:error, :hermes_same_workspace_disabled}

      request.status == "ready" and settings.allow_worker_dispatch != true ->
        {:error, :hermes_worker_dispatch_disabled}

      request.status == "ready" and settings.allow_ready_status != true ->
        {:error, :hermes_ready_status_disabled}

      request.status == "ready" and request.mode != "patch-artifact" ->
        {:error, :hermes_ready_requires_patch_artifact}

      request.status == "ready" and blank?(request.assignee) and blank?(settings.dispatch_assignee) ->
        {:error, :hermes_ready_requires_assignee}

      contains_secret_marker?([request.body | request.verify_commands]) ->
        {:error, :hermes_secret_marker}

      true ->
        :ok
    end
  end

  defp create_hermes_task(request, settings, opts) do
    runner = Keyword.get(opts, :command_runner, &run_command/3)
    workspace = Keyword.get(opts, :workspace)
    issue = Keyword.get(opts, :issue)
    target = request.target || workspace
    board = request.board || infer_board(target)
    idempotency_key = request.idempotency_key || make_idempotency_key(board, request, issue)
    body = compose_hermes_body(request, board, target, workspace, issue, idempotency_key, settings)
    command_cwd = hermes_command_cwd(target, workspace)

    with {:ok, boards} <- list_hermes_boards(settings, runner, command_cwd),
         :ok <- ensure_hermes_board(board, boards, settings, runner, command_cwd),
         {:ok, task} <-
           create_hermes_kanban_task(board, body, idempotency_key, request, settings, runner, command_cwd) do
      task_id = Map.get(task, "id") || Map.get(task, :id)

      if is_binary(task_id) and String.trim(task_id) != "" do
        {:ok,
         %{
           "board" => board,
           "task_id" => task_id,
           "title" => Map.get(task, "title") || Map.get(task, :title) || request.title,
           "status" => Map.get(task, "status") || Map.get(task, :status) || request.status,
           "dashboard_url" => settings.dashboard_url,
           "idempotency_key" => idempotency_key
         }}
      else
        {:error, {:hermes_missing_task_id, task}}
      end
    end
  end

  defp list_hermes_boards(settings, runner, command_cwd) do
    with {:ok, output} <- run_hermes(settings, ["kanban", "boards", "list", "--json"], runner, command_cwd),
         {:ok, boards} <- decode_json(output, :hermes_invalid_boards_json) do
      if is_list(boards), do: {:ok, boards}, else: {:error, :hermes_invalid_boards_json}
    end
  end

  defp ensure_hermes_board(board, boards, settings, runner, command_cwd) do
    exists? =
      Enum.any?(boards, fn item ->
        (Map.get(item, "slug") || Map.get(item, :slug)) == board and
          not truthy?(Map.get(item, "archived") || Map.get(item, :archived))
      end)

    if exists? do
      :ok
    else
      case run_hermes(settings, ["kanban", "boards", "create", board, "--name", title_case_slug(board)], runner, command_cwd) do
        {:ok, _output} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp create_hermes_kanban_task(board, body, idempotency_key, request, settings, runner, command_cwd) do
    args = [
      "kanban",
      "--board",
      board,
      "create",
      request.title,
      "--body",
      body,
      "--idempotency-key",
      idempotency_key,
      "--created-by",
      "symphony",
      "--priority",
      to_string(request.priority),
      "--json"
    ]

    args =
      case request.status do
        "triage" -> args ++ ["--triage"]
        "ready" -> args
      end

    args =
      if is_binary(effective_assignee(request, settings)) do
        args ++ ["--assignee", effective_assignee(request, settings)]
      else
        args
      end

    args =
      if request.mode == "patch-artifact" do
        args ++ ["--workspace", settings.dispatch_workspace]
      else
        args
      end

    with {:ok, output} <- run_hermes(settings, args, runner, command_cwd),
         {:ok, payload} <- decode_json(output, :hermes_invalid_task_json) do
      {:ok, Map.get(payload, "task") || Map.get(payload, :task) || payload}
    end
  end

  defp compose_hermes_body(request, board, target, workspace, issue, idempotency_key, settings) do
    safety =
      case request.mode do
        "patch-artifact" ->
          "You may edit files only inside a Hermes-owned isolated workspace/worktree. Do not edit the Symphony workspace."

        "write-enabled" ->
          "You may edit files only in the declared target. Do not edit the Symphony workspace unless this task explicitly allows same-workspace edits."

        _ ->
          "Do not edit files."
      end

    target_label = target || "(not provided)"
    workspace_label = workspace || "(not provided)"
    dispatch_label = if request.status == "ready", do: "enabled", else: "not requested"

    [
      "## Symphony -> Hermes Task",
      "",
      "Created by: Symphony `hermes_kanban_task` dynamic tool",
      "Board: #{board}",
      "Mode: #{request.mode}",
      "Status: #{request.status}",
      "Worker dispatch: #{dispatch_label}",
      "Idempotency key: #{idempotency_key}",
      "Safety: #{safety}",
      "",
      "## Linear Context",
      "",
      "- Identifier: #{issue_value(issue, :identifier) || "(unknown)"}",
      "- Title: #{issue_value(issue, :title) || "(unknown)"}",
      "- URL: #{issue_value(issue, :url) || "(unknown)"}",
      "",
      "## Target",
      "",
      "- Target: #{target_label}",
      "- Symphony workspace: #{workspace_label}",
      "- Hermes workspace policy: #{hermes_workspace_policy(request, settings)}",
      "- Patch artifact root: #{settings.artifact_root}",
      "",
      "## Request",
      "",
      request.body,
      "",
      "## Verification",
      ""
    ]
    |> append_verify_commands(request.verify_commands)
    |> Kernel.++([
      "",
      "## Safety Notes",
      "",
      "- Linear remains the source of truth for issue state, workpad progress, and PR workflow.",
      "- Symphony is the controller. Hermes must not create PRs, change Linear state, merge branches, or mark the Symphony issue complete.",
      "- For patch-artifact work, return the patch path or branch name, changed paths, summary, and verification evidence for Symphony to review and import.",
      "- Do not include secrets, API keys, tokens, credentials, private auth files, raw session transcripts, or long logs in task comments.",
      "- If blocked, comment with the blocker, evidence, and the next human decision needed."
    ])
    |> Enum.join("\n")
    |> then(&(&1 <> "\n"))
  end

  defp append_verify_commands(lines, []), do: lines ++ ["- Report what evidence was checked."]

  defp append_verify_commands(lines, verify_commands) do
    lines ++ Enum.map(verify_commands, &("- " <> &1))
  end

  defp hermes_workspace_policy(%{mode: "patch-artifact"}, settings) do
    "isolated Hermes #{settings.dispatch_workspace}; do not edit the Symphony workspace directly"
  end

  defp hermes_workspace_policy(%{mode: "write-enabled"}, settings) do
    if settings.allow_same_workspace_tasks do
      "declared target; same-workspace edits are explicitly allowed by workflow config"
    else
      "declared target only; same-workspace edits are blocked by workflow config"
    end
  end

  defp hermes_workspace_policy(_request, _settings), do: "read-only observation only"

  defp effective_assignee(request, settings) do
    if blank?(request.assignee), do: settings.dispatch_assignee, else: request.assignee
  end

  defp make_idempotency_key(board, request, issue) do
    payload = [
      ["board", board],
      ["issue_id", issue_value(issue, :id) || ""],
      ["issue_identifier", issue_value(issue, :identifier) || ""],
      ["title", request.title],
      ["body", request.body],
      ["target", request.target || ""],
      ["mode", request.mode],
      ["status", request.status]
    ]

    digest =
      payload
      |> Jason.encode!()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 20)

    "symphony-hermes:#{digest}"
  end

  defp infer_board(nil), do: @fallback_board

  defp infer_board(target) when is_binary(target) do
    path = Path.expand(target)

    cond do
      git_root = find_git_root(path) ->
        normalize_slug(Path.basename(git_root))

      Path.basename(path) not in ["", ".", "/"] ->
        normalize_slug(Path.basename(path))

      true ->
        @fallback_board
    end
  end

  defp find_git_root(path) do
    start = if File.dir?(path), do: path, else: Path.dirname(path)
    do_find_git_root(start)
  end

  defp do_find_git_root(path) do
    cond do
      File.exists?(Path.join(path, ".git")) ->
        path

      Path.dirname(path) == path ->
        nil

      true ->
        path |> Path.dirname() |> do_find_git_root()
    end
  end

  defp normalize_slug(value) do
    value
    |> to_string()
    |> String.trim()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9_-]+/, "-")
    |> String.replace(~r/-{2,}/, "-")
    |> String.trim("-_")
    |> case do
      "" -> @fallback_board
      slug -> slug
    end
  end

  defp title_case_slug(slug) do
    slug
    |> String.split(~r/[-_]+/, trim: true)
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp hermes_command_cwd(target, workspace) do
    [target, workspace]
    |> Enum.find(fn path -> is_binary(path) and File.dir?(path) end)
  end

  defp run_hermes(settings, args, runner, command_cwd) do
    {executable, base_args} = hermes_command(settings)
    run_with_runner(runner, executable, base_args ++ args, command_cwd)
  end

  defp hermes_command(settings) do
    case resolve_transport(settings.transport) do
      :wsl -> {wsl_executable(), [settings.hermes_bin]}
      :direct -> {settings.hermes_bin, []}
    end
  end

  defp resolve_transport("wsl"), do: :wsl
  defp resolve_transport("direct"), do: :direct

  defp resolve_transport("auto") do
    case :os.type() do
      {:win32, _} -> :wsl
      _ -> :direct
    end
  end

  defp wsl_executable do
    system_root = System.get_env("SystemRoot") || "C:\\Windows"
    candidate = Path.join([system_root, "System32", "wsl.exe"])

    if File.exists?(candidate), do: candidate, else: "wsl.exe"
  end

  defp run_with_runner(runner, executable, args, command_cwd) when is_function(runner, 3) do
    runner.(executable, args, command_options(command_cwd))
  end

  defp run_with_runner(runner, executable, args, _command_cwd) when is_function(runner, 2) do
    runner.(executable, args)
  end

  defp run_command(executable, args, opts) do
    case System.cmd(executable, args, Keyword.merge([stderr_to_stdout: true], opts)) do
      {output, 0} -> {:ok, output}
      {output, status} -> {:error, {:hermes_command_failed, status, output}}
    end
  rescue
    error -> {:error, {:hermes_command_error, Exception.message(error)}}
  end

  defp command_options(command_cwd) when is_binary(command_cwd), do: [cd: command_cwd]
  defp command_options(_command_cwd), do: []

  defp decode_json(output, error) do
    case Jason.decode(output) do
      {:ok, payload} -> {:ok, payload}
      {:error, _reason} -> {:error, error}
    end
  end

  defp issue_value(nil, _key), do: nil

  defp issue_value(issue, key) when is_map(issue) do
    Map.get(issue, key) || Map.get(issue, to_string(key))
  end

  defp contains_secret_marker?(values) do
    values
    |> Enum.reject(&is_nil/1)
    |> Enum.any?(fn value ->
      Enum.any?(@secret_patterns, &Regex.match?(&1, value))
    end)
  end

  defp same_path?(left, right) when is_binary(left) and is_binary(right) do
    Path.expand(left) == Path.expand(right)
  end

  defp same_path?(_left, _right), do: false

  defp blank?(value), do: not is_binary(value) or String.trim(value) == ""
  defp truthy?(value), do: value in [true, "true", 1]

  defp settings_from_opts(opts), do: Keyword.get(opts, :settings) || Config.settings!()
  defp hermes_settings(opts), do: settings_from_opts(opts).hermes

  defp graphql_response(response) do
    success =
      case response do
        %{"errors" => errors} when is_list(errors) and errors != [] -> false
        %{errors: errors} when is_list(errors) and errors != [] -> false
        _ -> true
      end

    dynamic_tool_response(success, encode_payload(response))
  end

  defp failure_response(payload) do
    dynamic_tool_response(false, encode_payload(payload))
  end

  defp dynamic_tool_response(success, output) when is_boolean(success) and is_binary(output) do
    %{
      "success" => success,
      "output" => output,
      "contentItems" => [
        %{
          "type" => "inputText",
          "text" => output
        }
      ]
    }
  end

  defp encode_payload(payload) when is_map(payload) or is_list(payload) do
    Jason.encode!(payload, pretty: true)
  end

  defp encode_payload(payload), do: inspect(payload)

  defp tool_error_payload(:missing_query) do
    %{
      "error" => %{
        "message" => "`linear_graphql` requires a non-empty `query` string."
      }
    }
  end

  defp tool_error_payload(:invalid_arguments) do
    %{
      "error" => %{
        "message" => "`linear_graphql` expects either a GraphQL query string or an object with `query` and optional `variables`."
      }
    }
  end

  defp tool_error_payload(:invalid_variables) do
    %{
      "error" => %{
        "message" => "`linear_graphql.variables` must be a JSON object when provided."
      }
    }
  end

  defp tool_error_payload(:missing_linear_api_token) do
    %{
      "error" => %{
        "message" => "Symphony is missing Linear auth. Set `linear.api_key` in `WORKFLOW.md` or export `LINEAR_API_KEY`."
      }
    }
  end

  defp tool_error_payload({:linear_api_status, status}) do
    %{
      "error" => %{
        "message" => "Linear GraphQL request failed with HTTP #{status}.",
        "status" => status
      }
    }
  end

  defp tool_error_payload({:linear_api_request, reason}) do
    %{
      "error" => %{
        "message" => "Linear GraphQL request failed before receiving a successful response.",
        "reason" => inspect(reason)
      }
    }
  end

  defp tool_error_payload(:hermes_disabled) do
    %{
      "error" => %{
        "message" => "`hermes_kanban_task` is disabled. Enable `hermes.enabled` in WORKFLOW.md."
      }
    }
  end

  defp tool_error_payload(:hermes_invalid_arguments) do
    %{
      "error" => %{
        "message" => "`hermes_kanban_task` expects an object with `title`, `body`, and optional task settings."
      }
    }
  end

  defp tool_error_payload(:hermes_missing_title) do
    %{"error" => %{"message" => "`hermes_kanban_task.title` is required."}}
  end

  defp tool_error_payload(:hermes_missing_body) do
    %{"error" => %{"message" => "`hermes_kanban_task.body` is required."}}
  end

  defp tool_error_payload({:hermes_invalid_string, key}) do
    %{"error" => %{"message" => "`hermes_kanban_task.#{key}` must be a string when provided."}}
  end

  defp tool_error_payload({:hermes_invalid_string_list, key}) do
    %{"error" => %{"message" => "`hermes_kanban_task.#{key}` must be a list of strings when provided."}}
  end

  defp tool_error_payload({:hermes_invalid_integer, key}) do
    %{"error" => %{"message" => "`hermes_kanban_task.#{key}` must be an integer when provided."}}
  end

  defp tool_error_payload({:hermes_invalid_mode, mode}) do
    %{
      "error" => %{
        "message" => "`hermes_kanban_task.mode` must be `read-only`, `patch-artifact`, or `write-enabled`.",
        "mode" => mode
      }
    }
  end

  defp tool_error_payload({:hermes_invalid_status, status}) do
    %{
      "error" => %{
        "message" => "`hermes_kanban_task.status` must be `triage` or `ready`.",
        "status" => status
      }
    }
  end

  defp tool_error_payload(:hermes_write_enabled_disabled) do
    %{
      "error" => %{
        "message" => "`hermes_kanban_task` write-enabled tasks are disabled by workflow config."
      }
    }
  end

  defp tool_error_payload(:hermes_ready_status_disabled) do
    %{
      "error" => %{
        "message" => "`hermes_kanban_task` ready tasks are disabled by workflow config."
      }
    }
  end

  defp tool_error_payload(:hermes_worker_dispatch_disabled) do
    %{
      "error" => %{
        "message" => "`hermes_kanban_task` worker dispatch handoffs are disabled by workflow config."
      }
    }
  end

  defp tool_error_payload(:hermes_same_workspace_disabled) do
    %{
      "error" => %{
        "message" => "`hermes_kanban_task` must not give Hermes write access to the Symphony workspace."
      }
    }
  end

  defp tool_error_payload(:hermes_ready_requires_patch_artifact) do
    %{
      "error" => %{
        "message" => "`hermes_kanban_task.status=ready` requires `mode=patch-artifact`."
      }
    }
  end

  defp tool_error_payload(:hermes_ready_requires_assignee) do
    %{
      "error" => %{
        "message" => "`hermes_kanban_task.status=ready` requires an `assignee`."
      }
    }
  end

  defp tool_error_payload(:hermes_secret_marker) do
    %{
      "error" => %{
        "message" => "`hermes_kanban_task.body` and `verify_commands` must not include secrets, credentials, auth files, or raw private logs."
      }
    }
  end

  defp tool_error_payload(:hermes_invalid_boards_json) do
    %{"error" => %{"message" => "Hermes boards list did not return a JSON array."}}
  end

  defp tool_error_payload(:hermes_invalid_task_json) do
    %{"error" => %{"message" => "Hermes task creation did not return a JSON object."}}
  end

  defp tool_error_payload({:hermes_missing_task_id, task}) do
    %{"error" => %{"message" => "Hermes task creation did not return a task id.", "task" => task}}
  end

  defp tool_error_payload({:hermes_command_failed, status, output}) do
    %{
      "error" => %{
        "message" => "Hermes command failed with exit status #{status}.",
        "status" => status,
        "output" => output
      }
    }
  end

  defp tool_error_payload({:hermes_command_error, message}) do
    %{
      "error" => %{
        "message" => "Hermes command could not be started.",
        "reason" => message
      }
    }
  end

  defp tool_error_payload(reason) do
    %{
      "error" => %{
        "message" => "Linear GraphQL tool execution failed.",
        "reason" => inspect(reason)
      }
    }
  end

  defp supported_tool_names(opts) do
    Enum.map(tool_specs(opts), & &1["name"])
  end
end
