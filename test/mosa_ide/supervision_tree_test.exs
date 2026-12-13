defmodule MosaIde.SupervisionTreeTest do
  use MosaIdeWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias MosaIde.{DebugSession, Session}

  describe "MosaIde.Supervisor の構成とシャットダウン順序" do
    test "SessionSupervisor と WorkerSupervisor が Endpoint より先に起動されている" do
      children = Supervisor.which_children(MosaIde.Supervisor)
      ids = Enum.map(children, fn {id, _pid, _type, _modules} -> id end)

      assert MosaIde.SessionSupervisor in ids
      assert MosaIde.WorkerSupervisor in ids
      assert MosaIdeWeb.Endpoint in ids

      # Supervisor.which_children/1 は起動の逆順（停止順）で返すため、
      # Endpoint が SessionSupervisor / WorkerSupervisor より先に停止される位置にあること
      endpoint_idx = Enum.find_index(ids, &(&1 == MosaIdeWeb.Endpoint))
      session_sup_idx = Enum.find_index(ids, &(&1 == MosaIde.SessionSupervisor))
      worker_sup_idx = Enum.find_index(ids, &(&1 == MosaIde.WorkerSupervisor))

      assert endpoint_idx < session_sup_idx
      assert endpoint_idx < worker_sup_idx
    end
  end

  describe "MosaIde.SessionSupervisor によるセッション管理" do
    @tag :requires_mosa
    test "EditorLive が起動する Session は SessionSupervisor 配下で管理され、LiveView 終了時に自動停止する", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/editor")
      session_pid = :sys.get_state(view.pid).socket.assigns.session_pid

      assert is_pid(session_pid)
      assert session_pid in supervised_session_pids()

      ref = Process.monitor(session_pid)
      GenServer.stop(view.pid, :normal)

      assert_receive {:DOWN, ^ref, :process, ^session_pid, _reason}, 5_000
      refute session_pid in supervised_session_pids()
    end

    @tag :requires_mosa
    test "DebugSession も SessionSupervisor 配下で起動でき、オーナー終了時に再起動せず終了する" do
      parent = self()

      owner =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      {:ok, debug_pid} =
        DynamicSupervisor.start_child(
          MosaIde.SessionSupervisor,
          {DebugSession, [owner: owner]}
        )

      assert debug_pid in supervised_session_pids()

      ref = Process.monitor(debug_pid)
      send(owner, :stop)

      assert_receive {:DOWN, ^ref, :process, ^debug_pid, _reason}, 5_000
      refute debug_pid in supervised_session_pids()
      assert is_pid(parent)
    end

    test "Session の child_spec が :temporary であり、SessionSupervisor 経由の異常終了で再起動されない" do
      assert %{restart: :temporary} = Session.child_spec([])
      assert %{restart: :temporary} = DebugSession.child_spec([])
    end
  end

  defp supervised_session_pids do
    MosaIde.SessionSupervisor
    |> DynamicSupervisor.which_children()
    |> Enum.map(fn {:undefined, pid, _type, _modules} -> pid end)
    |> Enum.filter(&is_pid/1)
  end
end
