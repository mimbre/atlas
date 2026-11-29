defmodule AtlasTui.Inbox do
  @moduledoc false

  def new, do: %{subject: nil, request: nil, timer: nil}

  def visible(%{subject: subject} = state, subject), do: {state, []}
  def visible(_state, nil), do: {new(), []}

  def visible(_state, {_, _} = subject) do
    id = Integer.to_string(System.unique_integer([:positive, :monotonic]))
    {%{subject: subject, request: id, timer: nil}, [{:request, id}]}
  end

  def entries(state, message, now \\ System.monotonic_time(:millisecond))

  def entries(
        %{request: id, subject: {kind, key}} = state,
        %{"id" => id, "entries" => entries},
        now
      )
      when is_binary(id) and is_list(entries) do
    ids =
      for %{"subject_kind" => ^kind, "subject_key" => ^key, "key" => id, "read" => false} <-
            entries,
          is_binary(id),
          do: id

    if ids == [] do
      {%{state | request: nil}, []}
    else
      token = make_ref()
      {%{state | request: nil, timer: {token, ids, now + 2_000}}, [{:timer, token}]}
    end
  end

  def entries(%{request: id} = state, %{"id" => id}, _now) when is_binary(id),
    do: {%{state | request: nil}, []}

  def entries(state, _message, _now), do: {state, []}

  def elapsed(state, token, now \\ System.monotonic_time(:millisecond))

  def elapsed(%{subject: {kind, key}, timer: {token, ids, deadline}} = state, token, now)
      when now >= deadline,
      do: {%{state | timer: nil}, [{:viewed, kind, key, ids}]}

  def elapsed(state, _token, _now), do: {state, []}
end
