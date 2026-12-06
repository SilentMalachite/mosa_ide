defmodule MosaIde.MosaBin do
  @moduledoc """
  ローカル環境に配置された Mosa ツール群（`mosa` / `mosatest` / `mosac`）の
  実行ファイルパスを解決するモジュールです。

  - `mosa`: 環境変数 `MOSA_BIN_PATH` を最優先で参照し、未設定または空文字の場合は
    システムの `PATH` から探索します。
  - `mosatest` / `mosac`: 専用環境変数（`MOSATEST_BIN_PATH` / `MOSAC_BIN_PATH`）を
    最優先で参照し、未設定または空文字の場合は `MOSA_BIN_PATH` と同一ディレクトリの
    兄弟実行ファイル（シンボリックリンクの場合はリンク先ディレクトリも参照）、
    さらに未設定の場合はシステムの `PATH` から探索します。
  - 取得されたパスはいずれも `Path.expand/1` により絶対パスへ正規化されます。
  """

  import Bitwise

  @max_symlink_depth 32

  @type tool :: :mosa | :mosatest | :mosac

  @type resolve_error ::
          :not_found
          | {:not_found, String.t()}
          | {:not_executable, String.t()}

  @supported_tools [:mosa, :mosatest, :mosac]

  @tool_specs %{
    mosa: %{bin_name: "mosa", env_var: "MOSA_BIN_PATH"},
    mosatest: %{bin_name: "mosatest", env_var: "MOSATEST_BIN_PATH"},
    mosac: %{bin_name: "mosac", env_var: "MOSAC_BIN_PATH"}
  }

  @doc """
  `mosa` 実行ファイルのパスを解決して返します。

  ## 解決順序
  1. 環境変数 `MOSA_BIN_PATH` が設定されており空白以外の文字を含む場合、
     そのパス（ディレクトリが指定された場合は配下の `mosa`）を正規化して実行可能性を確認します。
  2. 環境変数が未設定または空文字の場合、`System.find_executable("mosa")` で `PATH` 上を探索し絶対パスへ正規化します。
  """
  @spec resolve() :: {:ok, String.t()} | {:error, resolve_error()}
  def resolve, do: resolve_tool(:mosa)

  @doc """
  `mosa` 実行ファイルのパスを解決して文字列で返します。

  解決に失敗した場合は原因を含む `RuntimeError` を送出します。
  """
  @spec resolve!() :: String.t()
  def resolve!, do: resolve_tool!(:mosa)

  @doc """
  指定されたパスを正規化し、`mosa` 実行ファイルとしての有効性を検証します。

  `path` には実行ファイルのフルパス、または配下に `mosa` を含むディレクトリパスを
  指定できます。空白のみの文字列が渡された場合は `{:error, :not_found}` を返します。
  """
  @spec resolve_path(String.t()) :: {:ok, String.t()} | {:error, resolve_error()}
  def resolve_path(path) when is_binary(path), do: resolve_tool_path(:mosa, path)

  @doc """
  `mosatest` 実行ファイルのパスを解決して返します。

  詳細は `resolve_tool/1` を参照してください。
  """
  @spec resolve_mosatest() :: {:ok, String.t()} | {:error, resolve_error()}
  def resolve_mosatest, do: resolve_tool(:mosatest)

  @doc """
  `mosatest` 実行ファイルのパスを解決して文字列で返します。

  解決に失敗した場合は原因を含む `RuntimeError` を送出します。
  """
  @spec resolve_mosatest!() :: String.t()
  def resolve_mosatest!, do: resolve_tool!(:mosatest)

  @doc """
  `mosac` 実行ファイルのパスを解決して返します。

  詳細は `resolve_tool/1` を参照してください。
  """
  @spec resolve_mosac() :: {:ok, String.t()} | {:error, resolve_error()}
  def resolve_mosac, do: resolve_tool(:mosac)

  @doc """
  `mosac` 実行ファイルのパスを解決して文字列で返します。

  解決に失敗した場合は原因を含む `RuntimeError` を送出します。
  """
  @spec resolve_mosac!() :: String.t()
  def resolve_mosac!, do: resolve_tool!(:mosac)

  @doc """
  指定された Mosa ツール（`:mosa` / `:mosatest` / `:mosac`）の実行ファイルパスを解決して返します。

  ## 解決順序
  - `:mosa`:
    1. `MOSA_BIN_PATH`（ファイル直接パスまたは配下に `mosa` を含むディレクトリ）
    2. `System.find_executable("mosa")`（絶対パスへ正規化）
  - `:mosatest` / `:mosac`:
    1. 専用環境変数（`MOSATEST_BIN_PATH` / `MOSAC_BIN_PATH`）。
       設定されている場合は失敗時でも他へフォールバックしません。
    2. `MOSA_BIN_PATH` が設定されている場合、そのディレクトリ（または実行ファイルの親ディレクトリ、
       シンボリックリンクが指す実体の親ディレクトリ）配下の同名ファイル。
    3. `System.find_executable("mosatest" | "mosac")`（絶対パスへ正規化）
  """
  @spec resolve_tool(tool()) :: {:ok, String.t()} | {:error, resolve_error()}
  def resolve_tool(tool) when tool in @supported_tools do
    case resolve_tool_with_source(tool) do
      {:ok, path} -> {:ok, path}
      {:error, _source, reason} -> {:error, reason}
    end
  end

  @doc """
  指定された Mosa ツール（`:mosa` / `:mosatest` / `:mosac`）の実行ファイルパスを解決して文字列で返します。

  解決に失敗した場合は、実際に原因となった環境変数名または探索元の情報を含む `RuntimeError` を送出します。
  """
  @spec resolve_tool!(tool()) :: String.t()
  def resolve_tool!(tool) when tool in @supported_tools do
    case resolve_tool_with_source(tool) do
      {:ok, path} ->
        path

      {:error, source, reason} ->
        raise RuntimeError, message: format_resolve_error(tool, source, reason)
    end
  end

  @doc """
  指定されたパスを正規化し、指定ツールの実行ファイルとしての有効性を検証します。

  `path` には実行ファイルのフルパス、または配下にツールを含むディレクトリパスを指定できます。
  空白のみの文字列が渡された場合は `{:error, :not_found}` を返します。
  """
  @spec resolve_tool_path(tool(), String.t()) :: {:ok, String.t()} | {:error, resolve_error()}
  def resolve_tool_path(tool, path) when tool in @supported_tools and is_binary(path) do
    %{bin_name: bin_name} = Map.fetch!(@tool_specs, tool)
    trimmed = String.trim(path)

    if trimmed == "" do
      {:error, :not_found}
    else
      must_be_dir? = trailing_slash?(trimmed)

      case normalize_env_path(trimmed) do
        {:ok, expanded} ->
          cond do
            File.dir?(expanded) ->
              expanded |> Path.join(bin_name) |> Path.expand() |> validate_executable()

            must_be_dir? ->
              {:error, {:not_found, expanded <> "/"}}

            true ->
              validate_executable(expanded)
          end

        {:error, missing_path} ->
          {:error, {:not_found, missing_path}}
      end
    end
  end

  defp resolve_tool_with_source(:mosa) do
    case fetch_env_path("MOSA_BIN_PATH") do
      {:ok, env_path} ->
        case resolve_tool_path(:mosa, env_path) do
          {:ok, path} -> {:ok, path}
          {:error, reason} -> {:error, "MOSA_BIN_PATH", reason}
        end

      :unset ->
        case resolve_from_system_path("mosa") do
          {:ok, path} -> {:ok, path}
          {:error, reason} -> {:error, :path, reason}
        end
    end
  end

  defp resolve_tool_with_source(tool) when tool in @supported_tools do
    %{bin_name: bin_name, env_var: env_var} = Map.fetch!(@tool_specs, tool)

    case fetch_env_path(env_var) do
      {:ok, env_path} ->
        case resolve_tool_path(tool, env_path) do
          {:ok, path} -> {:ok, path}
          {:error, reason} -> {:error, env_var, reason}
        end

      :unset ->
        case fetch_env_path("MOSA_BIN_PATH") do
          {:ok, mosa_env_path} ->
            resolve_sibling_from_mosa_env(bin_name, mosa_env_path)

          :unset ->
            case resolve_from_system_path(bin_name) do
              {:ok, path} -> {:ok, path}
              {:error, reason} -> {:error, :path, reason}
            end
        end
    end
  end

  # 環境変数を取得し、前後空白を除いて有効な指定があるかを判定する
  defp fetch_env_path(env_var) do
    case System.get_env(env_var) do
      nil ->
        :unset

      value ->
        trimmed = String.trim(value)
        if trimmed == "", do: :unset, else: {:ok, trimmed}
    end
  end

  # MOSA_BIN_PATH（ディレクトリまたは実行ファイル／シンボリックリンク）から兄弟ツールを検証する
  defp resolve_sibling_from_mosa_env(bin_name, mosa_env_path) do
    must_be_dir? = trailing_slash?(mosa_env_path)

    case normalize_env_path(mosa_env_path) do
      {:ok, expanded} ->
        cond do
          File.dir?(expanded) ->
            candidate = expanded |> Path.join(bin_name) |> Path.expand()

            case validate_executable(candidate) do
              {:ok, path} -> {:ok, path}
              {:error, reason} -> {:error, "MOSA_BIN_PATH", reason}
            end

          must_be_dir? ->
            {:error, :mosa_env_missing, {:not_found, expanded <> "/"}}

          File.regular?(expanded) ->
            resolve_sibling_near_file(expanded, bin_name)

          true ->
            # MOSA_BIN_PATH 自体が存在しない（または壊れた・循環リンク）場合は親ディレクトリを誤探索しない
            {:error, :mosa_env_missing, {:not_found, expanded}}
        end

      {:error, missing_path} ->
        {:error, :mosa_env_missing, {:not_found, missing_path}}
    end
  end

  defp resolve_sibling_near_file(file_path, bin_name) do
    direct_candidate = file_path |> Path.dirname() |> Path.join(bin_name) |> Path.expand()

    case validate_executable(direct_candidate) do
      {:ok, path} ->
        {:ok, path}

      {:error, {:not_executable, _path} = reason} ->
        {:error, "MOSA_BIN_PATH", reason}

      {:error, {:not_found, _path}} ->
        resolve_sibling_via_symlink(file_path, bin_name, direct_candidate)
    end
  end

  defp resolve_sibling_via_symlink(file_path, bin_name, direct_candidate) do
    case resolve_real_path(file_path) do
      {:ok, real_path} when real_path != file_path ->
        real_candidate = real_path |> Path.dirname() |> Path.join(bin_name) |> Path.expand()

        case validate_executable(real_candidate) do
          {:ok, path} ->
            {:ok, path}

          {:error, {:not_executable, _path} = reason} ->
            {:error, "MOSA_BIN_PATH", reason}

          {:error, {:not_found, _path}} ->
            {:error, "MOSA_BIN_PATH", {:not_found, direct_candidate}}
        end

      _other ->
        {:error, "MOSA_BIN_PATH", {:not_found, direct_candidate}}
    end
  end

  # 途中に "." / ".." を含む場合は親ディレクトリのシンボリックリンクを解決してから末尾要素を結合し、
  # 解決失敗時は字句畳み込み（Path.expand）による誤フォールバックを行わない
  defp normalize_env_path(path) do
    abs_path = to_uncollapsed_absname(path)

    if contains_dot_segment?(abs_path) do
      resolve_lexical_path(abs_path)
    else
      {:ok, Path.expand(path)}
    end
  end

  defp resolve_lexical_path(abs_path) do
    case Path.split(abs_path) do
      [root | segments] when segments != [] ->
        case List.last(segments) do
          last when last in [".", ".."] ->
            case resolve_path_segments(root, segments, 0) do
              {:ok, real_path} -> {:ok, real_path}
              :error -> {:error, abs_path}
            end

          leaf ->
            parent_segments = Enum.slice(segments, 0..-2//1)

            case resolve_path_segments(root, parent_segments, 0) do
              {:ok, real_parent} ->
                if File.dir?(real_parent) do
                  {:ok, Path.join(real_parent, leaf)}
                else
                  {:error, abs_path}
                end

              :error ->
                {:error, abs_path}
            end
        end

      _other ->
        {:error, abs_path}
    end
  end

  defp trailing_slash?(path) do
    String.ends_with?(path, "/") and path != "/"
  end

  defp contains_dot_segment?(path) do
    path
    |> Path.split()
    |> Enum.any?(&(&1 in [".", ".."]))
  end

  # 先頭の "~" のみホームディレクトリへ展開し、途中の ".." を畳み込まず絶対パス化する
  defp to_uncollapsed_absname("~" <> rest = path)
       when rest == "" or binary_part(rest, 0, 1) == "/" do
    case System.user_home() do
      nil -> Path.absname(path)
      home -> Path.absname(home <> rest)
    end
  end

  defp to_uncollapsed_absname(path) do
    Path.absname(path)
  end

  @doc """
  POSIX の `realpath` 相当として、ルートから中間ディレクトリを含めて段階的に
  シンボリックリンクを解決した絶対パスを返します。

  空文字・空白のみ・不正な UTF-8・ヌルバイトを含むパス、存在しないパス、
  または循環シンボリックリンク（深度上限超過）の場合は `:error` を返します。
  """
  @spec resolve_real_path(term()) :: {:ok, String.t()} | :error
  def resolve_real_path(path) when is_binary(path) do
    if valid_real_path_input?(path) do
      case Path.split(to_uncollapsed_absname(path)) do
        [root | segments] -> resolve_path_segments(root, segments, 0)
        [] -> :error
      end
    else
      :error
    end
  end

  def resolve_real_path(_other), do: :error

  defp valid_real_path_input?(path) do
    String.valid?(path) and not String.contains?(path, <<0>>) and String.trim(path) != ""
  end

  defp resolve_path_segments(_current, _segments, depth) when depth > @max_symlink_depth do
    :error
  end

  defp resolve_path_segments(current, [], _depth), do: {:ok, current}

  defp resolve_path_segments(current, ["." | rest], depth) do
    resolve_path_segments(current, rest, depth)
  end

  defp resolve_path_segments(current, [".." | rest], depth) do
    resolve_path_segments(Path.dirname(current), rest, depth)
  end

  defp resolve_path_segments(current, [segment | rest], depth) do
    candidate = Path.join(current, segment)

    case File.read_link(candidate) do
      {:ok, target} ->
        expand_symlink_target(current, target, rest, depth + 1)

      {:error, :einval} ->
        if rest == [] or File.dir?(candidate) do
          resolve_path_segments(candidate, rest, depth)
        else
          :error
        end

      {:error, _reason} ->
        :error
    end
  end

  defp expand_symlink_target(_current, "", _rest, _depth), do: :error

  defp expand_symlink_target(current, target, rest, depth) do
    case Path.type(target) do
      :absolute ->
        case Path.split(target) do
          [root | target_segments] ->
            resolve_path_segments(root, target_segments ++ rest, depth)

          [] ->
            :error
        end

      :relative ->
        resolve_path_segments(current, Path.split(target) ++ rest, depth)

      _other ->
        :error
    end
  end

  # PATH 環境変数から実行ファイルを探索し、相対 PATH の場合も絶対パスへ正規化する
  defp resolve_from_system_path(bin_name) do
    case System.find_executable(bin_name) do
      nil -> {:error, :not_found}
      path -> {:ok, Path.expand(path)}
    end
  end

  # 解決エラーをツール種別と実際の解決元に応じた日本語メッセージへ整形する
  defp format_resolve_error(:mosa, _source, :not_found) do
    "mosa バイナリが見つかりません。環境変数 MOSA_BIN_PATH を設定するか、PATH に mosa を追加してください。"
  end

  defp format_resolve_error(:mosa, _source, {:not_found, path}) do
    "環境変数 MOSA_BIN_PATH で指定されたパスに mosa バイナリが見つかりません: #{path}"
  end

  defp format_resolve_error(:mosa, _source, {:not_executable, path}) do
    "環境変数 MOSA_BIN_PATH で指定されたファイルに実行権限がありません: #{path}"
  end

  defp format_resolve_error(tool, :path, :not_found) do
    %{bin_name: bin_name, env_var: env_var} = Map.fetch!(@tool_specs, tool)

    "#{bin_name} バイナリが見つかりません。環境変数 #{env_var} または MOSA_BIN_PATH を設定するか、PATH に #{bin_name} を追加してください。"
  end

  defp format_resolve_error(tool, :mosa_env_missing, {:not_found, path}) do
    %{bin_name: bin_name} = Map.fetch!(@tool_specs, tool)

    "環境変数 MOSA_BIN_PATH で指定されたパスが見つかりません（#{bin_name} を解決できません）: #{path}"
  end

  defp format_resolve_error(tool, source_env, {:not_found, path}) when is_binary(source_env) do
    %{bin_name: bin_name} = Map.fetch!(@tool_specs, tool)

    "環境変数 #{source_env} で指定されたパスに #{bin_name} バイナリが見つかりません: #{path}"
  end

  defp format_resolve_error(_tool, source_env, {:not_executable, path})
       when is_binary(source_env) do
    "環境変数 #{source_env} で指定されたファイルに実行権限がありません: #{path}"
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
