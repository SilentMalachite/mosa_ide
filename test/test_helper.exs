# mosa / mosatest バイナリが解決できない環境では対応する結合テストを自動除外する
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

ExUnit.start(exclude: Enum.uniq(excludes))
