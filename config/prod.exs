import Config

# 静的アセットのダイジェスト済みマニフェスト（`MIX_ENV=prod mix assets.deploy` で生成）を参照し、
# ローカル専用リリースとしてコンパイル時既定でもループバック待受・オリジン制限を明示する。
# なお `:force_ssl` はコンパイル時設定が必須のためここで定義し、localhost / 127.0.0.1 は HTTP 許可とする。
config :mosa_ide, MosaIdeWeb.Endpoint,
  cache_static_manifest: "priv/static/cache_manifest.json",
  http: [ip: {127, 0, 0, 1}],
  check_origin: ["//localhost", "//127.0.0.1"],
  force_ssl: [
    rewrite_on: [:x_forwarded_proto],
    exclude: [
      hosts: ["localhost", "127.0.0.1"]
    ]
  ]

# Configure Swoosh API Client
config :swoosh, api_client: Swoosh.ApiClient.Req

# Disable Swoosh Local Memory Storage
config :swoosh, local: false

# Do not print debug messages in production
config :logger, level: :info

# Runtime production configuration, including reading
# of environment variables, is done on config/runtime.exs.
