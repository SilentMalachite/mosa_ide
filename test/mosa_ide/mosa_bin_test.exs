defmodule MosaIde.MosaBinTest do
  # 環境変数 MOSA_BIN_PATH と PATH を書き換えるため非同期実行を無効化する
  use ExUnit.Case, async: false

  alias MosaIde.MosaBin

  setup do
    original_env = %{
      "MOSA_BIN_PATH" => System.get_env("MOSA_BIN_PATH"),
      "MOSATEST_BIN_PATH" => System.get_env("MOSATEST_BIN_PATH"),
      "MOSAC_BIN_PATH" => System.get_env("MOSAC_BIN_PATH"),
      "PATH" => System.get_env("PATH")
    }

    token = :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)
    tmp_dir = Path.join(System.tmp_dir!(), "mosa_bin_test_#{token}")

    File.mkdir!(tmp_dir)
    System.delete_env("MOSA_BIN_PATH")
    System.delete_env("MOSATEST_BIN_PATH")
    System.delete_env("MOSAC_BIN_PATH")

    on_exit(fn ->
      Enum.each(original_env, fn {key, value} -> restore_env(key, value) end)
      File.rm_rf!(tmp_dir)
    end)

    {:ok, tmp_dir: tmp_dir, original_env: original_env}
  end

  describe "resolve/0" do
    test "MOSA_BIN_PATH に実行可能ファイルのフルパスを指定すると {:ok, path} が返る", %{tmp_dir: tmp_dir} do
      executable = create_executable!(tmp_dir, "mosa")
      System.put_env("MOSA_BIN_PATH", executable)

      assert {:ok, ^executable} = MosaBin.resolve()
    end

    test "MOSA_BIN_PATH にディレクトリパスを指定すると配下の mosa への {:ok, path} が返る", %{
      tmp_dir: tmp_dir
    } do
      executable = create_executable!(tmp_dir, "mosa")
      System.put_env("MOSA_BIN_PATH", tmp_dir)

      assert {:ok, ^executable} = MosaBin.resolve()
    end

    test "MOSA_BIN_PATH に存在しないパスを指定すると {:error, {:not_found, path}} が返る", %{
      tmp_dir: tmp_dir
    } do
      missing = Path.join(tmp_dir, "missing_mosa")
      System.put_env("MOSA_BIN_PATH", missing)

      assert {:error, {:not_found, ^missing}} = MosaBin.resolve()
    end

    test "MOSA_BIN_PATH に実行権限のないファイルを指定すると {:error, {:not_executable, path}} が返る", %{
      tmp_dir: tmp_dir
    } do
      non_exec = Path.join(tmp_dir, "mosa")
      File.write!(non_exec, "#!/bin/sh\nexit 0\n")
      File.chmod!(non_exec, 0o644)
      System.put_env("MOSA_BIN_PATH", non_exec)

      assert {:error, {:not_executable, ^non_exec}} = MosaBin.resolve()
    end

    test "MOSA_BIN_PATH が未設定または空文字のとき、PATH 上の mosa 実行ファイルを解決して {:ok, path} が返る", %{
      tmp_dir: tmp_dir
    } do
      executable = create_executable!(tmp_dir, "mosa")
      System.put_env("PATH", tmp_dir)

      System.delete_env("MOSA_BIN_PATH")
      assert {:ok, ^executable} = MosaBin.resolve()

      System.put_env("MOSA_BIN_PATH", "   ")
      assert {:ok, ^executable} = MosaBin.resolve()
    end

    test "MOSA_BIN_PATH が未設定かつ PATH に mosa が存在しないとき {:error, :not_found} が返る", %{
      tmp_dir: tmp_dir
    } do
      empty_dir = Path.join(tmp_dir, "empty_bin")
      File.mkdir_p!(empty_dir)

      System.delete_env("MOSA_BIN_PATH")
      System.put_env("PATH", empty_dir)

      assert {:error, :not_found} = MosaBin.resolve()
    end
  end

  describe "resolve!/0" do
    test "解決成功時にパス文字列を返し、失敗時に RuntimeError を送出する", %{tmp_dir: tmp_dir} do
      executable = create_executable!(tmp_dir, "mosa")
      System.put_env("MOSA_BIN_PATH", executable)

      assert MosaBin.resolve!() == executable

      missing = Path.join(tmp_dir, "missing_mosa")
      System.put_env("MOSA_BIN_PATH", missing)

      assert_raise RuntimeError, ~r/MOSA_BIN_PATH/, fn ->
        MosaBin.resolve!()
      end

      non_exec = Path.join(tmp_dir, "non_exec_mosa")
      File.write!(non_exec, "#!/bin/sh\nexit 0\n")
      File.chmod!(non_exec, 0o644)
      System.put_env("MOSA_BIN_PATH", non_exec)

      assert_raise RuntimeError, ~r/実行権限/, fn ->
        MosaBin.resolve!()
      end

      empty_dir = Path.join(tmp_dir, "empty_bin")
      File.mkdir_p!(empty_dir)
      System.delete_env("MOSA_BIN_PATH")
      System.put_env("PATH", empty_dir)

      assert_raise RuntimeError, ~r/mosa バイナリが見つかりません/, fn ->
        MosaBin.resolve!()
      end
    end
  end

  describe "resolve_tool/1 ・ resolve_mosatest/0 ・ resolve_mosac/0" do
    test "専用環境変数（MOSATEST_BIN_PATH / MOSAC_BIN_PATH）が MOSA_BIN_PATH より優先して解決される",
         %{tmp_dir: tmp_dir} do
      mosa_dir = Path.join(tmp_dir, "mosa_dir")
      dedicated_dir = Path.join(tmp_dir, "dedicated_dir")
      File.mkdir_p!(mosa_dir)
      File.mkdir_p!(dedicated_dir)

      _ = create_executable!(mosa_dir, "mosa")
      _ = create_executable!(mosa_dir, "mosatest")
      _ = create_executable!(mosa_dir, "mosac")

      dedicated_mosatest = create_executable!(dedicated_dir, "mosatest_custom")
      dedicated_mosac = create_executable!(dedicated_dir, "mosac")

      System.put_env("MOSA_BIN_PATH", mosa_dir)
      System.put_env("MOSATEST_BIN_PATH", dedicated_mosatest)
      System.put_env("MOSAC_BIN_PATH", dedicated_dir)

      assert {:ok, ^dedicated_mosatest} = MosaBin.resolve_mosatest()
      assert {:ok, ^dedicated_mosatest} = MosaBin.resolve_tool(:mosatest)
      assert {:ok, ^dedicated_mosac} = MosaBin.resolve_mosac()
      assert {:ok, ^dedicated_mosac} = MosaBin.resolve_tool(:mosac)
    end

    test "専用環境変数が不正な場合は MOSA_BIN_PATH や PATH にフォールバックせずエラーを返す", %{
      tmp_dir: tmp_dir
    } do
      valid_dir = Path.join(tmp_dir, "valid_dir")
      File.mkdir_p!(valid_dir)
      _ = create_executable!(valid_dir, "mosa")
      _ = create_executable!(valid_dir, "mosatest")
      _ = create_executable!(valid_dir, "mosac")

      System.put_env("MOSA_BIN_PATH", valid_dir)
      System.put_env("PATH", valid_dir)

      missing_mosatest = Path.join(tmp_dir, "missing_mosatest")
      non_exec_mosac = Path.join(tmp_dir, "non_exec_mosac")
      File.write!(non_exec_mosac, "#!/bin/sh\nexit 0\n")
      File.chmod!(non_exec_mosac, 0o644)

      System.put_env("MOSATEST_BIN_PATH", missing_mosatest)
      System.put_env("MOSAC_BIN_PATH", non_exec_mosac)

      assert {:error, {:not_found, ^missing_mosatest}} = MosaBin.resolve_mosatest()
      assert {:error, {:not_executable, ^non_exec_mosac}} = MosaBin.resolve_mosac()
    end

    test "専用環境変数が未設定または空白のみのとき、MOSA_BIN_PATH のディレクトリや兄弟バイナリを解決できる",
         %{tmp_dir: tmp_dir} do
      bin_dir = Path.join(tmp_dir, "bin")
      File.mkdir_p!(bin_dir)
      mosa = create_executable!(bin_dir, "mosa")
      mosatest = create_executable!(bin_dir, "mosatest")
      mosac = create_executable!(bin_dir, "mosac")

      # ディレクトリ指定
      System.put_env("MOSA_BIN_PATH", bin_dir)
      System.delete_env("MOSATEST_BIN_PATH")
      System.put_env("MOSAC_BIN_PATH", "   ")

      assert {:ok, ^mosatest} = MosaBin.resolve_mosatest()
      assert {:ok, ^mosac} = MosaBin.resolve_mosac()

      # mosa 実行ファイルのフルパス指定（兄弟解決）
      System.put_env("MOSA_BIN_PATH", mosa)
      System.put_env("MOSATEST_BIN_PATH", "  ")
      System.delete_env("MOSAC_BIN_PATH")

      assert {:ok, ^mosatest} = MosaBin.resolve_mosatest()
      assert {:ok, ^mosac} = MosaBin.resolve_mosac()
    end

    test "MOSA_BIN_PATH のディレクトリ／兄弟にツールが存在しない・実行不可・親自体不在の場合はそれぞれエラーを返す",
         %{tmp_dir: tmp_dir} do
      bin_dir = Path.join(tmp_dir, "incomplete_bin")
      File.mkdir_p!(bin_dir)
      mosa = create_executable!(bin_dir, "mosa")
      non_exec_mosac = Path.join(bin_dir, "mosac")
      File.write!(non_exec_mosac, "#!/bin/sh\nexit 0\n")
      File.chmod!(non_exec_mosac, 0o644)

      expected_mosatest = Path.join(bin_dir, "mosatest")

      # ディレクトリ指定時
      System.put_env("MOSA_BIN_PATH", bin_dir)
      assert {:error, {:not_found, ^expected_mosatest}} = MosaBin.resolve_mosatest()
      assert {:error, {:not_executable, ^non_exec_mosac}} = MosaBin.resolve_mosac()

      # ファイルパス指定時
      System.put_env("MOSA_BIN_PATH", mosa)
      assert {:error, {:not_found, ^expected_mosatest}} = MosaBin.resolve_mosatest()
      assert {:error, {:not_executable, ^non_exec_mosac}} = MosaBin.resolve_mosac()

      # MOSA_BIN_PATH 自体が存在しない場合、親ディレクトリを誤探索せずそのまま未検出になること
      _ = create_executable!(tmp_dir, "mosatest")
      missing_mosa = Path.join(tmp_dir, "missing_subdir/mosa")
      System.put_env("MOSA_BIN_PATH", missing_mosa)
      assert {:error, {:not_found, ^missing_mosa}} = MosaBin.resolve_mosatest()
    end

    test "環境変数が未設定または空白のみのとき、PATH から解決し未検出時は :not_found を返す", %{
      tmp_dir: tmp_dir
    } do
      bin_dir = Path.join(tmp_dir, "path_bin")
      empty_dir = Path.join(tmp_dir, "empty_bin")
      File.mkdir_p!(bin_dir)
      File.mkdir_p!(empty_dir)

      mosatest = create_executable!(bin_dir, "mosatest")
      mosac = create_executable!(bin_dir, "mosac")

      System.put_env("PATH", bin_dir)
      assert {:ok, ^mosatest} = MosaBin.resolve_mosatest()
      assert {:ok, ^mosac} = MosaBin.resolve_mosac()

      System.put_env("MOSA_BIN_PATH", "  ")
      System.put_env("MOSATEST_BIN_PATH", "")
      System.put_env("MOSAC_BIN_PATH", "\t")
      assert {:ok, ^mosatest} = MosaBin.resolve_mosatest()
      assert {:ok, ^mosac} = MosaBin.resolve_mosac()

      System.put_env("PATH", empty_dir)
      assert {:error, :not_found} = MosaBin.resolve_mosatest()
      assert {:error, :not_found} = MosaBin.resolve_mosac()
    end
  end

  describe "resolve_tool!/1 ・ resolve_mosatest!/0 ・ resolve_mosac!/0" do
    test "解決成功時にパス文字列を返し、失敗時にツールと環境変数名を含む RuntimeError を送出する",
         %{tmp_dir: tmp_dir} do
      bin_dir = Path.join(tmp_dir, "bang_bin")
      empty_dir = Path.join(tmp_dir, "empty_bin")
      File.mkdir_p!(bin_dir)
      File.mkdir_p!(empty_dir)

      mosatest = create_executable!(bin_dir, "mosatest")
      mosac = create_executable!(bin_dir, "mosac")

      System.put_env("MOSATEST_BIN_PATH", mosatest)
      System.put_env("MOSAC_BIN_PATH", mosac)
      assert MosaBin.resolve_mosatest!() == mosatest
      assert MosaBin.resolve_tool!(:mosatest) == mosatest
      assert MosaBin.resolve_mosac!() == mosac
      assert MosaBin.resolve_tool!(:mosac) == mosac

      missing_mosatest = Path.join(tmp_dir, "missing_mosatest")
      System.put_env("MOSATEST_BIN_PATH", missing_mosatest)

      assert_raise RuntimeError, ~r/MOSATEST_BIN_PATH.*mosatest バイナリが見つかりません/, fn ->
        MosaBin.resolve_mosatest!()
      end

      non_exec_mosac = Path.join(tmp_dir, "non_exec_mosac")
      File.write!(non_exec_mosac, "#!/bin/sh\nexit 0\n")
      File.chmod!(non_exec_mosac, 0o644)
      System.put_env("MOSAC_BIN_PATH", non_exec_mosac)

      assert_raise RuntimeError, ~r/MOSAC_BIN_PATH.*実行権限がありません/, fn ->
        MosaBin.resolve_mosac!()
      end

      System.delete_env("MOSATEST_BIN_PATH")
      System.delete_env("MOSAC_BIN_PATH")
      System.put_env("PATH", empty_dir)

      assert_raise RuntimeError, ~r/mosatest バイナリが見つかりません.*MOSATEST_BIN_PATH/, fn ->
        MosaBin.resolve_mosatest!()
      end

      assert_raise RuntimeError, ~r/mosac バイナリが見つかりません.*MOSAC_BIN_PATH/, fn ->
        MosaBin.resolve_mosac!()
      end
    end

    test "例外メッセージが実際に原因となった環境変数名のみを正確に表示する", %{tmp_dir: tmp_dir} do
      missing_mosatest = Path.join(tmp_dir, "missing_mosatest")
      System.put_env("MOSATEST_BIN_PATH", missing_mosatest)

      err_dedicated =
        assert_raise RuntimeError, fn ->
          MosaBin.resolve_mosatest!()
        end

      assert err_dedicated.message =~ "MOSATEST_BIN_PATH"
      refute err_dedicated.message =~ "MOSA_BIN_PATH"

      # MOSA_BIN_PATH が有効ディレクトリだが兄弟 mosatest が不在の場合
      bin_dir = Path.join(tmp_dir, "only_mosa_dir")
      File.mkdir_p!(bin_dir)
      _ = create_executable!(bin_dir, "mosa")

      System.delete_env("MOSATEST_BIN_PATH")
      System.put_env("MOSA_BIN_PATH", bin_dir)

      err_sibling =
        assert_raise RuntimeError, fn ->
          MosaBin.resolve_mosatest!()
        end

      assert err_sibling.message =~ "MOSA_BIN_PATH"
      refute err_sibling.message =~ "MOSATEST_BIN_PATH"

      # MOSA_BIN_PATH 自体が存在しないパスの場合
      missing_mosa = Path.join(tmp_dir, "does_not_exist/mosa")
      System.put_env("MOSA_BIN_PATH", missing_mosa)

      err_mosa_missing =
        assert_raise RuntimeError, fn ->
          MosaBin.resolve_mosatest!()
        end

      assert err_mosa_missing.message =~ "MOSA_BIN_PATH で指定されたパスが見つかりません"
      assert err_mosa_missing.message =~ "mosatest を解決できません"
    end
  end

  describe "シンボリックリンクと相対 PATH の境界ケース" do
    test "MOSA_BIN_PATH がシンボリックリンク（絶対・相対・多段）の場合、リンク先の兄弟 mosatest / mosac を解決できる",
         %{tmp_dir: tmp_dir} do
      real_dir = Path.join(tmp_dir, "real/bin")
      link_dir = Path.join(tmp_dir, "local/bin")
      hop_dir = Path.join(tmp_dir, "hop/bin")
      File.mkdir_p!(real_dir)
      File.mkdir_p!(link_dir)
      File.mkdir_p!(hop_dir)

      real_mosa = create_executable!(real_dir, "mosa")
      _ = create_executable!(real_dir, "mosatest")
      _ = create_executable!(real_dir, "mosac")

      canonical_real_dir = File.cd!(real_dir, &File.cwd!/0)
      expected_mosatest = Path.join(canonical_real_dir, "mosatest")
      expected_mosac = Path.join(canonical_real_dir, "mosac")

      # 絶対シンボリックリンク
      abs_link = Path.join(link_dir, "mosa_abs")
      File.ln_s!(real_mosa, abs_link)
      System.put_env("MOSA_BIN_PATH", abs_link)
      assert {:ok, ^expected_mosatest} = MosaBin.resolve_mosatest()
      assert {:ok, ^expected_mosac} = MosaBin.resolve_mosac()

      # 相対シンボリックリンク + 多段リンク
      hop_link = Path.join(hop_dir, "mosa_hop")
      File.ln_s!("../../real/bin/mosa", hop_link)
      multi_link = Path.join(link_dir, "mosa_multi")
      File.ln_s!("../../hop/bin/mosa_hop", multi_link)

      System.put_env("MOSA_BIN_PATH", multi_link)
      assert {:ok, ^expected_mosatest} = MosaBin.resolve_mosatest()
      assert {:ok, ^expected_mosac} = MosaBin.resolve_mosac()
    end

    test "ディレクトリシンボリックリンク配下の相対シンボリックリンク（Homebrew 相当構成）から兄弟ツールを解決できる",
         %{tmp_dir: tmp_dir} do
      homebrew_bin = Path.join(tmp_dir, "opt/homebrew/bin")
      cellar_bin = Path.join(tmp_dir, "opt/homebrew/Cellar/mosa/bin")
      File.mkdir_p!(homebrew_bin)
      File.mkdir_p!(cellar_bin)

      _ = create_executable!(cellar_bin, "mosa")
      _ = create_executable!(cellar_bin, "mosatest")
      _ = create_executable!(cellar_bin, "mosac")

      # opt/homebrew/bin/mosa -> ../Cellar/mosa/bin/mosa
      File.ln_s!("../Cellar/mosa/bin/mosa", Path.join(homebrew_bin, "mosa"))

      # 中間ディレクトリ自体がシンボリックリンク（絶対・相対の双方）
      abs_dir_link = Path.join(tmp_dir, "home_bin_abs")
      rel_dir_link = Path.join(tmp_dir, "home_bin_rel")
      File.ln_s!(homebrew_bin, abs_dir_link)
      File.ln_s!("./opt/homebrew/bin", rel_dir_link)

      canonical_cellar_bin = File.cd!(cellar_bin, &File.cwd!/0)
      expected_mosatest = Path.join(canonical_cellar_bin, "mosatest")
      expected_mosac = Path.join(canonical_cellar_bin, "mosac")

      for dir_link <- [abs_dir_link, rel_dir_link] do
        System.put_env("MOSA_BIN_PATH", Path.join(dir_link, "mosa"))
        assert {:ok, ^expected_mosatest} = MosaBin.resolve_mosatest()
        assert {:ok, ^expected_mosac} = MosaBin.resolve_mosac()
      end
    end

    test "symlink の後ろに .. を含むパス、絶対ターゲット内の ..、ルート超過の .. を OS 同様に解決できる",
         %{tmp_dir: tmp_dir} do
      homebrew_bin = Path.join(tmp_dir, "opt/homebrew/bin")
      cellar_bin = Path.join(tmp_dir, "opt/homebrew/Cellar/mosa/bin")
      File.mkdir_p!(homebrew_bin)
      File.mkdir_p!(cellar_bin)

      _ = create_executable!(cellar_bin, "mosa")
      _ = create_executable!(cellar_bin, "mosatest")
      _ = create_executable!(cellar_bin, "mosac")

      dir_link = Path.join(tmp_dir, "dirlink")
      File.ln_s!(homebrew_bin, dir_link)

      canonical_cellar_bin = File.cd!(cellar_bin, &File.cwd!/0)
      expected_mosa = Path.join(canonical_cellar_bin, "mosa")
      expected_mosatest = Path.join(canonical_cellar_bin, "mosatest")
      expected_mosac = Path.join(canonical_cellar_bin, "mosac")

      # 1. MOSA_BIN_PATH 自体に symlink の後ろの ".." を含むケース（ファイル指定・ディレクトリ指定）
      for env_path <- [
            Path.join(dir_link, "../Cellar/mosa/bin/mosa"),
            Path.join(dir_link, "../Cellar/mosa/bin")
          ] do
        System.put_env("MOSA_BIN_PATH", env_path)
        assert {:ok, ^expected_mosa} = MosaBin.resolve()
        assert {:ok, ^expected_mosatest} = MosaBin.resolve_mosatest()
        assert {:ok, ^expected_mosac} = MosaBin.resolve_mosac()
      end

      # 2. 絶対シンボリックリンクのターゲット内に symlink/.. を含むケース
      abs_dotdot_link = Path.join(tmp_dir, "mosa_abs_dotdot")
      File.ln_s!(Path.join(dir_link, "../Cellar/mosa/bin/mosa"), abs_dotdot_link)
      System.put_env("MOSA_BIN_PATH", abs_dotdot_link)
      assert {:ok, ^expected_mosatest} = MosaBin.resolve_mosatest()
      assert {:ok, ^expected_mosac} = MosaBin.resolve_mosac()

      # 3. ルート "/" より上へ出る ".." を含む絶対ターゲットのケース
      root_overflow_link = Path.join(tmp_dir, "mosa_root_overflow")
      File.ln_s!("/../../../.." <> expected_mosa, root_overflow_link)
      System.put_env("MOSA_BIN_PATH", root_overflow_link)
      assert {:ok, ^expected_mosatest} = MosaBin.resolve_mosatest()
      assert {:ok, ^expected_mosac} = MosaBin.resolve_mosac()
    end

    test "symlink/.. の先が存在しない場合や通常ファイル/.. の場合に無関係な別バイナリへ誤フォールバックしない",
         %{tmp_dir: tmp_dir} do
      # 誤って Path.expand で畳み込まれた場合にヒットしてしまうダミーバイナリを配置する
      decoy_bin = Path.join(tmp_dir, "bin")
      File.mkdir_p!(decoy_bin)
      _ = create_executable!(decoy_bin, "mosa")
      _ = create_executable!(decoy_bin, "mosatest")

      real_sub = Path.join(tmp_dir, "isolated/sub")
      File.mkdir_p!(real_sub)
      dir_link = Path.join(tmp_dir, "dirlink")
      File.ln_s!(real_sub, dir_link)

      # isolated/bin は存在しないため、tmp_dir/bin/mosa へ誤フォールバックしてはならない
      missing_via_link = Path.join(dir_link, "../bin/mosa")
      System.put_env("MOSA_BIN_PATH", missing_via_link)
      assert {:error, {:not_found, _}} = MosaBin.resolve()
      assert {:error, {:not_found, _}} = MosaBin.resolve_mosatest()

      # 中間要素が通常ファイル（ディレクトリではない）場合も tmp_dir/bin/mosa へ誤解決してはならない
      regular_file = Path.join(tmp_dir, "not_a_dir")
      File.write!(regular_file, "hello")
      invalid_via_file = Path.join(regular_file, "../bin/mosa")
      System.put_env("MOSA_BIN_PATH", invalid_via_file)
      assert {:error, {:not_found, _}} = MosaBin.resolve()
      assert {:error, {:not_found, _}} = MosaBin.resolve_mosatest()
    end

    test ".. を含むパスでも最終要素シンボリックリンクを先に展開せず、リンク元ディレクトリの兄弟を優先探索する",
         %{tmp_dir: tmp_dir} do
      homebrew_bin = Path.join(tmp_dir, "opt/homebrew/bin")
      cellar_bin = Path.join(tmp_dir, "opt/homebrew/Cellar/mosa/bin")
      File.mkdir_p!(homebrew_bin)
      File.mkdir_p!(cellar_bin)

      _ = create_executable!(cellar_bin, "mosa")
      _ = create_executable!(cellar_bin, "mosatest")
      _ = create_executable!(cellar_bin, "mosac")

      # リンク元ディレクトリ側にも mosatest を配置し、mosac は Cellar 側のみに配置する
      _ = create_executable!(homebrew_bin, "mosatest")
      File.ln_s!("../Cellar/mosa/bin/mosa", Path.join(homebrew_bin, "mosa"))

      dir_link = Path.join(tmp_dir, "dirlink")
      File.ln_s!(homebrew_bin, dir_link)

      canonical_homebrew_bin = File.cd!(homebrew_bin, &File.cwd!/0)
      canonical_cellar_bin = File.cd!(cellar_bin, &File.cwd!/0)
      expected_link_dir_mosatest = Path.join(canonical_homebrew_bin, "mosatest")
      expected_cellar_mosac = Path.join(canonical_cellar_bin, "mosac")

      System.put_env("MOSA_BIN_PATH", Path.join(dir_link, "../bin/mosa"))
      assert {:ok, ^expected_link_dir_mosatest} = MosaBin.resolve_mosatest()
      assert {:ok, ^expected_cellar_mosac} = MosaBin.resolve_mosac()
    end

    test "通常ファイルへの末尾スラッシュ指定を拒否し、ディレクトリへの末尾スラッシュ指定は許可する",
         %{tmp_dir: tmp_dir} do
      bin_dir = Path.join(tmp_dir, "slash_bin")
      File.mkdir_p!(bin_dir)
      mosa = create_executable!(bin_dir, "mosa")
      mosatest = create_executable!(bin_dir, "mosatest")

      assert {:error, {:not_found, _}} = MosaBin.resolve_tool_path(:mosa, mosa <> "/")
      System.put_env("MOSA_BIN_PATH", mosa <> "/")
      assert {:error, {:not_found, _}} = MosaBin.resolve()
      assert {:error, {:not_found, _}} = MosaBin.resolve_mosatest()

      System.put_env("MOSA_BIN_PATH", bin_dir <> "/")
      assert {:ok, ^mosa} = MosaBin.resolve()
      assert {:ok, ^mosatest} = MosaBin.resolve_mosatest()
    end

    test "壊れたシンボリックリンクや循環シンボリックリンクを MOSA_BIN_PATH に指定しても安全に :not_found を返す",
         %{tmp_dir: tmp_dir} do
      broken_link = Path.join(tmp_dir, "broken_mosa")
      File.ln_s!(Path.join(tmp_dir, "nonexistent_target"), broken_link)
      System.put_env("MOSA_BIN_PATH", broken_link)
      assert {:error, {:not_found, ^broken_link}} = MosaBin.resolve_mosatest()

      loop_a = Path.join(tmp_dir, "loop_a")
      loop_b = Path.join(tmp_dir, "loop_b")
      File.ln_s!(loop_b, loop_a)
      File.ln_s!(loop_a, loop_b)
      System.put_env("MOSA_BIN_PATH", loop_a)
      assert {:error, {:not_found, ^loop_a}} = MosaBin.resolve_mosatest()
    end

    test "PATH に相対ディレクトリが含まれる場合でも絶対パスを返す", %{tmp_dir: tmp_dir} do
      rel_bin = Path.join(tmp_dir, "rel_bin")
      File.mkdir_p!(rel_bin)
      _ = create_executable!(rel_bin, "mosa")
      _ = create_executable!(rel_bin, "mosatest")
      _ = create_executable!(rel_bin, "mosac")

      File.cd!(tmp_dir, fn ->
        cwd = File.cwd!()
        System.delete_env("MOSA_BIN_PATH")
        System.delete_env("MOSATEST_BIN_PATH")
        System.delete_env("MOSAC_BIN_PATH")
        System.put_env("PATH", "rel_bin")

        assert {:ok, mosa_path} = MosaBin.resolve()
        assert {:ok, mosatest_path} = MosaBin.resolve_mosatest()
        assert {:ok, mosac_path} = MosaBin.resolve_mosac()

        for {resolved, name} <- [
              {mosa_path, "mosa"},
              {mosatest_path, "mosatest"},
              {mosac_path, "mosac"}
            ] do
          assert Path.type(resolved) == :absolute
          assert resolved == Path.join([cwd, "rel_bin", name])
        end
      end)
    end
  end

  describe "resolve_tool_path/2" do
    test "空白文字列で :not_found を返し、ディレクトリ指定と直接ファイル指定をそれぞれ検証できる", %{
      tmp_dir: tmp_dir
    } do
      assert {:error, :not_found} = MosaBin.resolve_tool_path(:mosatest, "   ")
      assert {:error, :not_found} = MosaBin.resolve_tool_path(:mosac, "")

      mosatest = create_executable!(tmp_dir, "mosatest")
      mosac = create_executable!(tmp_dir, "mosac")

      assert {:ok, ^mosatest} = MosaBin.resolve_tool_path(:mosatest, tmp_dir)
      assert {:ok, ^mosatest} = MosaBin.resolve_tool_path(:mosatest, mosatest)
      assert {:ok, ^mosac} = MosaBin.resolve_tool_path(:mosac, tmp_dir)
      assert {:ok, ^mosac} = MosaBin.resolve_tool_path(:mosac, mosac)
    end
  end

  describe "実環境ツールチェーン解決" do
    @tag :requires_mosa
    test "元の環境設定で mosa を解決でき、専用環境変数未設定時は同一ディレクトリの実行可能な mosatest / mosac を解決できる", %{
      original_env: original_env
    } do
      Enum.each(original_env, fn {key, value} -> restore_env(key, value) end)

      assert {:ok, mosa_path} = MosaBin.resolve()
      assert File.regular?(mosa_path)
      bin_dir = Path.dirname(mosa_path)

      if env_unset?(original_env["MOSATEST_BIN_PATH"]) and
           match?({:ok, _}, MosaBin.resolve_tool_path(:mosatest, bin_dir)) do
        assert {:ok, mosatest_path} = MosaBin.resolve_mosatest()
        assert File.regular?(mosatest_path)
      end

      if env_unset?(original_env["MOSAC_BIN_PATH"]) and
           match?({:ok, _}, MosaBin.resolve_tool_path(:mosac, bin_dir)) do
        assert {:ok, mosac_path} = MosaBin.resolve_mosac()
        assert File.regular?(mosac_path)
      end
    end

    @tag :requires_mosatest
    test "元の環境設定で実環境の mosatest バイナリを解決できる", %{original_env: original_env} do
      Enum.each(original_env, fn {key, value} -> restore_env(key, value) end)

      assert {:ok, mosatest_path} = MosaBin.resolve_mosatest()
      assert File.regular?(mosatest_path)
    end
  end

  defp env_unset?(nil), do: true
  defp env_unset?(value) when is_binary(value), do: String.trim(value) == ""

  defp create_executable!(dir, name) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\nexit 0\n")
    File.chmod!(path, 0o755)
    path
  end

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, value), do: System.put_env(key, value)
end
