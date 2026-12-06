defmodule MosaIdeWeb.BuildArtifactControllerTest do
  use MosaIdeWeb.ConnCase, async: true

  alias MosaIde.{BuildArtifactStore, Builder}

  defmodule MockArtifactStore do
    use GenServer

    def start_link(reply) do
      GenServer.start_link(__MODULE__, reply)
    end

    @impl true
    def init(reply), do: {:ok, reply}

    @impl true
    def handle_call({:fetch, _token}, _from, reply) do
      {:reply, reply, reply}
    end
  end

  setup do
    token = :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)
    tmp_dir = Path.join(System.tmp_dir!(), "artifact_ctrl_test_#{token}")
    File.mkdir!(tmp_dir)

    on_exit(fn ->
      File.rm_rf!(tmp_dir)
    end)

    {:ok, tmp_dir: tmp_dir}
  end

  describe "GET /builds/:token/download" do
    test "既定ストア経由でバイナリを取得でき、TTL 内なら複数回ダウンロードできる", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      payload = <<0, 1, 2, "HELLO_MOSA_NATIVE", 255>>
      expected_sha256 = sha256_hex(payload)
      src_file = write_sample_file!(tmp_dir, "hello_app.bin", payload)

      assert {:ok, info} =
               BuildArtifactStore.put(src_file, %{output_name: "hello_app"}, owner: self())

      on_exit(fn ->
        _ = BuildArtifactStore.delete(info.token)
      end)

      conn1 = get(conn, ~p"/builds/#{info.token}/download")
      assert conn1.status == 200
      assert conn1.resp_body == payload
      assert get_resp_header(conn1, "content-type") == ["application/octet-stream"]

      assert get_resp_header(conn1, "content-disposition") == [
               ~s(attachment; filename="hello_app")
             ]

      assert get_resp_header(conn1, "cache-control") == ["no-store, private"]
      assert get_resp_header(conn1, "cross-origin-resource-policy") == ["same-origin"]
      assert get_resp_header(conn1, "x-content-type-options") == ["nosniff"]
      assert get_resp_header(conn1, "x-artifact-sha256") == [expected_sha256]

      # TTL 内であれば同じトークンで繰り返しダウンロードできる
      conn2 = get(build_conn(), ~p"/builds/#{info.token}/download")
      assert conn2.status == 200
      assert conn2.resp_body == payload
      assert get_resp_header(conn2, "x-artifact-sha256") == [expected_sha256]
    end

    test "日本語ファイル名（NFD→NFC 正規化含む）に対して RFC 6266 準拠の Content-Disposition を返す", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      store = start_supervised!({BuildArtifactStore, name: nil})
      payload = "JAPANESE_BINARY_DATA"
      src_file = write_sample_file!(tmp_dir, "ja_app.bin", payload)

      assert {:ok, info} =
               BuildArtifactStore.put(src_file, %{output_name: "二乗アフ\u309Aリ"},
                 server: store,
                 owner: self()
               )

      assert info.output_name == "二乗アプリ"

      resp_conn =
        conn
        |> put_private(:build_artifact_store, store)
        |> get(~p"/builds/#{info.token}/download")

      assert resp_conn.status == 200
      assert resp_conn.resp_body == payload

      encoded_name = URI.encode("二乗アプリ", &URI.char_unreserved?/1)
      assert [disposition] = get_resp_header(resp_conn, "content-disposition")
      assert String.starts_with?(disposition, "attachment;")
      assert String.contains?(disposition, "filename*=utf-8''#{encoded_name}")
    end

    test "危険な拡張子や各種 Accept ヘッダでも application/octet-stream かつ attachment を強制する", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      store = start_supervised!({BuildArtifactStore, name: nil})
      html_payload = "<html><script>alert('xss')</script></html>"
      src_file = write_sample_file!(tmp_dir, "payload.bin", html_payload)

      assert {:ok, info} =
               BuildArtifactStore.put(src_file, %{output_name: "payload.html"},
                 server: store,
                 owner: self()
               )

      octet_conn =
        conn
        |> put_private(:build_artifact_store, store)
        |> put_req_header("accept", "application/octet-stream")
        |> get(~p"/builds/#{info.token}/download")

      assert octet_conn.status == 200
      assert octet_conn.resp_body == html_payload
      assert get_resp_header(octet_conn, "content-type") == ["application/octet-stream"]
      assert get_resp_header(octet_conn, "x-content-type-options") == ["nosniff"]
      assert [disp1] = get_resp_header(octet_conn, "content-disposition")
      assert String.starts_with?(disp1, "attachment;")

      # Accept: text/html でも 406 にならず octet-stream で配信される
      html_accept_conn =
        build_conn()
        |> put_private(:build_artifact_store, store)
        |> put_req_header("accept", "text/html")
        |> get(~p"/builds/#{info.token}/download")

      assert html_accept_conn.status == 200
      assert html_accept_conn.resp_body == html_payload
      assert get_resp_header(html_accept_conn, "content-type") == ["application/octet-stream"]
      assert [disp2] = get_resp_header(html_accept_conn, "content-disposition")
      assert String.starts_with?(disp2, "attachment;")
    end

    test "未知・不正形式・TTL 期限切れ・所有者終了・削除済みトークンには 404 を返し内部情報を漏らさない", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      store = start_supervised!({BuildArtifactStore, name: nil, ttl_ms: 80})
      {:ok, store_dir} = BuildArtifactStore.store_dir(server: store)
      unknown_token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

      unknown_conn =
        conn
        |> put_private(:build_artifact_store, store)
        |> get(~p"/builds/#{unknown_token}/download")

      assert unknown_conn.status == 404
      assert get_resp_header(unknown_conn, "content-type") == ["text/plain; charset=utf-8"]
      assert get_resp_header(unknown_conn, "cache-control") == ["no-store, private"]
      assert get_resp_header(unknown_conn, "cross-origin-resource-policy") == ["same-origin"]
      refute unknown_conn.resp_body =~ unknown_token
      refute unknown_conn.resp_body =~ store_dir

      for bad_path <- [
            ~p"/builds/#{"invalid"}/download",
            "/builds/..%2F..%2Fetc%2Fpasswd/download"
          ] do
        bad_conn =
          build_conn()
          |> put_private(:build_artifact_store, store)
          |> get(bad_path)

        assert bad_conn.status == 404
        assert get_resp_header(bad_conn, "content-type") == ["text/plain; charset=utf-8"]
        assert get_resp_header(bad_conn, "cache-control") == ["no-store, private"]
      end

      # TTL 期限切れで 404 になること
      src_ttl = write_sample_file!(tmp_dir, "ttl.bin", "EXPIRE_SOON")

      assert {:ok, ttl_info} =
               BuildArtifactStore.put(src_ttl, %{output_name: "ttl_app"},
                 server: store,
                 owner: self()
               )

      assert wait_until(fn ->
               BuildArtifactStore.fetch(ttl_info.token, server: store) == {:error, :not_found}
             end)

      expired_conn =
        build_conn()
        |> put_private(:build_artifact_store, store)
        |> get(~p"/builds/#{ttl_info.token}/download")

      assert expired_conn.status == 404

      # 所有プロセス終了で 404 になること
      owner_pid =
        spawn(fn ->
          receive do
            _ -> :ok
          end
        end)

      src_owner = write_sample_file!(tmp_dir, "owner.bin", "OWNER_EXITS")

      assert {:ok, owner_info} =
               BuildArtifactStore.put(src_owner, %{output_name: "owner_app"},
                 server: store,
                 owner: owner_pid,
                 ttl_ms: 5_000
               )

      Process.exit(owner_pid, :kill)

      assert wait_until(fn ->
               BuildArtifactStore.fetch(owner_info.token, server: store) == {:error, :not_found}
             end)

      owner_gone_conn =
        build_conn()
        |> put_private(:build_artifact_store, store)
        |> get(~p"/builds/#{owner_info.token}/download")

      assert owner_gone_conn.status == 404

      # 明示削除で 404 になること
      src_del = write_sample_file!(tmp_dir, "del.bin", "DELETE_ME")

      assert {:ok, del_info} =
               BuildArtifactStore.put(src_del, %{output_name: "del_app"},
                 server: store,
                 owner: self(),
                 ttl_ms: 5_000
               )

      assert :ok = BuildArtifactStore.delete(del_info.token, server: store)

      deleted_conn =
        build_conn()
        |> put_private(:build_artifact_store, store)
        |> get(~p"/builds/#{del_info.token}/download")

      assert deleted_conn.status == 404
    end

    test "ストア停止時は 503 Service Unavailable を返す", %{conn: conn} do
      stopped_store = start_supervised!({BuildArtifactStore, name: nil}, id: :stopped_dl_store)
      :ok = stop_supervised!(:stopped_dl_store)

      token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

      resp_conn =
        conn
        |> put_private(:build_artifact_store, stopped_store)
        |> get(~p"/builds/#{token}/download")

      assert resp_conn.status == 503
      assert get_resp_header(resp_conn, "content-type") == ["text/plain; charset=utf-8"]
      assert get_resp_header(resp_conn, "cache-control") == ["no-store, private"]
      assert get_resp_header(resp_conn, "cross-origin-resource-policy") == ["same-origin"]
      assert resp_conn.resp_body == "ビルド成果物ストアが利用できません。"
    end

    test "fetch 後・配信直前に実ファイルが消失した TOCTOU レースでもヘッダ汚染せず 404 を返す", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      missing_path = Path.join(tmp_dir, "vanished_before_send.bin")
      token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

      mock_store =
        start_supervised!(
          {MockArtifactStore,
           {:ok,
            %{
              path: missing_path,
              output_name: "race_app",
              sha256: String.duplicate("a", 64)
            }}},
          id: :toctou_mock_store
        )

      resp_conn =
        conn
        |> put_private(:build_artifact_store, mock_store)
        |> get(~p"/builds/#{token}/download")

      assert resp_conn.status == 404
      assert get_resp_header(resp_conn, "content-type") == ["text/plain; charset=utf-8"]
      assert get_resp_header(resp_conn, "cache-control") == ["no-store, private"]
      assert get_resp_header(resp_conn, "cross-origin-resource-policy") == ["same-origin"]
      assert get_resp_header(resp_conn, "content-disposition") == []
      assert get_resp_header(resp_conn, "x-artifact-sha256") == []
    end

    test "conn.state が :set（未送信）での TOCTOU 欠損は 404 へフォールバックし、{:plug_conn, :sent} 送信済み時は再送出する", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      missing_path = Path.join(tmp_dir, "vanished_state_check.bin")
      token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

      mock_store =
        start_supervised!(
          {MockArtifactStore,
           {:ok,
            %{
              path: missing_path,
              output_name: "race_state_app",
              sha256: String.duplicate("b", 64)
            }}},
          id: :toctou_state_mock_store
        )

      # 前段で :set 状態（未送信）の conn でも安全に 404 応答へフォールバックする
      set_conn =
        conn
        |> put_private(:build_artifact_store, mock_store)
        |> Plug.Conn.resp(200, "prefilled")

      assert set_conn.state == :set

      fallback_conn = MosaIdeWeb.BuildArtifactController.download(set_conn, %{"token" => token})
      assert fallback_conn.status == 404
      assert get_resp_header(fallback_conn, "content-type") == ["text/plain; charset=utf-8"]
      assert get_resp_header(fallback_conn, "x-artifact-sha256") == []
      assert_received {:plug_conn, :sent}

      # すでに送信済み通知 {:plug_conn, :sent} がある場合は 404 で握りつぶさず例外を再送出し、通知を戻す
      unset_conn =
        build_conn()
        |> put_private(:build_artifact_store, mock_store)

      assert unset_conn.state == :unset
      send(self(), {:plug_conn, :sent})

      assert_raise File.Error, fn ->
        MosaIdeWeb.BuildArtifactController.download(unset_conn, %{"token" => token})
      end

      assert_received {:plug_conn, :sent}
    end

    test "ストアから想定外エラーが返った場合は 500 Internal Server Error を返す", %{conn: conn} do
      token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

      error_store =
        start_supervised!(
          {MockArtifactStore, {:error, :unexpected_store_error}},
          id: :error_mock_store
        )

      resp_conn =
        conn
        |> put_private(:build_artifact_store, error_store)
        |> get(~p"/builds/#{token}/download")

      assert resp_conn.status == 500
      assert get_resp_header(resp_conn, "content-type") == ["text/plain; charset=utf-8"]
      assert get_resp_header(resp_conn, "cache-control") == ["no-store, private"]
      assert get_resp_header(resp_conn, "cross-origin-resource-policy") == ["same-origin"]
      assert resp_conn.resp_body == "ビルド成果物の取得に失敗しました。"
    end

    test "Builder + BuildArtifactStore + BuildArtifactController の一連のビルド＆ダウンロード連携が動作する", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      store = start_supervised!({BuildArtifactStore, name: nil})
      dir_file = Path.join(tmp_dir, "builder_work_dir")
      payload = "NATIVE_EXECUTABLE_こんにちはアプリ_BIN"
      expected_sha256 = sha256_hex(payload)

      mock_mosac =
        create_mock_mosac!(
          tmp_dir,
          "mosac_download_ok",
          """
          if [ "$1" = "--version" ]; then
            echo "mosa 0.5.2"
            exit 0
          fi
          pwd > "#{dir_file}"
          out_name=""
          while [ $# -gt 0 ]; do
            if [ "$1" = "-o" ]; then
              shift
              out_name="$1"
            fi
            shift
          done
          printf "#{payload}" > "$out_name"
          chmod +x "$out_name"
          exit 0
          """
        )

      owner_pid = self()

      assert {:ok, result} =
               Builder.build("main.",
                 mosac_bin: mock_mosac,
                 output_name: "こんにちはアプリ",
                 on_artifact: fn artifact_path, metadata ->
                   BuildArtifactStore.put(artifact_path, metadata,
                     server: store,
                     owner: owner_pid
                   )
                 end
               )

      assert result.status == :succeeded
      stored = result.artifact_result

      work_dir = dir_file |> File.read!() |> String.trim()
      assert wait_until(fn -> not File.exists?(work_dir) end)

      resp_conn =
        conn
        |> put_private(:build_artifact_store, store)
        |> get(~p"/builds/#{stored.token}/download")

      assert resp_conn.status == 200
      assert resp_conn.resp_body == payload
      assert get_resp_header(resp_conn, "content-type") == ["application/octet-stream"]
      assert get_resp_header(resp_conn, "x-artifact-sha256") == [expected_sha256]

      encoded_name = URI.encode("こんにちはアプリ", &URI.char_unreserved?/1)
      assert [disposition] = get_resp_header(resp_conn, "content-disposition")
      assert String.starts_with?(disposition, "attachment;")
      assert String.contains?(disposition, "filename*=utf-8''#{encoded_name}")
    end
  end

  defp write_sample_file!(dir, name, content) do
    path = Path.join(dir, name)
    File.write!(path, content)
    path
  end

  defp sha256_hex(binary) do
    :crypto.hash(:sha256, binary) |> Base.encode16(case: :lower)
  end

  defp create_mock_mosac!(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
    path
  end

  defp wait_until(fun, retries \\ 150)
  defp wait_until(_fun, 0), do: false

  defp wait_until(fun, retries) do
    if fun.() do
      true
    else
      receive do
      after
        10 -> wait_until(fun, retries - 1)
      end
    end
  end
end
