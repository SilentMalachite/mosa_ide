defmodule MosaIde.BuildArtifactStoreTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias MosaIde.{BuildArtifactStore, Builder}

  setup do
    token = :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)
    tmp_dir = Path.join(System.tmp_dir!(), "artifact_store_test_#{token}")
    File.mkdir!(tmp_dir)

    on_exit(fn ->
      File.rm_rf!(tmp_dir)
    end)

    {:ok, tmp_dir: tmp_dir}
  end

  describe "起動・設定・ディレクトリ管理・停止クリーンアップ" do
    test "Application スーパーバイザ配下の既定ストアが稼働し、登録・取得・削除できる", %{
      tmp_dir: tmp_dir
    } do
      assert is_pid(Process.whereis(BuildArtifactStore))
      assert {:ok, default_dir} = BuildArtifactStore.store_dir()
      assert File.dir?(default_dir)
      assert (File.lstat!(default_dir).mode &&& 0o777) == 0o700

      assert {:ok, stats} = BuildArtifactStore.stats()
      assert stats.max_entries == 32
      assert stats.max_entries_per_owner == 3
      assert stats.max_entry_bytes == 67_108_864
      assert stats.max_total_bytes == 268_435_456
      assert stats.ttl_ms == 600_000

      src_file = write_sample_file!(tmp_dir, "default_store.bin", "DEFAULT_STORE_OK")

      assert {:ok, info} =
               BuildArtifactStore.put(src_file, %{output_name: "default_app"}, owner: self())

      on_exit(fn ->
        _ = BuildArtifactStore.delete(info.token)
      end)

      assert {:ok, fetched} = BuildArtifactStore.fetch(info.token)
      assert File.read!(fetched.path) == "DEFAULT_STORE_OK"

      assert :ok = BuildArtifactStore.delete(info.token)
      assert {:error, :not_found} = BuildArtifactStore.fetch(info.token)
    end

    test "自動作成された store_dir は 0o700 であり、停止時にディレクトリごと削除される", %{
      tmp_dir: tmp_dir
    } do
      store = start_supervised!({BuildArtifactStore, name: nil}, id: :auto_dir_store)
      {:ok, store_dir} = BuildArtifactStore.store_dir(server: store)

      assert File.dir?(store_dir)
      assert Path.basename(store_dir) =~ ~r/^mosa_ide_artifacts_/
      assert (File.lstat!(store_dir).mode &&& 0o777) == 0o700

      src_file = write_sample_file!(tmp_dir, "auto_cleanup.bin", "CLEANUP_ME")

      assert {:ok, info} =
               BuildArtifactStore.put(src_file, %{output_name: "app"},
                 server: store,
                 owner: self()
               )

      assert {:ok, fetched} = BuildArtifactStore.fetch(info.token, server: store)
      assert File.regular?(fetched.path)

      assert :ok = stop_supervised(:auto_dir_store)
      assert wait_until(fn -> not File.exists?(store_dir) end)
    end

    test "外部 :store_dir 指定時は停止時に管理下の成果物ファイルのみ削除し既存ファイルを保護する", %{
      tmp_dir: tmp_dir
    } do
      external_dir = Path.join(tmp_dir, "external_store")
      File.mkdir!(external_dir)
      File.chmod!(external_dir, 0o700)
      unrelated_file = Path.join(external_dir, "user_keep.txt")
      File.write!(unrelated_file, "DO_NOT_DELETE")

      store =
        start_supervised!({BuildArtifactStore, name: nil, store_dir: external_dir},
          id: :ext_dir_store
        )

      assert {:ok, ^external_dir} = BuildArtifactStore.store_dir(server: store)

      src_file = write_sample_file!(tmp_dir, "ext.bin", "STORED_PAYLOAD")

      assert {:ok, info} =
               BuildArtifactStore.put(src_file, %{output_name: "ext_app"},
                 server: store,
                 owner: self()
               )

      assert {:ok, fetched} = BuildArtifactStore.fetch(info.token, server: store)
      assert Path.dirname(fetched.path) == external_dir
      assert File.regular?(fetched.path)

      assert :ok = stop_supervised(:ext_dir_store)
      refute File.exists?(fetched.path)
      assert File.dir?(external_dir)
      assert File.read!(unrelated_file) == "DO_NOT_DELETE"
    end

    test "不正な起動オプションおよび不正な外部 :store_dir（シンボリックリンク等）を拒否する", %{
      tmp_dir: tmp_dir
    } do
      assert {:error, :invalid_options} = BuildArtifactStore.start_link(:not_a_keyword_list)
      assert {:error, :invalid_options} = BuildArtifactStore.start_link(name: 123)
      assert {:error, :invalid_options} = BuildArtifactStore.start_link(name: nil, ttl_ms: 0)
      assert {:error, :invalid_options} = BuildArtifactStore.start_link(name: nil, ttl_ms: -10)

      assert {:error, :invalid_options} =
               BuildArtifactStore.start_link(name: nil, ttl_ms: 86_400_001)

      assert {:error, :invalid_options} =
               BuildArtifactStore.start_link(name: nil, ttl_ms: 4_294_967_296)

      max_ttl_store =
        start_supervised!({BuildArtifactStore, name: nil, ttl_ms: 86_400_000},
          id: :max_ttl_store
        )

      assert {:ok, %{ttl_ms: 86_400_000}} = BuildArtifactStore.stats(server: max_ttl_store)

      assert {:error, :invalid_options} = BuildArtifactStore.start_link(name: nil, max_entries: 0)

      assert {:error, :invalid_options} =
               BuildArtifactStore.start_link(name: nil, max_entries_per_owner: "3")

      assert {:error, :invalid_options} =
               BuildArtifactStore.start_link(name: nil, max_entry_bytes: 0)

      assert {:error, :invalid_options} =
               BuildArtifactStore.start_link(name: nil, max_total_bytes: -1)

      # 明示的に相互矛盾する上限設定を拒否する（max_entries_per_owner > max_entries / max_entry_bytes > max_total_bytes）
      assert {:error, :invalid_options} =
               BuildArtifactStore.start_link(name: nil, max_entries: 2, max_entries_per_owner: 3)

      assert {:error, :invalid_options} =
               BuildArtifactStore.start_link(name: nil, max_entries_per_owner: 33)

      assert {:error, :invalid_options} =
               BuildArtifactStore.start_link(name: nil, max_entry_bytes: 20, max_total_bytes: 10)

      assert {:error, :invalid_options} =
               BuildArtifactStore.start_link(name: nil, max_entry_bytes: 268_435_457)

      # 上限側のみ指定して下限側を省略した場合は、既定値を上限以下へ自動調整して起動できる
      clamped_store =
        start_supervised!(
          {BuildArtifactStore, name: nil, max_entries: 2, max_total_bytes: 10},
          id: :clamped_store
        )

      assert {:ok,
              %{
                max_entries: 2,
                max_entries_per_owner: 2,
                max_entry_bytes: 10,
                max_total_bytes: 10
              }} = BuildArtifactStore.stats(server: clamped_store)

      equal_bounds_store =
        start_supervised!(
          {BuildArtifactStore,
           name: nil,
           max_entries: 1,
           max_entries_per_owner: 1,
           max_entry_bytes: 16,
           max_total_bytes: 16},
          id: :equal_bounds_store
        )

      assert {:ok,
              %{
                max_entries: 1,
                max_entries_per_owner: 1,
                max_entry_bytes: 16,
                max_total_bytes: 16
              }} = BuildArtifactStore.stats(server: equal_bounds_store)

      assert {:error, :invalid_options} = BuildArtifactStore.start_link(name: nil, store_dir: "")

      assert {:error, :invalid_options} =
               BuildArtifactStore.start_link(name: nil, store_dir: "bad\0dir")

      assert {:error, :invalid_options} =
               BuildArtifactStore.start_link(name: nil, store_dir: <<0xFF, 0xFE>>)

      assert {:error, :invalid_options} = BuildArtifactStore.start_link(name: nil, store_dir: 123)

      missing_dir = Path.join(tmp_dir, "missing_store_dir")

      assert {:error, {:invalid_store_dir, ^missing_dir}} =
               BuildArtifactStore.start_link(name: nil, store_dir: missing_dir)

      regular_file = write_sample_file!(tmp_dir, "not_a_dir", "file")

      assert {:error, {:invalid_store_dir, ^regular_file}} =
               BuildArtifactStore.start_link(name: nil, store_dir: regular_file)

      real_dir = Path.join(tmp_dir, "real_dir")
      File.mkdir!(real_dir)
      File.chmod!(real_dir, 0o700)
      symlink_dir = Path.join(tmp_dir, "symlink_dir")
      File.ln_s!(real_dir, symlink_dir)

      assert {:error, {:invalid_store_dir, ^symlink_dir}} =
               BuildArtifactStore.start_link(name: nil, store_dir: symlink_dir)

      # グループ・他ユーザー書き込み可能な外部ディレクトリ（TOCTOU リスクあり）は拒否する
      group_writable_dir = Path.join(tmp_dir, "group_writable_dir")
      File.mkdir!(group_writable_dir)
      File.chmod!(group_writable_dir, 0o775)

      assert {:error, {:invalid_store_dir, ^group_writable_dir}} =
               BuildArtifactStore.start_link(name: nil, store_dir: group_writable_dir)

      world_writable_dir = Path.join(tmp_dir, "world_writable_dir")
      File.mkdir!(world_writable_dir)
      File.chmod!(world_writable_dir, 0o777)

      assert {:error, {:invalid_store_dir, ^world_writable_dir}} =
               BuildArtifactStore.start_link(name: nil, store_dir: world_writable_dir)
    end
  end

  describe "登録・取得・メタデータ・ファイル保護" do
    test "ASCII・日本語（NFD→NFC 正規化含む）の登録と複数回 fetch が動作し、保管パスは秘匿される", %{
      tmp_dir: tmp_dir
    } do
      store = start_supervised!({BuildArtifactStore, name: nil})
      payload = <<0, 1, 2, 3, "バイナリ内容", 255>>
      expected_sha256 = sha256_hex(payload)

      src_nfd = write_sample_file!(tmp_dir, "nfd.bin", payload)

      assert {:ok, info} =
               BuildArtifactStore.put(
                 src_nfd,
                 %{
                   output_name: "か\u3099き\u3099",
                   size: byte_size(payload),
                   sha256: expected_sha256,
                   interactive?: true,
                   debug?: false,
                   verbose?: true
                 },
                 server: store,
                 owner: self()
               )

      # put/3 の戻り値には内部保管パスを含めない
      refute Map.has_key?(info, :path)
      assert info.token =~ ~r/\A[A-Za-z0-9_-]{43}\z/
      assert info.output_name == "がぎ"
      assert info.size == byte_size(payload)
      assert info.sha256 == expected_sha256
      assert info.interactive? == true
      assert info.debug? == false
      assert info.verbose? == true
      assert is_integer(info.stored_at_ms)
      assert info.expires_at_ms > info.stored_at_ms

      # 元ファイルを削除してもコピー済み成果物を複数回取得できる
      File.rm!(src_nfd)

      assert {:ok, fetched1} = BuildArtifactStore.fetch(info.token, server: store)
      assert {:ok, fetched2} = BuildArtifactStore.fetch(info.token, server: store)
      assert fetched1.path == fetched2.path
      assert File.read!(fetched1.path) == payload
      assert fetched1.output_name == "がぎ"
      assert fetched1.size == byte_size(payload)
      assert fetched1.sha256 == expected_sha256
      assert fetched1.interactive? == true
      assert fetched1.debug? == false
      assert fetched1.verbose? == true

      # 保管ファイル名は乱数 ASCII（元の日本語名を含まず）かつパーミッション 0o600
      stored_basename = Path.basename(fetched1.path)
      assert stored_basename =~ ~r/\Aartifact_[A-Za-z0-9_-]{22}\.bin\z/
      refute String.contains?(stored_basename, "がぎ")
      assert (File.lstat!(fetched1.path).mode &&& 0o777) == 0o600
    end

    test "size・sha256・フラグを省略した場合はストア側で自動算出・補完される", %{tmp_dir: tmp_dir} do
      store = start_supervised!({BuildArtifactStore, name: nil})
      payload = "AUTO_HASH_AND_SIZE"
      src_file = write_sample_file!(tmp_dir, "minimal.bin", payload)

      assert {:ok, info} =
               BuildArtifactStore.put(src_file, %{output_name: "minimal_app"},
                 server: store,
                 owner: self()
               )

      assert info.output_name == "minimal_app"
      assert info.size == byte_size(payload)
      assert info.sha256 == sha256_hex(payload)
      assert info.interactive? == false
      assert info.debug? == false
      assert info.verbose? == false

      assert {:ok, stats} = BuildArtifactStore.stats(server: store)
      assert stats.entry_count == 1
      assert stats.total_bytes == byte_size(payload)
      assert stats.owner_count == 1
    end

    test "外部 :store_dir に既存ファイルや dangling symlink が存在しても破壊せず 0o600 で排他保管する",
         %{tmp_dir: tmp_dir} do
      external_dir = Path.join(tmp_dir, "safe_external_store")
      File.mkdir!(external_dir)
      File.chmod!(external_dir, 0o700)

      existing_file = write_sample_file!(external_dir, "existing.bin", "KEEP_EXISTING")
      nonexistent_target = Path.join(tmp_dir, "should_not_be_created.bin")
      dangling_link = Path.join(external_dir, "dangling.bin")
      File.ln_s!(nonexistent_target, dangling_link)

      store =
        start_supervised!({BuildArtifactStore, name: nil, store_dir: external_dir},
          id: :safe_external_store
        )

      src_file = write_sample_file!(tmp_dir, "payload.bin", "SAFE_PAYLOAD")

      assert {:ok, info} =
               BuildArtifactStore.put(src_file, %{output_name: "safe_app"},
                 server: store,
                 owner: self()
               )

      assert {:ok, fetched} = BuildArtifactStore.fetch(info.token, server: store)
      assert fetched.path != existing_file
      assert fetched.path != dangling_link
      assert File.read!(fetched.path) == "SAFE_PAYLOAD"
      assert (File.lstat!(fetched.path).mode &&& 0o777) == 0o600
      assert File.read!(existing_file) == "KEEP_EXISTING"
      refute File.exists?(nonexistent_target)
    end

    test "コピーチャンクサイズ（64 KiB）を超えるバイナリを上限付きストリームコピーで完全複製できる", %{
      tmp_dir: tmp_dir
    } do
      store = start_supervised!({BuildArtifactStore, name: nil})
      large_payload = :crypto.strong_rand_bytes(150_000)
      expected_sha256 = sha256_hex(large_payload)
      src_file = write_sample_file!(tmp_dir, "multi_chunk.bin", large_payload)

      assert {:ok, info} =
               BuildArtifactStore.put(
                 src_file,
                 %{
                   output_name: "large_app",
                   size: byte_size(large_payload),
                   sha256: expected_sha256
                 },
                 server: store,
                 owner: self()
               )

      assert {:ok, fetched} = BuildArtifactStore.fetch(info.token, server: store)
      assert File.read!(fetched.path) == large_payload
      assert (File.lstat!(fetched.path).mode &&& 0o777) == 0o600
    end
  end

  describe "異常系・入力検証・ファイル整合性・停止状態" do
    test "存在しないファイル・空ファイル・ディレクトリ・シンボリックリンクを拒否する", %{tmp_dir: tmp_dir} do
      store = start_supervised!({BuildArtifactStore, name: nil})
      {:ok, store_dir} = BuildArtifactStore.store_dir(server: store)

      missing = Path.join(tmp_dir, "does_not_exist")
      empty = write_sample_file!(tmp_dir, "empty.bin", "")
      dir_path = Path.join(tmp_dir, "subdir")
      File.mkdir!(dir_path)

      real_file = write_sample_file!(tmp_dir, "real.bin", "REAL")
      symlink_file = Path.join(tmp_dir, "link.bin")
      File.ln_s!(real_file, symlink_file)

      for invalid_path <- [missing, empty, dir_path, symlink_file] do
        assert {:error, :artifact_missing} =
                 BuildArtifactStore.put(invalid_path, %{output_name: "app"}, server: store)
      end

      assert File.ls!(store_dir) == []
    end

    test "サイズ上限超過・サイズ不一致・SHA-256 不一致を拒否しゴミファイルを残さない", %{tmp_dir: tmp_dir} do
      store = start_supervised!({BuildArtifactStore, name: nil, max_entry_bytes: 10})
      {:ok, store_dir} = BuildArtifactStore.store_dir(server: store)

      too_large = write_sample_file!(tmp_dir, "large.bin", String.duplicate("x", 11))

      assert {:error, {:artifact_too_large, 11, 10}} =
               BuildArtifactStore.put(too_large, %{output_name: "large"}, server: store)

      valid_payload = "12345"
      valid_file = write_sample_file!(tmp_dir, "valid.bin", valid_payload)

      assert {:error, :artifact_size_mismatch} =
               BuildArtifactStore.put(valid_file, %{output_name: "app", size: 99}, server: store)

      wrong_sha = String.duplicate("0", 64)

      assert {:error, :artifact_checksum_mismatch} =
               BuildArtifactStore.put(
                 valid_file,
                 %{output_name: "app", size: 5, sha256: wrong_sha},
                 server: store
               )

      assert File.ls!(store_dir) == []
      assert {:ok, %{entry_count: 0, total_bytes: 0}} = BuildArtifactStore.stats(server: store)
    end

    test "不正なパス・メタデータ・出力ファイル名・オプション・トークンを適切に拒否する", %{
      tmp_dir: tmp_dir
    } do
      store = start_supervised!({BuildArtifactStore, name: nil})
      valid_file = write_sample_file!(tmp_dir, "ok.bin", "OK")

      assert {:error, :invalid_artifact_path} =
               BuildArtifactStore.put("", %{output_name: "ok"}, server: store)

      assert {:error, :invalid_artifact_path} =
               BuildArtifactStore.put("bad\0path", %{output_name: "ok"}, server: store)

      assert {:error, :invalid_artifact_path} =
               BuildArtifactStore.put(<<0xFF, 0xFE>>, %{output_name: "ok"}, server: store)

      assert {:error, :invalid_artifact_path} =
               BuildArtifactStore.put(:not_a_path, %{output_name: "ok"}, server: store)

      assert {:error, :invalid_metadata} = BuildArtifactStore.put(valid_file, :not_a_map)
      assert {:error, :invalid_metadata} = BuildArtifactStore.put(valid_file, %{})
      assert {:error, :invalid_metadata} = BuildArtifactStore.put(valid_file, %{output_name: 123})

      assert {:error, :invalid_metadata} =
               BuildArtifactStore.put(valid_file, %{output_name: "ok", size: 0})

      assert {:error, :invalid_metadata} =
               BuildArtifactStore.put(valid_file, %{output_name: "ok", size: -2})

      assert {:error, :invalid_metadata} =
               BuildArtifactStore.put(valid_file, %{output_name: "ok", sha256: "INVALID"})

      assert {:error, :invalid_metadata} =
               BuildArtifactStore.put(valid_file, %{
                 output_name: "ok",
                 sha256: String.duplicate("A", 64)
               })

      assert {:error, :invalid_metadata} =
               BuildArtifactStore.put(valid_file, %{output_name: "ok", interactive?: "true"})

      assert {:error, :invalid_metadata} =
               BuildArtifactStore.put(valid_file, %{output_name: "ok", debug?: nil})

      assert {:error, :invalid_metadata} =
               BuildArtifactStore.put(valid_file, %{output_name: "ok", verbose?: 1})

      for bad_name <- ["", "../evil", "a/b", "app\0", "main.pl", String.duplicate("a", 65)] do
        assert {:error, :invalid_output_name} =
                 BuildArtifactStore.put(valid_file, %{output_name: bad_name}, server: store)
      end

      assert {:error, :invalid_options} =
               BuildArtifactStore.put(valid_file, %{output_name: "ok"}, :bad_opts)

      assert {:error, :invalid_options} =
               BuildArtifactStore.put(valid_file, %{output_name: "ok"},
                 server: store,
                 owner: :not_pid
               )

      assert {:error, :invalid_options} =
               BuildArtifactStore.put(valid_file, %{output_name: "ok"},
                 server: store,
                 ttl_ms: 0
               )

      assert {:error, :invalid_options} =
               BuildArtifactStore.put(valid_file, %{output_name: "ok"},
                 server: store,
                 ttl_ms: 86_400_001
               )

      assert {:error, :invalid_options} =
               BuildArtifactStore.put(valid_file, %{output_name: "ok"},
                 server: store,
                 ttl_ms: 4_294_967_296
               )

      assert {:ok, max_ttl_info} =
               BuildArtifactStore.put(valid_file, %{output_name: "max_ttl_ok"},
                 server: store,
                 owner: self(),
                 ttl_ms: 86_400_000
               )

      assert :ok = BuildArtifactStore.delete(max_ttl_info.token, server: store)
      assert Process.alive?(store)

      assert {:error, :invalid_options} =
               BuildArtifactStore.put(valid_file, %{output_name: "ok"}, server: nil)

      assert {:error, :invalid_options} = BuildArtifactStore.fetch("tok", :bad_opts)
      assert {:error, :invalid_options} = BuildArtifactStore.fetch("tok", server: 123)
      assert {:error, :invalid_options} = BuildArtifactStore.delete("tok", :bad_opts)
      assert {:error, :invalid_options} = BuildArtifactStore.delete_by_owner(:not_pid)
      assert {:error, :invalid_options} = BuildArtifactStore.delete_by_owner(self(), :bad_opts)
      assert {:error, :invalid_options} = BuildArtifactStore.stats(:bad_opts)
      assert {:error, :invalid_options} = BuildArtifactStore.store_dir(:bad_opts)

      unknown_token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
      assert {:error, :not_found} = BuildArtifactStore.fetch(unknown_token, server: store)
      assert {:error, :not_found} = BuildArtifactStore.fetch("invalid", server: store)
      assert {:error, :not_found} = BuildArtifactStore.fetch("../etc/passwd", server: store)
      assert {:error, :not_found} = BuildArtifactStore.fetch(nil, server: store)
    end

    test "保管ファイルが外部から削除・改変された場合は fetch で :not_found を返し stats も回復する", %{
      tmp_dir: tmp_dir
    } do
      store = start_supervised!({BuildArtifactStore, name: nil})
      src1 = write_sample_file!(tmp_dir, "gone1.bin", "GONE1")
      src2 = write_sample_file!(tmp_dir, "gone2.bin", "GONE2")

      assert {:ok, info1} =
               BuildArtifactStore.put(src1, %{output_name: "app1"}, server: store, owner: self())

      assert {:ok, info2} =
               BuildArtifactStore.put(src2, %{output_name: "app2"}, server: store, owner: self())

      {:ok, fetched1} = BuildArtifactStore.fetch(info1.token, server: store)
      {:ok, fetched2} = BuildArtifactStore.fetch(info2.token, server: store)

      File.rm!(fetched1.path)
      File.rm!(fetched2.path)
      File.ln_s!(src2, fetched2.path)

      assert {:error, :not_found} = BuildArtifactStore.fetch(info1.token, server: store)
      assert {:error, :not_found} = BuildArtifactStore.fetch(info2.token, server: store)
      refute File.exists?(fetched2.path)

      assert {:ok, %{entry_count: 0, total_bytes: 0, owner_count: 0}} =
               BuildArtifactStore.stats(server: store)
    end

    test "停止済みストアへの各 API 呼び出しは {:error, :not_running} を返す", %{tmp_dir: tmp_dir} do
      store = start_supervised!({BuildArtifactStore, name: nil}, id: :stopped_store)
      src = write_sample_file!(tmp_dir, "stopped.bin", "STOP")
      valid_token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

      assert :ok = stop_supervised(:stopped_store)

      assert {:error, :not_running} =
               BuildArtifactStore.put(src, %{output_name: "app"}, server: store)

      assert {:error, :not_running} = BuildArtifactStore.fetch(valid_token, server: store)
      assert {:error, :not_running} = BuildArtifactStore.delete(valid_token, server: store)
      assert {:error, :not_running} = BuildArtifactStore.delete_by_owner(self(), server: store)
      assert {:error, :not_running} = BuildArtifactStore.stats(server: store)
      assert {:error, :not_running} = BuildArtifactStore.store_dir(server: store)
    end
  end

  describe "TTL 自動削除" do
    test "ストア既定 TTL および put 個別 TTL の経過後に自動削除されファイルも消える", %{
      tmp_dir: tmp_dir
    } do
      store = start_supervised!({BuildArtifactStore, name: nil, ttl_ms: 200})
      {:ok, store_dir} = BuildArtifactStore.store_dir(server: store)

      src1 = write_sample_file!(tmp_dir, "ttl_default.bin", "DEFAULT_TTL")
      src2 = write_sample_file!(tmp_dir, "ttl_override.bin", "OVERRIDE_TTL")

      assert {:ok, default_info} =
               BuildArtifactStore.put(src1, %{output_name: "default_ttl"},
                 server: store,
                 owner: self()
               )

      assert {:ok, override_info} =
               BuildArtifactStore.put(src2, %{output_name: "override_ttl"},
                 server: store,
                 owner: self(),
                 ttl_ms: 800
               )

      assert {:ok, default_fetched} = BuildArtifactStore.fetch(default_info.token, server: store)

      assert {:ok, override_fetched} =
               BuildArtifactStore.fetch(override_info.token, server: store)

      # 既定 TTL (200ms) のみ切れた時点では override_info はまだ取得できる
      assert wait_until(fn ->
               BuildArtifactStore.fetch(default_info.token, server: store) == {:error, :not_found}
             end)

      refute File.exists?(default_fetched.path)
      assert {:ok, _} = BuildArtifactStore.fetch(override_info.token, server: store)

      # 個別 TTL (800ms) も切れた後はすべて削除される
      assert wait_until(fn ->
               BuildArtifactStore.fetch(override_info.token, server: store) ==
                 {:error, :not_found}
             end)

      refute File.exists?(override_fetched.path)
      assert File.ls!(store_dir) == []

      assert {:ok, %{entry_count: 0, total_bytes: 0, owner_count: 0}} =
               BuildArtifactStore.stats(server: store)
    end
  end

  describe "所有プロセス監視と明示削除" do
    test "終了済み PID を指定した場合は {:error, :owner_not_alive} を返しファイルを残さない", %{
      tmp_dir: tmp_dir
    } do
      store = start_supervised!({BuildArtifactStore, name: nil})
      {:ok, store_dir} = BuildArtifactStore.store_dir(server: store)
      src = write_sample_file!(tmp_dir, "dead_owner.bin", "DEAD")

      dead_pid = spawn(fn -> :ok end)
      ref = Process.monitor(dead_pid)
      assert_receive {:DOWN, ^ref, :process, ^dead_pid, _reason}, 1_000

      assert {:error, :owner_not_alive} =
               BuildArtifactStore.put(src, %{output_name: "app"}, server: store, owner: dead_pid)

      assert File.ls!(store_dir) == []
      assert {:ok, %{entry_count: 0, owner_count: 0}} = BuildArtifactStore.stats(server: store)
    end

    test "所有プロセスの通常終了および :kill 強制終了で該当成果物のみ自動削除される", %{
      tmp_dir: tmp_dir
    } do
      store = start_supervised!({BuildArtifactStore, name: nil})
      src1 = write_sample_file!(tmp_dir, "owner1.bin", "OWNER1")
      src2 = write_sample_file!(tmp_dir, "owner2.bin", "OWNER2")
      src_keep = write_sample_file!(tmp_dir, "keep.bin", "KEEP")

      owner_normal =
        spawn(fn ->
          receive do
            _ -> :ok
          end
        end)

      owner_killed =
        spawn(fn ->
          receive do
            _ -> :ok
          end
        end)

      assert {:ok, info1} =
               BuildArtifactStore.put(src1, %{output_name: "app1"},
                 server: store,
                 owner: owner_normal
               )

      assert {:ok, info2} =
               BuildArtifactStore.put(src2, %{output_name: "app2"},
                 server: store,
                 owner: owner_killed
               )

      assert {:ok, info_keep} =
               BuildArtifactStore.put(src_keep, %{output_name: "keep"},
                 server: store,
                 owner: self()
               )

      {:ok, fetched1} = BuildArtifactStore.fetch(info1.token, server: store)
      {:ok, fetched2} = BuildArtifactStore.fetch(info2.token, server: store)

      send(owner_normal, :stop)
      Process.exit(owner_killed, :kill)

      assert wait_until(fn ->
               BuildArtifactStore.fetch(info1.token, server: store) == {:error, :not_found} and
                 BuildArtifactStore.fetch(info2.token, server: store) == {:error, :not_found}
             end)

      refute File.exists?(fetched1.path)
      refute File.exists?(fetched2.path)

      assert {:ok, _} = BuildArtifactStore.fetch(info_keep.token, server: store)

      assert {:ok, %{entry_count: 1, total_bytes: 4, owner_count: 1}} =
               BuildArtifactStore.stats(server: store)
    end

    test "delete/2（べき等含む）および delete_by_owner/2 で対象成果物を削除できる", %{
      tmp_dir: tmp_dir
    } do
      store = start_supervised!({BuildArtifactStore, name: nil})
      src = write_sample_file!(tmp_dir, "del.bin", "DELETE")

      other_owner =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      on_exit(fn ->
        if Process.alive?(other_owner), do: send(other_owner, :stop)
      end)

      assert {:ok, info1} =
               BuildArtifactStore.put(src, %{output_name: "a1"}, server: store, owner: self())

      assert {:ok, info2} =
               BuildArtifactStore.put(src, %{output_name: "a2"}, server: store, owner: self())

      assert {:ok, other_info} =
               BuildArtifactStore.put(src, %{output_name: "other"},
                 server: store,
                 owner: other_owner
               )

      {:ok, fetched1} = BuildArtifactStore.fetch(info1.token, server: store)

      assert :ok = BuildArtifactStore.delete(info1.token, server: store)
      assert :ok = BuildArtifactStore.delete(info1.token, server: store)
      assert :ok = BuildArtifactStore.delete("bad_format_token", server: store)
      refute File.exists?(fetched1.path)
      assert {:error, :not_found} = BuildArtifactStore.fetch(info1.token, server: store)
      assert {:ok, _} = BuildArtifactStore.fetch(info2.token, server: store)

      assert :ok = BuildArtifactStore.delete_by_owner(self(), server: store)
      assert {:error, :not_found} = BuildArtifactStore.fetch(info2.token, server: store)
      assert {:ok, _} = BuildArtifactStore.fetch(other_info.token, server: store)

      assert {:ok, %{entry_count: 1, owner_count: 1}} = BuildArtifactStore.stats(server: store)
    end
  end

  describe "上限管理と追い出しの原子性" do
    test "同一所有者の max_entries_per_owner 超過時は最古エントリのみ追い出す", %{
      tmp_dir: tmp_dir
    } do
      store =
        start_supervised!(
          {BuildArtifactStore, name: nil, max_entries: 10, max_entries_per_owner: 2}
        )

      src = write_sample_file!(tmp_dir, "cap.bin", "DATA")

      assert {:ok, i1} =
               BuildArtifactStore.put(src, %{output_name: "v1"}, server: store, owner: self())

      assert {:ok, i2} =
               BuildArtifactStore.put(src, %{output_name: "v2"}, server: store, owner: self())

      {:ok, f1} = BuildArtifactStore.fetch(i1.token, server: store)

      assert {:ok, i3} =
               BuildArtifactStore.put(src, %{output_name: "v3"}, server: store, owner: self())

      assert {:error, :not_found} = BuildArtifactStore.fetch(i1.token, server: store)
      refute File.exists?(f1.path)

      assert {:ok, _} = BuildArtifactStore.fetch(i2.token, server: store)
      assert {:ok, _} = BuildArtifactStore.fetch(i3.token, server: store)

      assert {:ok, %{entry_count: 2, total_bytes: 8, owner_count: 1}} =
               BuildArtifactStore.stats(server: store)
    end

    test "同一所有者の古い複数エントリを追い出して max_total_bytes に収まる場合は登録できる", %{
      tmp_dir: tmp_dir
    } do
      store =
        start_supervised!(
          {BuildArtifactStore,
           name: nil,
           max_entries: 10,
           max_entries_per_owner: 5,
           max_entry_bytes: 12,
           max_total_bytes: 12}
        )

      src5 = write_sample_file!(tmp_dir, "s5.bin", "12345")
      src8 = write_sample_file!(tmp_dir, "s8.bin", "12345678")

      assert {:ok, i1} =
               BuildArtifactStore.put(src5, %{output_name: "s1"}, server: store, owner: self())

      assert {:ok, i2} =
               BuildArtifactStore.put(src5, %{output_name: "s2"}, server: store, owner: self())

      {:ok, f1} = BuildArtifactStore.fetch(i1.token, server: store)
      {:ok, f2} = BuildArtifactStore.fetch(i2.token, server: store)

      # 10 + 8 = 18 > 12 のため i1 のみ追い出しでは 13 > 12、i1・i2 の両方を追い出して 8 <= 12 に収める
      assert {:ok, i3} =
               BuildArtifactStore.put(src8, %{output_name: "s3"}, server: store, owner: self())

      assert {:error, :not_found} = BuildArtifactStore.fetch(i1.token, server: store)
      assert {:error, :not_found} = BuildArtifactStore.fetch(i2.token, server: store)
      refute File.exists?(f1.path)
      refute File.exists?(f2.path)
      assert {:ok, _} = BuildArtifactStore.fetch(i3.token, server: store)

      assert {:ok, %{entry_count: 1, total_bytes: 8}} = BuildArtifactStore.stats(server: store)
    end

    test "他所有者の上限占有や単一成果物の上限超過時は既存エントリを守りエラーを返す", %{
      tmp_dir: tmp_dir
    } do
      store =
        start_supervised!(
          {BuildArtifactStore,
           name: nil,
           max_entries: 2,
           max_entries_per_owner: 2,
           max_entry_bytes: 10,
           max_total_bytes: 10}
        )

      {:ok, store_dir} = BuildArtifactStore.store_dir(server: store)

      other_owner =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      on_exit(fn ->
        if Process.alive?(other_owner), do: send(other_owner, :stop)
      end)

      src4 = write_sample_file!(tmp_dir, "b4.bin", "1234")
      src8 = write_sample_file!(tmp_dir, "b8.bin", "12345678")
      src11 = write_sample_file!(tmp_dir, "b11.bin", "12345678901")

      assert {:ok, other1} =
               BuildArtifactStore.put(src4, %{output_name: "o1"},
                 server: store,
                 owner: other_owner
               )

      assert {:ok, self1} =
               BuildArtifactStore.put(src4, %{output_name: "s1"}, server: store, owner: self())

      # 単一ファイルが max_entry_bytes (10) を超過 -> 既存を消さず :artifact_too_large
      assert {:error, {:artifact_too_large, 11, 10}} =
               BuildArtifactStore.put(src11, %{output_name: "too_big"},
                 server: store,
                 owner: self()
               )

      # other_owner (4B) + 新規 (8B) = 12B > 10B（self1 を消しても収まらない） -> self1 も消さず :store_full
      assert {:error, :store_full} =
               BuildArtifactStore.put(src8, %{output_name: "wont_fit"},
                 server: store,
                 owner: self()
               )

      # owner: nil で max_entries (2) 超過 -> 既存を消さず :store_full
      assert {:error, :store_full} =
               BuildArtifactStore.put(src4, %{output_name: "nil_owner"}, server: store)

      assert {:ok, _} = BuildArtifactStore.fetch(other1.token, server: store)
      assert {:ok, _} = BuildArtifactStore.fetch(self1.token, server: store)

      assert {:ok, %{entry_count: 2, total_bytes: 8}} = BuildArtifactStore.stats(server: store)
      assert length(File.ls!(store_dir)) == 2
    end

    test "他所有者が max_entries を埋め尽くしている場合は新規所有者の登録が :store_full になる", %{
      tmp_dir: tmp_dir
    } do
      store =
        start_supervised!(
          {BuildArtifactStore, name: nil, max_entries: 2, max_entries_per_owner: 2}
        )

      other_owner =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      on_exit(fn ->
        if Process.alive?(other_owner), do: send(other_owner, :stop)
      end)

      src = write_sample_file!(tmp_dir, "slot.bin", "SLOT")

      assert {:ok, o1} =
               BuildArtifactStore.put(src, %{output_name: "o1"},
                 server: store,
                 owner: other_owner
               )

      assert {:ok, o2} =
               BuildArtifactStore.put(src, %{output_name: "o2"},
                 server: store,
                 owner: other_owner
               )

      assert {:error, :store_full} =
               BuildArtifactStore.put(src, %{output_name: "mine"}, server: store, owner: self())

      assert {:ok, _} = BuildArtifactStore.fetch(o1.token, server: store)
      assert {:ok, _} = BuildArtifactStore.fetch(o2.token, server: store)
      assert {:ok, %{entry_count: 2}} = BuildArtifactStore.stats(server: store)
    end
  end

  describe "MosaIde.Builder との結合動作（モック mosac）" do
    test "Builder.build/2 の :on_artifact から日本語成果物を一時保管し、作業ディレクトリ削除後も取得できる", %{
      tmp_dir: tmp_dir
    } do
      store = start_supervised!({BuildArtifactStore, name: nil})
      dir_file = Path.join(tmp_dir, "builder_work_dir")
      payload = "NATIVE_ELF_OR_MACHO_二乗アプリ"
      expected_sha256 = sha256_hex(payload)

      mock_mosac =
        create_mock_mosac!(
          tmp_dir,
          "mosac_ok",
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

      # Builder.build/2 は内部ワーカー上で :on_artifact を呼ぶため、呼び出し元の PID を事前に束縛する
      owner_pid = self()

      assert {:ok, result} =
               Builder.build("main.",
                 mosac_bin: mock_mosac,
                 output_name: "二乗アプリ",
                 interactive: true,
                 on_artifact: fn artifact_path, metadata ->
                   BuildArtifactStore.put(artifact_path, metadata,
                     server: store,
                     owner: owner_pid
                   )
                 end
               )

      assert result.status == :succeeded
      assert result.output_name == "二乗アプリ"
      assert result.artifact_size == byte_size(payload)
      assert result.artifact_sha256 == expected_sha256

      stored_info = result.artifact_result
      assert stored_info.output_name == "二乗アプリ"
      assert stored_info.size == byte_size(payload)
      assert stored_info.sha256 == expected_sha256
      assert stored_info.interactive? == true
      refute Map.has_key?(stored_info, :path)

      work_dir = dir_file |> File.read!() |> String.trim()
      assert wait_until(fn -> not File.exists?(work_dir) end)

      assert {:ok, fetched} = BuildArtifactStore.fetch(stored_info.token, server: store)
      assert File.read!(fetched.path) == payload
      assert fetched.output_name == "二乗アプリ"
      assert fetched.sha256 == expected_sha256
    end

    test "ストア満杯時に Builder.build/2 が {:artifact_callback_failed, :store_full} を返し一時ディレクトリも削除する", %{
      tmp_dir: tmp_dir
    } do
      store =
        start_supervised!(
          {BuildArtifactStore, name: nil, max_entries: 1, max_entries_per_owner: 1}
        )

      other_owner =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      on_exit(fn ->
        if Process.alive?(other_owner), do: send(other_owner, :stop)
      end)

      seed_file = write_sample_file!(tmp_dir, "seed.bin", "OCCUPIED")

      assert {:ok, seed_info} =
               BuildArtifactStore.put(seed_file, %{output_name: "seed"},
                 server: store,
                 owner: other_owner
               )

      dir_file = Path.join(tmp_dir, "full_work_dir")

      mock_mosac =
        create_mock_mosac!(
          tmp_dir,
          "mosac_full",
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
          printf "NEW_BINARY" > "$out_name"
          exit 0
          """
        )

      owner_pid = self()

      assert {:error, {:artifact_callback_failed, :store_full}} =
               Builder.build("main.",
                 mosac_bin: mock_mosac,
                 output_name: "blocked_app",
                 on_artifact: fn artifact_path, metadata ->
                   BuildArtifactStore.put(artifact_path, metadata,
                     server: store,
                     owner: owner_pid
                   )
                 end
               )

      work_dir = dir_file |> File.read!() |> String.trim()
      assert wait_until(fn -> not File.exists?(work_dir) end)
      assert {:ok, _} = BuildArtifactStore.fetch(seed_info.token, server: store)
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
