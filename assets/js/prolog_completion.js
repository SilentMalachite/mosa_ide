// Monaco Editor 向け Mosa-Prolog 言語登録・文脈認識補完プロバイダ
import {
  attachPrologLanguageFeatures,
  initPrologDiagnosticsListener,
  resetLanguageFeaturesState,
} from "./prolog_language_features.js"

export const DEFAULT_LANGUAGE_ID = "mosa-prolog"
export const DEFAULT_COMPLETIONS_URL = "/editor/completions"
export const MAX_BUFFER_SCAN_CHARS = 200_000
export const FETCH_FAILURE_COOLDOWN_MS = 5_000

// 日本語識別子（かな・漢字等）を含み、全角空白・句読点・全角記号を除外した単語・変数パターン
const IDENT_CHAR =
  /[A-Za-z0-9_\u0080-\u009f\u00a1-\u1fff\u200c-\u2027\u202a-\u2fff\u3040-\ud7ff\ue000-\ufefe\uff10-\uff19\uff21-\uff3a\uff41-\uff5a\uff66-\u{10ffff}]/u
const VARIABLE_START = /[\p{Lu}\p{Lt}_]/u
export const PROLOG_WORD_PATTERN = new RegExp(IDENT_CHAR.source + "+", "gu")
export const PROLOG_VARIABLE_PATTERN = new RegExp(
  VARIABLE_START.source + IDENT_CHAR.source + "*", "u"
)
// ISO Prolog 基数付き整数リテラル（<2..36>'<digits>）を基数ごとの有効桁集合で厳密に一致させるパターン
export const PROLOG_RADIX_INTEGER_PATTERN = new RegExp(
  `0*(?:${Array.from({ length: 35 }, (_, offset) => {
    const base = offset + 2
    if (base <= 10) {
      return `${base}'[0-${base - 1}]+`
    }
    const maxLetterOffset = base - 11
    const lower = String.fromCharCode(97 + maxLetterOffset)
    const upper = String.fromCharCode(65 + maxLetterOffset)
    const letterRange =
      maxLetterOffset === 0 ? "aA" : `a-${lower}A-${upper}`
    return `${base}'[0-9${letterRange}]+`
  }).join("|")})`
)

// 数値エスケープの末尾の \ を、次の引用符をエスケープする \ として再解釈させない。
function quotedTokenPattern(quote) {
  const escape = /\\(?:x[0-9a-fA-F]+\\|[0-7]+\\|(?!(?:x[0-9a-fA-F]+|[0-7]+)\\).)/
  return new RegExp(String.raw`${quote}(?:${escape.source}|${quote}${quote}|[^${quote}\\\r\n])*${quote}`, "u")
}

const GRAPHIC_CHARS = new Set("#$&*+-./:<=>?@^~\\".split(""))
const EMPTY_IMPORTED_SET = new Set()
const EMPTY_USER_ITEMS = []

const registeredLanguagesByMonaco = new WeakMap()
const providerStateByMonaco = new WeakMap()
let modelAnalysisCache = new WeakMap()
const catalogCacheByUrl = new Map()
const inFlightFetchByUrl = new Map()
const failedFetchUntilByUrl = new Map()

let mountedListener = null

/**
 * コードポイントが Prolog 識別子（英数字・`_`・全角記号等を除く日本語文字）に含まれるかを判定する。
 */
export function isPrologIdentCodePoint(cp) {
  if (
    (cp >= 0x30 && cp <= 0x39) ||
    (cp >= 0x41 && cp <= 0x5a) ||
    (cp >= 0x61 && cp <= 0x7a) ||
    cp === 0x5f
  ) {
    return true
  }

  return (
    cp >= 0x80 &&
    cp !== 0x00a0 &&
    cp !== 0x3000 &&
    cp !== 0xfeff &&
    !(cp >= 0xd800 && cp <= 0xdfff) &&
    !(cp >= 0x2000 && cp <= 0x200b) &&
    !(cp >= 0x2028 && cp <= 0x2029) &&
    !(cp >= 0x3001 && cp <= 0x303f) &&
    !(cp >= 0xff01 && cp <= 0xff0f) &&
    !(cp >= 0xff1a && cp <= 0xff20) &&
    !(cp >= 0xff3b && cp <= 0xff40) &&
    !(cp >= 0xff5b && cp <= 0xff65)
  )
}

function isIdentString(text) {
  if (!text || text.length === 0) return false
  for (let i = 0; i < text.length; ) {
    const cp = text.codePointAt(i)
    if (!isPrologIdentCodePoint(cp)) return false
    i += cp > 0xffff ? 2 : 1
  }
  return true
}

export function isGraphicChar(ch) {
  return GRAPHIC_CHARS.has(ch)
}

export function isVariableStartCodePoint(cp) {
  return Number.isInteger(cp) && cp >= 0 && cp <= 0x10ffff &&
    VARIABLE_START.test(String.fromCodePoint(cp))
}

function isVariablePrefix(prefix) {
  return (
    typeof prefix === "string" &&
    prefix.length > 0 &&
    isVariableStartCodePoint(prefix.codePointAt(0))
  )
}

export function extractModuleNameBeforeColon(line, colonIndex, nameEnd = colonIndex) {
  if (colonIndex <= 0 || line[colonIndex] !== ":") return null
  if (line.startsWith(":-", colonIndex)) return null

  const beforeColon = line.slice(0, nameEnd)
  let idx = beforeColon.length
  while (idx > 0) {
    const prev = codePointBefore(beforeColon, idx)
    if (!prev || !isPrologIdentCodePoint(prev.cp)) break
    idx -= prev.size
  }

  const moduleName = beforeColon.slice(idx)
  if (moduleName.length === 0) return null

  const firstCp = moduleName.codePointAt(0)
  if (isVariableStartCodePoint(firstCp) || (firstCp >= 0x30 && firstCp <= 0x39)) {
    return null
  }

  // `run:-lists:member` のように演算子と識別子は空白がなくても区切れる。
  // `a:b:c` の途中の b は単独のモジュール名として扱わない。
  if (beforeColon[idx - 1] === ":") return null

  return moduleName
}

function isHexDigitChar(ch) {
  return (
    (ch >= "0" && ch <= "9") ||
    (ch >= "a" && ch <= "f") ||
    (ch >= "A" && ch <= "F")
  )
}

function isOctalDigitChar(ch) {
  return ch >= "0" && ch <= "7"
}

function consumeIsoNumericEscape(text, backslashIndex) {
  if (text[backslashIndex] !== "\\") return -1
  const next = text[backslashIndex + 1]
  if (!next) return -1

  if (next === "x") {
    let idx = backslashIndex + 2
    let digits = 0
    while (idx < text.length && isHexDigitChar(text[idx])) {
      digits += 1
      idx += 1
    }
    return digits > 0 && text[idx] === "\\" ? idx + 1 : -1
  }

  if (isOctalDigitChar(next)) {
    let idx = backslashIndex + 1
    let digits = 0
    while (idx < text.length && isOctalDigitChar(text[idx])) {
      digits += 1
      idx += 1
    }
    return digits > 0 && text[idx] === "\\" ? idx + 1 : -1
  }

  return -1
}

function consumeCharCodeLiteral(text, index) {
  if (!text.startsWith("0'", index)) return -1
  const afterQuote = index + 2
  if (afterQuote >= text.length) return -1

  if (text.startsWith("0'''", index)) {
    return index + 4
  }

  if (text[afterQuote] === "\\") {
    const isoEnd = consumeIsoNumericEscape(text, afterQuote)
    if (isoEnd !== -1) return isoEnd

    const next = text[afterQuote + 1]
    if (!next || next === "\n" || next === "\r") return -1
    const cp = text.codePointAt(afterQuote + 1)
    return afterQuote + 1 + (cp > 0xffff ? 2 : 1)
  }

  const ch = text[afterQuote]
  if (ch === "\n" || ch === "\r") return -1
  const cp = text.codePointAt(afterQuote)
  return afterQuote + (cp > 0xffff ? 2 : 1)
}

function radixDigitValue(code) {
  if (code >= 48 && code <= 57) return code - 48
  if (code >= 97 && code <= 122) return code - 97 + 10
  if (code >= 65 && code <= 90) return code - 65 + 10
  return -1
}

function consumeRadixIntegerLiteral(text, index) {
  let i = index
  let base = 0
  let hasBaseDigits = false

  while (i < text.length) {
    const code = text.charCodeAt(i)
    if (code < 48 || code > 57) break
    hasBaseDigits = true
    base = base * 10 + (code - 48)
    if (base > 36) return -1
    i += 1
  }

  if (!hasBaseDigits || base < 2 || base > 36 || text[i] !== "'") {
    return -1
  }

  let j = i + 1
  while (j < text.length) {
    const val = radixDigitValue(text.charCodeAt(j))
    if (val < 0 || val >= base) break
    j += 1
  }

  return j > i + 1 ? j : -1
}

function consumeQuotedAdvance(text, index, quoteChar) {
  const ch = text[index]
  if (ch === "\n" || ch === "\r") {
    return { nextIndex: index + 1, closed: true }
  }

  if (ch === "\\") {
    const isoEnd = consumeIsoNumericEscape(text, index)
    if (isoEnd !== -1) {
      return { nextIndex: isoEnd, closed: false }
    }
    if (index + 1 >= text.length) {
      return { nextIndex: index + 1, closed: false }
    }
    if (text[index + 1] === "\r" && text[index + 2] === "\n") {
      return { nextIndex: index + 3, closed: false }
    }
    const cp = text.codePointAt(index + 1)
    return { nextIndex: index + 1 + (cp > 0xffff ? 2 : 1), closed: false }
  }

  if (ch === quoteChar) {
    if (text[index + 1] === quoteChar) {
      return { nextIndex: index + 2, closed: false }
    }
    return { nextIndex: index + 1, closed: true }
  }

  const cp = text.codePointAt(index)
  return { nextIndex: index + (cp > 0xffff ? 2 : 1), closed: false }
}

/**
 * Prolog 字句状態機械を 1 ステップ進める共通ヘルパー。
 */
function stepPrologScan(
  text,
  index,
  state,
  prevIdent,
  { includeSingleQuote = true } = {}
) {
  if (state === "normal") {
    if (!prevIdent && text.startsWith("0'", index)) {
      const charEnd = consumeCharCodeLiteral(text, index)
      if (charEnd !== -1) {
        return {
          kind: "char_code",
          nextIndex: charEnd,
          nextState: "normal",
          nextPrevIdent: false,
        }
      }
    }

    const ch = text[index]
    if (!prevIdent && ch >= "0" && ch <= "9") {
      const radixEnd = consumeRadixIntegerLiteral(text, index)
      if (radixEnd !== -1) {
        return {
          kind: "radix_int",
          nextIndex: radixEnd,
          nextState: "normal",
          nextPrevIdent: true,
        }
      }
    }

    if (ch === "%") {
      return {
        kind: "line_comment_start",
        nextIndex: index + 1,
        nextState: "line_comment",
        nextPrevIdent: false,
      }
    }
    if (text.startsWith("/*", index)) {
      return {
        kind: "block_comment_start",
        nextIndex: index + 2,
        nextState: "block_comment",
        nextPrevIdent: false,
      }
    }
    if (includeSingleQuote && ch === "'") {
      return {
        kind: "quote_start",
        nextIndex: index + 1,
        nextState: "single_quote",
        nextPrevIdent: false,
      }
    }
    if (ch === '"') {
      return {
        kind: "quote_start",
        nextIndex: index + 1,
        nextState: "double_quote",
        nextPrevIdent: false,
      }
    }
    if (ch === "`") {
      return {
        kind: "quote_start",
        nextIndex: index + 1,
        nextState: "back_quote",
        nextPrevIdent: false,
      }
    }

    const cp = text.codePointAt(index)
    return {
      kind: "normal",
      ch,
      nextIndex: index + (cp > 0xffff ? 2 : 1),
      nextState: "normal",
      nextPrevIdent: isPrologIdentCodePoint(cp),
    }
  }

  if (state === "line_comment") {
    const ch = text[index]
    const ended = ch === "\n" || ch === "\r"
    return {
      kind: ended ? "newline" : "comment",
      ch,
      nextIndex: index + 1,
      nextState: ended ? "normal" : "line_comment",
      nextPrevIdent: false,
    }
  }

  if (state === "block_comment") {
    if (text.startsWith("*/", index)) {
      return {
        kind: "block_comment_end",
        nextIndex: index + 2,
        nextState: "normal",
        nextPrevIdent: false,
      }
    }
    const ch = text[index]
    const cp = text.codePointAt(index)
    return {
      kind: ch === "\n" || ch === "\r" ? "newline" : "comment",
      ch,
      nextIndex: index + (cp > 0xffff ? 2 : 1),
      nextState: "block_comment",
      nextPrevIdent: false,
    }
  }

  const quoteChar =
    state === "single_quote" ? "'" : state === "double_quote" ? '"' : "`"
  const { nextIndex, closed } = consumeQuotedAdvance(text, index, quoteChar)
  return {
    kind: closed ? "quote_end" : "quote_body",
    nextIndex,
    nextState: closed ? "normal" : state,
    nextPrevIdent: false,
  }
}

