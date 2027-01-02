defmodule QueryPages do
  defstruct [:user, :pending, :result, :error]

  def switch(%{user: id} = state, id), do: state
  def switch(_, id), do: %__MODULE__{user: id}

  def run(state, user, query) do
    state |> switch(user) |> start(query, nil, [])
  end

  def next(
        %{user: user, pending: nil, result: %{token: token, query: query, pages: rows}} = state,
        user
      )
      when is_binary(token) and token != "", do: start(state, query, token, rows)

  def next(state, user), do: {:unavailable, switch(state, user)}

  defp start(state, query, token, pages) do
    request = %{id: make_ref(), user: state.user, query: query, token: token}
    {request, %{state | pending: {request, pages}, error: nil}}
  end

  def finish(%{pending: {%{user: user} = request, pages}, user: user} = state, request, outcome) do
    case outcome do
      {:ok, rows, token} ->
        result = %{query: request.query, user: user, pages: pages ++ [rows], token: token}
        %{state | pending: nil, result: result}

      {:error, reason} ->
        %{state | pending: nil, error: reason}
    end
  end

  def finish(state, _, _), do: state
end
