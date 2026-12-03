defmodule MosaIde.MosaBin do
  @moduledoc """
  ローカル環境に配置された `mosa` 実行ファイルのパスを解決するモジュールです。

  環境変数 `MOSA_BIN_PATH` を最優先で参照し、未設定または空文字の場合は
  システムの `PATH` から `mosa` 実行ファイルを探索します。
  """

  import Bitwise

  @type resolve_error ::
          :not_found
          | {:not_found, String.t()}
          | {:not_executable, String.t()}

  @doc """
  `mosa` 実行ファイルのパスを解決して返します。

  ## 解決順序
  1. 環境変数 `MOSA_BIN_PATH` が設定されており空白以外の文字を含む場合、
     そのパス（ディレクトリが指定された場合は配下の `mosa`）を正規化して実行可能性を確認します。
  2. 環境変数が未設定または空文字の場合、`System.find_executable("mosa")` で `PATH` 上を探索します。
  """
  @spec resolve() :: {:ok, String.t()} | {:error, resolve_error()}
  def resolve do
    case fetch_env_path() do
      {:ok, env_path} ->
        resolve_from_env(env_path)

      :unset ->
        resolve_from_system_path()
    end
  end

  @doc """
  `mosa` 実行ファイルのパスを解決して文字列で返します。

  解決に失敗した場合は原因を含む `RuntimeError` を送出します。
  """
  @spec resolve!() :: String.t()
  def resolve! do
    case resolve() do
      {:ok, path} ->
        path

      {:error, :not_found} ->
        raise RuntimeError,
          message: "mosa バイナリが見つかりません。環境変数 MOSA_BIN_PATH を設定するか、PATH に mosa を追加してください。"

      {:error, {:not_found, path}} ->
        raise RuntimeError,
          message: "環境変数 MOSA_BIN_PATH で指定されたパスに mosa バイナリが見つかりません: #{path}"

      {:error, {:not_executable, path}} ->
        raise RuntimeError,
          message: "環境変数 MOSA_BIN_PATH で指定されたファイルに実行権限がありません: #{path}"
    end
  end

  @doc """
  指定されたパスを正規化し、`mosa` 実行ファイルとしての有効性を検証します。

  `path` には実行ファイルのフルパス、または配下に `mosa` を含むディレクトリパスを
  指定できます。空白のみの文字列が渡された場合は `{:error, :not_found}` を返します。
  """
  @spec resolve_path(String.t()) :: {:ok, String.t()} | {:error, resolve_error()}
  def resolve_path(path) when is_binary(path) do
    trimmed = String.trim(path)

    if trimmed == "" do
      {:error, :not_found}
    else
      expanded = Path.expand(trimmed)

      candidate =
        if File.dir?(expanded) do
          Path.join(expanded, "mosa")
        else
          expanded
        end

      validate_executable(Path.expand(candidate))
    end
  end

  # 環境変数 MOSA_BIN_PATH を取得し、前後空白を除いて有効な指定があるかを判定する
  defp fetch_env_path do
    case System.get_env("MOSA_BIN_PATH") do
      nil ->
        :unset

      value ->
        trimmed = String.trim(value)
        if trimmed == "", do: :unset, else: {:ok, trimmed}
    end
  end

  # 環境変数で指定されたパスを resolve_path/1 に委譲して正規化・検証する
  defp resolve_from_env(env_path), do: resolve_path(env_path)

  # PATH 環境変数から mosa 実行ファイルを探索する
  defp resolve_from_system_path do
    case System.find_executable("mosa") do
      nil -> {:error, :not_found}
      path -> {:ok, path}
    end
  end

  # 通常ファイルとしての存在と実行権限ビット（0o111）を検証する
  defp validate_executable(path) do
    cond do
      not File.regular?(path) ->
        {:error, {:not_found, path}}

      executable_file?(path) ->
        {:ok, path}

      true ->
        {:error, {:not_executable, path}}
    end
  end

  defp executable_file?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{mode: mode}} -> band(mode, 0o111) != 0
      {:error, _reason} -> false
    end
  end
end
