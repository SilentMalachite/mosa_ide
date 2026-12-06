defmodule MosaIdeWeb.CompletionController do
  @moduledoc """
  Monaco Editor 向けの Prolog 補完辞書 JSON を配信するコントローラです。

  ## キャッシュ・安全性対策
  - SHA-256 ベースの `ETag` と `If-None-Match` 比較により、辞書内容に変更がない場合は
    `304 Not Modified` を返して不要な再転送を抑止します。
  - `cache-control: private, no-cache`、`x-content-type-options: nosniff`、
    `cross-origin-resource-policy: same-origin` を設定し、ブラウザ側の鮮度検証と
    クロスオリジン保護を徹底します。
  - 動的辞書の読み込みや JSON シリアライズ時に予期しない異常が発生した場合も
    HTTP 500 を返さず、静的カタログ（`source: "static"`）へフォールバックします。
  """

  use MosaIdeWeb, :controller

  alias MosaIde.{CompletionCatalog, CompletionLoader}

  @doc """
  補完辞書 JSON（`version`, `source`, `items`）を返します。

  リクエストヘッダ `If-None-Match` が現在の `ETag` と一致する場合は `304 Not Modified` を返します。
  """
  @spec index(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def index(conn, _params) do
    loader = Map.get(conn.private, :completion_loader, CompletionLoader)
    loader_opts = Map.get(conn.private, :completion_loader_opts, [])

    {body, etag} = load_encoded_response(loader, loader_opts)
    common_conn = put_common_headers(conn, etag)

    if if_none_match?(conn, etag) do
      send_resp(common_conn, :not_modified, "")
    else
      common_conn
      |> put_resp_content_type("application/json", "utf-8")
      |> send_resp(:ok, body)
    end
  end

  defp load_encoded_response(loader, loader_opts) do
    try do
      if is_atom(loader) and Code.ensure_loaded?(loader) and
           function_exported?(loader, :encoded_response, 1) do
        case loader.encoded_response(loader_opts) do
          %{body: body, etag: etag} when is_binary(body) and byte_size(body) > 0 ->
            if valid_etag?(etag) do
              {body, etag}
            else
              fallback_encoded_response()
            end

          _other ->
            fallback_encoded_response()
        end
      else
        load_from_json_payload(loader, loader_opts)
      end
    rescue
      _error -> fallback_encoded_response()
    catch
      :exit, _reason -> fallback_encoded_response()
      :throw, _value -> fallback_encoded_response()
    end
  end

  defp load_from_json_payload(loader, loader_opts) do
    case loader.json_payload(loader_opts) do
      %{"version" => version, "source" => source, "items" => items} = payload
      when is_binary(version) and is_binary(source) and is_list(items) ->
        case Jason.encode(payload) do
          {:ok, body} -> {body, build_etag(body)}
          {:error, _reason} -> fallback_encoded_response()
        end

      _other ->
        fallback_encoded_response()
    end
  end

  defp fallback_encoded_response do
    body =
      CompletionCatalog.static_entries()
      |> CompletionCatalog.to_json_payload(:static)
      |> Jason.encode!()

    {body, build_etag(body)}
  end

  defp valid_etag?(etag) do
    is_binary(etag) and String.valid?(etag) and
      not String.contains?(etag, ["\r", "\n", <<0>>]) and
      String.trim(etag) != ""
  end

  defp build_etag(body) do
    hash =
      :crypto.hash(:sha256, body)
      |> Base.encode16(case: :lower)

    ~s("#{hash}")
  end

  defp if_none_match?(conn, etag) do
    conn
    |> get_req_header("if-none-match")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&String.trim/1)
    |> Enum.any?(fn
      "*" -> true
      candidate -> strip_weak_prefix(candidate) == etag
    end)
  end

  defp strip_weak_prefix("W/" <> rest), do: rest
  defp strip_weak_prefix(other), do: other

  defp put_common_headers(conn, etag) do
    conn
    |> put_resp_header("cache-control", "private, no-cache")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("cross-origin-resource-policy", "same-origin")
    |> put_resp_header("etag", etag)
  end
end
