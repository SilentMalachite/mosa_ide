defmodule MosaIde.ProcessHelperTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias MosaIde.ProcessHelper

  describe "supported_version?/1" do
    test "mosa 0.5.x 系のみ true を返し、境界ケースや非対応バージョンは false を返す" do
      assert ProcessHelper.supported_version?("mosa 0.5.0")
      assert ProcessHelper.supported_version?("mosa 0.5.2")
      assert ProcessHelper.supported_version?("mosa 0.5.12 (darwin-arm64)")

      refute ProcessHelper.supported_version?("mosa 0.4.9")
      refute ProcessHelper.supported_version?("mosa 0.6.0")
      refute ProcessHelper.supported_version?("mosa 0.50.0")
      refute ProcessHelper.supported_version?(" mosa 0.5.2")
      refute ProcessHelper.supported_version?("mosa 0.5.")
      refute ProcessHelper.supported_version?("")
    end
  end

  describe "create_temp_dir/1" do
    test "乱数トークン付き・0o700 の一意なディレクトリを排他作成できる" do
      assert {:ok, dir1} = ProcessHelper.create_temp_dir("mosa_helper_test")
      assert {:ok, dir2} = ProcessHelper.create_temp_dir("mosa_helper_test")

      on_exit(fn ->
        File.rm_rf!(dir1)
        File.rm_rf!(dir2)
      end)

      assert dir1 != dir2
      assert File.dir?(dir1)
      assert File.dir?(dir2)
      assert Path.basename(dir1) =~ ~r/^mosa_helper_test_[A-Za-z0-9_-]{16}$/
      assert {:ok, %File.Stat{mode: mode}} = File.stat(dir1)
      assert band(mode, 0o777) == 0o700
    end

    test "ディレクトリ作成に失敗した場合は {:error, {:work_dir_error, reason}} を返す" do
      assert {:error, {:work_dir_error, :enoent}} =
               ProcessHelper.create_temp_dir("nonexistent_parent_dir/mosa_helper_test")
    end
  end

  describe "入力検証ヘルパー" do
    test "validate_source_code/1 が有効な UTF-8 を許可し、不正 UTF-8 とヌルバイトを拒否する" do
      assert :ok == ProcessHelper.validate_source_code("")
      assert :ok == ProcessHelper.validate_source_code("挨拶(こんにちは).\n")
      assert {:error, :invalid_utf8} = ProcessHelper.validate_source_code(<<0xFF, 0xFE>>)
      assert {:error, :invalid_source} = ProcessHelper.validate_source_code("a(1).\0")
    end

    test "validate_owner/1 が nil と PID のみ許可する" do
      pid = self()
      assert {:ok, nil} == ProcessHelper.validate_owner(nil)
      assert {:ok, ^pid} = ProcessHelper.validate_owner(pid)
      assert {:error, :invalid_options} = ProcessHelper.validate_owner(:not_a_pid)
      assert {:error, :invalid_options} = ProcessHelper.validate_owner("pid")
    end

    test "validate_lang/1 が有効な文字列のみ許可し、ヌルバイト・不正 UTF-8・非文字列を拒否する" do
      assert {:ok, "ja_JP.UTF-8"} = ProcessHelper.validate_lang("ja_JP.UTF-8")
      assert {:ok, "C"} = ProcessHelper.validate_lang("C")
      assert {:error, :invalid_options} = ProcessHelper.validate_lang("ja_JP.UTF-8\0")
      assert {:error, :invalid_options} = ProcessHelper.validate_lang(<<0xFF, 0xFE>>)
      assert {:error, :invalid_options} = ProcessHelper.validate_lang(:ja_jp)
      assert {:error, :invalid_options} = ProcessHelper.validate_lang(nil)
    end

    test "fetch_pos_integer/3 が正の整数と既定値を返し、0 以下や非整数を拒否する" do
      assert {:ok, 500} = ProcessHelper.fetch_pos_integer([], :timeout, 500)
      assert {:ok, 1_000} = ProcessHelper.fetch_pos_integer([timeout: 1_000], :timeout, 500)

      assert {:error, :invalid_options} =
               ProcessHelper.fetch_pos_integer([timeout: 0], :timeout, 500)

      assert {:error, :invalid_options} =
               ProcessHelper.fetch_pos_integer([timeout: -1], :timeout, 500)

      assert {:error, :invalid_options} =
               ProcessHelper.fetch_pos_integer([timeout: nil], :timeout, 500)

      assert {:error, :invalid_options} =
               ProcessHelper.fetch_pos_integer([timeout: "10"], :timeout, 500)
    end
  end

  describe "Port 制御ヘルパー" do
    test "safe_open_port/2 が起動失敗や不正引数を {:error, {:spawn_failed, _}} へ正規化する" do
      assert {:error, {:spawn_failed, :enoent}} =
               ProcessHelper.safe_open_port("/nonexistent/mosa_helper_bin", [:binary])

      assert {:error, {:spawn_failed, _reason}} =
               ProcessHelper.safe_open_port("/bin/sh", [:binary, args: ["bad\0arg"]])
    end

    test "fetch_os_pid/1・force_stop_port/2・safe_close_port/1 が安全にプロセス停止と重複クローズ抑止を行う" do
      sh_bin = System.find_executable("sh")
      assert is_binary(sh_bin)

      assert {:ok, port} =
               ProcessHelper.safe_open_port(sh_bin, [
                 :binary,
                 :exit_status,
                 args: ["-c", "exec sleep 30"]
               ])

      os_pid = ProcessHelper.fetch_os_pid(port)
      assert is_integer(os_pid) and os_pid > 0
      assert os_process_alive?(os_pid)

      assert :ok == ProcessHelper.force_stop_port(port, os_pid)
      assert Port.info(port) == nil
      assert ProcessHelper.fetch_os_pid(port) == nil
      assert wait_until(fn -> not os_process_alive?(os_pid) end)

      # 閉じたポートや nil に対する再呼び出しでも例外を出さず :ok を返すこと
      assert :ok == ProcessHelper.force_stop_port(port, os_pid)
      assert :ok == ProcessHelper.safe_close_port(port)
      assert :ok == ProcessHelper.force_stop_port(nil, nil)
      assert :ok == ProcessHelper.safe_close_port(nil)
    end
  end

  defp os_process_alive?(os_pid) do
    case System.find_executable("kill") do
      nil ->
        false

      kill_bin ->
        {_out, status} =
          System.cmd(kill_bin, ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true)

        status == 0
    end
  end

  defp wait_until(fun, retries \\ 100)
  defp wait_until(_fun, 0), do: false

  defp wait_until(fun, retries) do
    if fun.() do
      true
    else
      receive do
      after
        20 -> wait_until(fun, retries - 1)
      end
    end
  end
end
