defmodule AtlasTui.Inbox do
  @moduledoc false

  def new, do: %{subject: nil, generation: nil, request: nil, timer: nil, write: nil, ready: nil}

  def visible(%{subject: subject} = state, subject), do: {state, []}
  def visible(state, nil), do: {%{new() | write: state.write}, []}

  def visible(state, {_, _} = subject) do
    request(%{new() | subject: subject, generation: make_ref(), write: state.write})
  end

  defp request(state) do
    id = Integer.to_string(System.unique_integer([:positive, :monotonic]))
    {%{state | request: id, timer: nil}, [{:request, id}]}
  end

  def entries(state, message, now \\ System.monotonic_time(:millisecond))

  def entries(
        %{request: id, subject: {kind, key}} = state,
        %{"id" => id, "entries" => entries},
        now
      )
      when is_binary(id) and is_list(entries) do
    ids =
      for %{"subject_kind" => ^kind, "subject_key" => ^key, "key" => occurrence, "read" => false} <-
            entries,
          is_binary(occurrence),
          do: occurrence

    if ids == [] do
      {%{state | request: nil}, []}
    else
      token = make_ref()
      {%{state | request: nil, timer: {token, ids, now + 2_000}}, [{:timer, token}]}
    end
  end

  def entries(%{request: id} = state, %{"id" => id}, _now) when is_binary(id) do
    token = make_ref()
    {%{state | request: nil, timer: {:retry_entries, token}}, [{:retry, token}]}
  end

  def entries(state, _message, _now), do: {state, []}

  def elapsed(state, token, now \\ System.monotonic_time(:millisecond))

  def elapsed(%{timer: {token, ids, deadline}} = state, token, now) when now >= deadline do
    submit(%{state | timer: nil}, ids)
  end

  def elapsed(state, _token, _now), do: {state, []}

  def retry(%{timer: {:retry_entries, token}} = state, token), do: request(state)

  def retry(%{timer: {:retry_write, token, ids}} = state, token),
    do: submit(%{state | timer: nil}, ids)

  def retry(state, _token), do: {state, []}

  def result(%{write: nil} = state, _result), do: {state, []}

  def result(%{write: {generation, ids}} = state, result) do
    state = %{state | write: nil}

    cond do
      state.ready != nil ->
        submit(%{state | ready: nil}, state.ready)

      result == "refused" and generation == state.generation and state.subject != nil ->
        token = make_ref()
        {%{state | timer: {:retry_write, token, ids}}, [{:retry, token}]}

      true ->
        {state, []}
    end
  end

  defp submit(%{subject: {kind, key}, write: nil} = state, ids) do
    {%{state | write: {state.generation, ids}}, [{:viewed, kind, key, ids}]}
  end

  defp submit(state, ids), do: {%{state | ready: ids}, []}
end
