defmodule AtlasRuntimeBackend.Generator.Example.Struct do
  @moduledoc """
  The example facade's structs, written by hand: what the router needs of a facade's
  struct (`new/1` from decoded JSON, strict; `dump/1` to JSON-ready data). Fields are
  `name: {type, required}`; a type is `:string`, `:integer`, `:boolean`, `:datetime`,
  `{:enum, [atom]}`, `{:model, module}`, `{:list, type}`, `{:one_of, [{name, module}], tag}`
  or `:stream` (any `Enumerable`, never enumerated; dumping one raises, as a boundary's
  `dump/1` does).
  """

  defmacro __using__(fields) do
    quote do
      defstruct unquote(Enum.map(fields, &elem(&1, 0)))

      def __fields__,
        do: for({name, {type, required}} <- unquote(fields), do: {name, type, required})

      def new(params), do: AtlasRuntimeBackend.Generator.Example.Struct.new(__MODULE__, params)
      def dump(value), do: AtlasRuntimeBackend.Generator.Example.Struct.dump(value)
    end
  end

  def new(module, params) when is_map(params) and not is_struct(params) do
    fields = module.__fields__()
    names = Map.new(fields, fn {name, _, _} -> {Atom.to_string(name), name} end)

    unknown =
      for {key, _} <- params,
          not Map.has_key?(names, to_string(key)),
          do: "no field #{inspect(key)}"

    {values, errors} =
      Enum.map_reduce(fields, unknown, fn {name, type, required}, errors ->
        value = Map.get(params, Atom.to_string(name), Map.get(params, name))

        case {value, required} do
          {nil, true} ->
            {{name, nil}, errors ++ ["#{name} is required"]}

          {nil, false} ->
            {{name, nil}, errors}

          {value, _} ->
            case cast(type, value) do
              {:ok, value} -> {{name, value}, errors}
              :error -> {{name, nil}, errors ++ ["#{name} is invalid: #{inspect(value)}"]}
            end
        end
      end)

    if errors == [], do: {:ok, struct(module, values)}, else: {:error, errors}
  end

  def new(_module, params), do: {:error, ["not a map: #{inspect(params)}"]}

  def dump(%module{} = value) do
    for {name, type, _} <- module.__fields__(),
        (item = Map.fetch!(value, name)) != nil,
        into: %{},
        do: {Atom.to_string(name), dump(type, item)}
  end

  defp dump(:stream, _value), do: raise(ArgumentError, "a :stream is never dumped as JSON")
  defp dump(:datetime, value), do: DateTime.to_iso8601(value)
  defp dump({:enum, _}, value), do: Atom.to_string(value)
  defp dump({:model, _}, value), do: dump(value)
  defp dump({:list, inner}, values), do: Enum.map(values, &dump(inner, &1))

  defp dump({:one_of, members, tag}, %module{} = value) do
    {name, _} = List.keyfind(members, module, 1)
    Map.put(dump(value), Atom.to_string(tag), name)
  end

  defp dump(_type, value), do: value

  defp cast(:string, v) when is_binary(v), do: {:ok, v}
  defp cast(:integer, v) when is_integer(v), do: {:ok, v}
  defp cast(:boolean, v) when is_boolean(v), do: {:ok, v}

  defp cast(:datetime, v) when is_binary(v) do
    case DateTime.from_iso8601(v) do
      {:ok, dt, _} -> {:ok, dt}
      _ -> :error
    end
  end

  defp cast({:enum, values}, v) when is_binary(v) do
    case Enum.find(values, &(Atom.to_string(&1) == v)) do
      nil -> :error
      atom -> {:ok, atom}
    end
  end

  defp cast({:model, module}, v) when is_map(v) do
    case module.new(v) do
      {:ok, value} -> {:ok, value}
      _ -> :error
    end
  end

  defp cast({:list, inner}, v) when is_list(v) do
    Enum.reduce_while(v, {:ok, []}, fn item, {:ok, acc} ->
      case cast(inner, item) do
        {:ok, item} -> {:cont, {:ok, acc ++ [item]}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp cast({:one_of, members, tag}, v) when is_map(v) do
    case List.keyfind(members, Map.get(v, Atom.to_string(tag)), 0) do
      {_name, module} -> cast({:model, module}, Map.delete(v, Atom.to_string(tag)))
      nil -> :error
    end
  end

  defp cast(:stream, v) do
    if Enumerable.impl_for(v) != nil and not (is_map(v) and not is_struct(v)),
      do: {:ok, v},
      else: :error
  end

  defp cast(_type, _v), do: :error
end

defmodule AtlasRuntimeBackend.Generator.Example.Types do
  @moduledoc false
  # Field types of the example facade's structs that name other structs.
  @facade AtlasRuntimeBackend.Generator.Example.Facade
  def condition, do: {:enum, [:new, :worn, :"badly-worn"]}

  def place,
    do:
      {:one_of,
       [{"shelf", Module.concat(@facade, Shelf)}, {"branch", Module.concat(@facade, Branch)}],
       :kind}

  def book, do: {:model, Module.concat(@facade, Book)}
  def counts, do: {:model, Module.concat(@facade, Counts)}
end

defmodule AtlasRuntimeBackend.Generator.Example.Facade do
  @moduledoc """
  A neutral example facade for `AtlasRuntimeBackend.Generator.Example.Boundary`, written by
  hand with the module names a boundary facade has (`Facade.<Model>`,
  `Facade.Outcome.<Outcome>`). It refuses a client without the right, or an input it does
  not accept, with a refusal (`Denied`, `Rejected`) rather than an outcome, and tells the
  calling process what it was called with (`{:example_called, capability, client, input}`).
  `scan` answers with the calling process's `:example_scan` (`Process.put/2`), a stream
  of the scanned bytes, or two short pages without one.
  """
  alias AtlasRuntimeBackend.Generator.Example.Struct, as: S
  alias AtlasRuntimeBackend.Generator.Example.Types, as: T
  alias __MODULE__.{Book, Shelf, Branch, Counts, BookChanged, Tick}
  alias __MODULE__.Outcome

  defmodule Shelf do
    @moduledoc false
    use(S, row: {:integer, true})
  end

  defmodule Branch do
    @moduledoc false
    use(S, city: {:string, true})
  end

  defmodule Book do
    @moduledoc false
    use(S,
      book_id: {:string, true},
      title: {:string, true},
      edition: {:integer, true},
      condition: {T.condition(), true},
      place: {T.place(), false},
      due_at: {:datetime, false}
    )
  end

  defmodule LendInput do
    @moduledoc false
    use(S,
      request_key: {:string, false},
      title: {:string, true},
      place: {T.place(), false},
      until: {:datetime, false}
    )
  end

  defmodule FindBookInput do
    @moduledoc false
    use(S, book_id: {:string, true})
  end

  defmodule SearchInput do
    @moduledoc false
    use(S, title: {:string, true})
  end

  defmodule ListBooksInput do
    @moduledoc false
    use(S, condition: {T.condition(), false}, limit: {:integer, false}, lent: {:boolean, false})
  end

  defmodule GiveBackInput do
    @moduledoc false
    use(S, book_id: {:string, true}, note: {:string, false}, hurry: {:boolean, false})
  end

  defmodule WatchInput do
    @moduledoc false
    use(S, from: {:integer, false})
  end

  defmodule AuditInput do
    @moduledoc false
    use(S, [])
  end

  defmodule ScanInput do
    @moduledoc false
    use(S, book_id: {:string, true})
  end

  defmodule DepositInput do
    @moduledoc false
    use(S, book_id: {:string, true}, pages: {:stream, true})
  end

  defmodule Counts do
    @moduledoc false
    use(S, total: {:integer, true}, wait: {:integer, false})
  end

  defmodule BookChanged do
    @moduledoc false
    use(S, sequence: {:integer, true}, book_id: {:string, true})
  end

  defmodule Restart do
    @moduledoc false
    use(S, current_sequence: {:integer, true})
  end

  defmodule Tick do
    @moduledoc false
    use(S, at: {:datetime, true})
  end

  defmodule Outcome do
    @moduledoc false
    defmodule Lent do
      @moduledoc false
      use(S, book: {T.book(), true})
    end

    defmodule Found do
      @moduledoc false
      use(S, book: {T.book(), true})
    end

    defmodule Returned do
      @moduledoc false
      use(S, book: {T.book(), true})
    end

    defmodule Missing do
      @moduledoc false
      use(S, [])
    end

    defmodule Listed do
      @moduledoc false
      use(S, books: {{:list, T.book()}, true})
    end

    defmodule Busy do
      @moduledoc false
      use(S, retry_after: {:integer, true}, counts: {T.counts(), true})
    end

    defmodule Refused do
      @moduledoc false
      use(S,
        reason: {{:enum, [:invalid, :taken, :not_permitted]}, true},
        detail: {:string, false}
      )
    end

    defmodule Counted do
      @moduledoc false
      use(S, total: {:integer, true}, wait: {:integer, false})
    end

    defmodule Watching do
      @moduledoc false
      use(S, [])
    end

    defmodule Restart do
      @moduledoc false
      use(S, current_sequence: {:integer, true})
    end

    defmodule Audited do
      @moduledoc false
      use(S, [])
    end

    defmodule Deposited do
      @moduledoc false
      use(S, book_id: {:string, true}, bytes: {:integer, true}, sha256: {:string, true})
    end

    defmodule Scanned do
      @moduledoc false
      use(S,
        book_id: {:string, true},
        pages: {:integer, true},
        scanned_at: {:datetime, false},
        content: {:stream, true}
      )
    end
  end

  defmodule Denied do
    @moduledoc "What the facade returns, instead of an outcome, to a client without the right."
    defstruct [:capability, :right]
  end

  defmodule Rejected do
    @moduledoc "What the facade returns, instead of an outcome, for an input it does not accept."
    defstruct [:capability, :reasons]
  end

  @rights %{
    lend: :lend,
    find_book: :browse,
    search: :browse,
    list_books: :browse,
    give_back: :lend,
    count: :browse,
    watch: :browse,
    scan: :browse,
    deposit: :lend,
    audit: :audit
  }

  @doc """
  The most bytes `deposit`'s body may have: the calling process's `:example_deposit_limit`
  (`Process.put/2`), else 8 MiB. Asked by the router for each request.
  """
  def deposit_limit, do: Process.get(:example_deposit_limit, 8 * 1_048_576)

  # The pages are read here, chunk by chunk, as they arrive; each chunk's size goes to the
  # calling process (`{:deposit_chunk, bytes}`), and `{:deposit_after, book_id}` once the
  # reading has stopped, however it stopped. "missing" reads nothing; "early" reads one
  # chunk, looks at its first 10 bytes and refuses; "ignored" answers without reading.
  def deposit(client, input) do
    permitted(client, :deposit, input, fn ->
      case input.book_id do
        "missing" ->
          %Outcome.Missing{}

        "ignored" ->
          %Outcome.Deposited{book_id: "ignored", bytes: 0, sha256: ""}

        "early" ->
          try do
            [first] = Enum.take(input.pages, 1)
            send(self(), {:deposit_chunk, byte_size(first)})

            %Outcome.Refused{
              reason: :invalid,
              detail: "starts with #{byte_size(binary_part(first, 0, 10))} bad bytes"
            }
          after
            send(self(), {:deposit_after, "early"})
          end

        id ->
          try do
            {bytes, hash} =
              Enum.reduce(input.pages, {0, :crypto.hash_init(:sha256)}, fn chunk, {n, hash} ->
                send(self(), {:deposit_chunk, byte_size(chunk)})
                {n + byte_size(chunk), :crypto.hash_update(hash, chunk)}
              end)

            sha256 = hash |> :crypto.hash_final() |> Base.encode16(case: :lower)
            %Outcome.Deposited{book_id: id, bytes: bytes, sha256: sha256}
          after
            send(self(), {:deposit_after, id})
          end
      end
    end)
  end

  def lend(client, input) do
    permitted(client, :lend, input, fn ->
      case input.title do
        "busy" ->
          %Outcome.Busy{retry_after: 30, counts: %Counts{total: 3}}

        "taken" ->
          %Outcome.Refused{reason: :taken, detail: "already lent"}

        "odd" ->
          %Outcome.Refused{reason: :invalid}

        "not yours" ->
          %Outcome.Refused{reason: :not_permitted}

        "undeclared" ->
          :undeclared

        "unchecked" ->
          %Rejected{capability: :lend, reasons: ["title is not checked"]}

        title ->
          %Outcome.Lent{book: book(input.request_key || "b1", title, input.place, input.until)}
      end
    end)
  end

  # "reprinted" is in its second edition; every other book in its first.
  def find_book(client, input) do
    permitted(client, :find_book, input, fn ->
      case input.book_id do
        "missing" ->
          %Outcome.Missing{}

        id ->
          book = book(id, "Dune", %Shelf{row: 3}, nil)
          %Outcome.Found{book: %{book | edition: if(id == "reprinted", do: 2, else: 1)}}
      end
    end)
  end

  def search(client, input) do
    permitted(client, :search, input, fn ->
      if input.title == "missing",
        do: %Outcome.Missing{},
        else: %Outcome.Found{book: book("b2", input.title, %Branch{city: "Delft"}, nil)}
    end)
  end

  def list_books(client, input) do
    permitted(client, :list_books, input, fn ->
      %Outcome.Listed{books: List.duplicate(book("b3", "Emma", nil, nil), input.limit || 1)}
    end)
  end

  def give_back(client, input) do
    permitted(client, :give_back, input, fn ->
      if input.book_id == "missing",
        do: %Outcome.Missing{},
        else: %Outcome.Returned{book: book(input.book_id, "Dune", nil, nil)}
    end)
  end

  def count(client) do
    permitted(client, :count, nil, fn -> %Outcome.Counted{total: 2, wait: 5} end)
  end

  # Within the window (from 5 on): watching, and the missed events are on their way.
  def watch(client, input) do
    permitted(client, :watch, input, fn ->
      case input.from do
        from when is_integer(from) and from < 5 ->
          %Outcome.Restart{current_sequence: 9}

        from ->
          send(self(), {:notification, %BookChanged{sequence: (from || 8) + 1, book_id: "b1"}})
          send(self(), {:notification, %Tick{at: ~U[2026-03-01 10:00:00Z]}})
          send(self(), {:notification, :not_an_event})
          %Outcome.Watching{}
      end
    end)
  end

  # The pages go out as the stream the process put under :example_scan, never read here.
  def scan(client, input) do
    permitted(client, :scan, input, fn ->
      case input.book_id do
        "missing" ->
          %Outcome.Missing{}

        id ->
          content = Process.get(:example_scan, ["page 1\n", "page 2\n"])

          %Outcome.Scanned{
            book_id: id,
            pages: 2,
            scanned_at: if(id == "dated", do: ~U[2026-03-01 10:00:00Z]),
            content: content
          }
      end
    end)
  end

  def audit(client, input), do: permitted(client, :audit, input, fn -> %Outcome.Audited{} end)

  defp permitted({_id, rights} = client, capability, input, answer) do
    send(self(), {:example_called, capability, client, input})
    right = Map.fetch!(@rights, capability)

    if right in rights,
      do: answer.(),
      else: %Denied{capability: capability, right: right}
  end

  defp book(id, title, place, due_at),
    do: %Book{
      book_id: id,
      title: title,
      edition: 1,
      condition: :new,
      place: place,
      due_at: due_at
    }
end
