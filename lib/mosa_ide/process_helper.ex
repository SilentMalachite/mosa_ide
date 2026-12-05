defmodule MosaIde.ProcessHelper do
  @moduledoc """
  `MosaIde.Session`・`MosaIde.DebugSession`・`MosaIde.TestRunner`・`MosaIde.TraceParser` などの
  外部 Mosa ツール実行／解析モジュール間で共通利用する Port 制御・入力検証・
  一時作業ディレクトリ生成・起動検証ヘルパーです。

  本モジュールはアプリケーション内部利用専用であり、外部向けの公開 API ではありません。
  """

  require Logger

  alias MosaIde.MosaBin

  @supported_version_regex ~r/^mosa 0\.5\.\d+/
  @max_version_output_bytes 4_096
  @max_prompt_output_bytes 4_096
  @initial_prompt "?- "

  @doc """
  バージョン出力文字列が対応する Mosa バージョン（`mosa 0.5.x`）かを判定します。
  """
  @spec supported_version?(String.t()) :: boolean()
  def supported_version?(version) when is_binary(version) do
    Regex.match?(@supported_version_regex, version)
  end

  @doc """
  暗号学的乱数トークンを含む専用一時ディレクトリを排他作成し、パーミッションを `0o700` に設定します。
  """
  @spec create_temp_dir(String.t()) ::
          {:ok, String.t()} | {:error, {:work_dir_error, File.posix()}}
  def create_temp_dir(prefix) when is_binary(prefix) do
    token = :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)
    dir = Path.join(System.tmp_dir!(), "#{prefix}_#{token}")

    case File.mkdir(dir) do
      :ok ->
        _ = File.chmod(dir, 0o700)
        {:ok, dir}

      {:error, reason} ->
        {:error, {:work_dir_error, reason}}
    end
  end

  @doc """
  Prolog ソースコードが有効な UTF-8 であり、ヌルバイトを含まないことを検証します。
  """
  @spec validate_source_code(binary()) :: :ok | {:error, :invalid_utf8 | :invalid_source}
  def validate_source_code(source_code) when is_binary(source_code) do
    cond do
      not String.valid?(source_code) -> {:error, :invalid_utf8}
      String.contains?(source_code, <<0>>) -> {:error, :invalid_source}
      true -> :ok
    end
  end

  @doc """
  `:owner` オプションが `nil` または PID であることを検証します。
  """
  @spec validate_owner(term()) :: {:ok, pid() | nil} | {:error, :invalid_options}
  def validate_owner(nil), do: {:ok, nil}
  def validate_owner(pid) when is_pid(pid), do: {:ok, pid}
  def validate_owner(_invalid), do: {:error, :invalid_options}

  @doc """
  `:lang` オプションがヌルバイトを含まない有効な UTF-8 文字列であることを検証します。
  """
  @spec validate_lang(term()) :: {:ok, String.t()} | {:error, :invalid_options}
  def validate_lang(lang) when is_binary(lang) do
    if String.valid?(lang) and not String.contains?(lang, <<0>>) do
      {:ok, lang}
    else
      {:error, :invalid_options}
    end
  end

  def validate_lang(_invalid), do: {:error, :invalid_options}

  @doc """
  キーワードリストから正の整数オプションを取得・検証します。
  """
  @spec fetch_pos_integer(keyword(), atom(), pos_integer()) ::
          {:ok, pos_integer()} | {:error, :invalid_options}
  def fetch_pos_integer(opts, key, default) do
    case Keyword.get(opts, key, default) do
      val when is_integer(val) and val > 0 -> {:ok, val}
      _invalid -> {:error, :invalid_options}
    end
  end

  @doc """
  `Port.open/2` を安全に呼び出し、起動エラーを `{:error, {:spawn_failed, reason}}` へ正規化します。
  """
  @spec safe_open_port(String.t(), list()) :: {:ok, port()} | {:error, {:spawn_failed, term()}}
  def safe_open_port(executable, port_opts) when is_binary(executable) and is_list(port_opts) do
    {:ok, Port.open({:spawn_executable, executable}, port_opts)}
  rescue
    e in ArgumentError -> {:error, {:spawn_failed, e.message}}
    e in ErlangError -> {:error, {:spawn_failed, e.original}}
  end

  @doc """
  稼働中ポートに紐づく OS プロセス ID を取得します。取得できない場合は `nil` を返します。
  """
  @spec fetch_os_pid(port()) :: non_neg_integer() | nil
  def fetch_os_pid(port) when is_port(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> pid
      _ -> nil
    end
  end

  @doc """
  BEAM 管理下で生存中のポートに限り `SIGKILL` を送出してからポートを安全に閉じます。
  """
  @spec force_stop_port(port() | nil, non_neg_integer() | nil) :: :ok
  def force_stop_port(port, os_pid) do
    if is_port(port) and Port.info(port) != nil do
      if is_integer(os_pid) do
        case System.find_executable("kill") do
          nil ->
            :ok

          kill_bin ->
            System.cmd(kill_bin, ["-9", Integer.to_string(os_pid)], stderr_to_stdout: true)
            :ok
        end
      end

      safe_close_port(port)
    end

    :ok
  end

  @doc """
  ポートが開いている場合のみ例外を抑止して安全に閉じます。
  """
  @spec safe_close_port(port() | nil) :: :ok
  def safe_close_port(port) do
    if is_port(port) and Port.info(port) != nil do
      try do
        Port.close(port)
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc """
  不正な UTF-8 バイト列を置換文字（`U+FFFD`）へ置換し、有効な UTF-8 文字列へ正規化します。
  """
  @spec sanitize_utf8(binary()) :: String.t()
  def sanitize_utf8(binary) when is_binary(binary) do
    if String.valid?(binary) do
      binary
    else
      binary
      |> String.chunk(:valid)
      |> Enum.map_join(fn chunk ->
        if String.valid?(chunk), do: chunk, else: "\uFFFD"
      end)
    end
  end

  @doc """
  生バイナリの先頭が指定プレフィックスと一致するかを判定します（マルチバイト途中分割に対して安全）。
  """
  @spec binary_starts_with?(binary(), binary()) :: boolean()
  def binary_starts_with?(binary, prefix) when is_binary(binary) and is_binary(prefix) do
    bin_size = byte_size(binary)
    pre_size = byte_size(prefix)
    bin_size >= pre_size and binary_part(binary, 0, pre_size) == prefix
  end

  @doc """
  生バイナリの末尾が指定サフィックスと一致するかを判定します。
  """
  @spec binary_ends_with?(binary(), binary()) :: boolean()
  def binary_ends_with?(binary, suffix) when is_binary(binary) and is_binary(suffix) do
    bin_size = byte_size(binary)
    suf_size = byte_size(suffix)
    bin_size >= suf_size and binary_part(binary, bin_size - suf_size, suf_size) == suffix
  end

  @doc """
  `consult/1` の実行出力本文を解析し、`{:ok, output}` または `{:error, {:consult_failed, message}}` へ整形します。
  """
  @spec format_consult_reply(String.t()) ::
          {:ok, String.t()} | {:error, {:consult_failed, String.t()}}
  def format_consult_reply(body) when is_binary(body) do
    cond do
      body == "true." ->
        {:ok, ""}

      String.ends_with?(body, "\ntrue.") ->
        prefix_len = byte_size(body) - byte_size("\ntrue.")
        output = body |> binary_part(0, prefix_len) |> String.trim_trailing("\n")
        {:ok, output}

      String.ends_with?(body, "true.") ->
        prefix_len = byte_size(body) - byte_size("true.")
        {:ok, binary_part(body, 0, prefix_len)}

      body == "false." ->
        {:error, {:consult_failed, "コードの読み込みに失敗しました。"}}

      String.ends_with?(body, "\nfalse.") ->
        prefix_len = byte_size(body) - byte_size("\nfalse.")
        {:error, {:consult_failed, non_empty_consult_error(binary_part(body, 0, prefix_len))}}

      true ->
        {:error, {:consult_failed, non_empty_consult_error(body)}}
    end
  end

  @doc """
  稼働中のポートへ安全にコマンドを送信します。ポートが閉じている場合は `{:error, :not_running}` を返します。
  """
  @spec send_port_command(port() | nil, iodata()) :: :ok | {:error, :not_running}
  def send_port_command(port, payload) when is_port(port) do
    if Port.info(port) != nil do
      try do
        Port.command(port, payload)
        :ok
      rescue
        ArgumentError -> {:error, :not_running}
      end
    else
      {:error, :not_running}
    end
  end

  def send_port_command(_port, _payload), do: {:error, :not_running}

  @doc """
  オプション `:mosa_bin` または既定の解決経路（`MosaIde.MosaBin.resolve/0`）から `mosa` 実行ファイルを解決します。
  """
  @spec resolve_mosa_bin(keyword()) :: {:ok, String.t()} | {:error, term()}
  def resolve_mosa_bin(opts) when is_list(opts) do
    case Keyword.get(opts, :mosa_bin) do
      nil -> MosaBin.resolve()
      path when is_binary(path) -> MosaBin.resolve_path(path)
      _other -> {:error, :invalid_mosa_bin}
    end
  end

  @doc """
  セッション専用の作業ディレクトリを準備します。`:work_dir` 未指定時は一時ディレクトリを作成し、
  明示指定時は既存ディレクトリの存在のみ検証します（外部ディレクトリ保護フラグ `false`）。
  """
  @spec prepare_work_dir(keyword(), String.t()) ::
          {:ok, String.t(), boolean()} | {:error, term()}
  def prepare_work_dir(opts, prefix) when is_list(opts) and is_binary(prefix) do
    case Keyword.get(opts, :work_dir) do
      nil ->
        case create_temp_dir(prefix) do
          {:ok, dir} -> {:ok, dir, true}
          {:error, _reason} = error -> error
        end

      dir when is_binary(dir) and dir != "" ->
        expanded = Path.expand(dir)

        if File.dir?(expanded) do
          {:ok, expanded, false}
        else
          {:error, {:invalid_work_dir, expanded}}
        end

      _other ->
        {:error, :invalid_options}
    end
  end

  @doc """
  起動前に `mosa --version` を時間・出力サイズ制限付きで実行し、対応バージョン（`mosa 0.5.x`）を検証します。
  """
  @spec verify_mosa_version(String.t(), integer()) :: :ok | {:error, term()}
  def verify_mosa_version(mosa_bin, deadline)
      when is_binary(mosa_bin) and is_integer(deadline) do
    with {:ok, port} <-
           safe_open_port(mosa_bin, [
             :binary,
             :exit_status,
             :stderr_to_stdout,
             args: ["--version"]
           ]) do
      os_pid = fetch_os_pid(port)
      wait_version_output(port, os_pid, "", deadline)
    end
  end

  @doc """
  `MOSA_TRANSCRIPT=1`・`--heap-max`・作業ディレクトリ指定で `mosa` を起動し、初期プロンプト（`?- `）まで待機します。
  """
  @spec open_mosa_port(
          %{
            required(:mosa_bin) => String.t(),
            required(:lang) => String.t(),
            required(:heap_max_mib) => pos_integer(),
            required(:work_dir) => String.t()
          },
          integer()
        ) :: {:ok, port(), non_neg_integer() | nil} | {:error, term()}
  def open_mosa_port(
        %{
          mosa_bin: mosa_bin,
          lang: lang,
          heap_max_mib: heap_max_mib,
          work_dir: work_dir
        },
        deadline
      )
      when is_integer(deadline) do
    port_opts = [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      cd: String.to_charlist(work_dir),
      args: ["--heap-max", Integer.to_string(heap_max_mib)],
      env: [
        {~c"MOSA_TRANSCRIPT", ~c"1"},
        {~c"LANG", String.to_charlist(lang)}
      ]
    ]

    with {:ok, port} <- safe_open_port(mosa_bin, port_opts) do
      os_pid = fetch_os_pid(port)

      case wait_initial_prompt(port, "", deadline) do
        :ok ->
          {:ok, port, os_pid}

        {:error, reason} = error when reason in [:startup_timeout, :startup_output_overflow] ->
          force_stop_port(port, os_pid)
          error

        {:error, _reason} = error ->
          safe_close_port(port)
          error
      end
    end
  end

  @doc """
  セッション停止時や終了競合時に呼び出し元を巻き込まないための `GenServer.call/3` ラッパーです。
  想定外の終了理由のみ警告ログへ記録します。
  """
  @spec safe_call(GenServer.server(), term(), term(), String.t()) :: term()
  def safe_call(server, request, fallback, module_label) when is_binary(module_label) do
    try do
      GenServer.call(server, request, :infinity)
    catch
      :exit, reason ->
        maybe_log_unexpected_exit(module_label, request, reason)
        fallback
    end
  end

  defp non_empty_consult_error(text) do
    case String.trim(text) do
      "" -> "コードの読み込みに失敗しました。"
      message -> message
    end
  end

  defp wait_version_output(port, os_pid, buffer, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, chunk}} ->
        new_buffer = buffer <> chunk

        if byte_size(new_buffer) > @max_version_output_bytes do
          force_stop_port(port, os_pid)
          {:error, {:unsupported_version, :output_too_large}}
        else
          wait_version_output(port, os_pid, new_buffer, deadline)
        end

      {^port, {:exit_status, 0}} ->
        safe_close_port(port)
        trimmed = buffer |> sanitize_utf8() |> String.trim()

        if supported_version?(trimmed) do
          :ok
        else
          {:error, {:unsupported_version, trimmed}}
        end

      {^port, {:exit_status, status}} ->
        safe_close_port(port)
        {:error, {:unsupported_version, {status, buffer |> sanitize_utf8() |> String.trim()}}}
    after
      remaining ->
        force_stop_port(port, os_pid)
        {:error, :version_check_timeout}
    end
  end

  defp wait_initial_prompt(port, buffer, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, chunk}} ->
        new_buffer = buffer <> chunk

        cond do
          binary_ends_with?(new_buffer, @initial_prompt) ->
            :ok

          byte_size(new_buffer) > @max_prompt_output_bytes ->
            {:error, :startup_output_overflow}

          true ->
            wait_initial_prompt(port, new_buffer, deadline)
        end

      {^port, {:exit_status, status}} ->
        {:error, {:startup_exited, status}}
    after
      remaining ->
        {:error, :startup_timeout}
    end
  end

  defp maybe_log_unexpected_exit(module_label, request, {inner_reason, {GenServer, :call, _args}}) do
    if not expected_stop_reason?(inner_reason) do
      Logger.warning(
        "#{module_label} call #{inspect(request_tag(request))} exited unexpectedly: #{inspect(inner_reason)}"
      )
    end
  end

  defp maybe_log_unexpected_exit(module_label, request, reason) do
    if not expected_stop_reason?(reason) do
      Logger.warning(
        "#{module_label} call #{inspect(request_tag(request))} exited unexpectedly: #{inspect(reason)}"
      )
    end
  end

  defp request_tag(request) when is_tuple(request) and tuple_size(request) > 0,
    do: elem(request, 0)

  defp request_tag(request), do: request

  defp expected_stop_reason?(reason)
       when reason in [
              :noproc,
              :normal,
              :shutdown,
              :startup_timeout,
              :version_check_timeout,
              :startup_output_overflow
            ],
       do: true

  defp expected_stop_reason?({:shutdown, _}), do: true

  defp expected_stop_reason?({tag, _})
       when tag in [:unsupported_version, :startup_exited, :spawn_failed, :restart_failed],
       do: true

  defp expected_stop_reason?(_other), do: false
end