function isLayoutChar(ch) {
  return ch === " " || ch === "\t" || ch === "\n" || ch === "\r" || ch === "\u3000"
}

// コメント・引用符の判定と同じ走査で、述語名の直前にある修飾子も調べる。
// 空白・コメントは読み飛ばすが、文字コード記法や引用中のコロンは区切りにしない。
export function scanPrologPrefix(textBeforeCursor, prefixLength = 0) {
  if (typeof textBeforeCursor !== "string" || textBeforeCursor.length === 0) {
    return { inside: false, moduleName: null, directive: false }
  }

  let state = "normal"
  let prevIdent = false
  const predicateStart = textBeforeCursor.length - prefixLength
  let sentenceStart = 0
  let prevGraphic = false
  let tokenEnd = 0
  let colonIndex = -1
  let nameEnd = 0

  for (let i = 0; i < textBeforeCursor.length; ) {
    const step = stepPrologScan(textBeforeCursor, i, state, prevIdent)
    // 引用内のピリオドや =.. の末尾は文の区切りに含めない。
    if (i < predicateStart && state === "normal" && !prevGraphic && isEndPeriodAt(textBeforeCursor, i)) {
      sentenceStart = step.nextIndex
    }
    prevGraphic = step.kind === "normal" && isGraphicChar(step.ch)
    if (
      i < predicateStart &&
      state === "normal" &&
      step.kind !== "line_comment_start" &&
      step.kind !== "block_comment_start" &&
      !isLayoutChar(step.ch)
    ) {
      colonIndex = step.ch === ":" ? i : -1
      nameEnd = tokenEnd
      tokenEnd = step.kind === "normal" && step.nextPrevIdent ? step.nextIndex : 0
    }
    i = step.nextIndex
    state = step.nextState
    prevIdent = step.nextPrevIdent
  }

  const first = skipWsAndComments(textBeforeCursor, sentenceStart)
  return {
    inside: state !== "normal",
    directive: textBeforeCursor.startsWith(":-", first) &&
      skipWsAndComments(textBeforeCursor, first + 2) === predicateStart,
    moduleName: colonIndex < 0
      ? null
      : extractModuleNameBeforeColon(textBeforeCursor, colonIndex, nameEnd),
  }
}

