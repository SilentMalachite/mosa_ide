// Monaco Editor 向け Mosa-Prolog 言語支援機能（HoverProvider / DefinitionProvider / Diagnostics）
// 補完辞書キャッシュと WeakMap モデル解析キャッシュを prolog_completion.js と共有し、
// カーソル移動やホバー時の WebSocket 通信ゼロを維持する。

import {
  DEFAULT_COMPLETIONS_URL,
  DEFAULT_LANGUAGE_ID,
  FETCH_FAILURE_COOLDOWN_MS,
  MAX_BUFFER_SCAN_CHARS,
  codePointBefore,
  extractModuleNameBeforeColon,
  fetchCompletionCatalog,
  formatInlineCodeSpan,
  getCachedCompletionCatalog,
  getModelAnalysis,
  isClauseHeadTerminator,
  isGraphicChar,
  isPrologIdentCodePoint,
  isVariableStartCodePoint,
  readTextBeforeCursorBounded,
  scanParenthesizedArgs,
  scanPrologPrefix,
  skipToNextSentence,
  skipWsAndComments,
} from "./prolog_completion.js"

export const DIAGNOSTICS_MARKER_OWNER = "mosa-ide-diagnostics"
// 診断クリアの要求・送信失敗（フックが送出）と、サーバーからの受理応答イベント名
export const DIAGNOSTICS_CLEAR_REQUESTED_EVENT = "mosa:diagnostics-clear-requested"
export const DIAGNOSTICS_CLEAR_FAILED_EVENT = "mosa:diagnostics-clear-failed"
export const DIAGNOSTICS_CLEARED_EVENT = "phx:prolog:diagnostics_cleared"

const MAX_ARITY_LOOKAHEAD_LINES = 30
const MAX_ARITY_LOOKAHEAD_CHARS = 16_384
const MAX_USER_DEFINITIONS = 2_000
const MAX_HOVER_ENTRIES = 6
const MAX_SIGNATURE_PREVIEW_CHARS = 120
const MAX_USER_CLAUSE_PREVIEWS = 3
// マウント前に保留した診断・行ジャンプの有効期限（これを過ぎたものは破棄する）
const PENDING_DIAGNOSTICS_TTL_MS = 5_000
// クリア受理応答が届かない場合（再接続等）に診断を永久に抑止しないための上限
const CLEAR_ACK_TIMEOUT_MS = 10_000

// ホバー対象から除外する純粋区切り・構文記号
const NON_HOVER_SYMBOLS = new Set([".", ",", ";", ":", ":-", "-->", "?-", "|"])

let featureStateByMonaco = new WeakMap()
const activeStates = new Set()

let registeredWindow = null
let globalDiagnosticsListener = null
let globalRevealListener = null
let globalClearRequestedListener = null
let globalClearedListener = null
let pendingRawMarkers = null
let pendingRawMarkersAt = 0
let pendingRevealPayload = null
let pendingRevealAt = 0
let pendingClearSeq = null
let clearRequestedAt = 0

/**
 * UTF-16 インデックスがサロゲートペアの下位サロゲートを指している場合、上位サロゲート先頭へ補正する。
 */
function alignUtf16Index(text, idx) {
  if (
    typeof text === "string" &&
    idx > 0 &&
    idx < text.length
  ) {
    const code = text.charCodeAt(idx)
    const prev = text.charCodeAt(idx - 1)
    if (
      code >= 0xdc00 &&
      code <= 0xdfff &&
      prev >= 0xd800 &&
      prev <= 0xdbff
    ) {
      return idx - 1
    }
  }
  return idx
}

/**
 * mosa の列はコードポイント単位、Monaco の列は UTF-16 単位（ともに 1 始まり）。
 */
function diagnosticColumnToUtf16(lineContent, column, lineMaxColumn) {
  const target = clampInteger(column, 1, lineMaxColumn)
  let offset = 0
  for (let pos = 1; pos < target && offset < lineContent.length; pos += 1) {
    offset += lineContent.codePointAt(offset) > 0xffff ? 2 : 1
  }
  return offset + 1
}

/**
 * テキスト先頭から各行の開始オフセット配列を構築する（\r\n / \n / \r 対応）。
 */
function buildLineStarts(text) {
  const starts = [0]
  for (let i = 0; i < text.length; i += 1) {
    const ch = text[i]
    if (ch === "\n") {
      starts.push(i + 1)
    } else if (ch === "\r") {
      if (text[i + 1] === "\n") {
        i += 1
      }
      starts.push(i + 1)
    }
  }
  return starts
}

/**
 * 0-based UTF-16 オフセットを 1-based の `{ lineNumber, column }` へ二分探索変換する。
 */
function offsetToLineColumn(lineStarts, offset) {
  let lo = 0
  let hi = lineStarts.length - 1
  while (lo <= hi) {
    const mid = (lo + hi) >> 1
    if (lineStarts[mid] <= offset) {
      lo = mid + 1
    } else {
      hi = mid - 1
    }
  }
  const lineIndex = Math.max(0, hi)
  return {
    lineNumber: lineIndex + 1,
    column: offset - lineStarts[lineIndex] + 1,
  }
}

function normalizeClauseSignature(raw) {
  const collapsed = String(raw ?? "")
    .replace(/\s+/g, " ")
    .trim()
  if (collapsed.length <= MAX_SIGNATURE_PREVIEW_CHARS) {
    return collapsed
  }
  return `${collapsed.slice(0, MAX_SIGNATURE_PREVIEW_CHARS - 3)}...`
}

