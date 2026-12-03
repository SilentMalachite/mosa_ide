# mosa バイナリが解決できない環境では :requires_mosa タグ付きの結合テストを自動除外する
case MosaIde.MosaBin.resolve() do
  {:ok, _path} ->
    ExUnit.start()

  {:error, _reason} ->
    IO.puts(
      :stderr,
      "情報: mosa バイナリが見つからないため :requires_mosa タグの結合テストをスキップします（MOSA_BIN_PATH で指定可能）。"
    )

    existing_excludes = ExUnit.configuration()[:exclude] || []
    ExUnit.start(exclude: Enum.uniq([:requires_mosa | existing_excludes]))
end
