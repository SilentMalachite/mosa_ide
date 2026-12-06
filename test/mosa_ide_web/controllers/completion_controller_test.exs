defmodule MosaIdeWeb.CompletionControllerTest do
  use MosaIdeWeb.ConnCase, async: true

  alias MosaIde.{CompletionCatalog, CompletionLoader}

  @required_item_keys Enum.sort([
                        "name",
                        "arity",
                        "indicator",
                        "kind",
                        "module",
                        "signature",
                        "snippet",
                        "detail",
                        "documentation"
                      ])

  defmodule CrashLoader do
    def json_payload(_opts), do: raise(RuntimeError, "secret internal loader error")
  end

  defmodule ExitLoader do
    def json_payload(_opts), do: exit(:secret_loader_exit)
  end

  defmodule InvalidPayloadLoader do
    def json_payload(_opts), do: :unexpected_payload
  end

  defmodule UnencodablePayloadLoader do
    def json_payload(_opts) do
      %{"version" => "1", "source" => "hybrid", "items" => [self()]}
    end
  end

  setup do
    token = :crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false)
    tmp_dir = Path.join(System.tmp_dir!(), "mosa_ide_completion_ctrl_test_#{token}")
    File.mkdir_p!(tmp_dir)
    cache_id = make_ref()

    on_exit(fn ->
      CompletionLoader.clear_cache(cache_id)
      File.rm_rf(tmp_dir)
    end)

    %{tmp_dir: tmp_dir, cache_id: cache_id}
  end

  describe "GET /editor/completions" do
    test "HTTP 200 で有効な補完辞書 JSON とセキュリティ・キャッシュヘッダを返す", %{conn: conn} do
      resp_conn = get(conn, ~p"/editor/completions")

      assert resp_conn.status == 200
      assert get_resp_header(resp_conn, "content-type") == ["application/json; charset=utf-8"]
      assert get_resp_header(resp_conn, "x-content-type-options") == ["nosniff"]
      assert get_resp_header(resp_conn, "cache-control") == ["private, no-cache"]
      assert get_resp_header(resp_conn, "cross-origin-resource-policy") == ["same-origin"]

      assert [etag] = get_resp_header(resp_conn, "etag")
      assert etag =~ ~r/^"[0-9a-f]{64}"$/

      decoded = Jason.decode!(resp_conn.resp_body)
      assert decoded["version"] == CompletionCatalog.catalog_version()
      assert decoded["source"] in ["static", "hybrid"]
      assert is_list(decoded["items"])
      assert length(decoded["items"]) > 0

      first_item = hd(decoded["items"])
      assert Enum.sort(Map.keys(first_item)) == @required_item_keys
    end

    test "static / hybrid 切り替えおよび各種 Accept ヘッダで正しく 200 JSON を返す", %{
      conn: conn,
      tmp_dir: tmp_dir,
      cache_id: cache_id
    } do
      # 未配置時（static フォールバック）
      static_conn =
        conn
        |> put_private(:completion_loader_opts,
          mosa_bin: :none,
          mosa_lib: :none,
          cache_id: cache_id
        )
        |> get(~p"/editor/completions")

      assert static_conn.status == 200
      static_decoded = Jason.decode!(static_conn.resp_body)
      assert static_decoded["source"] == "static"
      assert length(static_decoded["items"]) == length(CompletionCatalog.static_entries())

      # 模擬標準ライブラリによる hybrid 応答
      lib_dir = Path.join(tmp_dir, "lib")
      File.mkdir_p!(lib_dir)

      File.write!(Path.join(lib_dir, "custom_mod.pl"), """
      :- module(custom_mod, [独自述語/1]).
      """)

      hybrid_cache_id = make_ref()
      on_exit(fn -> CompletionLoader.clear_cache(hybrid_cache_id) end)

      for accept_header <- ["application/json", "*/*", "text/html"] do
        hybrid_conn =
          build_conn()
          |> put_req_header("accept", accept_header)
          |> put_private(:completion_loader_opts,
            library_dirs: [lib_dir],
            mosa_bin: :none,
            cache_id: hybrid_cache_id
          )
          |> get(~p"/editor/completions")

        assert hybrid_conn.status == 200
        assert get_resp_header(hybrid_conn, "content-type") == ["application/json; charset=utf-8"]
        assert get_resp_header(hybrid_conn, "x-content-type-options") == ["nosniff"]

        decoded = Jason.decode!(hybrid_conn.resp_body)
        assert decoded["source"] == "hybrid"

        assert Enum.any?(decoded["items"], fn item ->
                 item["kind"] == "stdlib" and
                   item["module"] == "custom_mod" and
                   item["name"] == "独自述語" and
                   item["arity"] == 1
               end)
      end
    end

    test "ETag と If-None-Match により 304 Not Modified と再取得を正しく制御する", %{
      tmp_dir: tmp_dir,
      cache_id: cache_id
    } do
      lib_dir = Path.join(tmp_dir, "lib")
      File.mkdir_p!(lib_dir)
      File.write!(Path.join(lib_dir, "alpha.pl"), ":- module(alpha, [pred_one/1]).\n")

      opts = [library_dirs: [lib_dir], mosa_bin: :none, cache_id: cache_id]

      first_conn =
        build_conn()
        |> put_private(:completion_loader_opts, opts)
        |> get(~p"/editor/completions")

      assert first_conn.status == 200
      [etag] = get_resp_header(first_conn, "etag")

      # 一致 ETag・弱い ETag・カンマ区切り複数指定・ワイルドカードはいずれも 304
      for if_none_match <- [
            etag,
            "W/" <> etag,
            ~s("other_tag", #{etag}),
            "*"
          ] do
        cached_conn =
          build_conn()
          |> put_req_header("if-none-match", if_none_match)
          |> put_private(:completion_loader_opts, opts)
          |> get(~p"/editor/completions")

        assert cached_conn.status == 304
        assert cached_conn.resp_body == ""
        assert get_resp_header(cached_conn, "etag") == [etag]
        assert get_resp_header(cached_conn, "cache-control") == ["private, no-cache"]
        assert get_resp_header(cached_conn, "x-content-type-options") == ["nosniff"]
        assert get_resp_header(cached_conn, "cross-origin-resource-policy") == ["same-origin"]
      end

      # 不一致 ETag の場合は 200 OK
      mismatch_conn =
        build_conn()
        |> put_req_header("if-none-match", ~s("0000"))
        |> put_private(:completion_loader_opts, opts)
        |> get(~p"/editor/completions")

      assert mismatch_conn.status == 200
      assert mismatch_conn.resp_body == first_conn.resp_body

      # ライブラリ変更後は ETag が変わり、旧 ETag でも 200 OK で最新辞書が返る
      File.write!(Path.join(lib_dir, "beta.pl"), ":- module(beta, [pred_two/2]).\n")

      updated_conn =
        build_conn()
        |> put_req_header("if-none-match", etag)
        |> put_private(:completion_loader_opts, opts)
        |> get(~p"/editor/completions")

      assert updated_conn.status == 200
      assert [new_etag] = get_resp_header(updated_conn, "etag")
      assert new_etag != etag

      updated_decoded = Jason.decode!(updated_conn.resp_body)

      assert Enum.any?(updated_decoded["items"], fn item ->
               item["module"] == "beta" and item["name"] == "pred_two"
             end)
    end

    test "ローダーが例外・exit・不正ペイロード・エンコード不能値を返しても HTTP 500 にせず静的辞書へフォールバックする" do
      for failing_loader <- [
            CrashLoader,
            ExitLoader,
            InvalidPayloadLoader,
            UnencodablePayloadLoader
          ] do
        resp_conn =
          build_conn()
          |> put_private(:completion_loader, failing_loader)
          |> get(~p"/editor/completions")

        assert resp_conn.status == 200
        assert get_resp_header(resp_conn, "content-type") == ["application/json; charset=utf-8"]
        assert get_resp_header(resp_conn, "x-content-type-options") == ["nosniff"]
        refute resp_conn.resp_body =~ "secret"

        decoded = Jason.decode!(resp_conn.resp_body)
        assert decoded["version"] == CompletionCatalog.catalog_version()
        assert decoded["source"] == "static"
        assert length(decoded["items"]) == length(CompletionCatalog.static_entries())
      end
    end
  end
end
