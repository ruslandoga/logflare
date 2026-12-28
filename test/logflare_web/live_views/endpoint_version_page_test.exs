defmodule LogflareWeb.EndpointVersionPageTest do
  use ExUnit.Case, async: true

  alias LogflareWeb.EndpointsVersionsLive
  alias Phoenix.LiveView.AsyncResult

  test "a late page or failure cannot overwrite the first page after a restore" do
    socket = history(AsyncResult.ok(nil))
    old_page = {:ok, {[%PaperTrail.Version{id: 25}], nil}}

    assert {:noreply, ^socket} =
             EndpointsVersionsLive.handle_async(:load_more_versions, old_page, socket)

    assert {:noreply, ^socket} =
             EndpointsVersionsLive.handle_async(:load_more_versions, {:exit, :timeout}, socket)
  end

  test "a requested page advances the cursor" do
    socket = history(AsyncResult.loading())
    page = {:ok, {[%PaperTrail.Version{id: 26}], 26}}

    assert {:noreply, updated} =
             EndpointsVersionsLive.handle_async(:load_more_versions, page, socket)

    assert updated.assigns.next_cursor_id == 26
    assert updated.assigns.load_more_versions.ok?
  end

  defp history(load_state) do
    %Phoenix.LiveView.Socket{
      private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}},
      assigns: %{__changed__: %{}, flash: %{}, next_cursor_id: 27, load_more_versions: load_state}
    }
    |> Phoenix.LiveView.stream(:versions, [%PaperTrail.Version{id: 27}], reset: true)
  end
end
