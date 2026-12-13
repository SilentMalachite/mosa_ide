defmodule MosaIde.ReleaseConfigTest do
  # 環境変数（PORT / PHX_SERVER / PHX_HOST / SECRET_KEY_BASE）を書き換えて
  # config/runtime.exs を評価するため非同期実行を無効化する
  use ExUnit.Case, async: false

  @runtime_config_path Path.expand("../../config/runtime.exs", __DIR__)
  @managed_env_vars ["PORT", "PHX_SERVER", "PHX_HOST", "SECRET_KEY_BASE"]

  setup do
    original_env =
      Map.new(@managed_env_vars, fn key -> {key, System.get_env(key)} end)

    Enum.each(@managed_env_vars, &System.delete_env/1)

    on_exit(fn ->
      Enum.each(original_env, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)

    :ok
  end

  describe "mix.exs のリリース定義とエイリアス" do
    @tag :tmp_dir
    test "bin/server はリンクを32段まで解決し、上限超過や循環では起動しない", %{tmp_dir: dir} do
      wrapper = Path.expand("../../rel/overlays/bin/server", __DIR__)
      File.write!(Path.join(dir, "mosa_ide"), "#!/bin/sh\necho \"$PHX_SERVER $1\"\n")
      File.chmod!(Path.join(dir, "mosa_ide"), 0o755)
      File.cp!(wrapper, Path.join(dir, "server"))

      for n <- 1..33 do
        target = if n == 1, do: "server", else: "link#{n - 1}"
        File.ln_s!(target, Path.join(dir, "link#{n}"))
      end

      File.ln_s!("loop", Path.join(dir, "loop"))

      # OS のリンク追跡上限に先に遮られないよう、$0 にリンクを渡して本体を読み込む。
      run = fn name ->
        System.cmd("sh", ["-c", ". \"$1\"", Path.join(dir, name), wrapper],
          stderr_to_stdout: true
        )
      end

      assert {"true start\n", 0} = run.("link32")

      for name <- ["link33", "loop"] do
        assert {message, 1} = run.(name)
        assert message =~ "32"
        refute message =~ "true start"
      end
    end

    test "Unix 向け mosa_ide リリース定義と runtime_tools 常駐設定が含まれる" do
      project = MosaIde.MixProject.project()
      releases = Keyword.fetch!(project, :releases)
      mosa_ide_release = Keyword.fetch!(releases, :mosa_ide)

      assert Keyword.get(mosa_ide_release, :include_executables_for) == [:unix]
      assert Keyword.get(mosa_ide_release, :applications) == [runtime_tools: :permanent]
    end

    test "assets.deploy が esbuild 前に compile を実行し、最後に phx.digest を行う" do
      aliases = MosaIde.MixProject.project() |> Keyword.fetch!(:aliases)
      deploy_steps = Keyword.fetch!(aliases, :"assets.deploy")

      compile_idx = Enum.find_index(deploy_steps, &(&1 == "compile"))
      esbuild_idx = Enum.find_index(deploy_steps, &String.starts_with?(&1, "esbuild "))
      digest_idx = Enum.find_index(deploy_steps, &(&1 == "phx.digest"))

      assert is_integer(compile_idx)
      assert is_integer(esbuild_idx)
      assert is_integer(digest_idx)
      assert compile_idx < esbuild_idx
      assert List.last(deploy_steps) == "phx.digest"
    end

    test "release.local エイリアスと preferred_envs が prod 向けに定義されている" do
      aliases = MosaIde.MixProject.project() |> Keyword.fetch!(:aliases)
      preferred_envs = MosaIde.MixProject.cli() |> Keyword.fetch!(:preferred_envs)

      assert Keyword.fetch!(aliases, :"release.local") == [
               "compile --warnings-as-errors",
               "assets.setup",
               "assets.deploy",
               "release --overwrite"
             ]

      assert Keyword.get(preferred_envs, :"release.local") == :prod
    end
  end

  describe "config/runtime.exs（prod ローカル起動設定）" do
    test "環境変数未設定時の既定値で 127.0.0.1:4000 限定待受と安全な一時 SECRET_KEY_BASE が設定される" do
      config1 = read_runtime_config(:prod)
      config2 = read_runtime_config(:prod)

      endpoint1 = get_endpoint_config(config1)
      endpoint2 = get_endpoint_config(config2)

      assert Keyword.get(endpoint1, :http) == [ip: {127, 0, 0, 1}, port: 4000]
      assert Keyword.get(endpoint1, :url) == [host: "localhost", port: 4000, scheme: "http"]
      assert Keyword.get(endpoint1, :check_origin) == ["//localhost", "//127.0.0.1"]
      refute Keyword.has_key?(endpoint1, :server)
      refute Keyword.has_key?(Keyword.fetch!(config1, :mosa_ide), :dns_cluster_query)

      secret1 = Keyword.fetch!(endpoint1, :secret_key_base)
      secret2 = Keyword.fetch!(endpoint2, :secret_key_base)

      assert is_binary(secret1)
      assert byte_size(secret1) >= 64
      assert byte_size(secret2) >= 64
      refute secret1 == secret2
    end

    test "SECRET_KEY_BASE の明示指定・空白フォールバック・不正値拒否を正しく処理する" do
      valid_secret = String.duplicate("a", 64)
      System.put_env("SECRET_KEY_BASE", "  #{valid_secret}  ")

      endpoint = read_runtime_config(:prod) |> get_endpoint_config()
      assert Keyword.fetch!(endpoint, :secret_key_base) == valid_secret

      System.put_env("SECRET_KEY_BASE", "   ")
      fallback_endpoint = read_runtime_config(:prod) |> get_endpoint_config()
      assert byte_size(Keyword.fetch!(fallback_endpoint, :secret_key_base)) >= 64

      System.put_env("SECRET_KEY_BASE", String.duplicate("a", 63))

      assert_raise ArgumentError, ~r/SECRET_KEY_BASE.*64/, fn ->
        read_runtime_config(:prod)
      end

      System.put_env("SECRET_KEY_BASE", valid_secret <> "\ninjected")

      assert_raise ArgumentError, ~r/SECRET_KEY_BASE/, fn ->
        read_runtime_config(:prod)
      end
    end

    test "PHX_SERVER の真偽値パースと不正値拒否が機能する" do
      for truthy <- ["true", "TRUE", "1", "yes", " on "] do
        System.put_env("PHX_SERVER", truthy)
        endpoint = read_runtime_config(:prod) |> get_endpoint_config()
        assert Keyword.get(endpoint, :server) == true
      end

      for falsy <- ["false", "FALSE", "0", "no", " off "] do
        System.put_env("PHX_SERVER", falsy)
        endpoint = read_runtime_config(:prod) |> get_endpoint_config()
        assert Keyword.get(endpoint, :server) == false
      end

      System.put_env("PHX_SERVER", "   ")
      blank_endpoint = read_runtime_config(:prod) |> get_endpoint_config()
      refute Keyword.has_key?(blank_endpoint, :server)

      System.put_env("PHX_SERVER", "invalid")

      assert_raise ArgumentError, ~r/PHX_SERVER/, fn ->
        read_runtime_config(:prod)
      end
    end

    test "PORT の上書きと範囲外・不正値の拒否が機能し、ループバック IP は維持される" do
      System.put_env("PORT", " 4567 ")
      endpoint = read_runtime_config(:prod) |> get_endpoint_config()

      assert Keyword.get(endpoint, :http) == [ip: {127, 0, 0, 1}, port: 4567]
      assert Keyword.get(endpoint, :url) == [host: "localhost", port: 4567, scheme: "http"]

      System.put_env("PORT", "   ")
      default_endpoint = read_runtime_config(:prod) |> get_endpoint_config()
      assert Keyword.get(default_endpoint, :http) == [ip: {127, 0, 0, 1}, port: 4000]

      for invalid_port <- ["0", "65536", "-1", "abc", "4000px"] do
        System.put_env("PORT", invalid_port)

        assert_raise ArgumentError, ~r/PORT/, fn ->
          read_runtime_config(:prod)
        end
      end
    end

    test "PHX_HOST は localhost / 127.0.0.1 のみ許可し外部ホスト指定を拒否する" do
      System.put_env("PHX_HOST", " 127.0.0.1 ")
      endpoint = read_runtime_config(:prod) |> get_endpoint_config()

      assert Keyword.get(endpoint, :url) == [host: "127.0.0.1", port: 4000, scheme: "http"]
      assert Keyword.get(endpoint, :check_origin) == ["//localhost", "//127.0.0.1"]

      System.put_env("PHX_HOST", " LOCALHOST ")
      localhost_endpoint = read_runtime_config(:prod) |> get_endpoint_config()

      assert Keyword.get(localhost_endpoint, :url) == [
               host: "localhost",
               port: 4000,
               scheme: "http"
             ]

      System.put_env("PHX_HOST", "   ")
      blank_endpoint = read_runtime_config(:prod) |> get_endpoint_config()
      assert Keyword.get(blank_endpoint, :url) == [host: "localhost", port: 4000, scheme: "http"]

      for external_host <- ["0.0.0.0", "example.com", "::", "localhost:4000"] do
        System.put_env("PHX_HOST", external_host)

        assert_raise ArgumentError, ~r/PHX_HOST/, fn ->
          read_runtime_config(:prod)
        end
      end
    end

    test "test 環境では PORT 未指定時に config/test.exs のポートを上書きしない" do
      test_config = read_runtime_config(:test)
      assert get_in(test_config, [:mosa_ide, MosaIdeWeb.Endpoint, :http]) == nil

      System.put_env("PORT", "4999")
      explicit_test_config = read_runtime_config(:test)
      assert get_in(explicit_test_config, [:mosa_ide, MosaIdeWeb.Endpoint, :http]) == [port: 4999]
    end
  end

  defp read_runtime_config(env) do
    Config.Reader.read!(@runtime_config_path, env: env)
  end

  defp get_endpoint_config(config) do
    config
    |> Keyword.fetch!(:mosa_ide)
    |> Keyword.fetch!(MosaIdeWeb.Endpoint)
  end
end