/**
 * バッファ全体からユーザー定義述語のすべての定義節（行・列・アリティ・DCG 判定付き）を抽出する。
 * 同一述語に複数節がある場合は出現順ですべて保持する。
 */
export function extractUserPredicateDefinitions(fullText) {
  if (typeof fullText !== "string" || fullText.length === 0) return []

  const text = fullText.slice(0, MAX_BUFFER_SCAN_CHARS)
  const lineStarts = buildLineStarts(text)
  const definitions = []

  let i = 0
  while (i < text.length && definitions.length < MAX_USER_DEFINITIONS) {
    i = skipWsAndComments(text, i)
    if (i >= text.length) break

    if (text.startsWith(":-", i) || text.startsWith("?-", i)) {
      i = skipToNextSentence(text, i + 2)
      continue
    }

    const firstCp = text.codePointAt(i)
    if (
      isPrologIdentCodePoint(firstCp) &&
      !isVariableStartCodePoint(firstCp) &&
      !(firstCp >= 0x30 && firstCp <= 0x39)
    ) {
      let nameEnd = i
      while (nameEnd < text.length) {
        const cp = text.codePointAt(nameEnd)
        if (!isPrologIdentCodePoint(cp)) break
        nameEnd += cp > 0xffff ? 2 : 1
      }

      const name = text.slice(i, nameEnd)
      const afterName = skipWsAndComments(text, nameEnd)

      if (text[afterName] === "(") {
        const scanned = scanParenthesizedArgs(text, afterName)
        if (scanned) {
          const afterArgs = skipWsAndComments(text, scanned.endIndex)
          if (isClauseHeadTerminator(text, afterArgs)) {
            const isDcg = text.startsWith("-->", afterArgs)
            const startPos = offsetToLineColumn(lineStarts, i)
            definitions.push({
              name,
              arity: scanned.arity,
              isDcg,
              indicator: isDcg
                ? `${name}//${scanned.arity}`
                : `${name}/${scanned.arity}`,
              lineNumber: startPos.lineNumber,
              startColumn: startPos.column,
              endColumn: startPos.column + (nameEnd - i),
              signature: normalizeClauseSignature(
                text.slice(i, scanned.endIndex)
              ),
            })
          }
        }
      } else if (isClauseHeadTerminator(text, afterName)) {
        const isDcg = text.startsWith("-->", afterName)
        const startPos = offsetToLineColumn(lineStarts, i)
        definitions.push({
          name,
          arity: 0,
          isDcg,
          indicator: isDcg ? `${name}//0` : `${name}/0`,
          lineNumber: startPos.lineNumber,
          startColumn: startPos.column,
          endColumn: startPos.column + (nameEnd - i),
          signature: name,
        })
      }
    }

    i = skipToNextSentence(text, i)
  }

  return definitions
}

function isModuleColonAt(line, index) {
  if (line[index] !== ":" || line.startsWith(":-", index)) return false
  if (/\s/.test(line[index - 1]) || line.endsWith("*/", index)) {
    return scanPrologPrefix(line.slice(0, index + 1)).moduleName !== null
  }
  return extractModuleNameBeforeColon(line, index) !== null
}

function isBlockCommentBoundaryAt(line, index) {
  return (
    line.startsWith("/*", index) ||
    line.startsWith("*/", index) ||
    (index > 0 && line[index] === "/" && line[index - 1] === "*") ||
    (index > 0 && line[index] === "*" && line[index - 1] === "/")
  )
}

function isGraphicSymbolCharAt(line, index) {
  return (
    index >= 0 &&
    index < line.length &&
    isGraphicChar(line[index]) &&
    !isModuleColonAt(line, index) &&
    !isBlockCommentBoundaryAt(line, index)
  )
}

/**
 * 指定 UTF-16 インデックス上の文字そのものからトークン状態を検査する。
 * - `{ kind: "token", token }`: 有効な述語・記号述語トークン
 * - `{ kind: "blocked" }`: 変数・数値・ブロックコメント開始など直前フォールバックを禁止する位置
 * - `{ kind: "delimiter" }`: 空白・括弧・純粋区切り記号など直前トークンへフォールバック可能な位置
 */
