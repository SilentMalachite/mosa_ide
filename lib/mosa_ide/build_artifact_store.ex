defmodule MosaIde.BuildArtifactStore do
  @moduledoc """
  `MosaIde.Builder` で生成されたネイティブ実行ファイルを安全に一時保管し、
  ダウンロード用の不透明トークン発行・TTL 自動削除・所有プロセス監視・容量上限制御を行う
  `GenServer` ベースの成果物ストアです。

  ## 安全性・ライフサイクル管理
  - 保管先ディレクトリは未指定時に暗号学的乱数トークン付きの専用一時ディレクトリ（`0o700`）を
    排他作成し、ストア停止時にディレクトリごと確実に削除します。外部から `:store_dir` を明示指定した
    場合は、シンボリックリンクおよびグループ・他ユーザー書き込み可能ディレクトリ（`0o022`）を拒否した上で、
    停止時にストア管理下の成果物ファイルのみを削除し、外部ディレクトリおよび無関係な既存ファイルは保護します。
  - 保管ファイル名は乱数ベース（`artifact_<random>.bin`）とし、`O_CREAT | O_EXCL` で排他作成した
    空ファイルの段階でパーミッション `0o600` を設定した上で上限付きストリームコピーを行います。
    元の出力ファイル名（日本語含む）をファイルシステム上のパスに含めず、dangling symlink 上書きも防ぎます。
  - 登録時（`put/3`）はファイル種別・サイズ上限・サイズ整合性・チェックサム（SHA-256）・
    容量収容可否をすべて検証した後に状態へ確定するため、失敗時に既存エントリを巻き込んだり
    ゴミファイルを残したりしません。
  - 各成果物は TTL 経過後および所有プロセス（`:owner`）終了時に自動削除されます。
  """

  use GenServer

  import Bitwise

  alias MosaIde.{Builder, ProcessHelper}

  @default_ttl_ms 600_000
  @max_ttl_ms 86_400_000
  @default_max_entries 32
  @default_max_entries_per_owner 3
  @default_max_entry_bytes 67_108_864
  @default_max_total_bytes 268_435_456
  @token_bytes 32
  @storage_id_bytes 16
  @copy_chunk_bytes 65_536
  @max_create_retries 16

  @token_regex ~r/\A[A-Za-z0-9_-]{43}\z/
  @sha256_regex ~r/\A[0-9a-f]{64}\z/

  @type entry :: %{
          seq: pos_integer(),
          token: String.t(),
          path: String.t(),
          output_name: String.t(),
          size: pos_integer(),
          sha256: String.t(),
          interactive?: boolean(),
          debug?: boolean(),
          verbose?: boolean(),
          owner: pid() | nil,
          stored_at_ms: integer(),
          expires_at_ms: integer(),
          expires_monotonic_ms: integer(),
          timer_ref: reference()
        }

  @type public_info :: %{
          token: String.t(),
          output_name: String.t(),
          size: pos_integer(),
          sha256: String.t(),
          interactive?: boolean(),
          debug?: boolean(),
          verbose?: boolean(),
          stored_at_ms: integer(),
          expires_at_ms: integer()
        }

  @type fetched_info :: %{
          token: String.t(),
          path: String.t(),
          output_name: String.t(),
          size: pos_integer(),
          sha256: String.t(),
          interactive?: boolean(),
          debug?: boolean(),
          verbose?: boolean(),
          stored_at_ms: integer(),
          expires_at_ms: integer()
        }

  @type stats :: %{
          entry_count: non_neg_integer(),
          total_bytes: non_neg_integer(),
          owner_count: non_neg_integer(),
          max_entries: pos_integer(),
          max_entries_per_owner: pos_integer(),
          max_entry_bytes: pos_integer(),
          max_total_bytes: pos_integer(),
          ttl_ms: pos_integer()
        }

  defstruct [
    :store_dir,
    :own_store_dir?,
    :ttl_ms,
    :max_entries,
    :max_entries_per_owner,
    :max_entry_bytes,
    :max_total_bytes,
    seq: 0,
    total_bytes: 0,
    entries: %{},
    owner_entries: %{},
    owner_monitors: %{},
    monitor_owners: %{}
  ]

  @doc """
  ビルド成果物ストアの `GenServer` を起動します。

  ## オプション
  - `:name` - プロセス登録名（既定 `__MODULE__`、`nil` 指定時は無名起動）
  - `:store_dir` - 保管ディレクトリ（省略時は `0o700` の一時ディレクトリを自動作成。外部指定時はシンボリックリンクおよびグループ・他ユーザー書き込み可能ディレクトリを拒否）
  - `:ttl_ms` - 成果物の既定保持期限ミリ秒（1〜`86_400_000` の整数、既定 `600_000`）
  - `:max_entries` - ストア全体の最大保持件数（正の整数、既定 `32`）
  - `:max_entries_per_owner` - 所有者あたりの最大保持件数（正の整数・`:max_entries` 以下。省略時は既定 `3` を `:max_entries` 以下へ自動調整）
  - `:max_entry_bytes` - 1 成果物あたりの最大バイト数（正の整数・`:max_total_bytes` 以下。省略時は既定 `67_108_864` を `:max_total_bytes` 以下へ自動調整）
  - `:max_total_bytes` - ストア全体の最大合計バイト数（正の整数、既定 `268_435_456`）
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    with {:ok, name, _validated_opts} <- validate_start_opts(opts) do
      case name do
        nil -> GenServer.start_link(__MODULE__, opts)
        _registered_name -> GenServer.start_link(__MODULE__, opts, name: name)
      end
    end
  end

  @doc """
  ビルド生成物ファイルを検証した上でストアへコピー保管し、公開用メタデータとトークンを返します。

  戻り値のマップにはセキュリティ保護のため内部保管パス（`:path`）を含めません。

  ## オプション
  - `:server` - 対象ストアプロセス（既定 `__MODULE__`）
  - `:owner` - 所有プロセス PID（終了時に成果物を自動削除）
  - `:ttl_ms` - この成果物に適用する個別 TTL ミリ秒（1〜`86_400_000` の整数、省略時はストア既定値）
  """
  @spec put(String.t(), map(), keyword()) :: {:ok, public_info()} | {:error, term()}
  def put(artifact_path, metadata, opts \\ []) do
    with :ok <- validate_artifact_path(artifact_path),
         {:ok, validated_meta} <- validate_metadata(metadata),
         {:ok, call_opts} <- validate_put_opts(opts) do
      ProcessHelper.safe_call(
        call_opts.server,
        {:put, artifact_path, validated_meta, call_opts.owner, call_opts.ttl_ms},
        {:error, :not_running},
        "MosaIde.BuildArtifactStore"
      )
    end
  end

  @doc """
  トークンに対応する保管済み成果物の情報（内部保管パス `:path` を含む）を取得します。

  TTL 内であれば何度でも取得できます。未登録・期限切れ・不正形式・実ファイル欠損の場合は
  `{:error, :not_found}` を返します。
  """
  @spec fetch(String.t(), keyword()) :: {:ok, fetched_info()} | {:error, term()}
  def fetch(token, opts \\ []) do
    with {:ok, server} <- extract_server_opt(opts) do
      if valid_token?(token) do
        ProcessHelper.safe_call(
          server,
          {:fetch, token},
          {:error, :not_running},
          "MosaIde.BuildArtifactStore"
        )
      else
        {:error, :not_found}
      end
    end
  end

  @doc """
  指定されたトークンの成果物をストアおよびディスク上から即時削除します（べき等）。
  """
  @spec delete(String.t(), keyword()) :: :ok | {:error, :invalid_options | :not_running}
  def delete(token, opts \\ []) do
    with {:ok, server} <- extract_server_opt(opts) do
      if valid_token?(token) do
        ProcessHelper.safe_call(
          server,
          {:delete, token},
          {:error, :not_running},
          "MosaIde.BuildArtifactStore"
        )
      else
        :ok
      end
    end
  end

  @doc """
  指定された所有プロセス（`owner_pid`）に紐づくすべての成果物を即時削除し、監視を解除します。
  """
  @spec delete_by_owner(pid(), keyword()) :: :ok | {:error, :invalid_options | :not_running}
  def delete_by_owner(owner_pid, opts \\ [])

  def delete_by_owner(owner_pid, opts) when is_pid(owner_pid) do
    with {:ok, server} <- extract_server_opt(opts) do
      ProcessHelper.safe_call(
        server,
        {:delete_by_owner, owner_pid},
        {:error, :not_running},
        "MosaIde.BuildArtifactStore"
      )
    end
  end

  def delete_by_owner(_invalid_owner, _opts), do: {:error, :invalid_options}

  @doc """
  現在のストア使用状況（件数・合計バイト数・所有者数・各種上限設定）を返します。
  """
  @spec stats(keyword()) :: {:ok, stats()} | {:error, :invalid_options | :not_running}
  def stats(opts \\ []) do
    with {:ok, server} <- extract_server_opt(opts) do
      ProcessHelper.safe_call(
        server,
        :stats,
        {:error, :not_running},
        "MosaIde.BuildArtifactStore"
      )
    end
  end

  @doc """
  ストアが利用している保管ディレクトリの絶対パスを返します。
  """
  @spec store_dir(keyword()) :: {:ok, String.t()} | {:error, :invalid_options | :not_running}
  def store_dir(opts \\ []) do
    with {:ok, server} <- extract_server_opt(opts) do
      ProcessHelper.safe_call(
        server,
        :store_dir,
        {:error, :not_running},
        "MosaIde.BuildArtifactStore"
      )
    end
  end

  @impl true
  def init(opts) do
    # Supervisor / ExUnit 終了時に確実に terminate/2 を呼んで一時ディレクトリや保管ファイルを片付ける
    Process.flag(:trap_exit, true)

    with {:ok, _name, validated} <- validate_start_opts(opts),
         {:ok, store_dir, own_store_dir?} <- materialize_store_dir(validated.store_dir) do
      state = %__MODULE__{
        store_dir: store_dir,
        own_store_dir?: own_store_dir?,
        ttl_ms: validated.ttl_ms,
        max_entries: validated.max_entries,
        max_entries_per_owner: validated.max_entries_per_owner,
        max_entry_bytes: validated.max_entry_bytes,
        max_total_bytes: validated.max_total_bytes
      }

      {:ok, state}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:put, artifact_path, meta, owner, ttl_override}, _from, state) do
    case store_artifact(state, artifact_path, meta, owner, ttl_override) do
      {:ok, info, next_state} ->
        {:reply, {:ok, info}, next_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:fetch, token}, _from, state) do
    case Map.get(state.entries, token) do
      nil ->
        {:reply, {:error, :not_found}, state}

      entry ->
        now_mono = System.monotonic_time(:millisecond)

        if now_mono >= entry.expires_monotonic_ms or not valid_stored_file?(entry.path) do
          next_state = remove_entry(state, token)
          {:reply, {:error, :not_found}, next_state}
        else
          {:reply, {:ok, fetched_info(entry)}, state}
        end
    end
  end

  def handle_call({:delete, token}, _from, state) do
    {:reply, :ok, remove_entry(state, token)}
  end

  def handle_call({:delete_by_owner, owner_pid}, _from, state) do
    {:reply, :ok, remove_entries_by_owner(state, owner_pid)}
  end

  def handle_call(:stats, _from, state) do
    reply = %{
      entry_count: map_size(state.entries),
      total_bytes: state.total_bytes,
      owner_count: map_size(state.owner_entries),
      max_entries: state.max_entries,
      max_entries_per_owner: state.max_entries_per_owner,
      max_entry_bytes: state.max_entry_bytes,
      max_total_bytes: state.max_total_bytes,
      ttl_ms: state.ttl_ms
    }

    {:reply, {:ok, reply}, state}
  end

  def handle_call(:store_dir, _from, state) do
    {:reply, {:ok, state.store_dir}, state}
  end

  @impl true
  def handle_info({:expire_artifact, token}, state) do
    {:noreply, remove_entry(state, token)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.get(state.monitor_owners, ref) do
      nil ->
        {:noreply, state}

      owner ->
        {:noreply, remove_entries_by_owner(state, owner)}
    end
  end

  def handle_info(_other, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.entries, fn {_token, entry} ->
      _ = Process.cancel_timer(entry.timer_ref)
    end)

    Enum.each(state.owner_monitors, fn {_owner, ref} ->
      Process.demonitor(ref, [:flush])
    end)

    if state.own_store_dir? do
      _ = File.rm_rf(state.store_dir)
    else
      Enum.each(state.entries, fn {_token, entry} ->
        _ = File.rm(entry.path)
      end)
    end

    :ok
  end

  # コピー完了および全検証の成功後にのみ既存追い出しと状態確定を行い、原子性を担保する
  defp store_artifact(state, artifact_path, meta, owner, ttl_override) do
    with :ok <- check_owner_alive(owner),
         {:ok, stat_size} <- inspect_source_file(artifact_path),
         :ok <- check_entry_size_limit(stat_size, state.max_entry_bytes),
         :ok <- check_expected_size(meta.size, stat_size),
         {:ok, _pre_evictions} <- plan_evictions(state, owner, stat_size),
         {:ok, dest_path, dest_io} <- create_unique_dest_file(state.store_dir) do
      case copy_and_verify_artifact(
             state,
             artifact_path,
             dest_path,
             dest_io,
             meta,
             owner
           ) do
        {:ok, copied_bytes, sha256, evict_tokens} ->
          commit_entry(
            state,
            dest_path,
            meta,
            owner,
            ttl_override,
            copied_bytes,
            sha256,
            evict_tokens
          )

        {:error, _reason} = error ->
          _ = File.rm(dest_path)
          error
      end
    end
  end

  defp copy_and_verify_artifact(state, artifact_path, dest_path, dest_io, meta, owner) do
    with {:ok, copied_bytes} <-
           copy_bounded_file(artifact_path, dest_io, state.max_entry_bytes),
         :ok <- check_copied_size(copied_bytes, state.max_entry_bytes),
         :ok <- check_expected_size(meta.size, copied_bytes),
         {:ok, evict_tokens} <- plan_evictions(state, owner, copied_bytes),
         {:ok, sha256} <- ProcessHelper.compute_file_sha256(dest_path),
         :ok <- check_expected_sha256(meta.sha256, sha256),
         :ok <- check_owner_alive(owner) do
      {:ok, copied_bytes, sha256, evict_tokens}
    end
  end

  defp commit_entry(state, dest_path, meta, owner, ttl_override, size, sha256, evict_tokens) do
    state_after_evict = Enum.reduce(evict_tokens, state, &remove_entry(&2, &1))

    token = generate_unique_token(state_after_evict.entries)
    effective_ttl = ttl_override || state_after_evict.ttl_ms
    timer_ref = Process.send_after(self(), {:expire_artifact, token}, effective_ttl)

    stored_at_ms = System.system_time(:millisecond)
    expires_at_ms = stored_at_ms + effective_ttl
    expires_monotonic_ms = System.monotonic_time(:millisecond) + effective_ttl
    next_seq = state_after_evict.seq + 1

    entry = %{
      seq: next_seq,
      token: token,
      path: dest_path,
      output_name: meta.output_name,
      size: size,
      sha256: sha256,
      interactive?: meta.interactive?,
      debug?: meta.debug?,
      verbose?: meta.verbose?,
      owner: owner,
      stored_at_ms: stored_at_ms,
      expires_at_ms: expires_at_ms,
      expires_monotonic_ms: expires_monotonic_ms,
      timer_ref: timer_ref
    }

    state_with_owner =
      state_after_evict
      |> ensure_owner_monitor(owner)
      |> attach_owner_entry(owner, token)

    next_state = %{
      state_with_owner
      | seq: next_seq,
        total_bytes: state_with_owner.total_bytes + size,
        entries: Map.put(state_with_owner.entries, token, entry)
    }

    {:ok, public_info(entry), next_state}
  end

  defp check_owner_alive(nil), do: :ok

  defp check_owner_alive(owner) when is_pid(owner) do
    if Process.alive?(owner), do: :ok, else: {:error, :owner_not_alive}
  end

  # シンボリックリンクや空ファイルを排除し、通常ファイルのサイズを返す
  defp inspect_source_file(artifact_path) do
    case File.lstat(artifact_path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size > 0 ->
        {:ok, size}

      _other ->
        {:error, :artifact_missing}
    end
  end

  defp check_entry_size_limit(size, max_entry_bytes) do
    if size <= max_entry_bytes do
      :ok
    else
      {:error, {:artifact_too_large, size, max_entry_bytes}}
    end
  end

  defp check_expected_size(nil, _actual_size), do: :ok
  defp check_expected_size(expected, expected), do: :ok
  defp check_expected_size(_expected, _actual_size), do: {:error, :artifact_size_mismatch}

  # 排他作成済み（0o600 設定済み）の dest_io へ max_entry_bytes + 1 バイトを上限にストリームコピーする
  defp copy_bounded_file(src_path, dest_io, max_entry_bytes) do
    case :file.open(src_path, [:read, :raw, :binary]) do
      {:ok, src_io} ->
        try do
          copy_result = stream_copy_bounded(src_io, dest_io, max_entry_bytes + 1, 0)
          close_result = :file.close(dest_io)

          case {copy_result, close_result} do
            {{:ok, copied_bytes}, :ok} -> {:ok, copied_bytes}
            {{:ok, _copied_bytes}, {:error, reason}} -> {:error, {:store_copy_failed, reason}}
            {{:error, _reason} = error, _close} -> error
          end
        after
          _ = :file.close(src_io)
          _ = :file.close(dest_io)
        end

      {:error, :enoent} ->
        _ = :file.close(dest_io)
        {:error, :artifact_missing}

      {:error, reason} ->
        _ = :file.close(dest_io)
        {:error, {:store_copy_failed, reason}}
    end
  end

  defp stream_copy_bounded(_src_io, _dest_io, max_bytes, copied) when copied >= max_bytes do
    {:ok, copied}
  end

  defp stream_copy_bounded(src_io, dest_io, max_bytes, copied) do
    read_size = min(@copy_chunk_bytes, max_bytes - copied)

    case :file.read(src_io, read_size) do
      :eof ->
        if copied == 0, do: {:error, :artifact_missing}, else: {:ok, copied}

      {:ok, chunk} ->
        case :file.write(dest_io, chunk) do
          :ok ->
            stream_copy_bounded(src_io, dest_io, max_bytes, copied + byte_size(chunk))

          {:error, reason} ->
            {:error, {:store_copy_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:store_copy_failed, reason}}
    end
  end

  defp check_copied_size(copied_bytes, max_entry_bytes) do
    if copied_bytes <= max_entry_bytes do
      :ok
    else
      {:error, {:artifact_too_large, copied_bytes, max_entry_bytes}}
    end
  end

  defp check_expected_sha256(nil, _actual_sha256), do: :ok
  defp check_expected_sha256(expected, expected), do: :ok
  defp check_expected_sha256(_expected, _actual_sha256), do: {:error, :artifact_checksum_mismatch}

  defp valid_stored_file?(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> true
      _other -> false
    end
  end

  # 他所有者のエントリを奪わず、同一所有者の古いエントリのみで空きを作れる場合のみ追い出し計画を返す
  defp plan_evictions(state, _owner, new_size) when new_size > state.max_total_bytes do
    {:error, :store_full}
  end

  defp plan_evictions(state, nil, new_size) do
    if map_size(state.entries) + 1 <= state.max_entries and
         state.total_bytes + new_size <= state.max_total_bytes do
      {:ok, []}
    else
      {:error, :store_full}
    end
  end

  defp plan_evictions(state, owner, new_size) when is_pid(owner) do
    owner_tokens = Map.get(state.owner_entries, owner, [])
    min_for_owner_cap = max(length(owner_tokens) + 1 - state.max_entries_per_owner, 0)
    {initial_evicts, remaining_owner_tokens} = Enum.split(owner_tokens, min_for_owner_cap)

    evicted_bytes =
      Enum.reduce(initial_evicts, 0, fn token, acc ->
        acc + entry_size(state.entries, token)
      end)

    projected_count = map_size(state.entries) - length(initial_evicts) + 1
    projected_bytes = state.total_bytes - evicted_bytes + new_size

    pick_additional_evictions(
      remaining_owner_tokens,
      Enum.reverse(initial_evicts),
      projected_count,
      projected_bytes,
      state
    )
  end

  defp pick_additional_evictions(_remaining, acc_rev, count, bytes, state)
       when count <= state.max_entries and bytes <= state.max_total_bytes do
    {:ok, Enum.reverse(acc_rev)}
  end

  defp pick_additional_evictions([], _acc_rev, _count, _bytes, _state) do
    {:error, :store_full}
  end

  defp pick_additional_evictions([token | rest], acc_rev, count, bytes, state) do
    size = entry_size(state.entries, token)
    pick_additional_evictions(rest, [token | acc_rev], count - 1, bytes - size, state)
  end

  defp entry_size(entries, token) do
    case Map.get(entries, token) do
      %{size: size} -> size
      nil -> 0
    end
  end

  defp remove_entry(state, token) do
    case Map.pop(state.entries, token) do
      {nil, _entries} ->
        state

      {entry, remaining_entries} ->
        _ = Process.cancel_timer(entry.timer_ref)
        _ = File.rm(entry.path)

        state
        |> Map.put(:entries, remaining_entries)
        |> Map.put(:total_bytes, max(state.total_bytes - entry.size, 0))
        |> detach_owner_entry(entry.owner, token)
    end
  end

  defp remove_entries_by_owner(state, owner) do
    tokens = Map.get(state.owner_entries, owner, [])

    state_after_entries = Enum.reduce(tokens, state, &remove_entry(&2, &1))

    state_after_entries
    |> demonitor_owner(owner)
    |> Map.update!(:owner_entries, &Map.delete(&1, owner))
  end

  defp ensure_owner_monitor(state, nil), do: state

  defp ensure_owner_monitor(state, owner) when is_pid(owner) do
    if Map.has_key?(state.owner_monitors, owner) do
      state
    else
      ref = Process.monitor(owner)

      %{
        state
        | owner_monitors: Map.put(state.owner_monitors, owner, ref),
          monitor_owners: Map.put(state.monitor_owners, ref, owner)
      }
    end
  end

  defp attach_owner_entry(state, nil, _token), do: state

  defp attach_owner_entry(state, owner, token) when is_pid(owner) do
    %{state | owner_entries: Map.update(state.owner_entries, owner, [token], &(&1 ++ [token]))}
  end

  defp detach_owner_entry(state, nil, _token), do: state

  defp detach_owner_entry(state, owner, token) when is_pid(owner) do
    case Map.get(state.owner_entries, owner) do
      nil ->
        state

      tokens ->
        case List.delete(tokens, token) do
          [] ->
            state
            |> demonitor_owner(owner)
            |> Map.update!(:owner_entries, &Map.delete(&1, owner))

          remaining_tokens ->
            %{state | owner_entries: Map.put(state.owner_entries, owner, remaining_tokens)}
        end
    end
  end

  defp demonitor_owner(state, owner) do
    case Map.pop(state.owner_monitors, owner) do
      {nil, _monitors} ->
        state

      {ref, remaining_monitors} ->
        Process.demonitor(ref, [:flush])

        %{
          state
          | owner_monitors: remaining_monitors,
            monitor_owners: Map.delete(state.monitor_owners, ref)
        }
    end
  end

  defp create_unique_dest_file(store_dir, retries \\ @max_create_retries)

  defp create_unique_dest_file(_store_dir, 0) do
    {:error, {:store_create_failed, :eexist}}
  end

  defp create_unique_dest_file(store_dir, retries) do
    storage_id = :crypto.strong_rand_bytes(@storage_id_bytes) |> Base.url_encode64(padding: false)
    candidate = Path.join(store_dir, "artifact_#{storage_id}.bin")

    case open_exclusive_dest_file(candidate) do
      {:ok, dest_io} -> {:ok, candidate, dest_io}
      {:error, :eexist} -> create_unique_dest_file(store_dir, retries - 1)
      {:error, _reason} = error -> error
    end
  end

  # O_CREAT | O_EXCL で保存先を排他作成し、データコピー前の空ファイル段階で 0o600 を設定する
  defp open_exclusive_dest_file(dest_path) when is_binary(dest_path) do
    case :file.open(dest_path, [:write, :exclusive, :raw, :binary]) do
      {:ok, dest_io} ->
        case File.chmod(dest_path, 0o600) do
          :ok ->
            {:ok, dest_io}

          {:error, reason} ->
            _ = :file.close(dest_io)
            _ = File.rm(dest_path)
            {:error, {:store_chmod_failed, reason}}
        end

      {:error, :eexist} ->
        {:error, :eexist}

      {:error, reason} ->
        {:error, {:store_create_failed, reason}}
    end
  end

  defp generate_unique_token(entries) do
    token = :crypto.strong_rand_bytes(@token_bytes) |> Base.url_encode64(padding: false)

    if Map.has_key?(entries, token) do
      generate_unique_token(entries)
    else
      token
    end
  end

  defp public_info(entry) do
    %{
      token: entry.token,
      output_name: entry.output_name,
      size: entry.size,
      sha256: entry.sha256,
      interactive?: entry.interactive?,
      debug?: entry.debug?,
      verbose?: entry.verbose?,
      stored_at_ms: entry.stored_at_ms,
      expires_at_ms: entry.expires_at_ms
    }
  end

  defp fetched_info(entry) do
    Map.put(public_info(entry), :path, entry.path)
  end

  defp validate_start_opts(opts) do
    if Keyword.keyword?(opts) do
      with {:ok, name} <- validate_registered_name(Keyword.get(opts, :name, __MODULE__)),
           {:ok, ttl_ms} <- validate_ttl_ms(Keyword.get(opts, :ttl_ms, @default_ttl_ms)),
           {:ok, max_entries} <-
             ProcessHelper.fetch_pos_integer(opts, :max_entries, @default_max_entries),
           {:ok, max_entries_per_owner} <-
             fetch_bounded_pos_integer(
               opts,
               :max_entries_per_owner,
               @default_max_entries_per_owner,
               max_entries
             ),
           {:ok, max_total_bytes} <-
             ProcessHelper.fetch_pos_integer(opts, :max_total_bytes, @default_max_total_bytes),
           {:ok, max_entry_bytes} <-
             fetch_bounded_pos_integer(
               opts,
               :max_entry_bytes,
               @default_max_entry_bytes,
               max_total_bytes
             ),
           {:ok, store_dir} <- validate_store_dir_opt(Keyword.get(opts, :store_dir)) do
        {:ok, name,
         %{
           ttl_ms: ttl_ms,
           max_entries: max_entries,
           max_entries_per_owner: max_entries_per_owner,
           max_entry_bytes: max_entry_bytes,
           max_total_bytes: max_total_bytes,
           store_dir: store_dir
         }}
      end
    else
      {:error, :invalid_options}
    end
  end

  # 明示指定された下限側オプションが上限を超える場合は拒否し、省略時のみ既定値を上限以下へ自動調整する
  defp fetch_bounded_pos_integer(opts, key, default, upper_bound) do
    case Keyword.fetch(opts, key) do
      :error ->
        {:ok, min(default, upper_bound)}

      {:ok, val} when is_integer(val) and val > 0 and val <= upper_bound ->
        {:ok, val}

      {:ok, _invalid} ->
        {:error, :invalid_options}
    end
  end

  defp validate_registered_name(nil), do: {:ok, nil}
  defp validate_registered_name(name) when is_atom(name), do: {:ok, name}
  defp validate_registered_name({:global, _term} = name), do: {:ok, name}
  defp validate_registered_name({:via, mod, _term} = name) when is_atom(mod), do: {:ok, name}
  defp validate_registered_name(_invalid), do: {:error, :invalid_options}

  defp validate_store_dir_opt(nil), do: {:ok, nil}

  defp validate_store_dir_opt(dir) when is_binary(dir) do
    if String.valid?(dir) and dir != "" and not String.contains?(dir, <<0>>) do
      expanded = Path.expand(dir)

      case File.lstat(expanded) do
        {:ok, %File.Stat{type: :directory, mode: mode}}
        when is_integer(mode) and (mode &&& 0o022) == 0 ->
          {:ok, expanded}

        _other ->
          {:error, {:invalid_store_dir, expanded}}
      end
    else
      {:error, :invalid_options}
    end
  end

  defp validate_store_dir_opt(_invalid), do: {:error, :invalid_options}

  defp materialize_store_dir(nil) do
    case ProcessHelper.create_temp_dir("mosa_ide_artifacts") do
      {:ok, dir} -> {:ok, dir, true}
      {:error, _reason} = error -> error
    end
  end

  defp materialize_store_dir(expanded) when is_binary(expanded) do
    {:ok, expanded, false}
  end

  defp validate_artifact_path(path) when is_binary(path) do
    if String.valid?(path) and path != "" and not String.contains?(path, <<0>>) do
      :ok
    else
      {:error, :invalid_artifact_path}
    end
  end

  defp validate_artifact_path(_invalid), do: {:error, :invalid_artifact_path}

  defp validate_metadata(metadata) when is_map(metadata) do
    with {:ok, output_name} <- validate_meta_output_name(metadata),
         {:ok, size} <- validate_meta_size(Map.get(metadata, :size)),
         {:ok, sha256} <- validate_meta_sha256(Map.get(metadata, :sha256)),
         {:ok, interactive?} <- validate_meta_boolean(metadata, :interactive?),
         {:ok, debug?} <- validate_meta_boolean(metadata, :debug?),
         {:ok, verbose?} <- validate_meta_boolean(metadata, :verbose?) do
      {:ok,
       %{
         output_name: output_name,
         size: size,
         sha256: sha256,
         interactive?: interactive?,
         debug?: debug?,
         verbose?: verbose?
       }}
    end
  end

  defp validate_metadata(_invalid), do: {:error, :invalid_metadata}

  # Builder.validate_output_name/2 側で .pl 拡張子（大小文字非区別）を一律禁止しているため、
  # Builder 実行時の :filename オプションによらず同一基準で検証できる
  defp validate_meta_output_name(metadata) do
    case Map.fetch(metadata, :output_name) do
      {:ok, name} when is_binary(name) -> Builder.validate_output_name(name)
      _other -> {:error, :invalid_metadata}
    end
  end

  defp validate_meta_size(nil), do: {:ok, nil}
  defp validate_meta_size(size) when is_integer(size) and size > 0, do: {:ok, size}
  defp validate_meta_size(_invalid), do: {:error, :invalid_metadata}

  defp validate_meta_sha256(nil), do: {:ok, nil}

  defp validate_meta_sha256(sha256) when is_binary(sha256) do
    if String.valid?(sha256) and Regex.match?(@sha256_regex, sha256) do
      {:ok, sha256}
    else
      {:error, :invalid_metadata}
    end
  end

  defp validate_meta_sha256(_invalid), do: {:error, :invalid_metadata}

  defp validate_meta_boolean(metadata, key) do
    case Map.get(metadata, key, false) do
      val when is_boolean(val) -> {:ok, val}
      _invalid -> {:error, :invalid_metadata}
    end
  end

  defp validate_put_opts(opts) do
    if Keyword.keyword?(opts) do
      with {:ok, server} <- validate_server(Keyword.get(opts, :server, __MODULE__)),
           {:ok, owner} <- ProcessHelper.validate_owner(Keyword.get(opts, :owner)),
           {:ok, ttl_ms} <- validate_ttl_override(opts) do
        {:ok, %{server: server, owner: owner, ttl_ms: ttl_ms}}
      end
    else
      {:error, :invalid_options}
    end
  end

  defp validate_ttl_ms(val) when is_integer(val) and val > 0 and val <= @max_ttl_ms,
    do: {:ok, val}

  defp validate_ttl_ms(_invalid), do: {:error, :invalid_options}

  defp validate_ttl_override(opts) do
    case Keyword.fetch(opts, :ttl_ms) do
      :error -> {:ok, nil}
      {:ok, nil} -> {:ok, nil}
      {:ok, val} -> validate_ttl_ms(val)
    end
  end

  defp extract_server_opt(opts) do
    if Keyword.keyword?(opts) do
      validate_server(Keyword.get(opts, :server, __MODULE__))
    else
      {:error, :invalid_options}
    end
  end

  defp validate_server(pid) when is_pid(pid), do: {:ok, pid}
  defp validate_server(name) when is_atom(name) and not is_nil(name), do: {:ok, name}

  defp validate_server({name, node} = target) when is_atom(name) and is_atom(node),
    do: {:ok, target}

  defp validate_server({:global, _term} = target), do: {:ok, target}
  defp validate_server({:via, mod, _term} = target) when is_atom(mod), do: {:ok, target}
  defp validate_server(_invalid), do: {:error, :invalid_options}

  defp valid_token?(token) when is_binary(token) do
    String.valid?(token) and Regex.match?(@token_regex, token)
  end

  defp valid_token?(_invalid), do: false
end
