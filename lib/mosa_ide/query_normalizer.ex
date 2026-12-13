defmodule MosaIde.QueryNormalizer do
  @moduledoc """
  Prolog クエリ文字列を `mosa` REPL（`MOSA_TRANSCRIPT=1`）へ送信する前に正規化する純粋関数モジュールです。

  以下の前処理を単一パスで行います。
  - 不正な UTF-8 バイト列およびヌルバイト（`<<0>>`）の事前拒否
  - 改行コード（`\\r\\n` / `\\r`）の `\\n` 統一
  - クォート外にある行末コメント（`% ...`）およびブロックコメント（`/* ... */`）の除去
  - シングルクォート（`'...'`）、ダブルクォート（`"..."`）、バッククォート（`` `...` ``）、
    ISO 16進／8進エスケープ（`\\x<hex>\\` / `\\<octal>\\`）、
    文字コード記法（`0'a`, `0'%`, `0'''`, `0'\\'`, `0'.`, `0'\\x41\\` 等）、
    および基数付き整数リテラル（`16'ff`, `2'1010`, `36'zZ` 等）の保護
  - クォート外の空行・コメント単独行の除去と単一行連結（REPL 行単位エラー時の 2 行目以降独立実行を防止）
  - クォート内のエスケープされていない生改行の事前検出（`\\` による継続行エスケープ `\\\\\\n` は ISO 規則に従い空文字へ畳み込み）
  - 閉じていないクォートおよび閉じていないブロックコメントの事前検出
  - 1 回の入力に含まれる複数ゴール（文末ピリオド後に別のゴールが続く入力）の事前検出
  - 末尾の文末ピリオド（`.`）の有無判定と自動補完（末尾が graphic 記号トークンの場合は `" ."` を補完）
  """

  require MosaIde.PrologLexer, as: PrologLexer

  @type error_reason ::
          :invalid_utf8
          | :invalid_query
          | :empty_query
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
           line: [String.t()],
           line_has_content?: boolean(),
           last_token: token_kind(),
           last_token_graphic?: boolean(),
           completed_goal?: boolean(),
           prev_ident?: boolean(),
           prev_graphic?: boolean()
         }

  @doc """
  Prolog クエリ文字列を正規化し、改行を含まない単一ゴールの末尾ピリオド付き文字列を返します。

  ## エラー
  - `{:error, :invalid_utf8}` - 有効な UTF-8 でないバイト列を含む場合
  - `{:error, :invalid_query}` - ヌルバイト（`<<0>>`）を含む場合
  - `{:error, :empty_query}` - 空白やコメントのみで有効なクエリが含まれない場合
  - `{:error, :unterminated_quote}` - シングルクォート・ダブルクォート・バッククォートが閉じていない場合
  - `{:error, :unterminated_comment}` - ブロックコメント `/* ... */` が閉じていない場合
  - `{:error, :newline_in_quote}` - クォート内に `\\` で継続されていない生改行が含まれる場合
  - `{:error, :multiple_goals}` - 文末ピリオドの後に 2 つ目以降のゴールが含まれる場合
  """
  @spec normalize(String.t()) :: {:ok, String.t()} | {:error, error_reason()}
  def normalize(query_string) when is_binary(query_string) do
    cond do
      not String.valid?(query_string) ->
        {:error, :invalid_utf8}

      String.contains?(query_string, <<0>>) ->
        {:error, :invalid_query}

      true ->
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

  defp scan(<<ws::utf8, rest::binary>>, :normal, acc) when PrologLexer.is_layout_char(ws) do
    next_acc = %{
      acc
      | line: [<<ws::utf8>> | acc.line],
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
  defp scan(<<"0'", _::binary>> = bin, :normal, %{prev_ident?: false} = acc) do
    case PrologLexer.consume_char_code_literal(bin) do
      {:ok, literal, rest} ->
        next_acc = %{
          acc
          | line: [literal | acc.line],
            line_has_content?: true,
            last_token: :other,
            last_token_graphic?: false,
            prev_ident?: false,
            prev_graphic?: false
        }

        scan(rest, :normal, next_acc)

      :nomatch ->
        <<"0", rest::binary>> = bin
        scan_normal_char(?0, rest, acc)
    end
  end

  # 基数付き整数リテラル（直前が識別子/数字でない単語境界の <2..36>'<digits> のみ対象）
  defp scan(<<c, _::binary>> = bin, :normal, %{prev_ident?: false} = acc) when c in ?0..?9 do
    case PrologLexer.consume_radix_integer_literal(bin) do
      {:ok, literal, rest} ->
        next_acc = %{
          acc
          | line: [literal | acc.line],
            line_has_content?: true,
            last_token: :other,
            last_token_graphic?: false,
            prev_ident?: true,
            prev_graphic?: false
        }

        scan(rest, :normal, next_acc)

      :nomatch ->
        <<digit, rest::binary>> = bin
        scan_normal_char(digit, rest, acc)
    end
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
    full_stop? = not acc.prev_graphic? and PrologLexer.follows_full_stop?(rest)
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
    scan_normal_char(c, rest, acc)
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

  # クォート内（:single_quote / :double_quote / :back_quote）の共通エスケープ・改行判定
  defp scan(<<"\\", _::binary>> = bin, quote_state, acc)
       when quote_state in [:single_quote, :double_quote, :back_quote] do
    case PrologLexer.consume_quote_escape(bin) do
      # ISO/IEC 13211-1 6.4.2.1 の継続行エスケープ（\ + 改行）は空文字へ畳み込み単一行を維持する
      {:ok, "\\\n", rest} ->
        scan(rest, quote_state, acc)

      {:ok, esc_seq, rest} ->
        scan(rest, quote_state, %{acc | line: [esc_seq | acc.line]})

      :nomatch ->
        <<"\\", rest::binary>> = bin
        scan(rest, quote_state, %{acc | line: ["\\" | acc.line]})
    end
  end

  defp scan("\n" <> _rest, quote_state, _acc)
       when quote_state in [:single_quote, :double_quote, :back_quote] do
    {:error, :newline_in_quote}
  end

  defp scan("''" <> rest, :single_quote, acc) do
    scan(rest, :single_quote, %{acc | line: ["''" | acc.line]})
  end

  defp scan("'" <> rest, :single_quote, acc) do
    scan(rest, :normal, leave_quote(acc, "'"))
  end

  defp scan("\"\"" <> rest, :double_quote, acc) do
    scan(rest, :double_quote, %{acc | line: ["\"\"" | acc.line]})
  end

  defp scan("\"" <> rest, :double_quote, acc) do
    scan(rest, :normal, leave_quote(acc, "\""))
  end

  defp scan("``" <> rest, :back_quote, acc) do
    scan(rest, :back_quote, %{acc | line: ["``" | acc.line]})
  end

  defp scan("`" <> rest, :back_quote, acc) do
    scan(rest, :normal, leave_quote(acc, "`"))
  end

  defp scan(<<c::utf8, rest::binary>>, quote_state, acc)
       when quote_state in [:single_quote, :double_quote, :back_quote] do
    scan(rest, quote_state, %{acc | line: [<<c::utf8>> | acc.line]})
  end

  defp scan(<<byte, rest::binary>>, quote_state, acc)
       when quote_state in [:single_quote, :double_quote, :back_quote] do
    scan(rest, quote_state, %{acc | line: [<<byte>> | acc.line]})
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

  defp scan_normal_char(c, rest, acc) do
    graphic? = PrologLexer.graphic_char?(c)

    next_acc = %{
      acc
      | line: [<<c::utf8>> | acc.line],
        line_has_content?: true,
        last_token: :other,
        last_token_graphic?: graphic?,
        prev_ident?: PrologLexer.ident_char?(c),
        prev_graphic?: graphic?
    }

    scan(rest, :normal, next_acc)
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
    # 逆順の断片を連結する前に空白だけの断片を除く。文字コード記法「0' 」は一つの断片として残る。
    line_text =
      acc.line
      |> Enum.drop_while(&(String.trim(&1) == ""))
      |> Enum.reverse()
      |> IO.iodata_to_binary()
      |> String.trim_leading()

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
    # REPL の行単位構文エラー時に 2 行目以降が独立クエリとして実行されないよう、
    # クォート外の改行を Prolog 上で等価な空白 1 文字で連結して単一行へ正規化する
    cleaned = lines |> Enum.reverse() |> Enum.join(" ")

    case {last_token, graphic?} do
      {:period, _} -> {:ok, cleaned}
      {:other, true} -> {:ok, cleaned <> " ."}
      {:other, false} -> {:ok, cleaned <> "."}
    end
  end
end