function inspectTokenAtExactIndex(lineContent, rawIdx) {
  if (rawIdx < 0 || rawIdx >= lineContent.length) {
    return { kind: "delimiter" }
  }

  const idx = alignUtf16Index(lineContent, rawIdx)

  if (isBlockCommentBoundaryAt(lineContent, idx)) {
    return { kind: "blocked" }
  }

  // 1. 識別子（英数字・`_`・日本語文字）の判定
  const cpAtIdx = lineContent.codePointAt(idx)
  if (isPrologIdentCodePoint(cpAtIdx)) {
    let startIdx = idx
    while (startIdx > 0) {
      const prev = codePointBefore(lineContent, startIdx)
      if (!prev || !isPrologIdentCodePoint(prev.cp)) break
      startIdx -= prev.size
    }

    let endIdx = idx
    while (endIdx < lineContent.length) {
      const cp = lineContent.codePointAt(endIdx)
      if (!isPrologIdentCodePoint(cp)) break
      endIdx += cp > 0xffff ? 2 : 1
    }

    const name = lineContent.slice(startIdx, endIdx)
    const firstCp = name.codePointAt(0)
    // 変数（[A-Z_] 始まり）および数値リテラル上では隣接記号や直前トークンへ誤爆しないようブロックする
    if (
      isVariableStartCodePoint(firstCp) ||
      (firstCp >= 0x30 && firstCp <= 0x39)
    ) {
      return { kind: "blocked" }
    }

    return {
      kind: "token",
      token: { name, startIdx, endIdx, isSymbol: false },
    }
  }

  // 2. カット記号 `!` の判定
  if (lineContent[idx] === "!") {
    return {
      kind: "token",
      token: {
        name: "!",
        startIdx: idx,
        endIdx: idx + 1,
        isSymbol: true,
      },
    }
  }

  // 3. 記号（グラフィック）述語（\+, =.., =:=, =\=, @=<, -> 等）の判定
  if (isGraphicSymbolCharAt(lineContent, idx)) {
    let startIdx = idx
    while (startIdx > 0 && isGraphicSymbolCharAt(lineContent, startIdx - 1)) {
      startIdx -= 1
    }

    let endIdx = idx + 1
    while (
      endIdx < lineContent.length &&
      isGraphicSymbolCharAt(lineContent, endIdx)
    ) {
      endIdx += 1
    }

    const name = lineContent.slice(startIdx, endIdx)
    if (NON_HOVER_SYMBOLS.has(name)) {
      return { kind: "delimiter" }
    }
    return {
      kind: "token",
      token: { name, startIdx, endIdx, isSymbol: true },
    }
  }

  return { kind: "delimiter" }
}

/**
 * 指定位置の行文字列から識別子・カット `!`・記号述語の範囲と種別を切り出す。
 * 現在位置の文字を最優先し、空白・括弧・区切り記号上の場合のみ直前文字へフォールバックする。
 */
function findTokenSpanInLine(lineContent, colIdx) {
  if (typeof lineContent !== "string" || lineContent.length === 0) return null

  const clampedIdx = Math.max(0, Math.min(colIdx, lineContent.length))
  const exact = inspectTokenAtExactIndex(lineContent, clampedIdx)
  if (exact.kind === "token") return exact.token
  if (exact.kind === "blocked") return null

  if (clampedIdx > 0) {
    const prev = codePointBefore(lineContent, clampedIdx)
    if (prev) {
      const fallback = inspectTokenAtExactIndex(
        lineContent,
        clampedIdx - prev.size
      )
      if (fallback.kind === "token") return fallback.token
    }
  }

  return null
}

/**
 * トークン直後のテキスト（最大 30 行・16 KiB の安全な先読み）からアリティを解決する。
 */
function resolveArityAfterToken(model, lineNumber, lineContent, endIdx) {
  const restOfLine = lineContent.slice(endIdx)

  // パターン 1: 述語インジケータ表記 `pred/N` または DCG `pred//N`
  const indicatorMatch = restOfLine.match(/^(\/\/?)(\d+)/)
  if (indicatorMatch) {
    const afterDigitsIdx = indicatorMatch[0].length
    const nextCp =
      afterDigitsIdx < restOfLine.length
        ? restOfLine.codePointAt(afterDigitsIdx)
        : null
    if (nextCp === null || !isPrologIdentCodePoint(nextCp)) {
      return {
        arity: Number(indicatorMatch[2]),
        isDcgIndicator: indicatorMatch[1] === "//",
      }
    }
  }

  // パターン 2: 引数括弧 `pred(...)` の安全な括弧対応走査
  if (restOfLine.startsWith("(")) {
    const totalLines =
      typeof model.getLineCount === "function"
        ? model.getLineCount()
        : lineNumber
    const maxLine = Math.min(totalLines, lineNumber + MAX_ARITY_LOOKAHEAD_LINES)

    let lookahead = restOfLine
    for (
      let ln = lineNumber + 1;
      ln <= maxLine && lookahead.length < MAX_ARITY_LOOKAHEAD_CHARS;
      ln += 1
    ) {
      lookahead += `\n${model.getLineContent(ln)}`
    }
    if (lookahead.length > MAX_ARITY_LOOKAHEAD_CHARS) {
      lookahead = lookahead.slice(0, MAX_ARITY_LOOKAHEAD_CHARS)
    }

    const scanned = scanParenthesizedArgs(lookahead, 0)
    if (scanned) {
      return { arity: scanned.arity, isDcgIndicator: false }
    }
  }

  return { arity: null, isDcgIndicator: false }
}

/**
 * カーソル位置の Prolog 述語・モジュール修飾・アリティ・文脈を解決する。
 * コメント・クォート内や変数・数値上の場合は `null` を返す。
 */
