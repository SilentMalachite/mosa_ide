defmodule MosaIde.MosaBinTest do
  # 環境変数 MOSA_BIN_PATH と PATH を書き換えるため非同期実行を無効化する
  use ExUnit.Case, async: false

  alias MosaIde.MosaBin

  setup do
    original_mosa_bin_path = System.get_env("MOSA_BIN_PATH")
    original_path = System.get_env("PATH")

    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "mosa_bin_test_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)
    System.delete_env("MOSA_BIN_PATH")

    on_exit(fn ->
      restore_env("MOSA_BIN_PATH", original_mosa_bin_path)
      restore_env("PATH", original_path)
      File.rm_rf!(tmp_dir)
    end)

    {:ok, tmp_dir: tmp_dir}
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

  defp create_executable!(dir, name) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\nexit 0\n")
    File.chmod!(path, 0o755)
    path
  end

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, value), do: System.put_env(key, value)
end
