defmodule AttestoMCP.Server.Schema.RefBudget do
  @moduledoc false

  @budget_key :attesto_mcp_schema_ref_budget

  @spec init(non_neg_integer()) :: :ok
  def init(limit) when is_integer(limit) and limit >= 0 do
    Process.put(@budget_key, limit)
    :ok
  end

  @spec consume!() :: :ok
  def consume! do
    case Process.get(@budget_key) do
      nil ->
        :ok

      0 ->
        throw({__MODULE__, :ref_resolution_limit})

      remaining when is_integer(remaining) and remaining > 0 ->
        Process.put(@budget_key, remaining - 1)
        :ok
    end
  end
end

defmodule AttestoMCP.Server.Schema.Core202012 do
  @moduledoc false
  use JSV.Vocabulary, priority: 100

  alias AttestoMCP.Server.Schema.RefBudget
  alias JSV.Validator
  alias JSV.Vocabulary.V202012.Core

  @impl true
  defdelegate init_validators(opts), to: Core

  @impl true
  defdelegate handle_keyword(pair, acc, builder, raw_schema), to: Core

  @impl true
  defdelegate finalize_validators(acc), to: Core

  @impl true
  def validate(data, vds, vctx) do
    Validator.reduce(vds, data, vctx, fn {:ref, eval_path, ref}, data, vctx ->
      RefBudget.consume!()
      Validator.validate_ref(data, ref, eval_path, vctx)
    end)
  end
end

defmodule AttestoMCP.Server.Schema.Draft7Core do
  @moduledoc false
  use JSV.Vocabulary, priority: 100

  alias AttestoMCP.Server.Schema.Core202012
  alias JSV.Vocabulary.V7.Core

  @impl true
  defdelegate init_validators(opts), to: Core

  @impl true
  defdelegate handle_keyword(pair, acc, builder, raw_schema), to: Core

  @impl true
  defdelegate finalize_validators(acc), to: Core

  @impl true
  defdelegate validate(data, vds, vctx), to: Core202012
end