export function isInsideCommentOrQuote(textBeforeCursor) {
  return scanPrologPrefix(textBeforeCursor).inside
}

export function codePointBefore(text, endIndex) {
  if (endIndex <= 0) return null
  const last = text.charCodeAt(endIndex - 1)
  if (last >= 0xdc00 && last <= 0xdfff && endIndex >= 2) {
    const high = text.charCodeAt(endIndex - 2)
    if (high >= 0xd800 && high <= 0xdbff) {
      return {
        cp: ((high - 0xd800) << 10) + (last - 0xdc00) + 0x10000,
        size: 2,
      }
    }
  }
  return { cp: last, size: 1 }
}

/**
 * カーソル直前（同一行）から補完置換対象のプレフィックス文字列を抽出する。
 */
export function extractPrefixBeforeCursor(lineBeforeCursor) {
  if (typeof lineBeforeCursor !== "string" || lineBeforeCursor.length === 0) {
    return ""
  }

  let idx = lineBeforeCursor.length
  while (idx > 0) {
    const prev = codePointBefore(lineBeforeCursor, idx)
    if (!prev || !isPrologIdentCodePoint(prev.cp)) break
    idx -= prev.size
  }

  if (idx < lineBeforeCursor.length) {
    return lineBeforeCursor.slice(idx)
  }

  // モジュール修飾直後（例: mod:\+, mod:=, mod:=..）の記号述語プレフィックスを抽出する
  let gIdx = lineBeforeCursor.length
  while (
    gIdx > 0 &&
    GRAPHIC_CHARS.has(lineBeforeCursor[gIdx - 1]) &&
    !lineBeforeCursor.endsWith("*/", gIdx) &&
    lineBeforeCursor[gIdx - 1] !== ":"
  ) {
    gIdx -= 1
  }

  if (
    gIdx > 0 &&
    gIdx < lineBeforeCursor.length &&
    scanPrologPrefix(lineBeforeCursor, lineBeforeCursor.length - gIdx).moduleName
  ) {
    return lineBeforeCursor.slice(gIdx)
  }

  for (const opPrefix of ["=..", "=.", "\\+", "\\"]) {
    if (lineBeforeCursor.endsWith(opPrefix)) {
      const beforeStart = lineBeforeCursor.length - opPrefix.length
      if (beforeStart === 0) return opPrefix
      const prevChar = lineBeforeCursor[beforeStart - 1]
      const prev = codePointBefore(lineBeforeCursor, beforeStart)
      if (
        prev &&
        !isPrologIdentCodePoint(prev.cp) &&
        !GRAPHIC_CHARS.has(prevChar)
      ) {
        return opPrefix
      }
    }
  }

  return ""
}

/**
 * カーソル周辺の Prolog 文脈を判定する。
 *
 * 戻り値の type:
 * - `"suppressed"`: コメント／クォート内・変数入力中
 * - `"library"`: `use_module(library(...))` 内
 * - `"module_qualified"`: `module:predicate` 修飾入力中
 * - `"directive"`: 文頭の `:- ...` ディレクティブ入力中
 * - `"general"`: 一般ゴール・節本体
 */
