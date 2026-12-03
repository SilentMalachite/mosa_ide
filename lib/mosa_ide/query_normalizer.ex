defmodule MosaIde.QueryNormalizer do
  @moduledoc """
  Prolog クエリ文字列を `mosa` REPL（`MOSA_TRANSCRIPT=1`）へ送信する前に正規化する純粋関数モジュールです。

  以下の前処理を単一パスで行います。
  - 改行コード（`\\r\\n` / `\\r`）の `\\n` 統一
  - クォート外にある行末コメント（`% ...`）およびブロックコメント（`/* ... */`）の除去
  - シングルクォート（`'...'`）、ダブルクォート（`"..."`）、バッククォート（`` `...` ``）、
    および文字コード記法（`0'a`, `0'%`, `0'''`, `0'\\'`, `0'.` 等）の保護
  - クォート外の空行・コメント単独行の除去
  - クォート内のエスケープされていない生改行の事前検出（`\` による継続行エスケープ `\\\n` は保持）
  - 閉じていないクォートおよび閉じていないブロックコメントの事前検出
  - 1 回の入力に含まれる複数ゴール（文末ピリオド後に別のゴールが続く入力）の事前検出
  - 末尾の文末ピリオド（`.`）の有無判定と自動補完（末尾が graphic 記号トークンの場合は `" ."` を補完）
  """

  @type error_reason ::
          :empty_query
          | :unterminated_quote
          | :unterminated_comment
          | :newline_in_quote
          | :multiple_goals

  @typep scan_state ::
           :normal
           | :single_quote
           | :double_quote
           | :back_quote
           | :block_comment
           | :line_comment

  @typep token_kind :: :none | :period | :other

  @typep acc :: %{
           lines: [String.t()],
           line: iodata(),
           line_has_content?: boolean(),
           last_token: token_kind(),
           last_token_graphic?: boolean(),
           completed_goal?: boolean(),
           prev_ident?: boolean(),
           prev_graphic?: boolean()
         }

  @doc """
  Prolog クエリ文字列を正規化し、単一ゴールの末尾ピリオド付き文字列を返します。

  ## エラー
  - `{:error, :empty_query}` - 空白やコメントのみで有効なクエリが含まれない場合
  - `{:error, :unterminated_quote}` - シングルクォート・ダブルクォート・バッククォートが閉じていない場合
  - `{:error, :unterminated_comment}` - ブロックコメント `/* ... */` が閉じていない場合
  - `{:error, :newline_in_quote}` - クォート内に `\\` で継続されていない生改行が含まれる場合
  - `{:error, :multiple_goals}` - 文末ピリオドの後に 2 つ目以降のゴールが含まれる場合
  """
  @spec normalize(String.t()) :: {:ok, String.t()} | {:error, error_reason()}
  def normalize(query_string) when is_binary(query_string) do
    normalized_newlines =
      query_string
      |> String.replace("\r\n", "\n")
      |> String.replace("\r", "\n")

    initial_acc = %{
      lines: [],
      line: [],
      line_has_content?: false,
      last_token: :none,
      last_token_graphic?: false,
      completed_goal?: false,
      prev_ident?: false,
      prev_graphic?: false
    }

    case scan(normalized_newlines, :normal, initial_acc) do
      {:ok, final_acc} ->
        build_result(final_acc)

      {:error, _reason} = error ->
        error
    end
  end

  # スキャン終端時の状態確認
  @spec scan(binary(), scan_state(), acc()) :: {:ok, acc()} | {:error, error_reason()}
  defp scan("", state, _acc) when state in [:single_quote, :double_quote, :back_quote] do
    {:error, :unterminated_quote}
  end

  defp scan("", :block_comment, _acc) do
    {:error, :unterminated_comment}
  end

  defp scan("", state, acc) when state in [:normal, :line_comment] do
    {:ok, flush_line(acc)}
  end

  # :normal（クォート外・コメント外）
  defp scan("/*" <> rest, :normal, acc) do
    next_acc = %{
      acc
      | line: [" " | acc.line],
        prev_ident?: false,
        prev_graphic?: false
    }

    scan(rest, :block_comment, next_acc)
  end

  defp scan("%" <> rest, :normal, acc) do
    next_acc = %{acc | prev_ident?: false, prev_graphic?: false}
    scan(rest, :line_comment, next_acc)
  end

  defp scan("\n" <> rest, :normal, acc) do
    scan(rest, :normal, flush_line(acc))
  end

  defp scan(<<ws, rest::binary>>, :normal, acc) when ws in [?\s, ?\t] do
    next_acc = %{
      acc
      | line: [<<ws>> | acc.line],
        prev_ident?: false,
        prev_graphic?: false
    }

    scan(rest, :normal, next_acc)
  end

  defp scan("\u3000" <> rest, :normal, acc) do
    next_acc = %{
      acc
      | line: ["\u3000" | acc.line],
        prev_ident?: false,
        prev_graphic?: false
    }

    scan(rest, :normal, next_acc)
  end

  # 文末ピリオド確定後に空白・コメント以外のトークンが現れた場合は複数ゴールとして拒否する
  defp scan(_non_empty, :normal, %{completed_goal?: true}) do
    {:error, :multiple_goals}
  end

  # 文字コード記法（直前が識別子/数字でない単語境界の 0' のみ対象）
  # 0''' は 0' に続く ''（シングルクォート文字コード 39）として 4 文字まとめて消費する
  defp scan(<<"0'''", rest::binary>>, :normal, %{prev_ident?: false} = acc) do
    next_acc = %{
      acc
      | line: ["0'''" | acc.line],
        line_has_content?: true,
        last_token: :other,
        last_token_graphic?: false,
        prev_ident?: false,
        prev_graphic?: false
    }

    scan(rest, :normal, next_acc)
  end

  defp scan(<<"0'\\", c::utf8, rest::binary>>, :normal, %{prev_ident?: false} = acc) do
    next_acc = %{
      acc
      | line: [<<"0'\\", c::utf8>> | acc.line],
        line_has_content?: true,
        last_token: :other,
        last_token_graphic?: false,
        prev_ident?: false,
        prev_graphic?: false
    }

    scan(rest, :normal, next_acc)
  end

  defp scan(<<"0'", c::utf8, rest::binary>>, :normal, %{prev_ident?: false} = acc)
       when c != ?\n do
    next_acc = %{
      acc
      | line: [<<"0'", c::utf8>> | acc.line],
        line_has_content?: true,
        last_token: :other,
        last_token_graphic?: false,
        prev_ident?: false,
        prev_graphic?: false
    }

    scan(rest, :normal, next_acc)
  end

  defp scan("'" <> rest, :normal, acc) do
    scan(rest, :single_quote, enter_quote(acc, "'"))
  end

  defp scan("\"" <> rest, :normal, acc) do
    scan(rest, :double_quote, enter_quote(acc, "\""))
  end

  defp scan("`" <> rest, :normal, acc) do
    scan(rest, :back_quote, enter_quote(acc, "`"))
  end

  defp scan("." <> rest, :normal, acc) do
    full_stop? = not acc.prev_graphic? and follows_full_stop?(rest)
    token_kind = if full_stop?, do: :period, else: :other

    next_acc = %{
      acc
      | line: ["." | acc.line],
        line_has_content?: true,
        last_token: token_kind,
        last_token_graphic?: not full_stop?,
        completed_goal?: full_stop?,
        prev_ident?: false,
        prev_graphic?: true
    }

    scan(rest, :normal, next_acc)
  end

  defp scan(<<c::utf8, rest::binary>>, :normal, acc) do
    graphic? = graphic_char?(c)

    next_acc = %{
      acc
      | line: [<<c::utf8>> | acc.line],
        line_has_content?: true,
        last_token: :other,
        last_token_graphic?: graphic?,
        prev_ident?: ident_char?(c),
        prev_graphic?: graphic?
    }

    scan(rest, :normal, next_acc)
  end

  defp scan(<<byte, rest::binary>>, :normal, acc) do
    next_acc = %{
      acc
      | line: [<<byte>> | acc.line],
        line_has_content?: true,
        last_token: :other,
        last_token_graphic?: false,
        prev_ident?: false,
        prev_graphic?: false
    }

    scan(rest, :normal, next_acc)
  end

  # :single_quote（`\\\n` 継続行およびエスケープを保持し、生の改行は拒否する）
  defp scan("\\\\" <> rest, :single_quote, acc) do
    scan(rest, :single_quote, %{acc | line: ["\\\\" | acc.line]})
  end

  defp scan("\\'" <> rest, :single_quote, acc) do
    scan(rest, :single_quote, %{acc | line: ["\\'" | acc.line]})
  end

  defp scan("\\\n" <> rest, :single_quote, acc) do
    scan(rest, :single_quote, %{acc | line: ["\\\n" | acc.line]})
  end

  defp scan("\n" <> _rest, :single_quote, _acc) do
    {:error, :newline_in_quote}
  end

  defp scan("''" <> rest, :single_quote, acc) do
    scan(rest, :single_quote, %{acc | line: ["''" | acc.line]})
  end

  defp scan("'" <> rest, :single_quote, acc) do
    scan(rest, :normal, leave_quote(acc, "'"))
  end

  defp scan(<<c::utf8, rest::binary>>, :single_quote, acc) do
    scan(rest, :single_quote, %{acc | line: [<<c::utf8>> | acc.line]})
  end

  defp scan(<<byte, rest::binary>>, :single_quote, acc) do
    scan(rest, :single_quote, %{acc | line: [<<byte>> | acc.line]})
  end

  # :double_quote
  defp scan("\\\\" <> rest, :double_quote, acc) do
    scan(rest, :double_quote, %{acc | line: ["\\\\" | acc.line]})
  end

  defp scan("\\\"" <> rest, :double_quote, acc) do
    scan(rest, :double_quote, %{acc | line: ["\\\"" | acc.line]})
  end

  defp scan("\\\n" <> rest, :double_quote, acc) do
    scan(rest, :double_quote, %{acc | line: ["\\\n" | acc.line]})
  end

  defp scan("\n" <> _rest, :double_quote, _acc) do
    {:error, :newline_in_quote}
  end

  defp scan("\"\"" <> rest, :double_quote, acc) do
    scan(rest, :double_quote, %{acc | line: ["\"\"" | acc.line]})
  end

  defp scan("\"" <> rest, :double_quote, acc) do
    scan(rest, :normal, leave_quote(acc, "\""))
  end

  defp scan(<<c::utf8, rest::binary>>, :double_quote, acc) do
    scan(rest, :double_quote, %{acc | line: [<<c::utf8>> | acc.line]})
  end

  defp scan(<<byte, rest::binary>>, :double_quote, acc) do
    scan(rest, :double_quote, %{acc | line: [<<byte>> | acc.line]})
  end

  # :back_quote
  defp scan("\\\\" <> rest, :back_quote, acc) do
    scan(rest, :back_quote, %{acc | line: ["\\\\" | acc.line]})
  end

  defp scan("\\`" <> rest, :back_quote, acc) do
    scan(rest, :back_quote, %{acc | line: ["\\`" | acc.line]})
  end

  defp scan("\\\n" <> rest, :back_quote, acc) do
    scan(rest, :back_quote, %{acc | line: ["\\\n" | acc.line]})
  end

  defp scan("\n" <> _rest, :back_quote, _acc) do
    {:error, :newline_in_quote}
  end

  defp scan("``" <> rest, :back_quote, acc) do
    scan(rest, :back_quote, %{acc | line: ["``" | acc.line]})
  end

  defp scan("`" <> rest, :back_quote, acc) do
    scan(rest, :normal, leave_quote(acc, "`"))
  end

  defp scan(<<c::utf8, rest::binary>>, :back_quote, acc) do
    scan(rest, :back_quote, %{acc | line: [<<c::utf8>> | acc.line]})
  end

  defp scan(<<byte, rest::binary>>, :back_quote, acc) do
    scan(rest, :back_quote, %{acc | line: [<<byte>> | acc.line]})
  end

  # :block_comment（開始時に空白 1 文字を出力済みのため */ まで読み飛ばす）
  defp scan("*/" <> rest, :block_comment, acc) do
    scan(rest, :normal, acc)
  end

  defp scan(<<_c::utf8, rest::binary>>, :block_comment, acc) do
    scan(rest, :block_comment, acc)
  end

  defp scan(<<_byte, rest::binary>>, :block_comment, acc) do
    scan(rest, :block_comment, acc)
  end

  # :line_comment（改行で行を確定して :normal へ戻る）
  defp scan("\n" <> rest, :line_comment, acc) do
    scan(rest, :normal, flush_line(acc))
  end

  defp scan(<<_c::utf8, rest::binary>>, :line_comment, acc) do
    scan(rest, :line_comment, acc)
  end

  defp scan(<<_byte, rest::binary>>, :line_comment, acc) do
    scan(rest, :line_comment, acc)
  end

  defp enter_quote(acc, quote_char) do
    %{
      acc
      | line: [quote_char | acc.line],
        line_has_content?: true,
        last_token: :other,
        last_token_graphic?: false,
        prev_ident?: false,
        prev_graphic?: false
    }
  end

  defp leave_quote(acc, quote_char) do
    %{
      acc
      | line: [quote_char | acc.line],
        last_token: :other,
        last_token_graphic?: false,
        prev_ident?: false,
        prev_graphic?: false
    }
  end

  # 有効内容を含む行のみ確定し、空行やコメント単独行は除外する
  defp flush_line(%{line_has_content?: true} = acc) do
    line_text =
      acc.line
      |> Enum.reverse()
      |> IO.iodata_to_binary()
      |> String.trim_trailing()

    %{
      acc
      | lines: [line_text | acc.lines],
        line: [],
        line_has_content?: false,
        prev_ident?: false,
        prev_graphic?: false
    }
  end

  defp flush_line(acc) do
    %{
      acc
      | line: [],
        line_has_content?: false,
        prev_ident?: false,
        prev_graphic?: false
    }
  end

  defp build_result(%{lines: []}), do: {:error, :empty_query}
  defp build_result(%{last_token: :none}), do: {:error, :empty_query}

  defp build_result(%{lines: lines, last_token: last_token, last_token_graphic?: graphic?}) do
    cleaned =
      lines
      |> Enum.reverse()
      |> Enum.join("\n")
      |> String.trim()

    case {last_token, graphic?} do
      {:period, _} -> {:ok, cleaned}
      {:other, true} -> {:ok, cleaned <> " ."}
      {:other, false} -> {:ok, cleaned <> "."}
    end
  end

  # ISO Prolog の文末ピリオド（full-stop）条件: 直後が EOF・レイアウト文字・コメント開始のいずれか
  defp follows_full_stop?(""), do: true
  defp follows_full_stop?(<<ws, _::binary>>) when ws in [?\s, ?\t, ?\n], do: true
  defp follows_full_stop?("\u3000" <> _), do: true
  defp follows_full_stop?("%" <> _), do: true
  defp follows_full_stop?("/*" <> _), do: true
  defp follows_full_stop?(_other), do: false

  defp ident_char?(c)
       when c in ?0..?9 or c in ?A..?Z or c in ?a..?z or c == ?_ do
    true
  end

  # 日本語（かな・漢字等）の識別子直後にある 0' を文字コード記法と誤認しないため非 ASCII 識別子も許可する
  defp ident_char?(c)
       when c >= 0x80 and c not in [0x00A0, 0x3000, 0xFEFF] and
              c not in 0x2000..0x200B and c not in 0x2028..0x2029 and
              c not in 0x3001..0x303F and c not in 0xFF01..0xFF0F and
              c not in 0xFF1A..0xFF20 and c not in 0xFF3B..0xFF40 and
              c not in 0xFF5B..0xFF65 do
    true
  end

  defp ident_char?(_c), do: false

  # ISO Prolog の graphic char 集合
  defp graphic_char?(c)
       when c in [?#, ?$, ?&, ?*, ?+, ?-, ?., ?/, ?:, ?<, ?=, ?>, ??, ?@, ?^, ?~, ?\\] do
    true
  end

  defp graphic_char?(_c), do: false
end
