defmodule SymphonyElixir.VerificationCommand do
  @moduledoc false

  alias SymphonyElixir.PathSafety

  @timeout_ms 1_200_000
  @fingerprint_timeout_ms 10_000
  @max_result_bytes 120_000
  @statuses ~w(busy completed executable_unavailable interrupted source_changed source_unavailable supervisor_error timed_out)
  @unavailable %{"status" => "supervisor_error", "step" => nil, "code" => 125, "output" => ""}
  @lease_unavailable {:error, :verification_busy_or_board_unavailable}

  @spec with_lock(Path.t(), (-> term())) :: term()
  def with_lock(location, callback) do
    lock = {{__MODULE__, location}, self()}

    if :global.set_lock(lock, [node()], 0) do
      try do
        callback.()
      after
        :global.del_lock(lock, [node()])
      end
    else
      {:error, :verification_busy}
    end
  end

  @spec with_profile_lock(map(), (-> term())) :: term()
  def with_profile_lock(project, callback) do
    root = project["state_root"]
    with_lock(root, fn -> acquire_lease(project, root, callback) end)
  end

  defp acquire_lease(project, root, callback) do
    with {:ok, interpreter, helper} <- trusted_helper(project, "symphony_verify.py"),
         {:ok, port} <- open_port(interpreter, ["-I", "-B", helper, "--lease", root], [{:line, 32}]) do
      with_port(port, fn -> await_lease(port, callback) end)
    else
      _ -> @lease_unavailable
    end
  end

  defp await_lease(port, callback) do
    receive do
      {^port, {:data, {:eol, "held"}}} -> callback.()
      {^port, {:data, {:eol, "busy"}}} -> {:error, :verification_busy}
      {^port, _result} -> @lease_unavailable
    after
      3_000 -> @lease_unavailable
    end
  end

  @spec run(map(), Path.t(), [[String.t()]], keyword()) :: map()
  def run(project, workspace, steps, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, @timeout_ms)

    with true <- is_integer(timeout) and timeout in 1..@timeout_ms,
         {:ok, interpreter, helper} <- trusted_helper(project, "symphony_verify.py") do
      request = %{
        steps: steps,
        timeout_ms: timeout,
        include_output: Keyword.get(opts, :include_output, false),
        source_sha256: Keyword.get(opts, :source_sha256)
      }

      args = ["-I", "-B", helper, project["state_root"], workspace, Jason.encode!(request)]
      result = execute(interpreter, args, timeout + 6_000, @max_result_bytes)
      decode_result(result, length(steps))
    else
      _ -> @unavailable
    end
  end

  @spec fingerprint(map(), Path.t()) :: {:ok, String.t()} | {:error, :verification_source_unavailable}
  def fingerprint(project, workspace) do
    with {:ok, interpreter, helper} <- trusted_helper(project, "symphony_verify_source.py"),
         args = ["-I", "-B", helper, "--fingerprint", workspace],
         {:ok, <<digest::binary-size(64), ?\n>>} <- execute(interpreter, args, @fingerprint_timeout_ms, 65),
         true <- Regex.match?(~r/\A[0-9a-f]{64}\z/, digest) do
      {:ok, digest}
    else
      _ -> {:error, :verification_source_unavailable}
    end
  end

  defp trusted_helper(project, name) do
    with interpreter when is_binary(interpreter) <- System.find_executable("python3"),
         script when is_binary(script) <- project["helper"],
         helper = Path.join(Path.dirname(script), name),
         {:ok, ^helper} <- PathSafety.canonicalize(helper),
         true <- File.regular?(helper) do
      {:ok, interpreter, helper}
    end
  end

  defp execute(interpreter, args, timeout, max_bytes) do
    with {:ok, port} <- open_port(interpreter, args, []) do
      with_port(port, fn -> collect(port, System.monotonic_time(:millisecond) + timeout, max_bytes, "") end)
    end
  end

  defp open_port(interpreter, args, port_opts) do
    env =
      for {key, _value} <- System.get_env(), key != "PATH" do
        {String.to_charlist(key), false}
      end

    opts =
      [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :use_stdio,
        :hide,
        {:args, Enum.map(args, &String.to_charlist/1)},
        {:env, env}
      ] ++ port_opts

    {:ok, Port.open({:spawn_executable, String.to_charlist(interpreter)}, opts)}
  rescue
    _error in [ArgumentError, ErlangError] -> {:error, :unavailable}
  end

  defp with_port(port, callback) do
    callback.()
  after
    if Port.info(port), do: Port.close(port)
  end

  defp collect(port, deadline, max_bytes, output) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, data}} when byte_size(output) + byte_size(data) <= max_bytes ->
        collect(port, deadline, max_bytes, output <> data)

      {^port, {:exit_status, 0}} ->
        {:ok, output}

      {^port, _result} ->
        {:error, :unavailable}
    after
      remaining -> {:error, :timeout}
    end
  end

  defp decode_result({:ok, output}, count) do
    with {:ok, %{"status" => status, "code" => code, "step" => step, "output" => tail} = result} <- Jason.decode(output),
         true <- status in @statuses and is_integer(code) and is_binary(tail),
         true <- is_nil(step) or (is_integer(step) and step >= 0 and step < count) do
      result
    else
      _ -> @unavailable
    end
  end

  defp decode_result({:error, :timeout}, _count), do: %{@unavailable | "status" => "timed_out", "code" => 124}
  defp decode_result({:error, :unavailable}, _count), do: @unavailable
end
