defmodule MosaIde.ProcessHelper do
  @moduledoc """
  `MosaIde.Session` や `MosaIde.TestRunner` などの外部 Mosa ツール実行モジュール間で
  共通利用する Port 制御・入力検証・一時作業ディレクトリ生成ヘルパーです。

  本モジュールはアプリケーション内部利用専用であり、外部向けの公開 API ではありません。
  """

  @supported_version_regex ~r/^mosa 0\.5\.\d+/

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
end
