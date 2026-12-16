defmodule AttestoMCP.Server.Schema.ValidationMessage do
  @moduledoc false

  alias JSV.ErrorFormatter

  @fallback "Tool arguments failed inputSchema validation."
  @max_lines 20
  @max_bytes 2_048
  @cause_level ErrorFormatter.level_cause()
  @keywords ~w(
    type enum const format pattern multipleOf minimum maximum exclusiveMinimum exclusiveMaximum
    minLength maxLength minProperties maxProperties minItems maxItems uniqueItems
    contains minContains maxContains anyOf oneOf not
  )a
  @false_subschema_keywords ~w(
    properties patternProperties additionalProperties unevaluatedProperties propertyNames
    items prefixItems additionalItems unevaluatedItems then else
  )a

  def fallback, do: @fallback

  def format(%JSV.ValidationError{errors: errors}) do
    case Enum.flat_map(errors, &violations/1) do
      [] -> @fallback
      violations -> render(violations)
    end
  end

  # Read locations and keywords directly. JSV's rendered messages can include
  # input values. The wrapper errors for properties and items add no violations.
  defp violations(%{kind: :required, data_path: path, args: args}) do
    for key <- Enum.uniq(args[:required]), do: {[key | path], :required}
  end

  defp violations(%{kind: :dependentRequired, data_path: path, args: args}) do
    for key <- Enum.uniq(args[:missing]), do: {[key | path], :dependentRequired}
  end

  defp violations(%{kind: :allOf, args: args}) do
    for {_index, branch} <- args[:invalidated],
        error <- List.flatten(branch),
        violation <- violations(error),
        do: violation
  end

  defp violations(%{kind: :jsv@if, args: args}) do
    args[:after_errors] |> List.flatten() |> Enum.flat_map(&violations/1)
  end

  defp violations(%{kind: :boolean_schema, data_path: path, eval_path: [step | _], args: args}) do
    case Keyword.get(args, :keyword, step) do
      keyword when keyword in @false_subschema_keywords -> [{path, keyword}]
      "then" -> [{path, :then}]
      "else" -> [{path, :else}]
      _ -> []
    end
  end

  defp violations(%{kind: :minContains, data_path: path, args: args}) do
    keyword = if args[:min_contains] == 1, do: :contains, else: :minContains
    [{path, keyword}]
  end

  defp violations(%{kind: keyword, data_path: path, args: args}) when keyword in @keywords do
    if Keyword.get(args, :level, @cause_level) >= @cause_level, do: [{path, keyword}], else: []
  end

  defp violations(_error), do: []

  defp render(violations) do
    # Account for a newline after each line, with one extra byte for the last.
    {lines, remaining} = Enum.reduce_while(violations, {[], @max_bytes + 1}, &take_line/2)

    lines
    |> add_summary(remaining, length(violations) - length(lines))
    |> Enum.reverse()
    |> Enum.join("\n")
  end

  defp take_line(_violation, {lines, _remaining} = acc) when length(lines) == @max_lines,
    do: {:halt, acc}

  defp take_line({path, keyword}, {lines, remaining} = acc) do
    # A segment already over budget cannot fit after pointer escaping.
    if Enum.any?(path, &(is_binary(&1) and byte_size(&1) >= remaining)) do
      {:cont, acc}
    else
      line = pointer(path) <> ": " <> Atom.to_string(keyword)
      left = remaining - byte_size(line) - 1

      if left >= 0, do: {:cont, {[line | lines], left}}, else: {:cont, acc}
    end
  end

  defp add_summary(lines, _remaining, 0), do: lines

  defp add_summary(lines, remaining, omitted) do
    summary = if omitted == 1, do: "1 more violation.", else: "#{omitted} more violations."

    if length(lines) < @max_lines and byte_size(summary) < remaining do
      [summary | lines]
    else
      [last | rest] = lines
      add_summary(rest, remaining + byte_size(last) + 1, omitted + 1)
    end
  end

  defp pointer([]), do: "#"

  defp pointer(path) do
    "#" <> pointer = ErrorFormatter.format_data_path(path)

    # A fragment keeps control characters and line separators out of the text
    # while preserving the original pointer.
    if Regex.match?(~r/[\p{C}\p{Zl}\p{Zp}]/u, pointer) do
      "#" <> URI.encode(pointer, &(&1 == ?/ or URI.char_unreserved?(&1)))
    else
      pointer
    end
  end
end
