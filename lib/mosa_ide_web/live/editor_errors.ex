defmodule MosaIdeWeb.EditorErrors do
  @moduledoc """
  エディタの実行・セッション・テスト・デバッグ・ビルドのエラーを表示用に整形します。
  """

  alias MosaIdeWeb.EditorComponents

  @spec execution(term()) :: String.t()
  def execution({:consult_failed, message}),
    do: "コードの読み込みエラー:\n#{message}"

  def execution(:empty_query),
    do: "クエリを入力してください（例: X = hello.）。"

  def execution(:unterminated_quote),
    do: "クエリ内の引用符（' または \"）が閉じられていません。"

  def execution(:unterminated_comment),
    do: "クエリ内のブロックコメント（/* ... */）が閉じられていません。"

  def execution(:newline_in_quote),
    do: "クォート文字列内に改行を含めることはできません。"

  def execution(:multiple_goals),
    do: "1 回の実行につき 1 つのクエリ（ゴール）のみ指定できます。"

  def execution(:invalid_utf8),
    do: "無効な UTF-8 文字列が含まれています。"

  def execution(:invalid_query),
    do: "クエリに利用できない制御文字が含まれています。"

  def execution(:invalid_source),
    do: "ソースコードに利用できない制御文字が含まれています。"

  def execution({:write_failed, reason}),
    do: "一時ファイルの書き出しに失敗しました: #{inspect(reason)}"

  def execution(:timeout),
    do: "クエリの実行がタイムアウトしたため、セッションを再起動しました。"

  def execution(:output_overflow),
    do: "出力サイズが上限を超過したため中断しました。"

  def execution(:busy),
    do: "セッションが他の処理を実行中です。"

  def execution(:reset),
    do: "実行が中断され、セッションがリセットされました。"

  def execution(:not_running),
    do: "Mosa セッションが停止しています。「停止 / リセット」を押して再起動してください。"

  def execution({:process_exited, status}),
    do: "Mosa プロセスが異常終了しました（終了コード: #{status}）。セッションを自動復旧しました。"

  def execution(other),
    do: "実行エラーが発生しました: #{inspect(other)}"

  @spec session(term()) :: String.t()
  def session(:not_found),
    do: "mosa バイナリが見つかりません。環境変数 MOSA_BIN_PATH または PATH を確認してください。"

  def session({:not_found, path}),
    do: "mosa バイナリが見つかりません: #{path}"

  def session({:not_executable, path}),
    do: "mosa バイナリに実行権限がありません: #{path}"

  def session({:unsupported_version, version}),
    do: "非対応の mosa バージョンです（#{inspect(version)}）。"

  def session(:startup_timeout),
    do: "mosa の起動がタイムアウトしました。"

  def session(:version_check_timeout),
    do: "mosa のバージョン確認がタイムアウトしました。"

  def session({:work_dir_error, reason}),
    do: "セッション用一時ディレクトリの作成に失敗しました: #{inspect(reason)}"

  def session({:invalid_work_dir, path}),
    do: "セッションの作業ディレクトリが見つかりません: #{path}"

  def session({:spawn_failed, reason}),
    do: "mosa プロセスの起動に失敗しました: #{inspect(reason)}"

  def session({:startup_exited, status}),
    do: "mosa が起動途中で終了しました（終了コード: #{status}）。"

  def session(:startup_output_overflow),
    do: "mosa の起動出力サイズが上限を超過したため中断しました。"

  def session({:restart_failed, reason}) do
    detail = reason |> session() |> String.trim_trailing("。")
    "Mosa セッションの再起動に失敗しました（#{detail}）。"
  end

  def session(:killed),
    do: "Mosa セッションが強制終了されました。「停止 / リセット」を押して再起動してください。"

  def session(other),
    do: "Mosa セッションが停止しました（#{inspect(other)}）。「停止 / リセット」を押して再起動してください。"

  @spec test(term()) :: String.t()
  def test(:not_found),
    do: "mosatest バイナリが見つかりません。環境変数 MOSATEST_BIN_PATH または MOSA_BIN_PATH、あるいは PATH を確認してください。"

  def test({:not_found, path}),
    do: "mosatest バイナリが見つかりません: #{path}"

  def test({:not_executable, path}),
    do: "mosatest バイナリに実行権限がありません: #{path}"

  def test({:unsupported_version, version}),
    do: "非対応の mosatest バージョンです（#{inspect(version)}）。"

  def test(:version_check_timeout),
    do: "mosatest のバージョン確認がタイムアウトしました。"

  def test(:timeout),
    do: "テストの実行がタイムアウトしたため中断しました。"

  def test(:output_overflow),
    do: "テスト出力サイズが上限を超過したため中断しました。"

  def test(:invalid_utf8),
    do: "無効な UTF-8 文字列が含まれています。"

  def test(:invalid_source),
    do: "ソースコードに利用できない制御文字が含まれています。"

  def test({:write_failed, reason}),
    do: "テスト用一時ファイルの書き出しに失敗しました: #{inspect(reason)}"

  def test({:work_dir_error, reason}),
    do: "テスト用一時ディレクトリの作成に失敗しました: #{inspect(reason)}"

  def test({:spawn_failed, reason}),
    do: "mosatest プロセスの起動に失敗しました: #{inspect(reason)}"

  def test(:cancelled),
    do: "テストの実行を中断しました。"

  def test(other),
    do: "テストの実行エラーが発生しました: #{inspect(other)}"

  @spec debug(term()) :: String.t()
  def debug(:empty_query),
    do: "デバッグするクエリを入力してください（例: grandparent(alice, Who).）。"

  def debug(:invalid_command),
    do: "不正なデバッグコマンドを受信しました。"

  def debug({:invalid_command, _cmd, :paused}),
    do: "一時停止中に利用できないデバッグコマンドです。"

  def debug({:invalid_command, _cmd, :awaiting_choice}),
    do: "選択点待機中に利用できないデバッグコマンドです。"

  def debug({:invalid_state, _phase}),
    do: "現在はデバッグ操作を実行できない状態です。まず「ステップデバッグ開始」を押してください。"

  def debug(:busy),
    do: "現在デバッグ処理を実行中です。完了を待つか「停止 / リセット」を押してください。"

  def debug(:not_running),
    do: "デバッグセッションが停止しています。再度「ステップデバッグ開始」または「停止 / リセット」を押してください。"

  def debug(:timeout),
    do: "デバッグ処理がタイムアウトしたため、デバッグセッションを再起動しました。"

  def debug(:reset),
    do: "デバッグが中断され、セッションがリセットされました。"

  def debug({:process_exited, status}),
    do: "Mosa デバッグプロセスが異常終了しました（終了コード: #{status}）。"

  def debug(reason), do: execution(reason)

  @spec build(term()) :: String.t()
  def build(:not_found),
    do: "mosac バイナリが見つかりません。環境変数 MOSAC_BIN_PATH または MOSA_BIN_PATH、あるいは PATH を確認してください。"

  def build({:not_found, path}),
    do: "mosac バイナリが見つかりません: #{path}"

  def build({:not_executable, path}),
    do: "mosac バイナリに実行権限がありません: #{path}"

  def build({:unsupported_version, version}),
    do: "非対応の mosac バージョンです（#{inspect(version)}）。"

  def build(:version_check_timeout),
    do: "mosac のバージョン確認がタイムアウトしました。"

  def build(:timeout),
    do: "ビルドがタイムアウトしたため中断しました。"

  def build(:output_overflow),
    do: "ビルド出力サイズが上限を超過したため中断しました。"

  def build(:invalid_utf8),
    do: "無効な UTF-8 文字列が含まれています。"

  def build(:invalid_source),
    do: "ソースコードに利用できない制御文字が含まれています。"

  def build(:invalid_output_name),
    do: "出力ファイル名（-o）が不正です。1〜64文字の英数字・日本語（2文字目以降は . _ - 可）を指定してください。"

  def build({:artifact_too_large, size, limit}),
    do:
      "生成された実行ファイルのサイズが上限を超えています（#{EditorComponents.format_byte_size(size)} / 上限 #{EditorComponents.format_byte_size(limit)}）。"

  def build(:artifact_missing),
    do: "ビルドは終了しましたが、生成された実行ファイルを確認できませんでした。"

  def build({:artifact_callback_failed, :store_full}),
    do: "ビルド成果物ストアの容量または件数上限に達しているため保管できませんでした。"

  def build({:artifact_callback_failed, :not_running}),
    do: "ビルド成果物ストアが停止しているため保管できませんでした。"

  def build({:artifact_callback_failed, reason}),
    do: "ビルド成果物の保管中にエラーが発生しました: #{inspect(reason)}"

  def build({:write_failed, reason}),
    do: "ビルド用一時ファイルの書き出しに失敗しました: #{inspect(reason)}"

  def build({:work_dir_error, reason}),
    do: "ビルド用一時ディレクトリの作成に失敗しました: #{inspect(reason)}"

  def build({:spawn_failed, reason}),
    do: "mosac プロセスの起動に失敗しました: #{inspect(reason)}"

  def build(:cancelled),
    do: "ビルドの実行を中断しました。"

  def build(other),
    do: "ビルドの実行エラーが発生しました: #{inspect(other)}"
end
