Code.require_file("writers.exs", __DIR__)
ExUnit.start()

defmodule WriterChoiceTest do
  use ExUnit.Case, async: true

  test "existing opt-outs and new explicit choices take priority in both directions" do
    store =
      WriterChoice.upgrade(%{1 => false, 2 => true})
      |> WriterChoice.insert(3, %{})
      |> WriterChoice.insert(4, %{storage_write: false})

    assert store.sources == %{1 => false, 2 => true, 3 => nil, 4 => false}

    for flag <- [true, false] do
      assert WriterChoice.resolve(store.sources[1], flag) == :streaming
      assert WriterChoice.resolve(store.sources[2], flag) == :storage_write
      assert WriterChoice.resolve(store.sources[4], flag) == :streaming
    end

    assert WriterChoice.resolve(store.sources[3], false) == :streaming
    assert WriterChoice.resolve(store.sources[3], true) == :storage_write
  end

  test "rolling back resets inherited values and future defaults only" do
    result =
      WriterChoice.upgrade(%{1 => false, 2 => true})
      |> WriterChoice.insert(3, %{})
      |> WriterChoice.rollback()
      |> WriterChoice.insert(4, %{})

    assert result.sources == %{1 => false, 2 => true, 3 => false, 4 => false}
  end
end