export function detectCompletionContext(textBeforeCursor, lineBeforeCursor) {
  const line = typeof lineBeforeCursor === "string" ? lineBeforeCursor : ""
  const prefix = extractPrefixBeforeCursor(textBeforeCursor || line)
  const { inside, moduleName, directive } = scanPrologPrefix(textBeforeCursor || line, prefix.length)
  if (inside) {
    return { type: "suppressed", prefix: "" }
  }

  // 日本語識別子との連結（例: マイlibrary(）を誤認しないよう直前コードポイントで境界判定する
  const libMatch = /library\(\s*([^\s(),.]*)$/.exec(line)
  if (libMatch && (libMatch[1] === "" || isIdentString(libMatch[1]))) {
    const prevBeforeLib = codePointBefore(line, libMatch.index)
    if (!prevBeforeLib || !isPrologIdentCodePoint(prevBeforeLib.cp)) {
      if (isVariablePrefix(libMatch[1])) {
        return { type: "suppressed", prefix: libMatch[1] }
      }
      return { type: "library", prefix: libMatch[1] }
    }
  }

  if (isVariablePrefix(prefix)) {
    return { type: "suppressed", prefix }
  }

  if (moduleName) {
    return { type: "module_qualified", moduleName, prefix }
  }

  if (directive && (prefix === "" || isIdentString(prefix))) {
    return { type: "directive", prefix }
  }

  return { type: "general", prefix }
}

function sanitizeCommentsAndNonAtomQuotes(text) {
  const out = []
  let state = "normal"
  let prevIdent = false
  let singleQuoteStart = -1

  for (let i = 0; i < text.length; ) {
    const step = stepPrologScan(text, i, state, prevIdent, {
      includeSingleQuote: true,
    })

    if (state === "normal") {
      if (step.kind === "quote_start" && step.nextState === "single_quote") {
        singleQuoteStart = i
      } else if (step.kind === "normal") {
        out.push(text.slice(i, step.nextIndex))
      } else if (step.kind === "newline") {
        out.push(step.ch)
      } else {
        out.push(" ")
      }
    } else if (state === "single_quote") {
      if (step.kind === "quote_end") {
        // 正常にシングルクォートで閉じ、かつ中身が純粋な識別子（例: 'lists'）のときのみ保持する
        if (text[i] === "'" && singleQuoteStart !== -1) {
          const inner = text.slice(singleQuoteStart + 1, i)
          if (inner.length > 0 && isIdentString(inner)) {
            out.push(`'${inner}'`)
          } else {
            out.push(" ")
          }
        } else {
          out.push(" ")
          if (text[i] === "\n" || text[i] === "\r") {
            out.push(text[i])
          }
        }
        singleQuoteStart = -1
      }
    } else if (step.kind === "newline") {
      out.push(step.ch)
    } else {
      out.push(" ")
    }

    i = step.nextIndex
    state = step.nextState
    prevIdent = step.nextPrevIdent
  }

  if (singleQuoteStart !== -1) {
    out.push(" ")
  }

  return out.join("")
}

/**
 * ソースコード全体から `use_module` / `reexport` 済みのライブラリ／モジュール名を抽出する。
 */
export function extractImportedModules(fullText) {
  const imported = new Set()
  if (typeof fullText !== "string" || fullText.length === 0) return imported

  const sanitized = sanitizeCommentsAndNonAtomQuotes(
    fullText.slice(0, MAX_BUFFER_SCAN_CHARS)
  )

  const regex =
    /(use_module|reexport)\s*\(\s*(?:library\s*\(\s*'?([^'"()\s,]+)'?\s*\)|'?([^'"()\s,]+)'?)\s*(?:,|\))/g

  let match
  while ((match = regex.exec(sanitized)) !== null) {
    const prev = codePointBefore(sanitized, match.index)
    if (prev && isPrologIdentCodePoint(prev.cp)) continue

    const modName = match[2] || match[3]
    if (modName && modName !== "library" && isIdentString(modName)) {
      imported.add(modName)
    }
  }

  return imported
}

function escapeSnippetText(text) {
  return String(text)
    .replace(/\\/g, "\\\\")
    .replace(/\$/g, "\\$")
    .replace(/}/g, "\\}")
}

export function skipWsAndComments(text, startIndex) {
  let i = startIndex
  while (i < text.length) {
    const ch = text[i]
    if (isLayoutChar(ch)) {
      i += 1
      continue
    }
    if (ch === "%") {
      while (i < text.length && text[i] !== "\n" && text[i] !== "\r") {
        i += 1
      }
      continue
    }
    if (text.startsWith("/*", i)) {
      const closeIdx = text.indexOf("*/", i + 2)
      if (closeIdx === -1) return text.length
      i = closeIdx + 2
      continue
    }
    break
  }
  return i
}

export function isEndPeriodAt(text, dotIndex) {
  if (text[dotIndex] !== ".") return false
  const next = text[dotIndex + 1]
  if (next === undefined) return true
  if (isLayoutChar(next) || next === "%") return true
  return text.startsWith("/*", dotIndex + 1)
}

export function skipToNextSentence(text, startIndex) {
  let state = "normal"
  let prevIdent = false
  let prevGraphic = false

  for (let i = startIndex; i < text.length; ) {
    if (state === "normal" && !prevGraphic && isEndPeriodAt(text, i)) {
      return i + 1
    }
    const step = stepPrologScan(text, i, state, prevIdent)
    if (step.kind === "normal") {
      prevGraphic = GRAPHIC_CHARS.has(step.ch)
    } else {
      prevGraphic = false
    }
    i = step.nextIndex
    state = step.nextState
    prevIdent = step.nextPrevIdent
  }

  return text.length
}

export function scanParenthesizedArgs(text, openParenIndex) {
  let parenDepth = 1
  let bracketDepth = 0
  let braceDepth = 0
  let argCount = 1
  let hasContent = false
  let state = "normal"
  let prevIdent = false
  let prevGraphic = false

  for (let i = openParenIndex + 1; i < text.length; ) {
    // 閉じ忘れた節ごとに後続の全節を走査しない。=.. などの記号内の点は除く。
    if (state === "normal" && !prevGraphic && isEndPeriodAt(text, i)) return null
    const step = stepPrologScan(text, i, state, prevIdent)
    prevGraphic = step.kind === "normal" && isGraphicChar(step.ch)

    if (
      step.kind === "char_code" ||
      step.kind === "radix_int" ||
      step.kind === "quote_start"
    ) {
      hasContent = true
    } else if (step.kind === "normal") {
      const ch = step.ch
      if (ch === "(") {
        parenDepth += 1
        hasContent = true
      } else if (ch === ")") {
        parenDepth -= 1
        if (parenDepth === 0) {
          return hasContent ? { arity: argCount, endIndex: step.nextIndex } : null
        }
      } else if (ch === "[") {
        bracketDepth += 1
        hasContent = true
      } else if (ch === "]") {
        bracketDepth = Math.max(0, bracketDepth - 1)
        hasContent = true
      } else if (ch === "{") {
        braceDepth += 1
        hasContent = true
      } else if (ch === "}") {
        braceDepth = Math.max(0, braceDepth - 1)
        hasContent = true
      } else if (
        ch === "," &&
        parenDepth === 1 &&
        bracketDepth === 0 &&
        braceDepth === 0
      ) {
        argCount += 1
      } else if (!isLayoutChar(ch)) {
        hasContent = true
      }
    }

    i = step.nextIndex
    state = step.nextState
    prevIdent = step.nextPrevIdent
  }

  return null
}

export function isClauseHeadTerminator(text, index) {
  return (
    text.startsWith(":-", index) ||
    text.startsWith("-->", index) ||
    isEndPeriodAt(text, index)
  )
}

function buildUserPredicateItem(name, arity) {
  const indicator = `${name}/${arity}`
  const args = Array.from({ length: arity }, (_, idx) => `Arg${idx + 1}`)
  const signature = arity === 0 ? name : `${name}(${args.join(", ")})`
  const escapedName = escapeSnippetText(name)
  const snippet =
    arity === 0
      ? escapedName
      : `${escapedName}(${args
          .map((arg, idx) => `\${${idx + 1}:${arg}}`)
          .join(", ")})`

  return {
    name,
    arity,
    indicator,
    kind: "user",
    module: null,
    signature,
    snippet,
    detail: "ユーザー定義述語 (編集中)",
    documentation: `編集中のエディタバッファ内で定義されている述語 ${indicator} です。`,
  }
}

/**
 * 編集中のバッファテキストからユーザー定義述語（`head(...) :-` / `head(...).` / `head.`）を
 * 軽量抽出し、重複排除した補完アイテム配列を返す。
 */
export function extractUserDefinedPredicates(fullText) {
  if (typeof fullText !== "string" || fullText.length === 0) return []

  const text = fullText.slice(0, MAX_BUFFER_SCAN_CHARS)
  const seen = new Set()
  const items = []

  let i = 0
  while (i < text.length) {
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
            const indicator = `${name}/${scanned.arity}`
            if (!seen.has(indicator)) {
              seen.add(indicator)
              items.push(buildUserPredicateItem(name, scanned.arity))
            }
          }
        }
      } else if (isClauseHeadTerminator(text, afterName)) {
        const indicator = `${name}/0`
        if (!seen.has(indicator)) {
          seen.add(indicator)
          items.push(buildUserPredicateItem(name, 0))
        }
      }
    }

    i = skipToNextSentence(text, i)
  }

  return items
}

