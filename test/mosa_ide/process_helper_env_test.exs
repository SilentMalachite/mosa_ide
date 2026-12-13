defmodule MosaIde.ProcessHelperEnvTest do
  # MOSA_LIB は VM 全体で共有される。
  use ExUnit.Case, async: false

  alias MosaIde.{CompletionLoader, ProcessHelper}

  @moduletag :tmp_dir

  setup do
    original = System.get_env("MOSA_LIB")

    on_exit(fn ->
      if original, do: System.put_env("MOSA_LIB", original), else: System.delete_env("MOSA_LIB")
    end)
  end

  test "作業ディレクトリが変わっても補完と子プロセスが同じ相対 MOSA_LIB を参照する", %{
    tmp_dir: tmp_dir
  } do
    File.mkdir_p!(Path.join(tmp_dir, "target/custom lib"))
    File.mkdir_p!(Path.join(tmp_dir, "target/nested"))
    File.ln_s!("target/nested", Path.join(tmp_dir, "link"))
    relative = Path.join(Path.relative_to_cwd(tmp_dir), "link/../custom lib")
    assert Path.type(relative) == :relative
    System.put_env("MOSA_LIB", relative)

    assert %{library_dirs: [resolved]} = CompletionLoader.discover_library_dirs(mosa_bin: :none)
    assert child_env(tmp_dir) == "#{resolved}|C"
    assert System.get_env("MOSA_LIB") == relative
  end

  test "絶対パス、空文字、未設定と子プロセスの明示指定を維持する", %{tmp_dir: tmp_dir} do
    System.put_env("MOSA_LIB", tmp_dir)
    assert child_env(tmp_dir) == "#{tmp_dir}|C"

    System.put_env("MOSA_LIB", "")
    assert child_env(tmp_dir) == "|C"

    System.delete_env("MOSA_LIB")
    assert child_env(tmp_dir) == "unset|C"

    System.put_env("MOSA_LIB", ".")
    assert child_env(tmp_dir, [{~c"MOSA_LIB", ~c"local"}]) == "local|C"
  end

  defp child_env(work_dir, env \\ []) do
    assert {:ok, port} =
             ProcessHelper.safe_open_port("/bin/sh", [
               :binary,
               :exit_status,
               cd: String.to_charlist(work_dir),
               args: ["-c", ~S(printf '%s|%s' "${MOSA_LIB-unset}" "$LANG")],
               env: [{~c"LANG", ~c"C"} | env]
             ])

    assert_receive {^port, {:data, output}}, 2_000
    assert_receive {^port, {:exit_status, 0}}, 2_000
    output
  end
end
