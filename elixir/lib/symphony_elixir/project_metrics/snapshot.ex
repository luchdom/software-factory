defmodule SymphonyElixir.ProjectMetrics.Snapshot do
  @moduledoc false

  @version 1
  @retention_days 14
  @day_us 86_400_000_000
  @max_time 253_402_300_799_999_999
  @epoch ~D[1970-01-01]
  @outcomes ~w(completed failed interrupted)
  @unavailable [:unbound_project, :collector_unavailable]

  @spec new(String.t(), integer()) :: map()
  def new(project, now) do
    %{
      "version" => @version,
      "project_id" => project,
      "collection_started_at" => now,
      "coverage_through" => nil,
      "days" => %{},
      "attempts" => %{},
      "streams" => %{}
    }
  end

  @spec valid?(term(), String.t()) :: boolean()
  def valid?(
        %{
          "version" => @version,
          "project_id" => project,
          "collection_started_at" => started,
          "coverage_through" => through,
          "days" => days,
          "attempts" => attempts,
          "streams" => streams
        } = saved,
        project
      ) do
    map_size(saved) == 7 and valid_time?(started) and valid_time?(through) and through >= started and
      valid_entries?(days, &valid_day?/2) and valid_entries?(attempts, &valid_attempt?/2) and
      valid_entries?(streams, &valid_stream?(&1, &2, attempts))
  end

  def valid?(_saved, _project), do: false

  @spec valid_id?(term()) :: boolean()
  def valid_id?(id), do: is_binary(id) and byte_size(id) in 1..160 and String.valid?(id)

  @spec recover(map(), String.t(), integer(), boolean()) :: map()
  def recover(data, session, now, reconnect?) do
    Enum.reduce(data["attempts"], data, fn
      {id, %{"outcome" => nil} = attempt}, acc ->
        recover_owner(acc, id, attempt, session, now, reconnect?)

      {_id, _attempt}, acc ->
        acc
    end)
  end

  defp recover_owner(data, id, attempt, session, now, reconnect?) do
    case {live_owner?(attempt, session), reconnect?} do
      {true, true} -> put_stream_gaps(data, id, data["coverage_through"])
      {true, false} -> data
      {false, _} -> recover_attempt(data, id, attempt, now)
    end
  end

  @spec start_attempt(map(), String.t(), String.t(), pid(), String.t(), integer()) :: tuple() | :unchanged
  def start_attempt(data, id, issue, owner, session, at) when is_pid(owner) do
    case data["attempts"][id] do
      nil ->
        data = recover_replaced(data, issue, at)

        attempt = %{
          "issue_id" => issue,
          "owner" => owner |> :erlang.pid_to_list() |> to_string(),
          "session" => session,
          "started_at" => at,
          "last_activity_at" => at,
          "outcome" => nil,
          "finished_at" => nil,
          "recovered_at" => nil
        }

        {:ok, touch(put_in(data, ["attempts", id], attempt), at), :ok}

      %{"issue_id" => ^issue} ->
        :unchanged

      _ ->
        {:error, :invalid_attempt}
    end
  end

  def start_attempt(_data, _id, _issue, _owner, _session, _at), do: {:error, :invalid_attempt}

  @spec bind_thread(map(), String.t(), {String.t(), String.t()}, String.t(), integer()) :: tuple() | :unchanged
  def bind_thread(data, id, {thread, counter}, mode, at) do
    prior = data["streams"][thread]

    with {:ok, _attempt} <- running_attempt(data, id, at),
         :bind <- validate_binding(data, id, counter, mode, prior, at) do
      bind_stream(data, id, thread, counter, mode, prior, at)
    end
  end

  @spec observe(map(), String.t(), {String.t(), String.t()}, [non_neg_integer()] | nil, integer()) :: tuple()
  def observe(data, id, {thread, counter}, total, at) do
    with {:ok, _attempt} <- running_attempt(data, id, at),
         {:ok, stream} <- active_stream(data, id, thread, counter, at) do
      project_sample(data, id, thread, stream, total, at)
    end
  end

  @spec activity(map(), String.t(), integer()) :: tuple() | :unchanged
  def activity(data, id, at) do
    with {:ok, attempt} <- running_attempt(data, id, at) do
      if at > attempt["last_activity_at"], do: {:ok, record_activity(data, id, at), :ok}, else: :unchanged
    end
  end

  @spec gap(map(), String.t(), integer()) :: tuple()
  def gap(data, id, at) do
    with {:ok, attempt} <- running_attempt(data, id, at) do
      data =
        data
        |> put_stream_gaps(id, attempt["last_activity_at"])
        |> record_activity(id, at)
        |> mark_partial(attempt["last_activity_at"], at)

      {:ok, data, :ok}
    end
  end

  @spec finish_attempt(map(), String.t(), String.t(), integer()) :: tuple() | :unchanged
  def finish_attempt(data, id, outcome, at) do
    case data["attempts"][id] do
      %{"finished_at" => nil, "last_activity_at" => last} = attempt when at >= last ->
        finished = %{attempt | "outcome" => outcome, "finished_at" => at, "recovered_at" => nil}

        data = data |> mark_unobserved(id, attempt, at) |> put_in(["attempts", id], finished) |> touch(at)
        {:ok, data, :ok}

      %{"finished_at" => finish} when is_integer(finish) ->
        :unchanged

      %{} ->
        {:error, :stale_observation}

      nil ->
        {:error, :unknown_attempt}
    end
  end

  @spec failed_write(map(), integer()) :: map()
  def failed_write(data, now) do
    from = data["coverage_through"] || now

    data
    |> mark_partial(from, now)
    |> put_stream_gaps(nil, from)
    |> prune(now)
  end

  @spec advance(map(), integer() | nil, integer()) :: map()
  def advance(data, span_start, now) do
    through = max(data["coverage_through"] || now, now)
    from = span_start || through

    data =
      Enum.reduce(recent_days(from, through), data, fn index, acc ->
        start = index * @day_us
        duration = min(through, start + @day_us) - max(from, start)

        update_day(acc, index, fn row ->
          %{row | "seen" => true, "covered_us" => min(@day_us, row["covered_us"] + duration)}
        end)
      end)

    data
    |> Map.put("coverage_through", through)
    |> prune(through)
  end

  @spec health(map() | nil, atom() | nil) :: map()
  def health(data, error) do
    health =
      case error do
        nil -> :ok
        code when code in @unavailable -> :unavailable
        _ -> :degraded
      end

    %{health: health, code: error, collection_started_at: iso_time(data["collection_started_at"]), coverage_through: iso_time(data["coverage_through"])}
  end

  @spec window(map() | nil, atom() | nil, pos_integer(), integer()) :: map()
  def window(saved, error, count, now) do
    current = day(now)
    first = current - count + 1

    data =
      Enum.reduce((saved && saved["attempts"]) || %{}, saved, fn
        {id, %{"outcome" => nil} = attempt}, acc -> mark_unobserved(acc, id, attempt, now)
        {_id, _attempt}, acc -> acc
      end)

    dated = for {_id, %{"finished_at" => at} = attempt} <- data["attempts"] || %{}, is_integer(at), day(at) in first..current, do: attempt
    by_day = Enum.group_by(dated, &day(&1["finished_at"]))

    days =
      Enum.map(first..current, fn index ->
        row = data["days"][day_key(index)]
        render_day(index, current, row, Map.get(by_day, index, []))
      end)

    health(saved, error)
    |> Map.merge(%{days: days, totals: totals(days, dated), undated_interruptions: undated(data, first, current)})
  end

  defp running_attempt(data, id, at) do
    case data["attempts"][id] do
      %{"outcome" => nil, "started_at" => start} = attempt when at >= start -> {:ok, attempt}
      %{"outcome" => nil} -> {:error, :stale_observation}
      %{} -> {:error, :closed_attempt}
      nil -> {:error, :unknown_attempt}
    end
  end

  defp validate_binding(_data, _id, _counter, _mode, nil, _at), do: :bind

  defp validate_binding(_data, _id, counter, _mode, %{"retired" => retired}, _at) when is_map_key(retired, counter),
    do: {:error, :stale_observation}

  defp validate_binding(_data, id, counter, _mode, %{"counter" => counter, "attempt_id" => id}, _at), do: :unchanged

  defp validate_binding(_data, _id, counter, "fresh", %{"counter" => counter}, _at), do: {:error, :thread_already_bound}

  defp validate_binding(_data, _id, counter, mode, %{"counter" => current}, _at) when current != counter and mode != "fresh",
    do: {:error, :stale_observation}

  defp validate_binding(data, id, _counter, _mode, %{"attempt_id" => owner, "bound_at" => bound, "sample_at" => sample}, at) do
    cond do
      owner != id and is_nil(data["attempts"][owner]["outcome"]) -> {:error, :thread_already_bound}
      at < max(bound, sample || bound) -> {:error, :stale_observation}
      true -> :bind
    end
  end

  defp bind_stream(data, id, thread, counter, mode, prior, at) do
    {total, sample_at} = baseline(mode, prior)
    {data, retired} = retire_counter(data, counter, prior, at)

    stream = %{
      "attempt_id" => id,
      "counter" => counter,
      "retired" => retired,
      "mode" => mode,
      "total" => total,
      "sample_at" => sample_at,
      "bound_at" => at,
      "gap_at" => sample_at
    }

    {:ok, data |> put_in(["streams", thread], stream) |> record_activity(id, at), :ok}
  end

  defp retire_counter(data, counter, %{"counter" => current, "retired" => retired} = prior, at) when current != counter do
    {mark_missing_usage(data, prior, at), Map.put(retired, current, true)}
  end

  defp retire_counter(data, _counter, prior, _at), do: {data, prior["retired"] || %{}}

  defp baseline("fresh", _prior), do: {[0, 0], nil}
  defp baseline("continued", %{"sample_at" => at, "total" => total}) when is_integer(at), do: {total, at}
  defp baseline(_mode, _prior), do: {nil, nil}

  defp active_stream(data, id, thread, counter, at) do
    case data["streams"][thread] do
      %{"attempt_id" => ^id, "counter" => ^counter, "bound_at" => bound, "sample_at" => sample} = stream
      when at >= bound and (is_nil(sample) or at >= sample) ->
        {:ok, stream}

      %{"attempt_id" => ^id} ->
        {:error, :stale_observation}

      _ ->
        {:error, :unknown_thread}
    end
  end

  defp project_sample(data, id, scope, %{"mode" => "unsupported"} = stream, _total, at) do
    partial_sample(data, id, scope, stream, at, {:error, :unsupported_usage})
  end

  defp project_sample(data, id, scope, stream, nil, at) do
    partial_sample(data, id, scope, stream, at, {:error, :invalid_usage})
  end

  defp project_sample(data, id, scope, %{"total" => [previous_input, previous_output]} = stream, [input, output], at)
       when input < previous_input or output < previous_output do
    partial_sample(data, id, scope, stream, at, :ok)
  end

  defp project_sample(data, id, scope, stream, total, at) do
    data =
      data
      |> record_activity(id, at)
      |> sample_delta(stream, total, at)
      |> put_in(["streams", scope], %{stream | "total" => total, "sample_at" => at, "gap_at" => nil})

    {:ok, data, :ok}
  end

  defp sample_delta(data, %{"total" => nil} = stream, _total, at), do: mark_partial(data, stream_start(stream), at)

  defp sample_delta(data, %{"total" => [prior_input, prior_output]} = stream, [input, output], at) do
    data =
      if stream["gap_at"] || (is_nil(stream["sample_at"]) and day(stream["bound_at"]) != day(at)) do
        mark_partial(data, stream_start(stream), at)
      else
        data
      end

    update_day(data, day(at), fn row ->
      %{row | "input_tokens" => (row["input_tokens"] || 0) + input - prior_input, "output_tokens" => (row["output_tokens"] || 0) + output - prior_output}
    end)
  end

  defp partial_sample(data, id, scope, stream, at, reply) do
    from = stream_start(stream)

    data =
      data
      |> put_in(["streams", scope, "gap_at"], from)
      |> record_activity(id, at)
      |> mark_partial(from, at)

    {:ok, data, reply}
  end

  defp stream_start(stream), do: stream["gap_at"] || stream["sample_at"] || stream["bound_at"]

  defp record_activity(data, id, at) do
    data |> update_in(["attempts", id, "last_activity_at"], &max(&1, at)) |> touch(at)
  end

  defp recover_replaced(data, issue, now) do
    Enum.reduce(data["attempts"], data, fn
      {id, %{"outcome" => nil, "issue_id" => ^issue} = attempt}, acc -> recover_attempt(acc, id, attempt, now)
      {_id, _attempt}, acc -> acc
    end)
  end

  defp recover_attempt(data, id, attempt, now) do
    from = attempt["last_activity_at"]
    recovered = %{attempt | "outcome" => "interrupted", "recovered_at" => max(from, now)}

    data |> mark_unobserved(id, attempt, now) |> mark_partial(from, now) |> put_in(["attempts", id], recovered)
  end

  defp mark_unobserved(data, id, attempt, until_at) do
    case Enum.filter(data["streams"], fn {_scope, stream} -> stream["attempt_id"] == id end) do
      [] ->
        mark_partial(data, attempt["started_at"], until_at)

      streams ->
        Enum.reduce(streams, data, fn {_scope, stream}, acc -> mark_missing_usage(acc, stream, until_at) end)
    end
  end

  defp put_stream_gaps(data, id, from) do
    streams =
      Map.new(data["streams"], fn {scope, stream} ->
        {scope, gap_if_active(data["attempts"], stream, id, from)}
      end)

    %{data | "streams" => streams}
  end

  defp gap_if_active(attempts, %{"attempt_id" => owner} = stream, id, from) do
    if (is_nil(id) or owner == id) and is_nil(attempts[owner]["outcome"]) do
      %{stream | "gap_at" => stream["gap_at"] || from}
    else
      stream
    end
  end

  defp mark_missing_usage(data, stream, until_at) do
    if stream["gap_at"] || is_nil(stream["sample_at"]), do: mark_partial(data, stream_start(stream), until_at), else: data
  end

  defp live_owner?(%{"session" => session, "owner" => owner}, session) do
    pid = saved_pid(owner)
    is_pid(pid) and node(pid) == node() and Process.alive?(pid)
  end

  defp live_owner?(_attempt, _session), do: false

  defp touch(data, at), do: update_day(data, day(at), &%{&1 | "seen" => true})

  defp mark_partial(data, from, until_at) do
    Enum.reduce(recent_days(from, until_at), data, &update_day(&2, &1, fn row -> %{row | "partial" => true} end))
  end

  defp update_day(data, index, update) do
    default = %{"seen" => false, "covered_us" => 0, "partial" => false, "input_tokens" => nil, "output_tokens" => nil}
    update_in(data, ["days"], &Map.update(&1, day_key(index), update.(default), update))
  end

  defp recent_days(from, until_at) do
    last = day(until_at)
    first = max(day(from), last - @retention_days + 1)
    first..last//1
  end

  defp prune(data, now) do
    oldest = day(now) - @retention_days + 1

    attempts =
      Map.reject(data["attempts"], fn {_id, attempt} ->
        is_binary(attempt["outcome"]) and day(attempt["finished_at"] || attempt["last_activity_at"]) < oldest
      end)

    days = Map.reject(data["days"], fn {key, _row} -> String.to_integer(key) < oldest end)
    streams = Map.filter(data["streams"], fn {_scope, stream} -> Map.has_key?(attempts, stream["attempt_id"]) end)
    %{data | "attempts" => attempts, "days" => days, "streams" => streams}
  end

  defp render_day(index, current, row, dated) do
    coverage =
      case row do
        %{"seen" => true, "covered_us" => @day_us, "partial" => false} when index < current -> :complete
        %{"seen" => true} -> :partial
        _ -> :missing
      end

    counts = frequencies(dated)

    %{
      date: @epoch |> Date.add(index) |> Date.to_iso8601(),
      coverage: coverage,
      input_tokens: recorded(row["input_tokens"], coverage),
      output_tokens: recorded(row["output_tokens"], coverage),
      completed: observed_count(counts, "completed", coverage),
      failed: observed_count(counts, "failed", coverage),
      interrupted: observed_count(counts, "interrupted", coverage)
    }
  end

  defp recorded(nil, :complete), do: 0
  defp recorded(value, _coverage), do: value

  defp observed_count(_counts, _status, :missing), do: nil
  defp observed_count(counts, status, _coverage), do: Map.get(counts, status, 0)

  defp totals(days, dated) do
    counts = frequencies(dated)
    completed = Map.get(counts, "completed", 0)
    finished = length(dated)

    %{
      input_tokens: sum_recorded(days, :input_tokens),
      output_tokens: sum_recorded(days, :output_tokens),
      completed: completed,
      failed: Map.get(counts, "failed", 0),
      interrupted: Map.get(counts, "interrupted", 0),
      finished: finished,
      median_duration_seconds: median(dated),
      success_rate: if(finished > 0, do: completed / finished)
    }
  end

  defp frequencies(dated), do: Enum.frequencies_by(dated, & &1["outcome"])

  defp sum_recorded(days, field) do
    values = days |> Enum.map(&Map.fetch!(&1, field)) |> Enum.reject(&is_nil/1)
    if values != [], do: Enum.sum(values)
  end

  defp median([]), do: nil

  defp median(dated) do
    sorted = dated |> Enum.map(&(&1["finished_at"] - &1["started_at"])) |> Enum.sort()
    middle = div(length(sorted), 2)

    if rem(length(sorted), 2) == 0 do
      (Enum.at(sorted, middle - 1) + Enum.at(sorted, middle)) / 2_000_000
    else
      Enum.at(sorted, middle) / 1_000_000
    end
  end

  defp undated(data, first, current) do
    for {_id, %{"recovered_at" => recovered, "last_activity_at" => last}} <- data["attempts"] || %{},
        is_integer(recovered),
        day(last) in first..current do
      %{last_activity_at: iso_time(last), recovered_at: iso_time(recovered)}
    end
    |> Enum.sort_by(& &1.last_activity_at, :desc)
  end

  defp day(at), do: div(at, @day_us)
  defp day_key(index), do: Integer.to_string(index)

  defp iso_time(nil), do: nil
  defp iso_time(at), do: at |> DateTime.from_unix!(:microsecond) |> DateTime.to_iso8601()

  defp valid_time?(time), do: is_integer(time) and time in 0..@max_time
  defp valid_optional_time?(time), do: is_nil(time) or valid_time?(time)
  defp valid_count?(count), do: is_integer(count) and count >= 0

  defp valid_entries?(map, check), do: is_map(map) and Enum.all?(map, fn {key, value} -> check.(key, value) end)

  defp valid_day?(
         key,
         %{
           "seen" => seen,
           "covered_us" => covered,
           "partial" => partial,
           "input_tokens" => input,
           "output_tokens" => output
         } = row
       ) do
    map_size(row) == 5 and is_boolean(seen) and is_boolean(partial) and
      is_integer(covered) and covered in 0..@day_us and valid_counts?(input, output) and valid_day_key?(key)
  end

  defp valid_day?(_key, _row), do: false

  defp valid_day_key?(key) do
    case Integer.parse(key) do
      {index, ""} -> index in 0..div(@max_time, @day_us) and day_key(index) == key
      _ -> false
    end
  end

  defp valid_attempt?(id, %{"issue_id" => issue, "owner" => owner, "session" => session, "started_at" => started, "last_activity_at" => last} = attempt) do
    map_size(attempt) == 8 and valid_id?(id) and valid_id?(issue) and valid_id?(session) and
      is_pid(saved_pid(owner)) and
      valid_time?(started) and valid_time?(last) and last >= started and valid_finish?(attempt, last)
  end

  defp valid_attempt?(_id, _attempt), do: false

  defp saved_pid(owner) when is_binary(owner) do
    owner |> String.to_charlist() |> :erlang.list_to_pid()
  rescue
    ArgumentError -> nil
  end

  defp saved_pid(_owner), do: nil

  defp valid_finish?(%{"outcome" => nil, "finished_at" => nil, "recovered_at" => nil}, _last), do: true
  defp valid_finish?(%{"outcome" => "interrupted", "finished_at" => nil, "recovered_at" => at}, last), do: valid_time?(at) and at >= last
  defp valid_finish?(%{"outcome" => outcome, "finished_at" => at, "recovered_at" => nil}, last), do: outcome in @outcomes and valid_time?(at) and at >= last
  defp valid_finish?(_attempt, _last), do: false

  defp valid_stream?(thread, %{"attempt_id" => id, "counter" => counter, "retired" => retired} = stream, attempts) do
    map_size(stream) == 8 and valid_id?(thread) and valid_id?(counter) and
      Map.has_key?(attempts, id) and valid_entries?(retired, fn key, value -> valid_id?(key) and value == true end) and
      valid_sample?(stream)
  end

  defp valid_stream?(_scope, _stream, _attempts), do: false

  defp valid_sample?(%{"mode" => mode, "sample_at" => sample, "bound_at" => bound, "gap_at" => gap, "total" => total}) do
    mode in ~w(fresh continued unknown unsupported) and valid_time?(bound) and
      valid_optional_time?(sample) and valid_optional_time?(gap) and valid_total?(total)
  end

  defp valid_sample?(_sample), do: false

  defp valid_total?(nil), do: true
  defp valid_total?([input, output]), do: valid_count?(input) and valid_count?(output)
  defp valid_total?(_total), do: false
  defp valid_counts?(nil, nil), do: true
  defp valid_counts?(input, output), do: valid_count?(input) and valid_count?(output)
end
