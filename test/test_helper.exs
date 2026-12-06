# mosa / mosatest / mosac バイナリが解決できない環境では対応する結合テストを自動除外する
excludes = ExUnit.configuration()[:exclude] || []

excludes =
  case MosaIde.MosaBin.resolve() do
    {:ok, _path} ->
      excludes

    {:error, _reason} ->
      IO.puts(
        :stderr,
        "情報: mosa バイナリが見つからないため :requires_mosa タグの結合テストをスキップします（MOSA_BIN_PATH で指定可能）。"
      )

      [:requires_mosa | excludes]
  end

excludes =
  case MosaIde.MosaBin.resolve_mosatest() do
    {:ok, _path} ->
      excludes

    {:error, _reason} ->
      IO.puts(
        :stderr,
        "情報: mosatest バイナリが見つからないため :requires_mosatest タグの結合テストをスキップします（MOSATEST_BIN_PATH / MOSA_BIN_PATH で指定可能）。"
      )

      [:requires_mosatest | excludes]
  end

check_mosac_toolchain = fn mosac_path ->
  try do
    case System.cmd(mosac_path, ["toolchain"], stderr_to_stdout: true) do
      {_output, 0} ->
        :ok

      {output, status} ->
        detail =
          output
          |> String.split(~r/\r?\n/, trim: true)
          |> Enum.take(4)
          |> Enum.join(" / ")

        reason =
          if detail == "" do
            "終了コード #{status}"
          else
            "終了コード #{status}: #{detail}"
          end

        {:error, reason}
    end
  rescue
    error ->
      {:error, Exception.message(error)}
  end
end

excludes =
  case MosaIde.MosaBin.resolve_mosac() do
    {:ok, mosac_path} ->
      case check_mosac_toolchain.(mosac_path) do
        :ok ->
          excludes

        {:error, reason} ->
          IO.puts(
            :stderr,
            "情報: `mosac toolchain` の検証に失敗したため :requires_mosac タグの結合テストをスキップします（#{reason}）。"
          )

          [:requires_mosac | excludes]
      end

    {:error, _reason} ->
      IO.puts(
        :stderr,
        "情報: mosac バイナリが見つからないため :requires_mosac タグの結合テストをスキップします（MOSAC_BIN_PATH / MOSA_BIN_PATH で指定可能）。"
      )

      [:requires_mosac | excludes]
  end

ExUnit.start(exclude: Enum.uniq(excludes))
