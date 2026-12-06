defmodule MosaIdeWeb.BuildArtifactController do
  @moduledoc """
  `MosaIde.BuildArtifactStore` に一時保管されたビルド成果物（ネイティブ実行ファイル）を
  安全にダウンロード配信するコントローラです。

  ## セキュリティ対策
  - 不透明トークンにより成果物を参照し、エラー応答にも内部保管パスやトークンを含めません。
  - `content-type: application/octet-stream` および `content-disposition: attachment` を強制し、
    `charset` を付与しないことでブラウザ上での誤解釈やスクリプト実行（XSS）を防ぎます。
  - `cache-control: no-store, private` と `cross-origin-resource-policy: same-origin` を設定し、
    ローカル成果物の不要なキャッシュおよびクロスオリジン読み込みを防ぎます。
  """

  use MosaIdeWeb, :controller

  alias MosaIde.BuildArtifactStore

  @doc """
  指定されたトークンに対応するビルド成果物をダウンロード応答として返します。
  """
  @spec download(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def download(conn, %{"token" => token}) when is_binary(token) do
    store = Map.get(conn.private, :build_artifact_store, BuildArtifactStore)

    case BuildArtifactStore.fetch(token, server: store) do
      {:ok, artifact} ->
        send_artifact_file(conn, artifact)

      {:error, :not_found} ->
        send_not_found(conn)

      {:error, :not_running} ->
        send_service_unavailable(conn)

      {:error, _reason} ->
        send_internal_error(conn)
    end
  end

  def download(conn, _params), do: send_not_found(conn)

  defp send_artifact_file(conn, artifact) do
    download_conn =
      conn
      |> put_common_security_headers()
      |> put_resp_header("x-artifact-sha256", artifact.sha256)

    send_download(download_conn, {:file, artifact.path},
      filename: artifact.output_name,
      content_type: "application/octet-stream",
      charset: nil,
      disposition: :attachment,
      encode: true
    )
  rescue
    e in [File.Error, ErlangError] ->
      handle_send_rescue(conn, e, __STACKTRACE__)

    e in MatchError ->
      case e.term do
        {:error, _reason} -> handle_send_rescue(conn, e, __STACKTRACE__)
        _other -> reraise e, __STACKTRACE__
      end
  end

  # fetch/2 と send_download/3 の間の極小 TOCTOU 窓でファイルが消えた場合は 404 へフォールバックする。
  # ただし Elixir の conn は不変なため、送信済み判定には {:plug_conn, :sent} メッセージも確認する。
  defp handle_send_rescue(conn, exception, stacktrace) do
    receive do
      {:plug_conn, :sent} ->
        send(self(), {:plug_conn, :sent})
        reraise exception, stacktrace
    after
      0 ->
        if conn.state in [:unset, :set] do
          send_not_found(conn)
        else
          reraise exception, stacktrace
        end
    end
  end

  defp send_not_found(conn) do
    send_plain_error(conn, :not_found, "指定されたビルド成果物が見つからないか、有効期限が切れています。")
  end

  defp send_service_unavailable(conn) do
    send_plain_error(conn, :service_unavailable, "ビルド成果物ストアが利用できません。")
  end

  defp send_internal_error(conn) do
    send_plain_error(conn, :internal_server_error, "ビルド成果物の取得に失敗しました。")
  end

  defp send_plain_error(conn, status, message) do
    conn
    |> put_common_security_headers()
    |> put_resp_content_type("text/plain", "utf-8")
    |> send_resp(status, message)
  end

  defp put_common_security_headers(conn) do
    conn
    |> put_resp_header("cache-control", "no-store, private")
    |> put_resp_header("cross-origin-resource-policy", "same-origin")
  end
end