export function extractPredicateTargetAtPosition(model, position) {
  if (!model || !position) return null
  if (typeof model.getLineContent !== "function") return null

  const lineNumber = position.lineNumber
  const lineContent = model.getLineContent(lineNumber)
  if (typeof lineContent !== "string") return null

  const token = findTokenSpanInLine(lineContent, position.column - 1)
  if (!token) return null

  // トークン先頭直前までのテキストでコメント・クォート内判定を行う（切り詰め不能時は抑止）
  const tokenStartPosition = {
    lineNumber,
    column: token.startIdx + 1,
  }
  const bounded = readTextBeforeCursorBounded(model, tokenStartPosition)
  if (bounded.text === null) return null
  const { inside, moduleName } = scanPrologPrefix(bounded.text)
  if (inside) {
    return null
  }

  // トークン先頭からカーソルまでは識別子文字またはブロックコメント境界を含まない記号文字だけであり、
  // この区間でコメント・クォート状態は変化しない。全文走査の二重実行を避けるため再判定しない。

  const beforeToken = lineContent.slice(0, token.startIdx)
  let contextKind = moduleName ? "module_qualified" : "general"

  if (contextKind === "general") {
    const afterName = skipWsAndComments(lineContent, token.endIdx)
    const libMatch = beforeToken.match(/library\s*\(\s*$/)
    const prevBeforeLib =
      libMatch && libMatch.index > 0
        ? codePointBefore(beforeToken, libMatch.index)
        : null
    if (libMatch && (!prevBeforeLib || !isPrologIdentCodePoint(prevBeforeLib.cp))) {
      contextKind = "library"
    } else if (/^\s*:-\s*$/.test(beforeToken)) {
      contextKind = "directive"
    } else if (
      !token.isSymbol &&
      lineContent[afterName] === ":" &&
      !lineContent.startsWith(":-", afterName) &&
      lineContent[afterName + 1] !== ":"
    ) {
      // `lists:member(...)` の `lists` 側（モジュール修飾子名）
      contextKind = "module_prefix"
    }
  }

  const { arity, isDcgIndicator } =
    contextKind === "library" || contextKind === "module_prefix"
      ? { arity: null, isDcgIndicator: false }
      : resolveArityAfterToken(model, lineNumber, lineContent, token.endIdx)

  return {
    name: token.name,
    arity,
    isDcgIndicator,
    moduleName,
    contextKind,
    range: {
      startLineNumber: lineNumber,
      startColumn: token.startIdx + 1,
      endLineNumber: lineNumber,
      endColumn: token.endIdx + 1,
    },
  }
}

function doesUserDefMatchTarget(def, target) {
  if (def.name !== target.name) return false
  if (target.arity === null) return true
  if (target.isDcgIndicator) {
    return def.isDcg && def.arity === target.arity
  }
  if (def.isDcg) {
    // DCG 規則 `head(A) --> ...` は通常呼び出しでは `head(A, S0, S)`（arity + 2）または `head(A)` として照合
    return def.arity === target.arity || def.arity + 2 === target.arity
  }
  return def.arity === target.arity
}

/**
 * ユーザー定義節リストを述語インジケータ（`name/arity` または `name//arity`）単位へ集約し、
 * ホバー表示用エントリ配列へ変換する。
 */
function groupUserDefinitionsForHover(userDefinitions, target) {
  const byIndicator = new Map()
  for (const def of userDefinitions) {
    if (def.name !== target.name) continue
    let group = byIndicator.get(def.indicator)
    if (!group) {
      group = {
        name: def.name,
        arity: def.arity,
        isDcg: def.isDcg,
        indicator: def.indicator,
        kind: "user",
        module: null,
        signature: def.signature,
        clauses: [],
      }
      byIndicator.set(def.indicator, group)
    }
    group.clauses.push(def)
  }

  const allGroups = Array.from(byIndicator.values())
  if (target.arity === null) {
    return allGroups
  }

  const exact = allGroups.filter((group) =>
    doesUserDefMatchTarget(group.clauses[0], target)
  )
  return exact.length > 0 ? exact : allGroups
}

function catalogKindPriority(item, importedModules, target) {
  if (target.contextKind === "directive" && item.kind === "directive") {
    return 0
  }
  if (item.kind === "stdlib" && importedModules?.has?.(item.module)) {
    return 1
  }
  if (item.kind === "control" || item.kind === "builtin") {
    return 2
  }
  if (item.kind === "arithmetic") {
    return 3
  }
  if (item.kind === "stdlib") {
    return 4
  }
  if (item.kind === "directive") {
    return 5
  }
  return 6
}

/**
 * ターゲット述語に合致するユーザー定義＋辞書エントリを優先順位付きで解決する。
 */
export function resolveHoverItems({
  target,
  catalogItems = [],
  userDefinitions = [],
  importedModules = new Set(),
}) {
  if (!target) return []

  // library(...) または module:pred のモジュール名側
  if (
    target.contextKind === "library" ||
    target.contextKind === "module_prefix"
  ) {
    return catalogItems
      .filter(
        (item) =>
          item.kind === "library" &&
          (item.name === target.name || item.module === target.name)
      )
      .slice(0, MAX_HOVER_ENTRIES)
  }

  // module:pred の修飾呼び出し
  if (target.contextKind === "module_qualified" && target.moduleName) {
    const sameModule = catalogItems.filter(
      (item) =>
        item.kind === "stdlib" &&
        item.module === target.moduleName &&
        item.name === target.name
    )
    if (target.arity !== null) {
      const exact = sameModule.filter((item) => item.arity === target.arity)
      if (exact.length > 0) return exact.slice(0, MAX_HOVER_ENTRIES)
    }
    return sameModule.slice(0, MAX_HOVER_ENTRIES)
  }

  const userGroups =
    target.contextKind === "directive"
      ? []
      : groupUserDefinitionsForHover(userDefinitions, target)

  const catalogCandidates = catalogItems.filter((item) => {
    if (item.kind === "library") return false
    if (item.name !== target.name) return false
    if (target.contextKind === "directive") {
      return item.kind === "directive"
    }
    return true
  })

  let filteredCatalog = catalogCandidates
  if (target.arity !== null) {
    const exactCatalog = catalogCandidates.filter(
      (item) => item.arity === target.arity
    )
    if (exactCatalog.length > 0) {
      filteredCatalog = exactCatalog
    }
  }

  const sortedCatalog = filteredCatalog.slice().sort((a, b) => {
    const pa = catalogKindPriority(a, importedModules, target)
    const pb = catalogKindPriority(b, importedModules, target)
    if (pa !== pb) return pa - pb
    const arityDiff = (a.arity ?? 0) - (b.arity ?? 0)
    if (arityDiff !== 0) return arityDiff
    return String(a.module || "").localeCompare(String(b.module || ""))
  })

  // アリティ指定時、ユーザー定義またはカタログの一方のみが厳密一致していれば厳密一致側を優先する
  if (target.arity !== null) {
    const exactUser = userGroups.filter((group) =>
      doesUserDefMatchTarget(group.clauses[0], target)
    )
    const exactCatalog = sortedCatalog.filter(
      (item) => item.arity === target.arity
    )
    if (exactUser.length > 0 || exactCatalog.length > 0) {
      return [...exactUser, ...exactCatalog].slice(0, MAX_HOVER_ENTRIES)
    }
  }

  return [...userGroups, ...sortedCatalog].slice(0, MAX_HOVER_ENTRIES)
}

function formatKindLabel(item, importedModules) {
  switch (item.kind) {
    case "user": {
      const lines = (item.clauses || []).map((clause) => `L${clause.lineNumber}`)
      const lineSummary =
        lines.length > 5
          ? `${lines.slice(0, 5).join(", ")} ほか ${lines.length - 5} 件`
          : lines.join(", ")
      return `ユーザー定義述語（定義箇所: ${lineSummary}）`
    }
    case "control":
      return "制御構文"
    case "directive":
      return "ディレクティブ"
    case "builtin":
      return "組み込み述語"
    case "arithmetic":
      return "算術関数"
    case "library":
      return "標準ライブラリ"
    case "stdlib": {
      const mod = item.module || "stdlib"
      return importedModules?.has?.(mod)
        ? `標準ライブラリ (${mod} / インポート済み)`
        : `標準ライブラリ (${mod})`
    }
    default:
      return item.detail || "述語"
  }
}

/**
 * ホバー候補一覧を Monaco 向けの安全な Markdown 文字列（`isTrusted: false`）へ整形する。
 */
export function buildHoverContents(items, importedModules = new Set()) {
  if (!Array.isArray(items) || items.length === 0) return []

  return items.map((item) => {
    const isMultiClauseUser =
      item.kind === "user" &&
      Array.isArray(item.clauses) &&
      item.clauses.length > 1
    const headerPrimary = isMultiClauseUser
      ? item.indicator || item.signature || item.name
      : item.signature || item.name
    const headerSig = formatInlineCodeSpan(headerPrimary)
    const headerInd =
      !isMultiClauseUser && item.indicator
        ? ` — ${formatInlineCodeSpan(item.indicator)}`
        : ""
    const kindLabel = formatKindLabel(item, importedModules)
    const lines = [`**${headerSig}**${headerInd}`, `*${kindLabel}*`]

    if (item.kind === "user" && Array.isArray(item.clauses)) {
      const previews = item.clauses
        .slice(0, MAX_USER_CLAUSE_PREVIEWS)
        .map(
          (clause) =>
            `- L${clause.lineNumber}: ${formatInlineCodeSpan(clause.signature)}`
        )
      if (item.clauses.length > MAX_USER_CLAUSE_PREVIEWS) {
        previews.push(
          `- …ほか ${item.clauses.length - MAX_USER_CLAUSE_PREVIEWS} 節`
        )
      }
      lines.push(previews.join("\n"))
    } else if (item.documentation) {
      lines.push(String(item.documentation))
    }

    return {
      value: lines.join("\n\n"),
      isTrusted: false,
    }
  })
}

/**
 * 指定位置の述語に対するバッファ内ユーザー定義箇所（Monaco `Location[]`）を解決する。
 */
export function findDefinitionsAtPosition(model, position) {
  const target = extractPredicateTargetAtPosition(model, position)
  if (!target) return []

  // ライブラリ名・モジュール修飾子・外部モジュール修飾呼び出し・ディレクティブはバッファ内定義ジャンプ対象外
  if (
    target.contextKind === "library" ||
    target.contextKind === "module_prefix" ||
    target.contextKind === "module_qualified" ||
    target.contextKind === "directive"
  ) {
    return []
  }

  const { userDefinitions } = getModelAnalysis(model, {
    needDefinitions: true,
    definitionsExtractor: extractUserPredicateDefinitions,
  })
  if (!userDefinitions || userDefinitions.length === 0) return []

  const matches = userDefinitions.filter((def) =>
    doesUserDefMatchTarget(def, target)
  )

  if (matches.length === 0) return []

  const uri = model.uri ?? null
  return matches.map((def) => ({
    uri,
    range: {
      startLineNumber: def.lineNumber,
      startColumn: def.startColumn,
      endLineNumber: def.lineNumber,
      endColumn: def.endColumn,
    },
  }))
}

function getLineMaxColumnSafe(model, lineNumber) {
  if (typeof model?.getLineMaxColumn === "function") {
    const maxCol = model.getLineMaxColumn(lineNumber)
    if (Number.isInteger(maxCol) && maxCol >= 1) return maxCol
  }
  if (typeof model?.getLineContent === "function") {
    const content = model.getLineContent(lineNumber)
    if (typeof content === "string") return content.length + 1
  }
  return 1
}

function clampInteger(value, minVal, maxVal) {
  const num = Number(value)
  if (!Number.isFinite(num)) return minVal
  return Math.max(minVal, Math.min(maxVal, Math.trunc(num)))
}

/**
 * サーバーから受信した診断マーカー配列を、現在の Monaco モデル行数・行長へ安全にクランプし
 * `monaco.editor.IMarkerData[]` 形式へ正規化する。
 */
export function normalizeDiagnosticsToMonacoMarkers(rawMarkers, model, monaco) {
  if (!Array.isArray(rawMarkers) || rawMarkers.length === 0 || !model) {
    return []
  }

  const lineCount =
    typeof model.getLineCount === "function"
      ? Math.max(1, model.getLineCount())
      : 1
  const errorSeverity = monaco?.MarkerSeverity?.Error ?? 8
  const warningSeverity = monaco?.MarkerSeverity?.Warning ?? 4

  const normalized = []
  for (const raw of rawMarkers) {
    if (!raw || typeof raw !== "object") continue
    const message = typeof raw.message === "string" ? raw.message.trim() : ""
    if (message === "") continue

    // 末尾改行なしの EOF エラー（最終行 + 1）だけ最終行へ寄せ、それより先の行は
    // 編集後のコードと食い違う診断とみなして破棄する（無関係な行へ波線を出さない）
    const rawLine = Number(raw.line ?? 1)
    if (Number.isFinite(rawLine) && rawLine > lineCount + 1) continue

    const lineNumber = clampInteger(raw.line ?? 1, 1, lineCount)
    const lineContent =
      typeof model.getLineContent === "function"
        ? String(model.getLineContent(lineNumber) ?? "")
        : ""
    const lineMaxColumn = getLineMaxColumnSafe(model, lineNumber)

    let startColumn = 1
    let endColumn = lineMaxColumn

    if (raw.column !== null && raw.column !== undefined) {
      startColumn = diagnosticColumnToUtf16(lineContent, raw.column, lineMaxColumn)
      const startIdx = startColumn - 1
      const cpWidthAtStart =
        startIdx >= 0 &&
        startIdx < lineContent.length &&
        (lineContent.codePointAt(startIdx) ?? 0) > 0xffff
          ? 2
          : 1

      if (startColumn < lineMaxColumn) {
        endColumn = startColumn + cpWidthAtStart
        if (raw.end_column !== null && raw.end_column !== undefined) {
          endColumn = Math.max(
            endColumn,
            diagnosticColumnToUtf16(lineContent, raw.end_column, lineMaxColumn)
          )
        }
      } else {
        // 行末位置を指す構文エラーでも波線が見えるよう直前 1 コードポイント分へ幅を確保する
        const prevCpSize =
          codePointBefore(lineContent, lineContent.length)?.size ?? 1
        startColumn = Math.max(1, lineMaxColumn - prevCpSize)
        endColumn = lineMaxColumn
      }
    }

    const severity =
      raw.severity === "warning" ? warningSeverity : errorSeverity
    const sourceLabel =
      typeof raw.source === "string" && raw.source !== ""
        ? `mosa-ide (${raw.source})`
        : "mosa-ide"

    normalized.push({
      severity,
      startLineNumber: lineNumber,
      startColumn,
      endLineNumber: lineNumber,
      endColumn,
      message,
      source: sourceLabel,
    })
  }

  return normalized
}

/**
 * 診断マーカー配列を現在のエディタモデルへ適用する（空配列時は既存マーカーをクリア）。
 */
export function applyPrologDiagnostics(monaco, editor, rawMarkers) {
  const model = editor?.getModel?.()
  if (!model || typeof monaco?.editor?.setModelMarkers !== "function") {
    return []
  }
  const markers = normalizeDiagnosticsToMonacoMarkers(rawMarkers, model, monaco)
  monaco.editor.setModelMarkers(model, DIAGNOSTICS_MARKER_OWNER, markers)
  return markers
}

/**
 * 現在のエディタモデル上の Mosa IDE 診断マーカーをクリアする。
 */
export function clearPrologDiagnostics(monaco, editor) {
  pendingRawMarkers = null
  return applyPrologDiagnostics(monaco, editor, [])
}

function isLiveEditor(editor) {
  if (!editor) return false
  if (typeof editor.getModel === "function") {
    return Boolean(editor.getModel())
  }
  return true
}

// 編集によるクリア要求をサーバーが受理するまでは、それ以前に送出済みの古い診断が届きうる。
// LiveView のイベントは順序保証されるため、最新の要求への応答だけを待てばよい。
function isAwaitingClearAck() {
  if (pendingClearSeq === null) return false
  if (Date.now() - clearRequestedAt >= CLEAR_ACK_TIMEOUT_MS) {
    pendingClearSeq = null
    return false
  }
  return true
}

function isPendingFresh(receivedAt) {
  return Date.now() - receivedAt < PENDING_DIAGNOSTICS_TTL_MS
}

/**
 * 指定された行・列へエディタを中央スクロール・カーソル移動・フォーカスする。
 */
export function revealDiagnosticPosition(editor, payload) {
  const model = editor?.getModel?.()
  if (!model || !payload || typeof payload !== "object") return null

  const lineCount =
    typeof model.getLineCount === "function"
      ? Math.max(1, model.getLineCount())
      : 1
  const lineNumber = clampInteger(payload.line ?? 1, 1, lineCount)
  const lineContent =
    typeof model.getLineContent === "function"
      ? String(model.getLineContent(lineNumber) ?? "")
      : ""
  const lineMaxColumn = getLineMaxColumnSafe(model, lineNumber)
  const column = diagnosticColumnToUtf16(lineContent, payload.column ?? 1, lineMaxColumn)

  editor.revealLineInCenter?.(lineNumber)
  editor.setPosition?.({ lineNumber, column })
  editor.focus?.()

  return { lineNumber, column }
}

/**
 * Monaco Editor の非同期マウント完了前（または再マウント間隙）に届いた
 * `phx:prolog:diagnostics` / `phx:prolog:reveal_line` も取りこぼさないよう、
 * `window` 上にシングルトンリスナーを登録する。
 */
export function initPrologDiagnosticsListener() {
  if (typeof window === "undefined") return false
  if (registeredWindow === window && globalDiagnosticsListener) return true

  teardownGlobalDiagnosticsListeners()

  registeredWindow = window
  globalDiagnosticsListener = (event) => {
    const markers = Array.isArray(event?.detail?.markers)
      ? event.detail.markers
      : []
    if (markers.length > 0 && isAwaitingClearAck()) return
    let handled = false
    for (const state of activeStates) {
      if (state.monaco && isLiveEditor(state.editor)) {
        applyPrologDiagnostics(state.monaco, state.editor, markers)
        handled = true
      }
    }
    pendingRawMarkers = handled ? null : markers
    pendingRawMarkersAt = Date.now()
  }
  globalRevealListener = (event) => {
    const detail = event?.detail
    if (!detail || typeof detail !== "object") return
    let handled = false
    for (const state of activeStates) {
      if (isLiveEditor(state.editor)) {
        revealDiagnosticPosition(state.editor, detail)
        handled = true
      }
    }
    if (!handled) {
      pendingRevealPayload = detail
      pendingRevealAt = Date.now()
    }
  }
  globalClearRequestedListener = (event) => {
    pendingClearSeq = event.detail?.clear_seq ?? 0
    clearRequestedAt = Date.now()
    pendingRawMarkers = null
  }
  globalClearedListener = (event) => {
    if ((event.detail?.clear_seq ?? 0) === pendingClearSeq) pendingClearSeq = null
  }

  registeredWindow.addEventListener(
    "phx:prolog:diagnostics",
    globalDiagnosticsListener
  )
  registeredWindow.addEventListener(
    "phx:prolog:reveal_line",
    globalRevealListener
  )
  registeredWindow.addEventListener(
    DIAGNOSTICS_CLEAR_REQUESTED_EVENT,
    globalClearRequestedListener
  )
  registeredWindow.addEventListener(
    DIAGNOSTICS_CLEARED_EVENT,
    globalClearedListener
  )
  registeredWindow.addEventListener(
    DIAGNOSTICS_CLEAR_FAILED_EVENT,
    globalClearedListener
  )
  return true
}

function teardownGlobalDiagnosticsListeners() {
  if (registeredWindow) {
    if (globalDiagnosticsListener) {
      registeredWindow.removeEventListener(
        "phx:prolog:diagnostics",
        globalDiagnosticsListener
      )
    }
    if (globalRevealListener) {
      registeredWindow.removeEventListener(
        "phx:prolog:reveal_line",
        globalRevealListener
      )
    }
    if (globalClearRequestedListener) {
      registeredWindow.removeEventListener(
        DIAGNOSTICS_CLEAR_REQUESTED_EVENT,
        globalClearRequestedListener
      )
    }
    if (globalClearedListener) {
      registeredWindow.removeEventListener(
        DIAGNOSTICS_CLEARED_EVENT,
        globalClearedListener
      )
      registeredWindow.removeEventListener(
        DIAGNOSTICS_CLEAR_FAILED_EVENT,
        globalClearedListener
      )
    }
  }
  registeredWindow = null
  globalDiagnosticsListener = null
  globalRevealListener = null
  globalClearRequestedListener = null
  globalClearedListener = null
  pendingClearSeq = null
}

function flushPendingDiagnosticsToEditor(monaco, editor) {
  if (!isLiveEditor(editor)) return
  if (Array.isArray(pendingRawMarkers)) {
    const markers = pendingRawMarkers
    pendingRawMarkers = null
    // 長時間保留した診断は現在のコードと食い違う可能性が高いため破棄する
    if (markers.length > 0 && isPendingFresh(pendingRawMarkersAt)) {
      applyPrologDiagnostics(monaco, editor, markers)
    }
  }
  if (pendingRevealPayload) {
    const payload = pendingRevealPayload
    pendingRevealPayload = null
    // 古い行ジャンプで突然スクロール・フォーカスを奪わない
    if (isPendingFresh(pendingRevealAt)) {
      revealDiagnosticPosition(editor, payload)
    }
  }
}

function bindEditorContentClear(monaco, state, editor) {
  detachStateListeners(state)
  if (!editor) return

  if (typeof editor.onDidChangeModelContent === "function") {
    state.contentChangeDisposable = editor.onDidChangeModelContent(() => {
      clearPrologDiagnostics(monaco, state.editor)
    })
  }
  if (typeof editor.onDidDispose === "function") {
    state.editorDisposeDisposable = editor.onDidDispose(() => {
      detachStateListeners(state)
      if (state.editor === editor) {
        state.editor = null
      }
    })
  }
}

function detachStateListeners(state) {
  if (state.contentChangeDisposable) {
    state.contentChangeDisposable.dispose?.()
    state.contentChangeDisposable = null
  }
  if (state.editorDisposeDisposable) {
    state.editorDisposeDisposable.dispose?.()
    state.editorDisposeDisposable = null
  }
}

/**
 * 指定された Monaco インスタンスへ `HoverProvider`・`DefinitionProvider` および
 * 診断マーカー（`prolog:diagnostics` / `prolog:reveal_line`）リスナーを
 * 同一 `(monaco, languageId)` ごとにシングルトン登録する。
 */
export function attachPrologLanguageFeatures({
  monaco,
  editor = null,
  languageId = DEFAULT_LANGUAGE_ID,
  completionsUrl = DEFAULT_COMPLETIONS_URL,
  fetchImpl = globalThis.fetch,
  failureCooldownMs = FETCH_FAILURE_COOLDOWN_MS,
  now = Date.now,
} = {}) {
  if (!monaco) return null

  initPrologDiagnosticsListener()

  let featuresByLang = featureStateByMonaco.get(monaco)
  if (!featuresByLang) {
    featuresByLang = new Map()
    featureStateByMonaco.set(monaco, featuresByLang)
  }

  let state = featuresByLang.get(languageId)
  if (!state) {
    state = {
      monaco,
      activeUrl: completionsUrl,
      fetchImpl,
      failureCooldownMs,
      now,
      editor,
      hoverDisposable: null,
      definitionDisposable: null,
      contentChangeDisposable: null,
      editorDisposeDisposable: null,
    }

    if (typeof monaco.languages?.registerHoverProvider === "function") {
      state.hoverDisposable = monaco.languages.registerHoverProvider(
        languageId,
        {
          async provideHover(model, position) {
            const target = extractPredicateTargetAtPosition(model, position)
            if (!target) return null

            let catalogItems = getCachedCompletionCatalog(state.activeUrl)
            if (!catalogItems) {
              catalogItems = await fetchCompletionCatalog(
                state.activeUrl,
                state.fetchImpl,
                {
                  cooldownMs: state.failureCooldownMs,
                  now: state.now,
                }
              )
            }

            const needUserDefs =
              target.contextKind === "general" && target.moduleName === null
            const { importedModules, userDefinitions } = getModelAnalysis(
              model,
              {
                needImported: target.contextKind === "general",
                needDefinitions: needUserDefs,
                definitionsExtractor: extractUserPredicateDefinitions,
              }
            )

            const matchedItems = resolveHoverItems({
              target,
              catalogItems,
              userDefinitions,
              importedModules,
            })
            if (matchedItems.length === 0) return null

            return {
              range: target.range,
              contents: buildHoverContents(matchedItems, importedModules),
            }
          },
        }
      )
    }

    if (typeof monaco.languages?.registerDefinitionProvider === "function") {
      state.definitionDisposable = monaco.languages.registerDefinitionProvider(
        languageId,
        {
          provideDefinition(model, position) {
            const locations = findDefinitionsAtPosition(model, position)
            return locations.length > 0 ? locations : null
          },
        }
      )
    }

    bindEditorContentClear(monaco, state, editor)
    flushPendingDiagnosticsToEditor(monaco, editor)
    featuresByLang.set(languageId, state)
    activeStates.add(state)
  } else {
    state.monaco = monaco
    if (completionsUrl) {
      state.activeUrl = completionsUrl
    }
    if (typeof fetchImpl === "function") {
      state.fetchImpl = fetchImpl
    }
    if (typeof failureCooldownMs === "number") {
      state.failureCooldownMs = failureCooldownMs
    }
    if (typeof now === "function") {
      state.now = now
    }
    if (editor && editor !== state.editor) {
      state.editor = editor
      bindEditorContentClear(monaco, state, editor)
      flushPendingDiagnosticsToEditor(monaco, editor)
    }
  }

  return state
}

/**
 * 登録済みの `HoverProvider` / `DefinitionProvider` と診断イベントリスナーを安全に破棄する。
 */
export function disposePrologLanguageFeatures(
  monaco,
  languageId = DEFAULT_LANGUAGE_ID
) {
  const featuresByLang = featureStateByMonaco.get(monaco)
  const state = featuresByLang?.get(languageId)
  if (!state) return false

  state.hoverDisposable?.dispose?.()
  state.definitionDisposable?.dispose?.()
  detachStateListeners(state)
  activeStates.delete(state)
  featuresByLang.delete(languageId)
  return true
}

/**
 * 言語機能プロバイダの登録状態と診断イベントリスナーをリセットする（主に単体テスト用）。
 */
export function resetLanguageFeaturesState() {
  for (const state of activeStates) {
    detachStateListeners(state)
  }
  activeStates.clear()
  teardownGlobalDiagnosticsListeners()
  pendingRawMarkers = null
  pendingRevealPayload = null
  featureStateByMonaco = new WeakMap()
}
