defmodule MosaIdeWeb.EditorLive do
  @moduledoc """
  Mosa-Prolog Web IDE のメインエディタ画面（LiveView）。

  左ペインに Monaco Editor を用いたコードエディタ、右ペインにクエリ入力欄と
  出力パネルを配置する。文字入力はクライアント側で完結させ、送信操作時のみ
  サーバーへイベントを通知する。
  """
  use MosaIdeWeb, :live_view

  require Logger

  alias MosaIde.Session

  # クエリ入力・コードサイズ・出力履歴の安全上限
  @max_query_length 4_096
  @max_query_bytes 65_536
  @max_code_bytes 262_144
  @max_outputs 100
  @editor_storage_key "mosa_ide:editor:main.pl"

  # エディタ初期表示用のサンプルコード（親子・祖父母関係）
  @initial_code """
  % サンプル: 親子関係と祖父母の推論ルール
  parent(alice, bob).
  parent(bob, charlie).

  grandparent(X, Z) :-
      parent(X, Y),
      parent(Y, Z).
  """

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:page_title, "エディタ")
      |> assign(:initial_code, @initial_code)
      |> assign(:code, @initial_code)
      |> assign(:query_form, to_form(%{"expression" => "grandparent(alice, Who)."}, as: :query))
      |> assign(:has_outputs?, false)
      |> assign(:next_output_id, 1)
      |> assign(:status, :idle)
      |> assign(:session_pid, nil)
      |> assign(:session_ref, nil)
      |> assign(:session_error, nil)
      |> assign(:running_query, nil)
      |> assign(:run_seq, 0)
      |> stream(:outputs, [], dom_id: &"output-entry-#{&1.id}")

    # 静的レンダリング（connected? == false）では外部プロセスを起動せず、WebSocket 接続後のみセッションを開始する
    socket =
      if connected?(socket) do
        start_session(socket)
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def terminate(_reason, socket) do
    if is_pid(socket.assigns[:session_pid]) do
      Session.stop(socket.assigns.session_pid)
    end

    :ok
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="min-h-dvh lg:h-dvh flex flex-col lg:overflow-hidden bg-base-200 text-base-content">
      <header class="navbar shrink-0 border-b border-base-300 bg-base-100 px-4 sm:px-6">
        <div class="flex flex-1 items-center gap-3">
          <.link navigate={~p"/editor"} class="text-base font-bold tracking-tight">
            Mosa-Prolog IDE
          </.link>
          <span id="session-status-badge" class={["badge badge-sm", status_badge_class(@status)]}>
            {status_label(@status)}
          </span>
        </div>

        <nav aria-label="主要ナビゲーション" class="flex flex-none items-center gap-3">
          <.link navigate={~p"/"} class="btn btn-ghost btn-sm">
            ホーム
          </.link>
          <Layouts.theme_toggle />
        </nav>
      </header>

      <main class="flex flex-1 min-h-0 flex-col p-4">
        <div
          :if={@session_error}
          id="session-error-banner"
          role="alert"
          class="alert alert-error mb-3 text-sm"
        >
          <span>{@session_error}</span>
        </div>

        <div class="mb-3 flex flex-wrap items-center justify-between gap-2">
          <h1 class="text-lg font-semibold">
            Mosa-Prolog ワークスペース
          </h1>
          <p class="text-sm text-base-content/70">
            左ペインでルールを記述し、右ペインでクエリを実行できます。
          </p>
        </div>

        <div class="grid flex-1 min-h-0 grid-cols-1 gap-4 lg:grid-cols-12">
          <%!-- 左ペイン: コードエディタ --%>
          <section
            aria-labelledby="editor-pane-heading"
            class="flex min-h-[420px] flex-col overflow-hidden rounded-box border border-base-300 bg-base-100 shadow-sm lg:col-span-7 lg:min-h-0"
          >
            <div class="flex shrink-0 items-center justify-between border-b border-base-300 px-4 py-2.5">
              <h2 id="editor-pane-heading" class="text-sm font-semibold">
                コードエディタ（main.pl）
              </h2>
              <span class="text-xs text-base-content/60">
                ローカル編集モード
              </span>
            </div>

            <%!-- Monaco Editor が行数に応じて height を書き換えるため、外側でスクロールを吸収する --%>
            <div
              id="prolog-editor-container"
              phx-hook=".PrologEditorPersistence"
              data-storage-key={editor_storage_key()}
              class="flex-1 min-h-0 overflow-y-auto bg-[#282c34]"
            >
              <LiveMonacoEditor.code_editor
                path="main.pl"
                value={@initial_code}
                style="min-height: 360px; width: 100%;"
                opts={editor_opts()}
                data-testid="prolog-code-editor"
              />
            </div>
          </section>

          <%!-- 右ペイン: クエリ入力と実行結果出力 --%>
          <div class="flex min-h-[420px] flex-col gap-4 lg:col-span-5 lg:min-h-0">
            <section
              aria-labelledby="query-pane-heading"
              class="shrink-0 rounded-box border border-base-300 bg-base-100 p-4 shadow-sm"
            >
              <h2 id="query-pane-heading" class="mb-3 text-sm font-semibold">
                クエリ実行
              </h2>

              <.form
                for={@query_form}
                id="query-form"
                phx-submit="run_query"
                class="space-y-3"
              >
                <input
                  type="hidden"
                  id="prolog-code"
                  name={@query_form[:code].name}
                  value={@initial_code}
                  phx-update="ignore"
                />

                <div>
                  <label for="prolog-query" class="label mb-1 block text-sm font-medium">
                    Prolog クエリ
                  </label>
                  <input
                    type="text"
                    id="prolog-query"
                    name={@query_form[:expression].name}
                    value={@query_form[:expression].value}
                    autocomplete="off"
                    autocorrect="off"
                    autocapitalize="none"
                    spellcheck="false"
                    enterkeyhint="send"
                    maxlength={max_query_length()}
                    aria-describedby="prolog-query-hint"
                    placeholder="例: grandparent(alice, Who)."
                    class="input input-bordered w-full font-mono text-base"
                  />
                  <p id="prolog-query-hint" class="mt-1.5 text-xs text-base-content/70">
                    末尾にピリオド「.」を付けて入力してください。
                  </p>
                </div>

                <div class="flex flex-wrap items-center gap-2 pt-1">
                  <button
                    type="submit"
                    id="run-query-button"
                    disabled={@status == :running}
                    aria-busy={to_string(@status == :running)}
                    class="btn btn-primary min-h-11"
                  >
                    {if @status == :running, do: "実行中...", else: "実行"}
                  </button>
                  <button
                    type="button"
                    id="reset-session-button"
                    phx-click="reset_session"
                    class="btn btn-outline btn-warning min-h-11"
                  >
                    停止 / リセット
                  </button>
                </div>
              </.form>
            </section>

            <section
              aria-labelledby="output-pane-heading"
              class="flex flex-1 min-h-0 flex-col rounded-box border border-base-300 bg-base-100 shadow-sm"
            >
              <div class="flex shrink-0 items-center justify-between border-b border-base-300 px-4 py-2.5">
                <h2 id="output-pane-heading" class="text-sm font-semibold">
                  出力結果
                </h2>
                <button
                  type="button"
                  id="clear-output-button"
                  phx-click="clear_output"
                  class="btn btn-ghost btn-xs min-h-8"
                >
                  クリア
                </button>
              </div>

              <div
                id="output-panel"
                phx-hook=".OutputAutoScroll"
                role="log"
                aria-live="polite"
                aria-atomic="false"
                aria-busy={to_string(@status == :running)}
                class="flex-1 min-h-0 overflow-y-auto p-4 font-mono text-sm"
              >
                <p :if={not @has_outputs?} id="output-empty-state" class="text-base-content/60">
                  クエリを入力して「実行」を押すと、ここに結果が表示されます。
                </p>

                <ul
                  id="output-list"
                  phx-update="stream"
                  class={["space-y-3", not @has_outputs? && "hidden"]}
                >
                  <li
                    :for={{dom_id, entry} <- @streams.outputs}
                    id={dom_id}
                    class={[
                      "rounded-box border p-3",
                      entry.kind == :error && "border-error/40 bg-error/10 text-error",
                      entry.kind == :info && "border-base-300 bg-base-200/70"
                    ]}
                  >
                    <p :if={entry.query != ""} class="mb-1 text-xs font-semibold opacity-80">
                      ?- {entry.query}
                    </p>
                    <p class="whitespace-pre-wrap break-words">{entry.body}</p>
                  </li>
                </ul>
              </div>
            </section>
          </div>
        </div>
      </main>

      <Layouts.flash_group flash={@flash} />

      <script :type={Phoenix.LiveView.ColocatedHook} name=".PrologEditorPersistence">
        // 再接続で Monaco Editor が再生成されても編集中のコードを失わないよう sessionStorage へ退避・復元する
        // 文字入力ごとにサーバーへ送信せず、クエリ送信時のみ隠しフィールドへ同期する
        export default {
          mounted() {
            this.storageKey = this.el.dataset.storageKey || "mosa_ide:editor:main.pl"
            this.editor = null
            this.saveTimer = null
            this.contentDisposable = null

            this.getCurrentCode = () => {
              if (this.editor) {
                return this.editor.getValue()
              }
              try {
                return window.sessionStorage.getItem(this.storageKey)
              } catch (_error) {
                return null
              }
            }

            this.syncCodeInput = () => {
              const codeInput = document.getElementById("prolog-code")
              if (!codeInput) return
              const currentCode = this.getCurrentCode()
              if (currentCode !== null) {
                codeInput.value = currentCode
              }
            }

            this.saveNow = () => {
              if (!this.editor) return
              try {
                window.sessionStorage.setItem(this.storageKey, this.editor.getValue())
              } catch (_error) {
                // プライベートブラウジング等で sessionStorage が使えない環境は無視する
              }
            }

            this.scheduleSave = () => {
              if (this.saveTimer) window.clearTimeout(this.saveTimer)
              this.saveTimer = window.setTimeout(() => {
                this.saveTimer = null
                this.saveNow()
              }, 200)
            }

            // LiveView の submit ハンドラより先に発火させて隠しフィールドへ最新コードを入れる
            this.onDocumentSubmit = (ev) => {
              if (ev.target && ev.target.id === "query-form") {
                this.saveNow()
                this.syncCodeInput()
              }
            }

            this.onEditorMounted = (ev) => {
              const editor = ev.detail && ev.detail.editor && ev.detail.editor.standalone_code_editor
              if (!editor) return

              if (this.contentDisposable) {
                this.contentDisposable.dispose()
                this.contentDisposable = null
              }
              if (this.saveTimer) {
                window.clearTimeout(this.saveTimer)
                this.saveTimer = null
              }

              this.editor = editor

              // 退避済みコードがあれば先に復元してから変更監視を開始する
              try {
                const saved = window.sessionStorage.getItem(this.storageKey)
                if (saved !== null && saved !== editor.getValue()) {
                  editor.setValue(saved)
                }
              } catch (_error) {
                // sessionStorage 参照不可時は初期コードのまま続行する
              }

              this.syncCodeInput()

              this.contentDisposable = editor.onDidChangeModelContent(() => {
                this.scheduleSave()
              })
            }

            this.syncCodeInput()
            this.el.addEventListener("lme:editor_mounted", this.onEditorMounted)
            document.addEventListener("submit", this.onDocumentSubmit, true)
            window.addEventListener("pagehide", this.saveNow)
          },

          destroyed() {
            this.saveNow()
            this.el.removeEventListener("lme:editor_mounted", this.onEditorMounted)
            document.removeEventListener("submit", this.onDocumentSubmit, true)
            window.removeEventListener("pagehide", this.saveNow)
            if (this.saveTimer) {
              window.clearTimeout(this.saveTimer)
              this.saveTimer = null
            }
            if (this.contentDisposable) {
              this.contentDisposable.dispose()
              this.contentDisposable = null
            }
            this.editor = null
          }
        }
      </script>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".OutputAutoScroll">
        // Stream で新しい出力が追加された際に出力パネルを最下部へ自動スクロールする
        export default {
          mounted() {
            this.scrollToBottom = () => {
              this.el.scrollTop = this.el.scrollHeight
            }

            const list = this.el.querySelector("#output-list")
            if (list) {
              this.observer = new MutationObserver(() => {
                this.scrollToBottom()
              })
              this.observer.observe(list, { childList: true })
            }
            this.scrollToBottom()
          },

          updated() {
            this.scrollToBottom()
          },

          destroyed() {
            if (this.observer) {
              this.observer.disconnect()
              this.observer = null
            }
          }
        }
      </script>
    </div>
    """
  end

  @impl true
  def handle_event("run_query", %{"query" => query_params}, socket) when is_map(query_params) do
    with {:ok, expression, code} <- extract_run_params(query_params, socket.assigns.code),
         :ok <- validate_query_length(expression),
         :ok <- validate_code_size(code) do
      handle_validated_run_query(expression, code, socket)
    else
      {:error, :invalid_payload} ->
        {:noreply,
         append_output(socket, %{
           kind: :error,
           query: "",
           body: "不正なクエリ入力を受信しました。"
         })}

      {:error, message} ->
        {:noreply,
         append_output(socket, %{
           kind: :error,
           query: "",
           body: message
         })}
    end
  end

  # 不正・欠損ペイロードで LiveView がクラッシュし、未保存の編集内容が失われるのを防ぐ
  def handle_event("run_query", _params, socket) do
    {:noreply,
     append_output(socket, %{
       kind: :error,
       query: "",
       body: "不正なクエリ入力を受信しました。"
     })}
  end

  @impl true
  def handle_event("clear_output", _params, socket) do
    {:noreply,
     socket
     |> stream(:outputs, [], reset: true)
     |> assign(:has_outputs?, false)}
  end

  @impl true
  def handle_event("reset_session", _params, socket) do
    was_running? = socket.assigns.status == :running

    socket =
      socket
      |> clear_flash()
      |> cancel_async(:run_execution)
      |> update(:run_seq, &(&1 + 1))
      |> restart_or_reset_session()
      |> stream(:outputs, [], reset: true)
      |> assign(:has_outputs?, false)
      |> assign(:running_query, nil)

    socket =
      if is_pid(socket.assigns.session_pid) do
        message =
          if was_running? do
            "実行を中断し、Mosa セッションをリセットしました。"
          else
            "Mosa セッションをリセットしました。"
          end

        put_flash(socket, :info, message)
      else
        put_flash(
          socket,
          :error,
          socket.assigns.session_error || "Mosa セッションの再起動に失敗しました。"
        )
      end

    {:noreply, socket}
  end

  # 未知のイベント名で LiveView がクラッシュし、編集中のコードが失われるのを防ぐ
  def handle_event(event, _params, socket) do
    Logger.warning("EditorLive で未知のイベントを受信しました: #{inspect(event)}")
    {:noreply, socket}
  end

  @impl true
  def handle_async(:run_execution, {:exit, {:shutdown, :cancel}}, socket) do
    {:noreply, socket}
  end

  def handle_async(
        :run_execution,
        {:ok, {seq, _result}},
        %{assigns: %{run_seq: current_seq}} = socket
      )
      when seq != current_seq do
    {:noreply, socket}
  end

  def handle_async(:run_execution, {:ok, {seq, result}}, %{assigns: %{run_seq: seq}} = socket) do
    query_label = socket.assigns.running_query || ""
    next_status = if is_pid(socket.assigns.session_pid), do: :idle, else: :error

    socket =
      case result do
        {:ok, consult_output, query_output} ->
          body =
            if consult_output == "" do
              query_output
            else
              "[読み込み出力]\n#{consult_output}\n\n#{query_output}"
            end

          append_output(socket, %{kind: :info, query: query_label, body: body})

        {:error, reason} ->
          append_output(socket, %{
            kind: :error,
            query: query_label,
            body: format_execution_error(reason)
          })
      end

    {:noreply,
     socket
     |> assign(:status, next_status)
     |> assign(:running_query, nil)}
  end

  def handle_async(:run_execution, {:exit, reason}, socket) do
    if socket.assigns.status == :running do
      Logger.warning("EditorLive の非同期実行タスクが異常終了しました: #{inspect(reason)}")
      query_label = socket.assigns.running_query || ""
      next_status = if is_pid(socket.assigns.session_pid), do: :idle, else: :error

      {:noreply,
       socket
       |> append_output(%{
         kind: :error,
         query: query_label,
         body: "クエリの実行中に予期しないエラーが発生しました。"
       })
       |> assign(:status, next_status)
       |> assign(:running_query, nil)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, reason}, socket) do
    if socket.assigns.session_pid == pid and socket.assigns.session_ref == ref do
      if reason != :normal do
        Logger.warning("MosaIde.Session プロセスが終了しました: #{inspect(reason)}")
      end

      error_message = format_session_error(reason)
      was_running? = socket.assigns.status == :running
      running_query = socket.assigns.running_query || ""

      socket =
        socket
        |> clear_flash()
        |> assign(:session_pid, nil)
        |> assign(:session_ref, nil)
        |> assign(:status, :error)
        |> assign(:session_error, error_message)

      socket =
        if was_running? do
          socket
          |> cancel_async(:run_execution)
          |> update(:run_seq, &(&1 + 1))
          |> assign(:running_query, nil)
          |> append_output(%{kind: :error, query: running_query, body: error_message})
        else
          socket
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info(_message, socket) do
    {:noreply, socket}
  end

  defp handle_validated_run_query(expression, code, socket) do
    trimmed = String.trim(expression)
    socket = socket |> clear_flash() |> assign(:code, code)

    cond do
      trimmed == "" ->
        {:noreply,
         socket
         |> append_output(%{
           kind: :error,
           query: "",
           body: "クエリを入力してください（例: X = hello.）。"
         })
         |> assign(:query_form, to_form(%{"expression" => expression}, as: :query))}

      socket.assigns.status == :running ->
        {:noreply,
         append_output(socket, %{
           kind: :error,
           query: "",
           body: "現在クエリを実行中です。完了を待つか「停止 / リセット」を押してください。"
         })}

      true ->
        case active_session_pid(socket) do
          {:ok, session_pid} ->
            run_seq = socket.assigns.run_seq + 1

            {:noreply,
             socket
             |> assign(:status, :running)
             |> assign(:running_query, trimmed)
             |> assign(:run_seq, run_seq)
             |> assign(:query_form, to_form(%{"expression" => expression}, as: :query))
             |> start_async(:run_execution, fn ->
               {run_seq, execute_code_and_query(session_pid, code, trimmed)}
             end)}

          :stopped ->
            socket = mark_session_stopped(socket)

            {:noreply,
             socket
             |> append_output(%{
               kind: :error,
               query: trimmed,
               body:
                 socket.assigns.session_error ||
                   "Mosa セッションが停止しています。「停止 / リセット」を押して再起動してください。"
             })
             |> assign(:query_form, to_form(%{"expression" => expression}, as: :query))}
        end
    end
  end

  defp active_session_pid(%{assigns: %{session_pid: pid}}) when is_pid(pid) do
    if Process.alive?(pid), do: {:ok, pid}, else: :stopped
  end

  defp active_session_pid(_socket), do: :stopped

  defp mark_session_stopped(%{assigns: %{session_pid: pid, session_ref: ref}} = socket)
       when is_pid(pid) do
    # 未処理の :DOWN メッセージを破棄せず取り出して終了理由を保持する
    reason =
      if is_reference(ref) do
        Process.demonitor(ref)

        receive do
          {:DOWN, ^ref, :process, ^pid, down_reason} -> down_reason
        after
          0 -> nil
        end
      else
        nil
      end

    error_message =
      cond do
        not is_nil(reason) ->
          format_session_error(reason)

        is_binary(socket.assigns.session_error) ->
          socket.assigns.session_error

        true ->
          "Mosa セッションが停止しています。「停止 / リセット」を押して再起動してください。"
      end

    socket
    |> clear_flash()
    |> assign(:session_pid, nil)
    |> assign(:session_ref, nil)
    |> assign(:status, :error)
    |> assign(:session_error, error_message)
  end

  defp mark_session_stopped(socket), do: socket

  defp execute_code_and_query(session_pid, code, query) do
    with {:ok, consult_output} <- Session.consult(session_pid, code),
         {:ok, query_output} <- Session.query(session_pid, query) do
      {:ok, consult_output, query_output}
    end
  end

  defp extract_run_params(%{"expression" => expression} = params, fallback_code)
       when is_binary(expression) do
    case Map.fetch(params, "code") do
      {:ok, code} when is_binary(code) -> {:ok, expression, code}
      :error -> {:ok, expression, fallback_code}
      _invalid -> {:error, :invalid_payload}
    end
  end

  defp extract_run_params(_params, _fallback_code), do: {:error, :invalid_payload}

  defp start_session(socket) do
    case Session.start(owner: self()) do
      {:ok, pid} ->
        ref = Process.monitor(pid)

        socket
        |> assign(:session_pid, pid)
        |> assign(:session_ref, ref)
        |> assign(:session_error, nil)
        |> assign(:status, :idle)

      {:error, reason} ->
        Logger.warning("MosaIde.Session の起動に失敗しました: #{inspect(reason)}")

        socket
        |> assign(:session_pid, nil)
        |> assign(:session_ref, nil)
        |> assign(:session_error, format_session_error(reason))
        |> assign(:status, :error)
    end
  end

  defp restart_or_reset_session(%{assigns: %{session_pid: pid, session_ref: ref}} = socket)
       when is_pid(pid) do
    case Session.reset(pid) do
      :ok ->
        socket
        |> assign(:status, :idle)
        |> assign(:session_error, nil)

      {:error, _reason} ->
        if is_reference(ref), do: Process.demonitor(ref, [:flush])
        start_session(socket)
    end
  end

  defp restart_or_reset_session(socket), do: start_session(socket)

  # 出力ストリームへエントリを末尾追加し、最大件数（@max_outputs）以内に維持する
  defp append_output(socket, attrs) do
    id = socket.assigns.next_output_id
    entry = Map.put(attrs, :id, id)

    socket
    |> stream_insert(:outputs, entry, limit: -@max_outputs)
    |> assign(:has_outputs?, true)
    |> assign(:next_output_id, id + 1)
  end

  # 巨大バイナリを O(1) で弾きつつ、バイト数上限と文字数上限を個別に判定する
  defp validate_query_length(expression) do
    cond do
      byte_size(expression) > @max_query_bytes ->
        {:error, "クエリのデータサイズが大きすぎます（最大 64 KB まで）。"}

      String.length(expression) > @max_query_length ->
        {:error, "クエリが長すぎます（最大 #{@max_query_length} 文字まで）。"}

      true ->
        :ok
    end
  end

  defp validate_code_size(code) do
    if byte_size(code) > @max_code_bytes do
      {:error, "コードのデータサイズが大きすぎます（最大 256 KB まで）。"}
    else
      :ok
    end
  end

  defp format_execution_error({:consult_failed, message}),
    do: "コードの読み込みエラー:\n#{message}"

  defp format_execution_error(:empty_query),
    do: "クエリを入力してください（例: X = hello.）。"

  defp format_execution_error(:unterminated_quote),
    do: "クエリ内の引用符（' または \"）が閉じられていません。"

  defp format_execution_error(:unterminated_comment),
    do: "クエリ内のブロックコメント（/* ... */）が閉じられていません。"

  defp format_execution_error(:newline_in_quote),
    do: "クォート文字列内に改行を含めることはできません。"

  defp format_execution_error(:multiple_goals),
    do: "1 回の実行につき 1 つのクエリ（ゴール）のみ指定できます。"

  defp format_execution_error(:invalid_utf8),
    do: "無効な UTF-8 文字列が含まれています。"

  defp format_execution_error(:invalid_source),
    do: "ソースコードに利用できない制御文字が含まれています。"

  defp format_execution_error({:write_failed, reason}),
    do: "一時ファイルの書き出しに失敗しました: #{inspect(reason)}"

  defp format_execution_error(:timeout),
    do: "クエリの実行がタイムアウトしたため、セッションを再起動しました。"

  defp format_execution_error(:output_overflow),
    do: "出力サイズが上限を超過したため中断しました。"

  defp format_execution_error(:busy),
    do: "セッションが他の処理を実行中です。"

  defp format_execution_error(:reset),
    do: "実行が中断され、セッションがリセットされました。"

  defp format_execution_error(:not_running),
    do: "Mosa セッションが停止しています。「停止 / リセット」を押して再起動してください。"

  defp format_execution_error({:process_exited, status}),
    do: "Mosa プロセスが異常終了しました（終了コード: #{status}）。セッションを自動復旧しました。"

  defp format_execution_error(other),
    do: "実行エラーが発生しました: #{inspect(other)}"

  defp format_session_error(:not_found),
    do: "mosa バイナリが見つかりません。環境変数 MOSA_BIN_PATH または PATH を確認してください。"

  defp format_session_error({:not_found, path}),
    do: "mosa バイナリが見つかりません: #{path}"

  defp format_session_error({:not_executable, path}),
    do: "mosa バイナリに実行権限がありません: #{path}"

  defp format_session_error({:unsupported_version, version}),
    do: "非対応の mosa バージョンです（#{inspect(version)}）。"

  defp format_session_error(:startup_timeout),
    do: "mosa の起動がタイムアウトしました。"

  defp format_session_error(:version_check_timeout),
    do: "mosa のバージョン確認がタイムアウトしました。"

  defp format_session_error(:killed),
    do: "Mosa セッションが強制終了されました。「停止 / リセット」を押して再起動してください。"

  defp format_session_error(other),
    do: "Mosa セッションが停止しました（#{inspect(other)}）。「停止 / リセット」を押して再起動してください。"

  # クエリ入力欄の最大文字数を返す
  defp max_query_length, do: @max_query_length

  # sessionStorage 退避用のキーを返す
  defp editor_storage_key, do: @editor_storage_key

  # Monaco Editor の初期オプションを構築する
  defp editor_opts do
    Map.merge(LiveMonacoEditor.default_opts(), %{
      "language" => "plaintext",
      "automaticLayout" => true,
      "wordWrap" => "on",
      "minimap" => %{"enabled" => false}
    })
  end

  # ステータス表示用ラベルとバッジスタイルを返す
  defp status_label(:idle), do: "待機中"
  defp status_label(:running), do: "実行中..."
  defp status_label(:error), do: "エラー"

  defp status_badge_class(:idle), do: "badge-ghost"
  defp status_badge_class(:running), do: "badge-info"
  defp status_badge_class(:error), do: "badge-error"
end