function resolveCompletionItemKind(kind, monaco) {
  const kinds = monaco?.languages?.CompletionItemKind || {}
  switch (kind) {
    case "control":
    case "directive":
      return kinds.Keyword ?? 17
    case "arithmetic":
      return kinds.Operator ?? 11
    case "library":
      return kinds.Module ?? 8
    case "stdlib":
      return kinds.Method ?? 0
    case "builtin":
    case "user":
    default:
      return kinds.Function ?? 1
  }
}

function buildSortText(item, importedModules) {
  let rank = "5"
  if (item.kind === "user") {
    rank = "0"
  } else if (item.kind === "stdlib" && importedModules?.has?.(item.module)) {
    rank = "1"
  } else if (item.kind === "control" || item.kind === "builtin") {
    rank = "2"
  } else if (item.kind === "arithmetic") {
    rank = "3"
  } else if (item.kind === "stdlib") {
    rank = "4"
  } else {
    rank = "2"
  }

  const arityStr = String(item.arity ?? 0).padStart(3, "0")
  return `${rank}_${item.name}_${arityStr}_${item.module || ""}`
}

function isItemAllowedInContext(item, context) {
  switch (context.type) {
    case "library":
      return item.kind === "library"
    case "module_qualified":
      return item.kind === "stdlib" && item.module === context.moduleName
    case "directive":
      return item.kind === "directive"
    case "general":
      return (
        item.kind === "user" ||
        item.kind === "control" ||
        item.kind === "builtin" ||
        item.kind === "arithmetic" ||
        item.kind === "stdlib"
      )
    case "suppressed":
    default:
      return false
  }
}

export function formatInlineCodeSpan(text) {
  const str = String(text ?? "")
  let maxTicks = 0
  let current = 0
  for (let i = 0; i < str.length; i += 1) {
    if (str[i] === "`") {
      current += 1
      if (current > maxTicks) maxTicks = current
    } else {
      current = 0
    }
  }
  const fence = "`".repeat(maxTicks + 1)
  const needsPadding =
    str.length > 0 &&
    (str.startsWith("`") ||
      str.endsWith("`") ||
      (str.startsWith(" ") && str.endsWith(" ") && str.trim().length > 0))
  return needsPadding ? `${fence} ${str} ${fence}` : `${fence}${str}${fence}`
}

// 既存の引数を残す場合は、Monaco 用にエスケープする前の引用付き述語名を使う。
// 動的辞書の引数は Arg1, Arg2, ... なので、名前に括弧があっても最後の ( が引数開始。
function insertionName(item) {
  if (item.kind !== "stdlib" || !item.signature?.startsWith("'")) return item.name
  const openParen = item.arity > 0 ? item.signature.lastIndexOf("(") : -1
  return openParen < 0 ? item.signature : item.signature.slice(0, openParen)
}

/**
 * 辞書項目・バッファ内ユーザー定義述語・文脈情報から Monaco 補完候補配列を構築する。
 */
export function buildCompletionItems({
  catalogItems = [],
  userItems = [],
  importedModules = new Set(),
  context,
  range,
  charAfterCursor = "",
  monaco,
}) {
  if (!context || context.type === "suppressed") {
    return []
  }

  const allItems =
    context.type === "general" ? [...userItems, ...catalogItems] : catalogItems

  const snippetRule =
    monaco?.languages?.CompletionItemInsertTextRule?.InsertAsSnippet

  const suggestions = []
  for (const item of allItems) {
    if (!item || !isItemAllowedInContext(item, context)) continue

    const suppressSnippetParens =
      charAfterCursor === "(" && item.kind !== "library"
    const insertText = suppressSnippetParens ? insertionName(item) : item.snippet
    const useSnippetRule = !suppressSnippetParens && snippetRule !== undefined

    const suggestion = {
      label: item.kind === "library" ? item.name : item.indicator,
      kind: resolveCompletionItemKind(item.kind, monaco),
      detail: `${item.detail} — ${item.signature}`,
      documentation: {
        value: `**${formatInlineCodeSpan(item.signature)}**\n\n${item.documentation}`,
      },
      insertText,
      filterText: item.name,
      sortText: buildSortText(item, importedModules),
      range,
    }

    if (useSnippetRule) {
      suggestion.insertTextRules = snippetRule
    }

    suggestions.push(suggestion)
  }

  return suggestions
}

/**
 * Monaco Editor にカスタム言語（既定 `"mosa-prolog"`）の構文設定および
 * 最小限の Monarch トークナイザを未登録時のみ登録する。
 */
