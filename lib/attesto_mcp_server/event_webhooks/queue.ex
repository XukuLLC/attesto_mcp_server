defmodule AttestoMCP.Server.EventWebhooks.Queue do
  @moduledoc false
  # The events of one subscription that are not acknowledged yet, in upstream
  # order, and the watermark in front of them.
  #
  # The watermark is the position a client may safely persist: every event at
  # or before it was acknowledged or given up. Events settle in any order, and
  # the watermark moves only over a settled prefix.

  defstruct [:watermark, entries: [], next_ref: 1]

  @type ref :: pos_integer()
  @type t :: %__MODULE__{watermark: String.t(), entries: [map()], next_ref: ref()}

  @spec new(String.t()) :: t()
  def new(watermark), do: %__MODULE__{watermark: watermark}

  @doc """
  Adds an event. `cursor` is the position after it, or `nil` when the event
  type does not say, in which case only a later entry moves the watermark.
  """
  @spec push(t(), String.t() | nil, map()) :: t()
  def push(%__MODULE__{next_ref: ref} = queue, cursor, item) do
    entry = %{ref: ref, cursor: cursor, settled: false, item: item}
    %{queue | entries: queue.entries ++ [entry], next_ref: ref + 1}
  end

  @doc "Records a position with no event of its own, such as the end of a batch."
  @spec mark(t(), String.t()) :: t()
  def mark(%__MODULE__{next_ref: ref} = queue, cursor) do
    marker = %{ref: ref, cursor: cursor, settled: true, item: nil}

    entries =
      case List.last(queue.entries) do
        %{item: nil} -> List.replace_at(queue.entries, -1, marker)
        _event_or_empty -> queue.entries ++ [marker]
      end

    advance(%{queue | entries: entries, next_ref: ref + 1})
  end

  @doc "Settles an event: it was acknowledged, or the server gave up on it."
  @spec settle(t(), ref()) :: t()
  def settle(queue, ref) do
    queue
    |> map_entry(ref, &%{&1 | settled: true})
    |> advance()
  end

  @spec update(t(), ref(), (map() -> map())) :: t()
  def update(queue, ref, fun), do: map_entry(queue, ref, &%{&1 | item: fun.(&1.item)})

  @doc "Applies `fun` to every event that is not settled."
  @spec update_all(t(), (map() -> map())) :: t()
  def update_all(queue, fun),
    do: Enum.reduce(pending(queue), queue, fn {ref, _item}, acc -> update(acc, ref, fun) end)

  @doc "The events that are not settled, oldest first."
  @spec pending(t()) :: [{ref(), map()}]
  def pending(queue),
    do: for(%{settled: false} = entry <- queue.entries, do: {entry.ref, entry.item})

  @doc """
  The cursor to send with an event. It is the event's own position when
  everything before it is settled, and the watermark otherwise.
  """
  @spec payload_cursor(t(), ref()) :: String.t()
  def payload_cursor(%{entries: [%{ref: ref, cursor: cursor} | _]}, ref) when is_binary(cursor),
    do: cursor

  def payload_cursor(queue, _ref), do: queue.watermark

  defp map_entry(queue, ref, fun) do
    entries = Enum.map(queue.entries, &if(&1.ref == ref, do: fun.(&1), else: &1))
    %{queue | entries: entries}
  end

  defp advance(%{entries: [%{settled: true, cursor: cursor} | rest]} = queue),
    do: advance(%{queue | entries: rest, watermark: cursor || queue.watermark})

  defp advance(queue), do: queue
end
