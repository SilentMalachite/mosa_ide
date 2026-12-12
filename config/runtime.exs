import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/mosa_ide start
#
# Alternatively, use the generated `bin/server` wrapper script that
# automatically sets `PHX_SERVER=true`.
parse_bool_env = fn env_var ->
  case System.get_env(env_var) do
    nil ->
      :unset

    raw ->
      case raw |> String.trim() |> String.downcase() do
        "" ->
          :unset

        value when value in ["true", "1", "yes", "on"] ->
          {:ok, true}

        value when value in ["false", "0", "no", "off"] ->
          {:ok, false}

        _other ->
          raise ArgumentError,
                "環境変数 #{env_var} には true/false（または 1/0, yes/no, on/off）を指定してください（指定値: #{inspect(raw)}）。"
      end
  end
end

parse_port_env = fn default_port ->
  case System.get_env("PORT") do
    nil ->
      {:default, default_port}

    raw ->
      trimmed = String.trim(raw)

      if trimmed == "" do
        {:default, default_port}
      else
        case Integer.parse(trimmed) do
          {parsed, ""} when parsed in 1..65535 ->
            {:explicit, parsed}

          _other ->
            raise ArgumentError,
                  "環境変数 PORT には 1〜65535 の整数を指定してください（指定値: #{inspect(raw)}）。"
        end
      end
  end
end

case parse_bool_env.("PHX_SERVER") do
  {:ok, enabled?} ->
    config :mosa_ide, MosaIdeWeb.Endpoint, server: enabled?

  :unset ->
    :ok
end

{port_source, port} = parse_port_env.(4000)

# test 環境では config/test.exs の既定ポート（4002）を尊重し、PORT 明示時のみ上書きする
if config_env() != :test or port_source == :explicit do
  config :mosa_ide, MosaIdeWeb.Endpoint, http: [port: port]
end

if config_env() == :dev do
  # Elixir 1.18 でも設定を展開できるよう、対応バージョンでのみ E を実行時に指定する。
  regex_options = if Version.match?(System.version(), ">= 1.19.3"), do: "E", else: ""

  # Reload browser tabs when matching files change.
  config :mosa_ide, MosaIdeWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        # Static assets, except user uploads
        Regex.compile!(
          ~S"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$",
          regex_options
        ),
        # Gettext translations
        Regex.compile!(~S"priv/gettext/.*\.po$", regex_options),
        # Router, Controllers, LiveViews and LiveComponents
        Regex.compile!(~S"lib/mosa_ide_web/router\.ex$", regex_options),
        Regex.compile!(
          ~S"lib/mosa_ide_web/(controllers|live|components)/.*\.(ex|heex)$",
          regex_options
        )
      ]
    ]
end

if config_env() == :prod do
  # ローカル専用 Web IDE のため、SECRET_KEY_BASE が未指定・空文字の場合は
  # 起動ごとに 64 バイト以上の暗号論的乱数から一時鍵を自動生成する。
  # セッション署名を再起動後も維持したい場合は 64 バイト以上の SECRET_KEY_BASE を明示指定する。
  secret_key_base =
    case System.get_env("SECRET_KEY_BASE") do
      nil ->
        :crypto.strong_rand_bytes(64) |> Base.url_encode64(padding: false)

      raw ->
        trimmed = String.trim(raw)

        cond do
          trimmed == "" ->
            :crypto.strong_rand_bytes(64) |> Base.url_encode64(padding: false)

          String.contains?(trimmed, ["\n", "\r", <<0>>]) ->
            raise ArgumentError,
                  "環境変数 SECRET_KEY_BASE に改行文字や NUL バイトは指定できません。"

          byte_size(trimmed) < 64 ->
            raise ArgumentError,
                  "環境変数 SECRET_KEY_BASE は 64 バイト以上を指定してください（`mix phx.gen.secret` で生成できます）。"

          true ->
            trimmed
        end
    end

  # ループバック専用 Web IDE のため、PHX_HOST は localhost または 127.0.0.1 のみを許可する
  host =
    case System.get_env("PHX_HOST") do
      nil ->
        "localhost"

      raw ->
        case raw |> String.trim() |> String.downcase() do
          "" ->
            "localhost"

          allowed when allowed in ["localhost", "127.0.0.1"] ->
            allowed

          _other ->
            raise ArgumentError,
                  "環境変数 PHX_HOST にはローカル専用の localhost または 127.0.0.1 のみ指定できます（指定値: #{inspect(raw)}）。"
        end
    end

  # 単一ノードのローカル実行専用のためクラスタリングは無効化する
  config :mosa_ide, :dns_cluster_query, :ignore

  config :mosa_ide, MosaIdeWeb.Endpoint,
    url: [host: host, port: port, scheme: "http"],
    # localhost と 127.0.0.1 の双方からの接続を許可しつつ、外部オリジンからの WebSocket 接続を遮断する
    check_origin: ["//localhost", "//127.0.0.1"],
    http: [
      # ローカル専用 Web IDE のため、prod 環境でもループバック（127.0.0.1）のみにバインドする。
      # Prolog 処理系はホストのファイル入出力を実行でき、認証・同時セッション数上限を持たないため、
      # 外部ネットワークへ直接公開しないこと。
      ip: {127, 0, 0, 1},
      port: port
    ],
    secret_key_base: secret_key_base

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :mosa_ide, MosaIdeWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :mosa_ide, MosaIdeWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.

  # ## Configuring the mailer
  #
  # In production you need to configure the mailer to use a different adapter.
  # Here is an example configuration for Mailgun:
  #
  #     config :mosa_ide, MosaIde.Mailer,
  #       adapter: Swoosh.Adapters.Mailgun,
  #       api_key: System.get_env("MAILGUN_API_KEY"),
  #       domain: System.get_env("MAILGUN_DOMAIN")
  #
  # Most non-SMTP adapters require an API client. Swoosh supports Req, Hackney,
  # and Finch out-of-the-box. This configuration is typically done at
  # compile-time in your config/prod.exs:
  #
  #     config :swoosh, :api_client, Swoosh.ApiClient.Req
  #
  # See https://swoosh.hexdocs.pm/Swoosh.html#module-installation for details.
end
