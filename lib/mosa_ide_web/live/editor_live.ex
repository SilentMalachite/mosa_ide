defmodule MosaIdeWeb.EditorLive do
  @moduledoc """
  Mosa-Prolog Web IDE のメインエディタ画面（LiveView）。

  左ペインに Monaco Editor を用いたコードエディタ、右ペインにクエリ入力欄と
  出力パネルを配置する。文字入力はクライアント側で完結させ、送信操作時のみ
  サーバーへイベントを通知する。
  """
  use MosaIdeWeb, :live_view

  require Logger

  # クエリ入力と出力履歴の安全上限
  @max_query_length 4_096
  @max_query_bytes 65_536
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
    {:ok,
     socket
     |> assign(:page_title, "エディタ")
     |> assign(:initial_code, @initial_code)
     |> assign(:query_form, to_form(%{"expression" => "grandparent(alice, Who)."}, as: :query))
     |> assign(:has_outputs?, false)
     |> assign(:next_output_id, 1)
     |> assign(:status, :idle)
     |> stream(:outputs, [], dom_id: &"output-entry-#{&1.id}")}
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
          <span class="badge badge-sm badge-ghost">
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
                    class="btn btn-primary min-h-11"
                  >
                    実行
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
        export default {
          mounted() {
            this.storageKey = this.el.dataset.storageKey || "mosa_ide:editor:main.pl"
            this.editor = null
            this.saveTimer = null
            this.contentDisposable = null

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

              this.contentDisposable = editor.onDidChangeModelContent(() => {
                this.scheduleSave()
              })
            }

            this.el.addEventListener("lme:editor_mounted", this.onEditorMounted)
            window.addEventListener("pagehide", this.saveNow)
          },

          destroyed() {
            this.saveNow()
            this.el.removeEventListener("lme:editor_mounted", this.onEditorMounted)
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
  def handle_event("run_query", %{"query" => %{"expression" => expression}}, socket)
      when is_binary(expression) do
    case validate_query_length(expression) do
      {:error, message} ->
        {:noreply,
         append_output(socket, %{
           kind: :error,
           query: "",
           body: message
         })}

      :ok ->
        trimmed = String.trim(expression)

        attrs =
          if trimmed == "" do
            %{
              kind: :error,
              query: "",
              body: "クエリを入力してください（例: X = hello.）。"
            }
          else
            %{
              kind: :info,
              query: trimmed,
              body: "（プレビュー表示）バックエンド実行連携は Step 4 で有効化されます。"
            }
          end

        {:noreply,
         socket
         |> append_output(attrs)
         |> assign(:query_form, to_form(%{"expression" => expression}, as: :query))}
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
    {:noreply,
     socket
     |> stream(:outputs, [], reset: true)
     |> assign(:has_outputs?, false)
     |> assign(:status, :idle)}
  end

  # 未知のイベント名で LiveView がクラッシュし、編集中のコードが失われるのを防ぐ
  def handle_event(event, _params, socket) do
    Logger.warning("EditorLive で未知のイベントを受信しました: #{inspect(event)}")
    {:noreply, socket}
  end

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

  # ステータス表示用ラベルを返す
  defp status_label(:idle), do: "待機中"
end
