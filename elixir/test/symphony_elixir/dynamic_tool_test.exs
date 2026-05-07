defmodule SymphonyElixir.Codex.DynamicToolTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Codex.DynamicTool

  test "tool_specs advertises the linear_graphql input contract" do
    assert [
             %{
               "description" => description,
               "inputSchema" => %{
                 "properties" => %{
                   "query" => _,
                   "variables" => _
                 },
                 "required" => ["query"],
                 "type" => "object"
               },
               "name" => "linear_graphql"
             }
           ] = DynamicTool.tool_specs()

    assert description =~ "Linear"
  end

  test "tool_specs advertises Hermes Kanban task tool only when workflow enables it" do
    assert Enum.map(DynamicTool.tool_specs(), & &1["name"]) == ["linear_graphql"]

    write_workflow_file!(Workflow.workflow_file_path(), hermes_enabled: true)

    assert [
             %{"name" => "linear_graphql"},
             %{
               "description" => hermes_description,
               "inputSchema" => %{
                 "properties" => %{
                   "body" => _,
                   "title" => _,
                   "verify_commands" => _
                 },
                 "required" => ["title", "body"],
                 "type" => "object"
               },
               "name" => "hermes_kanban_task"
             }
           ] = DynamicTool.tool_specs()

    assert hermes_description =~ "Hermes Kanban"
  end

  test "unsupported tools return a failure payload with the supported tool list" do
    response = DynamicTool.execute("not_a_real_tool", %{})

    assert response["success"] == false

    assert Jason.decode!(response["output"]) == %{
             "error" => %{
               "message" => ~s(Unsupported dynamic tool: "not_a_real_tool".),
               "supportedTools" => ["linear_graphql"]
             }
           }

    assert response["contentItems"] == [
             %{
               "type" => "inputText",
               "text" => response["output"]
             }
           ]
  end

  test "hermes_kanban_task rejects calls while disabled" do
    response =
      DynamicTool.execute("hermes_kanban_task", %{
        "title" => "Track follow-up",
        "body" => "Create a sidecar tracking task."
      })

    assert response["success"] == false
    assert Jason.decode!(response["output"])["error"]["message"] =~ "disabled"
  end

  test "hermes_kanban_task validates side-effect and secret boundaries before running Hermes" do
    write_workflow_file!(Workflow.workflow_file_path(), hermes_enabled: true)

    blocked_write =
      DynamicTool.execute(
        "hermes_kanban_task",
        %{
          "title" => "Write task",
          "body" => "Let Hermes edit this.",
          "mode" => "write-enabled"
        },
        command_runner: fn _executable, _args -> flunk("Hermes should not run for rejected write tasks") end
      )

    assert blocked_write["success"] == false
    assert Jason.decode!(blocked_write["output"])["error"]["message"] =~ "write-enabled tasks are disabled"

    blocked_ready =
      DynamicTool.execute(
        "hermes_kanban_task",
        %{
          "title" => "Ready task",
          "body" => "Queue for dispatch.",
          "status" => "ready"
        },
        command_runner: fn _executable, _args -> flunk("Hermes should not run for rejected ready tasks") end
      )

    assert blocked_ready["success"] == false
    assert Jason.decode!(blocked_ready["output"])["error"]["message"] =~ "worker dispatch handoffs are disabled"

    secret_body =
      DynamicTool.execute(
        "hermes_kanban_task",
        %{
          "title" => "Unsafe task",
          "body" => "OPENAI_API_KEY=sk-testsecret1234567890"
        },
        command_runner: fn _executable, _args -> flunk("Hermes should not run for secret-bearing tasks") end
      )

    assert secret_body["success"] == false
    assert Jason.decode!(secret_body["output"])["error"]["message"] =~ "must not include secrets"
  end

  test "hermes_kanban_task rejects unsafe dispatch and same-workspace write requests" do
    write_workflow_file!(Workflow.workflow_file_path(),
      hermes_enabled: true,
      hermes_allow_worker_dispatch: true,
      hermes_allow_ready_status: true,
      hermes_allow_write_enabled_tasks: true
    )

    workspace =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-hermes-same-workspace-#{System.unique_integer([:positive])}"
      )

    try do
      File.mkdir_p!(workspace)

      same_workspace_write =
        DynamicTool.execute(
          "hermes_kanban_task",
          %{
            "title" => "Unsafe write",
            "body" => "Edit the Symphony workspace directly.",
            "mode" => "write-enabled"
          },
          workspace: workspace,
          command_runner: fn _executable, _args -> flunk("Hermes should not run for same-workspace writes") end
        )

      assert same_workspace_write["success"] == false
      assert Jason.decode!(same_workspace_write["output"])["error"]["message"] =~ "must not give Hermes write access"

      ready_read_only =
        DynamicTool.execute(
          "hermes_kanban_task",
          %{
            "title" => "Unsafe ready",
            "body" => "Dispatch read-only work.",
            "status" => "ready",
            "assignee" => "symphony"
          },
          workspace: workspace,
          command_runner: fn _executable, _args -> flunk("Hermes should not run for read-only ready tasks") end
        )

      assert ready_read_only["success"] == false
      assert Jason.decode!(ready_read_only["output"])["error"]["message"] =~ "requires `mode=patch-artifact`"
    after
      File.rm_rf(workspace)
    end
  end

  test "hermes_kanban_task creates a triage task with stable board and argv calls" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-hermes-dynamic-tool-#{System.unique_integer([:positive])}"
      )

    try do
      workspace = Path.join(test_root, "Example Repo")
      File.mkdir_p!(Path.join(workspace, ".git"))

      write_workflow_file!(Workflow.workflow_file_path(),
        hermes_enabled: true,
        hermes_transport: "direct",
        hermes_bin: "hermes-test"
      )

      test_pid = self()

      runner = fn executable, args ->
        send(test_pid, {:hermes_cmd, executable, args})

        case args do
          ["kanban", "boards", "list", "--json"] ->
            {:ok, "[]"}

          ["kanban", "boards", "create", "example-repo", "--name", "Example Repo"] ->
            {:ok, ""}

          [
            "kanban",
            "--board",
            "example-repo",
            "create",
            "Track follow-up",
            "--body",
            body,
            "--idempotency-key",
            idempotency_key,
            "--created-by",
            "symphony",
            "--priority",
            "2",
            "--json",
            "--triage"
          ] ->
            assert body =~ "Do not edit files."
            assert body =~ "Identifier: SYM-1"
            assert body =~ "Run targeted validation."
            assert String.starts_with?(idempotency_key, "symphony-hermes:")
            {:ok, ~s({"id":"task-123","title":"Track follow-up","status":"triage"})}

          other ->
            flunk("unexpected Hermes argv: #{inspect(other)}")
        end
      end

      issue = %Issue{
        id: "issue-123",
        identifier: "SYM-1",
        title: "Implement Hermes integration",
        description: "Create a sidecar task",
        state: "In Progress",
        url: "https://example.org/SYM-1",
        labels: []
      }

      response =
        DynamicTool.execute(
          "hermes_kanban_task",
          %{
            "title" => "Track follow-up",
            "body" => "Create a Hermes tracking task.",
            "verify_commands" => ["Run targeted validation."],
            "priority" => 2
          },
          workspace: workspace,
          issue: issue,
          command_runner: runner
        )

      assert response["success"] == true

      payload = Jason.decode!(response["output"])

      assert payload == %{
               "board" => "example-repo",
               "dashboard_url" => "http://127.0.0.1:9119/kanban",
               "idempotency_key" => payload["idempotency_key"],
               "status" => "triage",
               "task_id" => "task-123",
               "title" => "Track follow-up"
             }

      assert_received {:hermes_cmd, "hermes-test", ["kanban", "boards", "list", "--json"]}
      assert_received {:hermes_cmd, "hermes-test", ["kanban", "boards", "create", "example-repo", "--name", "Example Repo"]}
      assert_received {:hermes_cmd, "hermes-test", ["kanban", "--board", "example-repo", "create" | _]}
    after
      File.rm_rf(test_root)
    end
  end

  test "hermes_kanban_task creates explicitly allowed patch-artifact ready handoffs in the workspace cwd" do
    test_root =
      Path.join(
        System.tmp_dir!(),
        "symphony-elixir-hermes-patch-artifact-#{System.unique_integer([:positive])}"
      )

    try do
      workspace = Path.join(test_root, "Patch Repo")
      File.mkdir_p!(Path.join(workspace, ".git"))

      write_workflow_file!(Workflow.workflow_file_path(),
        hermes_enabled: true,
        hermes_transport: "direct",
        hermes_bin: "hermes-test",
        hermes_allow_worker_dispatch: true,
        hermes_allow_ready_status: true,
        hermes_dispatch_assignee: "symphony",
        hermes_artifact_root: "/tmp/symphony-hermes-artifacts"
      )

      test_pid = self()

      runner = fn executable, args, opts ->
        send(test_pid, {:hermes_cmd, executable, args, opts})

        case args do
          ["kanban", "boards", "list", "--json"] ->
            assert opts[:cd] == workspace
            {:ok, ~s([{"slug":"patch-repo","archived":false}])}

          [
            "kanban",
            "--board",
            "patch-repo",
            "create",
            "Implement patch",
            "--body",
            body,
            "--idempotency-key",
            idempotency_key,
            "--created-by",
            "symphony",
            "--priority",
            "0",
            "--json",
            "--assignee",
            "symphony",
            "--workspace",
            "worktree"
          ] ->
            assert body =~ "Mode: patch-artifact"
            assert body =~ "Worker dispatch: enabled"
            assert body =~ "Do not edit the Symphony workspace"
            assert body =~ "Patch artifact root: /tmp/symphony-hermes-artifacts"
            assert body =~ "return the patch path or branch name"
            assert String.starts_with?(idempotency_key, "symphony-hermes:")
            {:ok, ~s({"task":{"id":"task-ready","title":"Implement patch","status":"ready"}})}

          other ->
            flunk("unexpected Hermes argv: #{inspect(other)}")
        end
      end

      issue = %Issue{
        id: "issue-patch",
        identifier: "SYM-2",
        title: "Implement via Hermes patch artifact",
        description: "Delegate safely",
        state: "In Progress",
        url: "https://example.org/SYM-2",
        labels: []
      }

      response =
        DynamicTool.execute(
          "hermes_kanban_task",
          %{
            "title" => "Implement patch",
            "body" => "Work in an isolated Hermes workspace and return a patch.",
            "mode" => "patch-artifact",
            "status" => "ready"
          },
          workspace: workspace,
          issue: issue,
          command_runner: runner
        )

      assert response["success"] == true
      assert Jason.decode!(response["output"])["task_id"] == "task-ready"
      assert_received {:hermes_cmd, "hermes-test", ["kanban", "boards", "list", "--json"], [cd: ^workspace]}
      assert_received {:hermes_cmd, "hermes-test", ["kanban", "--board", "patch-repo", "create" | _], [cd: ^workspace]}
    after
      File.rm_rf(test_root)
    end
  end

  test "linear_graphql returns successful GraphQL responses as tool text" do
    test_pid = self()

    response =
      DynamicTool.execute(
        "linear_graphql",
        %{
          "query" => "query Viewer { viewer { id } }",
          "variables" => %{"includeTeams" => false}
        },
        linear_client: fn query, variables, opts ->
          send(test_pid, {:linear_client_called, query, variables, opts})
          {:ok, %{"data" => %{"viewer" => %{"id" => "usr_123"}}}}
        end
      )

    assert_received {:linear_client_called, "query Viewer { viewer { id } }", %{"includeTeams" => false}, []}

    assert response["success"] == true
    assert Jason.decode!(response["output"]) == %{"data" => %{"viewer" => %{"id" => "usr_123"}}}
    assert response["contentItems"] == [%{"type" => "inputText", "text" => response["output"]}]
  end

  test "linear_graphql accepts a raw GraphQL query string" do
    test_pid = self()

    response =
      DynamicTool.execute(
        "linear_graphql",
        "  query Viewer { viewer { id } }  ",
        linear_client: fn query, variables, opts ->
          send(test_pid, {:linear_client_called, query, variables, opts})
          {:ok, %{"data" => %{"viewer" => %{"id" => "usr_456"}}}}
        end
      )

    assert_received {:linear_client_called, "query Viewer { viewer { id } }", %{}, []}
    assert response["success"] == true
  end

  test "linear_graphql ignores legacy operationName arguments" do
    test_pid = self()

    response =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "query Viewer { viewer { id } }", "operationName" => "Viewer"},
        linear_client: fn query, variables, opts ->
          send(test_pid, {:linear_client_called, query, variables, opts})
          {:ok, %{"data" => %{"viewer" => %{"id" => "usr_789"}}}}
        end
      )

    assert_received {:linear_client_called, "query Viewer { viewer { id } }", %{}, []}
    assert response["success"] == true
  end

  test "linear_graphql passes multi-operation documents through unchanged" do
    test_pid = self()

    query = """
    query Viewer { viewer { id } }
    query Teams { teams { nodes { id } } }
    """

    response =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => query},
        linear_client: fn forwarded_query, variables, opts ->
          send(test_pid, {:linear_client_called, forwarded_query, variables, opts})
          {:ok, %{"errors" => [%{"message" => "Must provide operation name if query contains multiple operations."}]}}
        end
      )

    assert_received {:linear_client_called, forwarded_query, %{}, []}
    assert forwarded_query == String.trim(query)
    assert response["success"] == false
  end

  test "linear_graphql rejects blank raw query strings even when using the default client" do
    response = DynamicTool.execute("linear_graphql", "   ")

    assert response["success"] == false

    assert Jason.decode!(response["output"]) == %{
             "error" => %{
               "message" => "`linear_graphql` requires a non-empty `query` string."
             }
           }
  end

  test "linear_graphql marks GraphQL error responses as failures while preserving the body" do
    response =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "mutation BadMutation { nope }"},
        linear_client: fn _query, _variables, _opts ->
          {:ok, %{"errors" => [%{"message" => "Unknown field `nope`"}], "data" => nil}}
        end
      )

    assert response["success"] == false

    assert Jason.decode!(response["output"]) == %{
             "data" => nil,
             "errors" => [%{"message" => "Unknown field `nope`"}]
           }
  end

  test "linear_graphql marks atom-key GraphQL error responses as failures" do
    response =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "query Viewer { viewer { id } }"},
        linear_client: fn _query, _variables, _opts ->
          {:ok, %{errors: [%{message: "boom"}], data: nil}}
        end
      )

    assert response["success"] == false
  end

  test "linear_graphql validates required arguments before calling Linear" do
    response =
      DynamicTool.execute(
        "linear_graphql",
        %{"variables" => %{"commentId" => "comment-1"}},
        linear_client: fn _query, _variables, _opts ->
          flunk("linear client should not be called when arguments are invalid")
        end
      )

    assert response["success"] == false

    assert Jason.decode!(response["output"]) == %{
             "error" => %{
               "message" => "`linear_graphql` requires a non-empty `query` string."
             }
           }

    blank_query =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "   "},
        linear_client: fn _query, _variables, _opts ->
          flunk("linear client should not be called when the query is blank")
        end
      )

    assert blank_query["success"] == false
  end

  test "linear_graphql rejects invalid argument types" do
    response =
      DynamicTool.execute(
        "linear_graphql",
        [:not, :valid],
        linear_client: fn _query, _variables, _opts ->
          flunk("linear client should not be called when arguments are invalid")
        end
      )

    assert response["success"] == false

    assert Jason.decode!(response["output"]) == %{
             "error" => %{
               "message" => "`linear_graphql` expects either a GraphQL query string or an object with `query` and optional `variables`."
             }
           }
  end

  test "linear_graphql rejects invalid variables" do
    response =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "query Viewer { viewer { id } }", "variables" => ["bad"]},
        linear_client: fn _query, _variables, _opts ->
          flunk("linear client should not be called when variables are invalid")
        end
      )

    assert response["success"] == false

    assert Jason.decode!(response["output"]) == %{
             "error" => %{
               "message" => "`linear_graphql.variables` must be a JSON object when provided."
             }
           }
  end

  test "linear_graphql formats transport and auth failures" do
    missing_token =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "query Viewer { viewer { id } }"},
        linear_client: fn _query, _variables, _opts -> {:error, :missing_linear_api_token} end
      )

    assert missing_token["success"] == false

    assert Jason.decode!(missing_token["output"]) == %{
             "error" => %{
               "message" => "Symphony is missing Linear auth. Set `linear.api_key` in `WORKFLOW.md` or export `LINEAR_API_KEY`."
             }
           }

    status_error =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "query Viewer { viewer { id } }"},
        linear_client: fn _query, _variables, _opts -> {:error, {:linear_api_status, 503}} end
      )

    assert Jason.decode!(status_error["output"]) == %{
             "error" => %{
               "message" => "Linear GraphQL request failed with HTTP 503.",
               "status" => 503
             }
           }

    request_error =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "query Viewer { viewer { id } }"},
        linear_client: fn _query, _variables, _opts -> {:error, {:linear_api_request, :timeout}} end
      )

    assert Jason.decode!(request_error["output"]) == %{
             "error" => %{
               "message" => "Linear GraphQL request failed before receiving a successful response.",
               "reason" => ":timeout"
             }
           }
  end

  test "linear_graphql formats unexpected failures from the client" do
    response =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "query Viewer { viewer { id } }"},
        linear_client: fn _query, _variables, _opts -> {:error, :boom} end
      )

    assert response["success"] == false

    assert Jason.decode!(response["output"]) == %{
             "error" => %{
               "message" => "Linear GraphQL tool execution failed.",
               "reason" => ":boom"
             }
           }
  end

  test "linear_graphql falls back to inspect for non-JSON payloads" do
    response =
      DynamicTool.execute(
        "linear_graphql",
        %{"query" => "query Viewer { viewer { id } }"},
        linear_client: fn _query, _variables, _opts -> {:ok, :ok} end
      )

    assert response["success"] == true
    assert response["output"] == ":ok"
  end
end