export function registerPrologLanguage(
  monaco,
  languageId = DEFAULT_LANGUAGE_ID
) {
  if (!monaco?.languages || !languageId) return false

  let registered = registeredLanguagesByMonaco.get(monaco)
  if (!registered) {
    registered = new Set()
    registeredLanguagesByMonaco.set(monaco, registered)
  }
  if (registered.has(languageId)) return false

  const alreadyKnown =
    typeof monaco.languages.getLanguages === "function" &&
    monaco.languages
      .getLanguages()
      .some((lang) => lang && lang.id === languageId)

  if (!alreadyKnown && typeof monaco.languages.register === "function") {
    monaco.languages.register({
      id: languageId,
      extensions: [".pl", ".pro"],
      aliases: ["Mosa Prolog", "Prolog"],
    })
  }

  if (typeof monaco.languages.setLanguageConfiguration === "function") {
    monaco.languages.setLanguageConfiguration(languageId, {
      comments: {
        lineComment: "%",
        blockComment: ["/*", "*/"],
      },
      brackets: [
        ["(", ")"],
        ["[", "]"],
        ["{", "}"],
      ],
      autoClosingPairs: [
        { open: "(", close: ")" },
        { open: "[", close: "]" },
        { open: "{", close: "}" },
        { open: '"', close: '"' },
      ],
      surroundingPairs: [
        { open: "(", close: ")" },
        { open: "[", close: "]" },
        { open: "{", close: "}" },
        { open: "'", close: "'" },
        { open: '"', close: '"' },
      ],
      wordPattern: PROLOG_WORD_PATTERN,
    })
  }

  if (typeof monaco.languages.setMonarchTokensProvider === "function") {
    monaco.languages.setMonarchTokensProvider(languageId, {
      unicode: true,
      defaultToken: "",
      tokenizer: {
        root: [
          [/[ \t\r\n\u3000]+/, "white"],
          [/%.*/, "comment"],
          [/\/\*/, "comment", "@blockComment"],
          [quotedTokenPattern("'"), "string"],
          [quotedTokenPattern('"'), "string"],
          [quotedTokenPattern("`"), "string"],
          [/0'(?:''|\\x[0-9a-fA-F]+\\|\\[0-7]+\\|\\.|[^\r\n])/, "number"],
          [PROLOG_RADIX_INTEGER_PATTERN, "number"],
          [/\b(?:0x[\da-fA-F]+|0o[0-7]+|0b[01]+|\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)\b/, "number"],
          [/:-|-->|\?-/, "keyword"],
          [/[()[\]{},|;.!]/, "delimiter"],
          [PROLOG_VARIABLE_PATTERN, "variable"],
          [/[#$&*+\-./:<=>?@^~\\]+/, "operator"],
          [PROLOG_WORD_PATTERN, "identifier"],
        ],
        blockComment: [
          [/[^/*]+/, "comment"],
          [/\*\//, "comment", "@pop"],
          [/[/*]/, "comment"],
        ],
      },
    })
  }

  registered.add(languageId)
  return true
}

/**
 * キャッシュ済みの補完辞書配列を取得する（未取得時は `null`）。
 */
export function getCachedCompletionCatalog(url = DEFAULT_COMPLETIONS_URL) {
  return catalogCacheByUrl.has(url) ? catalogCacheByUrl.get(url) : null
}

/**
 * サーバーの JSON エンドポイントから補完辞書を 1 回だけ取得し、メモリキャッシュする。
 * 同一 URL への並列リクエストは 1 本の通信に統合し、取得失敗時は一定時間の
 * クールダウン（既定 `FETCH_FAILURE_COOLDOWN_MS`）を設けて連続再送を抑止する。
 */
export async function fetchCompletionCatalog(
  url = DEFAULT_COMPLETIONS_URL,
  fetchImpl = globalThis.fetch,
  { cooldownMs = FETCH_FAILURE_COOLDOWN_MS, now = Date.now } = {}
) {
  if (!url) return []
  if (catalogCacheByUrl.has(url)) {
    return catalogCacheByUrl.get(url)
  }
  if (inFlightFetchByUrl.has(url)) {
    return inFlightFetchByUrl.get(url)
  }

  const getNow = typeof now === "function" ? now : Date.now
  const effectiveCooldownMs =
    typeof cooldownMs === "number" &&
    Number.isFinite(cooldownMs) &&
    cooldownMs > 0
      ? cooldownMs
      : 0

  const retryAfter = failedFetchUntilByUrl.get(url)
  if (retryAfter !== undefined) {
    if (getNow() < retryAfter) {
      return []
    }
    failedFetchUntilByUrl.delete(url)
  }

  if (typeof fetchImpl !== "function") {
    return []
  }

  const recordFailure = () => {
    if (effectiveCooldownMs > 0) {
      failedFetchUntilByUrl.set(url, getNow() + effectiveCooldownMs)
    }
  }

  const request = (async () => {
    try {
      const response = await fetchImpl(url, {
        headers: { Accept: "application/json" },
        credentials: "same-origin",
      })
      if (!response?.ok) {
        recordFailure()
        return []
      }

      const payload = await response.json()
      if (!Array.isArray(payload?.items)) {
        recordFailure()
        return []
      }

      failedFetchUntilByUrl.delete(url)
      catalogCacheByUrl.set(url, payload.items)
      return payload.items
    } catch (_error) {
      recordFailure()
      return []
    } finally {
      inFlightFetchByUrl.delete(url)
    }
  })()

  inFlightFetchByUrl.set(url, request)
  return request
}

function countPrecedingBackslashes(text, index) {
  let count = 0
  let i = index - 1
  while (i >= 0 && text[i] === "\\") {
    count += 1
    i -= 1
  }
  return count
}

function skipIncompleteFirstLine(slice) {
  for (let i = 0; i < slice.length; i += 1) {
    const ch = slice[i]
    if (ch === "\r" || ch === "\n") {
      const isLineContinuation = countPrecedingBackslashes(slice, i) % 2 === 1
      const nextIndex = ch === "\r" && slice[i + 1] === "\n" ? i + 2 : i + 1
      if (!isLineContinuation) {
        return nextIndex
      }
      i = nextIndex - 1
    }
  }
  return -1
}

/**
 * 先頭が切り詰められた走査スライスから、不完全な先頭行を読み飛ばした上で
 * 安全な文境界（`.` + 空白／改行等）またはブロックコメント終端（`*\/`）へ同期する。
 * 安全な同期点が見つからない場合は誤判定を避けるため `null` を返す。
 */
export function alignTruncatedTextBeforeCursor(slice) {
  if (typeof slice !== "string" || slice.length === 0) {
    return null
  }

  const startIdx = skipIncompleteFirstLine(slice)
  if (startIdx === -1 || startIdx >= slice.length) {
    return null
  }

  let state = "normal"
  let prevIdent = false
  let prevGraphic = false
  let syncIndex = -1
  let lastResyncIndex = startIdx
  let unclosedQuoteBlockEndPos = -1

  for (let i = startIdx; i < slice.length; ) {
    if (state === "normal") {
      // 通常状態で裸の `*/` が現れた場合は直前までブロックコメント内だったため直後から再同期する
      if (slice.startsWith("*/", i)) {
        const resync = i + 2
        syncIndex = resync
        lastResyncIndex = resync
        i = resync
        prevIdent = false
        prevGraphic = false
        continue
      }

      if (
        syncIndex === -1 &&
        !prevGraphic &&
        i + 1 < slice.length &&
        isEndPeriodAt(slice, i)
      ) {
        syncIndex = i + 1
      }
    } else if (
      state === "single_quote" ||
      state === "double_quote" ||
      state === "back_quote"
    ) {
      if (unclosedQuoteBlockEndPos === -1 && slice.startsWith("*/", i)) {
        unclosedQuoteBlockEndPos = i + 2
      }
    }

    const step = stepPrologScan(slice, i, state, prevIdent)

    if (
      state === "block_comment" &&
      step.kind === "block_comment_end" &&
      syncIndex === -1
    ) {
      // 非ネストのブロックコメント終端直後は先頭状態によらず通常状態となる
      syncIndex = step.nextIndex
    }

    if (
      (state === "single_quote" ||
        state === "double_quote" ||
        state === "back_quote") &&
      step.kind === "quote_end"
    ) {
      const endedByNewline = slice[i] === "\n" || slice[i] === "\r"
      if (
        endedByNewline &&
        unclosedQuoteBlockEndPos !== -1 &&
        unclosedQuoteBlockEndPos > lastResyncIndex
      ) {
        // ブロックコメント途中の未閉じクォート行内に `*/` があった場合、`*/` 直後から再同期する
        const resync = unclosedQuoteBlockEndPos
        syncIndex = resync
        lastResyncIndex = resync
        unclosedQuoteBlockEndPos = -1
        i = resync
        state = "normal"
        prevIdent = false
        prevGraphic = false
        continue
      }
      unclosedQuoteBlockEndPos = -1
    }

    if (step.kind === "normal") {
      prevGraphic = GRAPHIC_CHARS.has(step.ch)
    } else {
      prevGraphic = false
    }

    i = step.nextIndex
    state = step.nextState
    prevIdent = step.nextPrevIdent
  }

  if (syncIndex === -1) {
    return null
  }

  return slice.slice(syncIndex)
}

export function readTextBeforeCursorBounded(model, position) {
  let raw = ""
  let truncated = false

  if (
    typeof model.getOffsetAt === "function" &&
    typeof model.getPositionAt === "function"
  ) {
    const endOffset = model.getOffsetAt(position)
    if (endOffset > MAX_BUFFER_SCAN_CHARS) {
      truncated = true
      const startPos = model.getPositionAt(endOffset - MAX_BUFFER_SCAN_CHARS)
      raw = model.getValueInRange({
        startLineNumber: startPos.lineNumber,
        startColumn: startPos.column,
        endLineNumber: position.lineNumber,
        endColumn: position.column,
      })
    } else {
      raw = model.getValueInRange({
        startLineNumber: 1,
        startColumn: 1,
        endLineNumber: position.lineNumber,
        endColumn: position.column,
      })
    }
  } else {
    const fullBefore = model.getValueInRange({
      startLineNumber: 1,
      startColumn: 1,
      endLineNumber: position.lineNumber,
      endColumn: position.column,
    })
    if (fullBefore.length > MAX_BUFFER_SCAN_CHARS) {
      truncated = true
      raw = fullBefore.slice(-MAX_BUFFER_SCAN_CHARS)
    } else {
      raw = fullBefore
    }
  }

  if (!truncated) {
    return { text: raw, truncated: false }
  }

  return {
    text: alignTruncatedTextBeforeCursor(raw),
    truncated: true,
  }
}

export function getModelAnalysis(
  model,
  {
    needImported = false,
    needUser = false,
    needDefinitions = false,
    definitionsExtractor = null,
  } = {}
) {
  if (!needImported && !needUser && !needDefinitions) {
    return {
      importedModules: EMPTY_IMPORTED_SET,
      userItems: EMPTY_USER_ITEMS,
      userDefinitions: EMPTY_USER_ITEMS,
    }
  }

  const hasVersionId = typeof model.getVersionId === "function"
  const versionId = hasVersionId ? model.getVersionId() : null
  let cached = modelAnalysisCache.get(model)

  if (hasVersionId) {
    if (!cached || cached.versionId !== versionId) {
      cached = {
        versionId,
        fullText: null,
        importedModules: null,
        userItems: null,
        userDefinitions: null,
      }
      modelAnalysisCache.set(model, cached)
    }
  } else {
    const currentText = model.getValue()
    if (!cached || cached.fullText !== currentText) {
      cached = {
        versionId: null,
        fullText: currentText,
        importedModules: null,
        userItems: null,
        userDefinitions: null,
      }
      modelAnalysisCache.set(model, cached)
    }
  }

  const ensureFullText = () => {
    if (cached.fullText === null) {
      cached.fullText = model.getValue()
    }
    return cached.fullText
  }

  if (needImported && cached.importedModules === null) {
    cached.importedModules = extractImportedModules(ensureFullText())
  }
  if (needUser && cached.userItems === null) {
    cached.userItems = extractUserDefinedPredicates(ensureFullText())
  }
  if (
    needDefinitions &&
    cached.userDefinitions === null &&
    typeof definitionsExtractor === "function"
  ) {
    cached.userDefinitions = definitionsExtractor(ensureFullText())
  }

  return {
    importedModules: needImported ? cached.importedModules : EMPTY_IMPORTED_SET,
    userItems: needUser ? cached.userItems : EMPTY_USER_ITEMS,
    userDefinitions:
      needDefinitions && Array.isArray(cached.userDefinitions)
        ? cached.userDefinitions
        : EMPTY_USER_ITEMS,
  }
}

/**
 * 指定された Monaco Editor インスタンスへ `"mosa-prolog"` 言語設定と
 * `CompletionItemProvider`（同一 monaco + languageId ごとにシングルトン）を接続する。
 */
export function attachPrologCompletion({
  monaco,
  editor,
  languageId = DEFAULT_LANGUAGE_ID,
  completionsUrl = DEFAULT_COMPLETIONS_URL,
  fetchImpl = globalThis.fetch,
  failureCooldownMs = FETCH_FAILURE_COOLDOWN_MS,
  now = Date.now,
}) {
  if (!monaco || !editor) return null

  registerPrologLanguage(monaco, languageId)

  let providersByLang = providerStateByMonaco.get(monaco)
  if (!providersByLang) {
    providersByLang = new Map()
    providerStateByMonaco.set(monaco, providersByLang)
  }

  let providerState = providersByLang.get(languageId)
  if (!providerState) {
    const state = {
      activeUrl: completionsUrl,
      fetchImpl,
      failureCooldownMs,
      now,
      disposable: null,
      ready: null,
    }
    if (typeof monaco.languages?.registerCompletionItemProvider === "function") {
      state.disposable = monaco.languages.registerCompletionItemProvider(
        languageId,
        {
          triggerCharacters: [":", "("],
          async provideCompletionItems(model, position) {
            const bounded = readTextBeforeCursorBounded(model, position)
            if (bounded.text === null) {
              return { suggestions: [] }
            }
            const textBeforeCursor = bounded.text
            const lineContent = model.getLineContent(position.lineNumber)
            const lineBeforeCursor = lineContent.slice(0, position.column - 1)
            const charAfterCursor = lineContent.slice(
              position.column - 1,
              position.column
            )

            const context = detectCompletionContext(
              textBeforeCursor,
              lineBeforeCursor
            )
            if (context.type === "suppressed") {
              return { suggestions: [] }
            }

            const startColumn = Math.max(
              1,
              position.column - context.prefix.length
            )
            const range = {
              startLineNumber: position.lineNumber,
              startColumn,
              endLineNumber: position.lineNumber,
              endColumn: position.column,
            }

            let catalogItems = catalogCacheByUrl.get(state.activeUrl)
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

            const needGeneralAnalysis = context.type === "general"
            const { importedModules, userItems } = getModelAnalysis(model, {
              needImported: needGeneralAnalysis,
              needUser: needGeneralAnalysis,
            })

            return {
              suggestions: buildCompletionItems({
                catalogItems,
                userItems,
                importedModules,
                context,
                range,
                charAfterCursor,
                monaco,
              }),
            }
          },
        }
      )
    }
    providersByLang.set(languageId, state)
    providerState = state
  } else {
    if (completionsUrl) {
      providerState.activeUrl = completionsUrl
    }
    if (typeof fetchImpl === "function") {
      providerState.fetchImpl = fetchImpl
    }
    if (typeof failureCooldownMs === "number") {
      providerState.failureCooldownMs = failureCooldownMs
    }
    if (typeof now === "function") {
      providerState.now = now
    }
  }

  const model = editor.getModel?.()
  if (
    model &&
    typeof model.getLanguageId === "function" &&
    model.getLanguageId() !== languageId &&
    typeof monaco.editor?.setModelLanguage === "function"
  ) {
    monaco.editor.setModelLanguage(model, languageId)
  }

  providerState.ready = fetchCompletionCatalog(completionsUrl, fetchImpl, {
    cooldownMs: providerState.failureCooldownMs,
    now: providerState.now,
  })

  // ホバー解説・定義ジャンプの言語プロバイダも同一 (monaco, languageId) でシングルトン接続する
  providerState.languageFeatures = attachPrologLanguageFeatures({
    monaco,
    editor,
    languageId,
    completionsUrl,
    fetchImpl,
    failureCooldownMs: providerState.failureCooldownMs,
    now: providerState.now,
  })

  return providerState
}

function resolveMonacoInstance(event, options = {}) {
  return (
    options.monaco ||
    event?.detail?.monaco ||
    event?.detail?.editor?.monaco ||
    globalThis.monaco ||
    null
  )
}

/**
 * `live_monaco_editor` の `lme:editor_mounted` イベントに連動して
 * 補完プロバイダを自動接続するリスナーを 1 回だけ登録する。
 */
export function initPrologCompletion(options = {}) {
  if (typeof window === "undefined") return null
  initPrologDiagnosticsListener()
  if (mountedListener) return mountedListener

  const logger = options.logger ?? globalThis.console

  mountedListener = (event) => {
    const target = event?.target
    const container = target?.closest?.(
      "[data-completions-url], [data-editor-language], #prolog-editor-container"
    )
    const isTargetEditor = Boolean(
      container ||
        target?.dataset?.completionsUrl ||
        target?.dataset?.editorLanguage ||
        event?.detail?.editor?.path?.endsWith?.(".pl") ||
        event?.detail?.editor?.path?.endsWith?.(".pro")
    )
    if (!isTargetEditor) return null

    const editor = event?.detail?.editor?.standalone_code_editor
    if (!editor) {
      logger?.warn?.(
        "[mosa-prolog completion] Monaco Editor インスタンスを取得できなかったため補完プロバイダを接続できませんでした。"
      )
      return null
    }

    const completionsUrl =
      container?.dataset?.completionsUrl ||
      target?.dataset?.completionsUrl ||
      DEFAULT_COMPLETIONS_URL
    const languageId =
      container?.dataset?.editorLanguage ||
      target?.dataset?.editorLanguage ||
      DEFAULT_LANGUAGE_ID
    const fetchImpl = options.fetchImpl || globalThis.fetch

    const monaco = resolveMonacoInstance(event, options)
    if (monaco) {
      return attachPrologCompletion({
        monaco,
        editor,
        languageId,
        completionsUrl,
        fetchImpl,
      })
    }

    // live_monaco_editor が globalThis.monaco を公開しない構成向けに、任意のローダー経由でも解決できるようにする
    if (typeof options.monacoLoader?.init === "function") {
      return Promise.resolve(options.monacoLoader.init())
        .then((loadedMonaco) => {
          if (!loadedMonaco) {
            logger?.warn?.(
              "[mosa-prolog completion] Monaco API を取得できなかったため補完プロバイダを接続できませんでした。"
            )
            return null
          }
          return attachPrologCompletion({
            monaco: loadedMonaco,
            editor,
            languageId,
            completionsUrl,
            fetchImpl,
          })
        })
        .catch(() => {
          logger?.warn?.(
            "[mosa-prolog completion] Monaco ローダーの初期化に失敗したため補完プロバイダを接続できませんでした。"
          )
          return null
        })
    }

    logger?.warn?.(
      "[mosa-prolog completion] Monaco API（event.detail.monaco / globalThis.monaco）を取得できなかったため補完プロバイダを接続できませんでした。"
    )
    return null
  }

  window.addEventListener("lme:editor_mounted", mountedListener)
  return mountedListener
}

/**
 * キャッシュ・イベントリスナーを初期化する（主に単体テスト用）。
 */
export function resetCompletionState() {
  catalogCacheByUrl.clear()
  inFlightFetchByUrl.clear()
  failedFetchUntilByUrl.clear()
  modelAnalysisCache = new WeakMap()
  resetLanguageFeaturesState()
  if (mountedListener && typeof window !== "undefined") {
    window.removeEventListener("lme:editor_mounted", mountedListener)
  }
  mountedListener = null
}
