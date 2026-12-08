# frozen_string_literal: true

# 機密らしい値・平文パスワード・構造化ファイル内シークレットの検出と伏字化。
require "yaml"
require "json"
require "date"
require "set"
require_relative "yaml_codec"

def non_empty_str(val)
  val.is_a?(String) && !val.empty? ? val : nil
end

def safe_dig(obj, *keys)
  cur = obj
  keys.each do |k|
    return nil unless cur.is_a?(Hash)

    cur = cur[k]
  end
  cur
end

def safe_array(val)
  val.is_a?(Array) ? val : []
end

def valid_port_int(raw)
  num = if raw.is_a?(Integer)
          raw
        elsif raw.is_a?(String) && raw.match?(/\A\d+\z/)
          raw.to_i
        end
  num if num && num.between?(1, 65_535)
end

# ---------------------------------------------------------------------------
# 機密らしい値の検出（当たったら昇格を止める。値そのものは表示しない）
# ---------------------------------------------------------------------------
SECRET_VALUE_PATTERNS = {
  "PEM 形式の秘密鍵" => /-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----/,
  "PGP 秘密鍵ブロック" => /-----BEGIN PGP PRIVATE KEY BLOCK-----/,
  "AWS アクセスキー ID" => /(?<![A-Za-z0-9])(?:AKIA|ASIA)[0-9A-Z]{16}(?![A-Za-z0-9])/,
  "GitHub トークン" => /(?<![A-Za-z0-9])(?:gh[pousr]_[A-Za-z0-9]{36,}|github_pat_\w{22,})/,
  "Slack トークン" => /(?<![A-Za-z0-9])xox[bpars]-[A-Za-z0-9-]{10,}/,
  "Discord Bot トークン" => /(?<![A-Za-z0-9])[MNO][A-Za-z\d]{23,25}\.[A-Za-z\d_-]{6}\.[A-Za-z\d_-]{27,}(?![A-Za-z0-9_-])/,
  "Discord Webhook URL" => %r{https://(?:ptb\.|canary\.)?discord(?:app)?\.com/api/webhooks/\d+/[A-Za-z0-9_-]+},
  "OpenAI API キー" => /(?<![A-Za-z0-9])sk-(?!ant-)(?:proj-|svcacct-)?[A-Za-z0-9_-]{20,}(?![A-Za-z0-9_-])/,
  "Anthropic API キー" => /(?<![A-Za-z0-9])sk-ant-[A-Za-z0-9_-]{20,}(?![A-Za-z0-9_-])/,
  "Stripe の本番キー" => /(?<![A-Za-z0-9])(?:sk|rk)_live_[A-Za-z0-9]{16,}/,
  "Google API キー" => /(?<![A-Za-z0-9])AIza[0-9A-Za-z_-]{35}/,
  "JWT トークン" => /(?<![A-Za-z0-9])eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}(?![A-Za-z0-9_-])/,
  "認証ヘッダ (Bearer / Basic)" => /(?:(?<![A-Za-z0-9])Authorization(?>\s*):(?>\s*)(?:Bearer|Basic)(?>\s+)[A-Za-z0-9._~+\/=-]{10,}|(?<![A-Za-z0-9])Bearer(?>\s+)[A-Za-z0-9._~+\/=-]{20,})/i,
  "サービスアカウントの秘密鍵（JSON）" => /"private_key"(?>\s*):/,
  "パスワード入りの URL" => %r{(?<![a-zA-Z0-9])[a-zA-Z][a-zA-Z0-9+.-]{0,31}://[^/\s@:]*:[^/\s@]+@}
}.freeze

SECRET_NAME_TOKEN_RE = /(?:^|_)(?:PASSWORD|PASSWD|PASS|PWD|SECRET|SECRET_KEY_BASE|TOKEN|API_?KEY|PRIVATE_?KEY|ACCESS_?KEY|SECRET_?KEY|MASTER_?KEY|ENCRYPTION_?KEY|SIGNING_?KEY|CREDENTIALS?|PASSPHRASE|WEBHOOK_URL)(?:$|_)/i
SECRET_NAME_BENIGN_SUFFIX_RE = /_(?:TTL|TIMEOUT|EXPIR(?:Y|ES|ATION)|MAX_AGE|LENGTH|MIN_LENGTH|MAX_LENGTH|HEADER|PATH|FILE|DIR|ENABLED|DISABLED|MODE|TYPE|FORMAT|ALGO(?:RITHM)?|ENCRYPTION|ENCODING|POLICY|SCHEME|METHOD|ISSUER|AUDIENCE|SCOPES?|PREFIX|SUFFIX|NAME|COUNT|LIMIT|SIZE|INTERVAL|SECONDS|MS|MINUTES|HOURS|DAYS|ENDPOINT)\z/i
SECRET_HTTP_HEADER_RE = /\A(?:(?:proxy[-_.])?authorization|cookie|x[-_.](?:api[-_.]?key|auth(?:[-_.].*)?|token))\z/i

PLACEHOLDER_VALUE_RE = /\A(?:
  \$\{[!#]?(?>[A-Za-z_][A-Za-z0-9_.]*)(?:\}|[:#%\/^,?+=-](?>(?:(?!\$\()[^}`])*)\}) |
  \$\([A-Za-z_][A-Za-z0-9_.-]*\) |
  \$[A-Za-z_][A-Za-z0-9_]* |
  <[^>"'=]+> |
  \{\{[^}"'=]+\}\} |
  changeme |
  replace[_-]?me |
  your[_-][A-Za-z0-9_.-]* |
  example |
  dummy |
  placeholder |
  null | ~ | true | false
)\z/ix

# K8s 参照名のみを格納するスキーマキー（キー名判定のみ対象外とし、値パターン検査は必ず実施する）
SAFE_REF_META_KEYS = %w[
  secretKey configMapKey secretName cmName claimName envName key name ref existingServiceName
  secret.reloader.stakater.com/reload
  nginx.ingress.kubernetes.io/auth-secret
  nginx.ingress.kubernetes.io/auth-tls-secret
  nginx.ingress.kubernetes.io/proxy-ssl-secret
].freeze

STRICT_BASE64_RE = /\A(?:[A-Za-z0-9+\/]{4})*(?:[A-Za-z0-9+\/]{2}==|[A-Za-z0-9+\/]{3}=)?\z/

# 値に当たる検出パターンの名前だけを返す（当たらなければ空）。値そのものは返さない。
# SECRET_VALUE_PATTERNS の最短一致は "a://:b@" の 7 バイトのため、7 バイト未満は即座に除外する。
def secret_value_rules(str)
  return [] unless str.is_a?(String) && str.bytesize >= 7

  text = normalize_utf8(str)
  SECRET_VALUE_PATTERNS.filter_map { |label, re| label if text.match?(re) }
end

def string_contains_dotenv_secret?(str)
  return false unless str.is_a?(String) && str.bytesize >= 5 && respond_to?(:dotenv_secret_rules, true)

  text = normalize_utf8(str)
  return false unless text.include?("{") || text.include?("[") || text.include?(":") || text.include?("=")

  !dotenv_secret_rules(text, redact_keys: false).empty?
end

def redact_secret_label(str, replacement: "<redacted>")
  unless str.is_a?(String) || str.is_a?(Symbol) || str.is_a?(Numeric) ||
         str.nil? || str == true || str == false || str.is_a?(Date) || str.is_a?(Time)
    return replacement
  end

  s = str.to_s
  return s if s.bytesize < 5
  return replacement unless secret_value_rules(s).empty?
  return replacement if string_contains_dotenv_secret?(s)

  s
end

def value_contains_secret?(val, depth = 0)
  return true if depth > 16

  case val
  when String
    !secret_value_rules(val).empty? || string_contains_dotenv_secret?(val)
  when Symbol
    s = val.to_s
    !secret_value_rules(s).empty? || string_contains_dotenv_secret?(s)
  when Array
    val.any? { |el| value_contains_secret?(el, depth + 1) }
  when Hash
    val.any? do |k, v|
      ks = k.is_a?(String) || k.is_a?(Symbol) ? normalize_utf8(k.to_s).tr("\uFFFD", "_") : nil
      placeholder_fn = respond_to?(:secret_value_placeholder?, true) ? :secret_value_placeholder? : :secret_placeholder?
      key_secret = ks && secret_name?(ks) &&
                   ((v.is_a?(String) && !send(placeholder_fn, normalize_utf8(v))) ||
                    (v.is_a?(Symbol) && !send(placeholder_fn, normalize_utf8(v.to_s))) ||
                    v.is_a?(Numeric) ||
                    (v.is_a?(Hash) && !v.empty?) ||
                    (v.is_a?(Array) && !v.empty?))
      key_secret || value_contains_secret?(k, depth + 1) || value_contains_secret?(v, depth + 1)
    end
  else
    raw = val.inspect
    !secret_value_rules(raw).empty? || string_contains_dotenv_secret?(raw)
  end
end

def redact_inspect(val, replacement: "<redacted>")
  if val.is_a?(Hash) || val.is_a?(Array)
    return value_contains_secret?(val) ? replacement.inspect : "<#{val.class}>"
  end

  if val.is_a?(String)
    redact_secret_label(val, replacement: replacement).inspect
  elsif value_contains_secret?(val)
    replacement.inspect
  else
    raw = val.inspect
    redact_secret_label(raw, replacement: replacement) == raw ? raw : replacement.inspect
  end
end

def decode_strict_base64(b64)
  return nil unless b64.is_a?(String) && !b64.empty? && b64.match?(STRICT_BASE64_RE)

  b64.unpack1("m0")
rescue ArgumentError
  nil
end

# 厳密な RFC 4648 base64 検証のうえ復号し、検出規則にかける（値そのものは返さない）。
def secret_binary_rules(b64)
  return ["binaryData を復号できない"] unless b64.is_a?(String)
  return [] if b64.empty?

  raw_bytes = decode_strict_base64(b64)
  return ["binaryData を復号できない"] if raw_bytes.nil?

  rules = secret_value_rules(b64)
  utf8 = String.new(raw_bytes, encoding: Encoding::UTF_8)
  decoded_text = utf8.valid_encoding? ? utf8 : normalize_utf8(raw_bytes)
  rules = (rules + secret_value_rules(decoded_text)).uniq
  if utf8.valid_encoding? && !utf8.include?("\x00")
    rules = (rules + dotenv_secret_rules(utf8)).uniq
  end
  rules
end

def secret_name?(name)
  s = name.to_s.strip.tr(". \t/:-", "_").squeeze("_")
  return false if s.empty?
  return false if s.match?(SECRET_NAME_BENIGN_SUFFIX_RE)

  s.match?(SECRET_NAME_TOKEN_RE)
end

def secret_placeholder?(val)
  s = val.to_s.strip
  if (s.start_with?('"') && s.end_with?('"') && s.length >= 2) ||
     (s.start_with?("'") && s.end_with?("'") && s.length >= 2)
    s = s[1..-2].to_s.strip
  end
  s.empty? || s.match?(PLACEHOLDER_VALUE_RE)
end

MAX_YAML_AST_BYTES = 262_144
MAX_LARGE_JSON_BYTES = 1_048_576
MAX_NESTED_LEAF_BYTES = 65_536
MAX_AST_NODES = 20_000
MAX_AST_DEPTH = 32
MAX_LEAF_NEST_DEPTH = 8
MAX_SCALAR_ANCHORS = MAX_AST_NODES

PLAIN_YAML_KEY_RE = /\A[A-Za-z0-9_][A-Za-z0-9_.\/:-]*\z/
PLAIN_YAML_SPACE_KEY_RE = /\A[A-Za-z0-9_][A-Za-z0-9_. \t\/-]{0,63}\z/
ENGLISH_PROSE_KEY_WORD_RE = /\b(?:do|not|dont|never|always|please|note|warning|warn|info|debug|notice|hint|tip|about|for|to|the|a|an|this|that|your|how|when|where|if|use|see|remember|hardcode|commit|error|failed|loading|unable|cannot|configure|rotate)\b/i
YAML_RUBY_SYM_KEY_RE = /\A:[A-Za-z_][A-Za-z0-9_.-]*\z/
YAML_PLAIN_BOOL_RE = /\A(?:yes|no|on|off)\z/i
YAML_NON_SCALAR_MARKERS = %w[{ } [ ] {} [] | > |- >- |+ >+].freeze
YAML_BLOCK_SCALAR_MARKER_RE = /\A[|>](?:[1-9][+-]?|[+-][1-9]?)?(?:(?>[ \t]*)#.*)?\z/
YAML_NODE_PROP_PREFIX_RE = /\A(?:(?:&[A-Za-z0-9_-]+|![^\s,}\]]+)(?>[ \t]+)){1,2}/
YAML_EMPTY_SPACE_KEY_TAIL_RE = /\A(?:(?>[ \t]+)(?>&[A-Za-z0-9_-]+|![^\s,}\]]+)){1,2}\z/
FLOW_CONTAINER_LOOKAHEAD_RE = /(?:\{(?!\{)(?>\s{0,64})(?:\}|"[^"\r\n]{1,64}"(?>\s{0,16}):|'[^'\r\n]{1,64}'(?>\s{0,16}):|(?>[A-Za-z_][A-Za-z0-9_.\/-]{0,63})(?>\s{0,16}):(?:\s|["']))|\[(?>\s{0,64})(?:\]|\{|\[))/
YAML_FLOW_CONTAINER_PREFIX_RE = /\A#{FLOW_CONTAINER_LOOKAHEAD_RE}/

# クォート付きキー本体: Ruby Onigmo の真のアトミックグループ (?>...)＋排他原子＋上限 64 原子で厳密 O(N) を保証
# （注意: Onigmo では {m,n}+ が所有量指定子ではなく (X{m,n})+ となり ReDoS を起こすため使用禁止）
QUOTED_KV_KEY_ATOM = /(?>(?:[A-Za-z0-9_:]|\\u[0-9A-Fa-f]{4})(?:[A-Za-z0-9_. \t\/:-]|\\u[0-9A-Fa-f]{4}|\\[nrt]){0,63})/

# 行頭代入（dotenv / INI / YAML 行）: 未クォートの ":" は後ろに空白またはクォートを必須とし
# コンテナイメージ "token:v1.2.3" 等の誤検知を防ぐ。アトミック [ \t] + 貪欲 (.+)\z で O(N^2) バックトラックを排除。
LINE_KV_RE = /\A(?:(export)(?>[ \t]+))?(?:
  "[\t\x20]{0,8}(#{QUOTED_KV_KEY_ATOM})"(?>[ \t]*)([:=])(?>[ \t]*) |
  '[\t\x20]{0,8}(#{QUOTED_KV_KEY_ATOM})'(?>[ \t]*)([:=])(?>[ \t]*) |
  ([A-Za-z_][A-Za-z0-9_.-]*)(?>[ \t]*)(\+?=)(?>[ \t]*) |
  :?([A-Za-z_][A-Za-z0-9_.\/-]*)(?>[ \t]*)(:)(?:(?>[ \t]+)|(?=["']))
)(.+)\z/x
YAML_EMPTY_KEY_LINE_RE = /\A(?:
  "[\t\x20]{0,8}(#{QUOTED_KV_KEY_ATOM})" |
  '[\t\x20]{0,8}(#{QUOTED_KV_KEY_ATOM})' |
  :?([A-Za-z_][A-Za-z0-9_.\/-]{0,63})
)(?>[ \t]*):(?:(?>[ \t]+)(?>&[A-Za-z0-9_-]+|![^\s,}\]]+)){0,2}\z/x
SHELL_PLACEHOLDER_CMD_RE = /\A(?:"(?:\$\{(?>(?:(?!\$\()[^}\s{`]){1,128})\}|\$\([A-Za-z_][A-Za-z0-9_.-]{0,127}\)|\$[A-Za-z_][A-Za-z0-9_]*)"|\$\{(?>(?:(?!\$\()[^}\s{`]){1,128})\}|\$\([A-Za-z_][A-Za-z0-9_.-]{0,127}\)|\$[A-Za-z_][A-Za-z0-9_]*)\s+(?:(?:&&|\|\|)\s+[A-Za-z_.\/]|(?:\.?\/[A-Za-z0-9._\/-]+|(?:exec|node(?:js)?|python\d*(?:\.\d+)?|ruby|sh|bash|env|java|go|php|perl|dotnet)\s|[A-Za-z_][A-Za-z0-9_]*=))/

# 線形時間 O(N) のインライン KV 走査（dotenv_secret_rules と shell/script スキャナで共有）:
# - クォート付きキー: 空白・"/"・":"・\uXXXX エスケープ対応（上限 64 原子、アトミックグループでバックトラックなし）
# - 未クォートキー + "=" / "+=": ゼロ幅境界 (?<=[\s{,\[\(;&?'"`]) で区切り文字を消費せず検出
# - 未クォートキー + ":": 行頭または構造区切り・クォートの直後のみ（英文中の "password: use ESO" を除外）
# - 単一クォート値は POSIX / YAML 仕様どおり '([^']*)' とし、\' によるクォート飲み込みを防ぐ
# - 裸値は真の構造化オブジェクト/配列先頭（{}, {k:...}, [], [{, [[）のみ O(1) 有界先読みで除外し、
#   {leaked} / {"leaked"} / [leaked] / ["leaked"] 等のリテラル値を確実に捕捉する
INLINE_KV_RE = /
  (?:
    (?:^|(?<=[\s{,\[\(;&?'"]))"[\t\x20]{0,8}(#{QUOTED_KV_KEY_ATOM})"\s*[:=]\s* |
    (?:^|(?<=[\s{,\[\(;&?'"]))'[\t\x20]{0,8}(#{QUOTED_KV_KEY_ATOM})'\s*[:=]\s* |
    (?:^|(?<=[\s{,\[\(;&?'"`]))([A-Za-z_][A-Za-z0-9_.-]*)\s*\+?=\s* |
    (?:^(?>[ \t-]*)(?=[A-Za-z_:])|(?<=[{,\[\(;'"`])(?>\s*)):?([A-Za-z_][A-Za-z0-9_.\/-]*)\s*(?::\s+|:(?=["']))
  )
  (?:
    "((?>[^"\\]*(?:\\.[^"\\]*)*))" |
    '([^']*)' |
    ((?:\$\{[^}\s{]{1,128}\}|\{\{[^}\r\n{"'=]{1,128}\}\}|\$\([^)\s(]{1,128}\)|<[^>\r\n<"'=:;]{1,128}>)(?=$|[\s,}\];"')&])|(?!#{FLOW_CONTAINER_LOOKAHEAD_RE})(?:[\{\[](?>\s{0,16})(?:"(?>[^"\\]*(?:\\.[^"\\]*)*)"|'[^']*')(?>[^\s,}\];"')&]*)|(?>(?:[^\s,}\];"')&${]+|\$\{[^}\s{]{1,128}\}|\{\{[^}\r\n{"'=]{1,128}\}\}|\$\([^)\s(]{1,128}\)|[${])+)))
  )
/x

def decode_quoted_kv_key(raw)
  return raw unless raw.include?("\\")

  raw.gsub(/\\u([0-9A-Fa-f]{4})|\\([nrt])/) do
    if Regexp.last_match(1)
      cp = Regexp.last_match(1).to_i(16)
      cp.between?(0x20, 0xD7FF) || cp.between?(0xE000, 0xFFFF) ? cp.chr(Encoding::UTF_8) : " "
    else
      " "
    end
  end
end

def strip_unquoted_inline_comment(line)
  return line unless line.include?("#")

  quote = nil
  pos = 0
  len = line.length
  while pos < len
    idx = line.index(/["'\\#]/, pos)
    break unless idx

    ch = line[idx]
    if quote == '"'
      if ch == "\\"
        pos = idx + 2
        next
      elsif ch == '"'
        quote = nil
      end
    elsif quote == "'"
      quote = nil if ch == "'"
    else
      if ch == '"'
        quote = '"'
      elsif ch == "'"
        # 単語中のアポストロフィ ("it's", "don't") は単一クォート開始とみなさない
        prev = idx > 0 ? line[idx - 1] : nil
        quote = "'" unless prev && prev.match?(/[A-Za-z0-9_]/)
      elsif ch == "#"
        return "" if idx == 0

        prev = line[idx - 1]
        return line[0...idx] if prev == " " || prev == "\t" || prev == ";"
      end
    end
    pos = idx + 1
  end
  line
end

def extract_valid_yaml_ast_key(k_node, v_node = nil)
  return [false, nil] unless k_node.is_a?(Psych::Nodes::Scalar)

  raw = k_node.value.to_s
  if k_node.tag == "!ruby/symbol"
    norm = raw.sub(/\A:/, "").tr("\r\n", " ").strip
    return [true, norm] unless norm.empty?

    return [false, nil]
  end

  unless k_node.plain
    norm = raw.tr("\r\n", " ").strip
    return [true, norm] unless norm.empty?

    return [false, nil]
  end

  return [true, raw] if raw == "<<"
  return [true, raw[1..]] if raw.match?(YAML_RUBY_SYM_KEY_RE)
  return [true, raw] if raw.match?(PLAIN_YAML_KEY_RE) && !raw.include?("://")

  if raw.match?(PLAIN_YAML_SPACE_KEY_RE) && !raw.match?(/\s-/)
    if v_node.is_a?(Psych::Nodes::Scalar) && v_node.plain
      v_str = v_node.value.to_s.strip
      words = raw.split(/[ \t]+/)
      if v_str.match?(/[ \t]/) && (raw.match?(ENGLISH_PROSE_KEY_WORD_RE) || words.length >= 4)
        return [false, nil]
      end
    end
    return [true, raw]
  end

  [false, nil]
end

def record_scalar_anchor(scalar_node, state)
  anchor = scalar_node.anchor
  return true if anchor.nil? || anchor.empty?

  if state[:scalar_anchors].key?(anchor) || state[:scalar_anchors].size < MAX_SCALAR_ANCHORS
    state[:scalar_anchors][anchor] = scalar_node
    true
  else
    state[:truncated] = true
    false
  end
end

def yaml_scalar_placeholder?(scalar_node)
  val = scalar_node.value.to_s
  return true if secret_value_placeholder?(val)
  return true if scalar_node.plain && val.strip.match?(YAML_PLAIN_BOOL_RE)

  false
end

def yaml_stage3_unquote_key(raw)
  s = raw.strip
  if s.length >= 2 && s.start_with?('"') && s.end_with?('"')
    decode_quoted_kv_key(s[1..-2]).strip
  elsif s.length >= 2 && s.start_with?("'") && s.end_with?("'")
    s[1..-2].gsub("''", "'").strip
  else
    s.sub(/\A:/, "").strip
  end
end

def yaml_stage3_space_key_prose?(raw_key, val_no_props)
  return false unless val_no_props.match?(/[ \t]/)

  quoted = val_no_props.length >= 2 &&
           ((val_no_props.start_with?('"') && val_no_props.end_with?('"')) ||
            (val_no_props.start_with?("'") && val_no_props.end_with?("'")))
  return false if quoted

  raw_key.match?(ENGLISH_PROSE_KEY_WORD_RE) || raw_key.split(/[ \t]+/).length >= 4
end

# Stage 3 用: 空白を含む未クォート YAML キー（例: "api key: <SECRET>" / "api key: |-" / "api key:"）を
# 厳密 O(N)・UTF-8 安全（先頭〜":" 間を 7-bit ASCII バイト走査）で解析する。
def parse_stage3_space_yaml_line(line_body)
  n = line_body.bytesize
  return nil if n < 4

  b0 = line_body.getbyte(0)
  return nil unless (b0 >= 65 && b0 <= 90) || (b0 >= 97 && b0 <= 122) || (b0 >= 48 && b0 <= 57) || b0 == 95

  i = 1
  last_non_ws = 0
  while i < n
    b = line_body.getbyte(i)
    break if b == 58 # ':'

    if b == 32 || b == 9
      i += 1
    elsif (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57) ||
          b == 95 || b == 46 || b == 47 || b == 45 # '_' '.' '/' '-'
      return nil if i >= 64

      last_non_ws = i
      i += 1
    else
      return nil
    end
  end
  return nil if i >= n || line_body.getbyte(i) != 58

  key_end = last_non_ws + 1
  return nil if key_end < 3 || key_end > 64

  # 0..i は全て 7-bit ASCII のため byte offset == UTF-8 char offset
  raw_key = line_body[0...key_end]
  return nil unless raw_key.include?(" ") || raw_key.include?("\t")
  return nil unless raw_key.match?(PLAIN_YAML_SPACE_KEY_RE)
  return nil if raw_key.match?(/\s-/)

  after_colon = line_body[(i + 1)..]
  return [:empty, raw_key, nil] if after_colon.empty? || after_colon.match?(YAML_EMPTY_SPACE_KEY_TAIL_RE)
  return nil unless after_colon.start_with?(" ", "\t")

  raw_val = after_colon.strip.sub(/,\z/, "").rstrip
  return [:empty, raw_key, nil] if raw_val.empty?

  val_no_props = raw_val.sub(YAML_NODE_PROP_PREFIX_RE, "")
  return [:block, raw_key, nil] if val_no_props.match?(YAML_BLOCK_SCALAR_MARKER_RE)
  return nil if yaml_stage3_space_key_prose?(raw_key, val_no_props)

  [:kv, raw_key, raw_val]
end

def yaml_stage3_nested_structure_line?(clean)
  return true if clean == "-" || clean.start_with?("- ", "-\t")
  return true if clean == "?" || clean.start_with?("? ", "?\t")
  return true if clean == "{" || clean == "[" || clean.match?(YAML_FLOW_CONTAINER_PREFIX_RE)
  return true if clean.match?(YAML_EMPTY_KEY_LINE_RE)

  if (nm = clean.match(LINE_KV_RE))
    op = nm[3] || nm[5] || nm[7] || nm[9]
    return true if op == ":"
  end
  return true if parse_stage3_space_yaml_line(clean)

  false
end

def scan_text_lines_and_inline_kv(text, found_keys, inner_depth = 0, whole_line: true)
  return if text.empty? || inner_depth > 2

  pending_block_key = nil
  pending_block_indent = -1
  pending_block_lines = nil
  pending_block_bytes = 0
  pending_block_overflow = false

  pending_nextline_key = nil
  pending_nextline_indent = -1
  pending_nextline_is_space_key = false

  pending_explicit_key = nil
  pending_explicit_indent = -1
  pending_explicit_key_block = false
  pending_explicit_key_lines = nil
  pending_explicit_key_bytes = 0

  flush_pending_block = lambda do
    if pending_block_key
      if pending_block_overflow
        found_keys << pending_block_key
      else
        body = pending_block_lines.join("\n").strip
        if !body.empty? && !secret_value_placeholder?(body) && !body.match?(YAML_PLAIN_BOOL_RE)
          found_keys << pending_block_key
        end
      end
      pending_block_key = nil
      pending_block_indent = -1
      pending_block_lines = nil
      pending_block_bytes = 0
      pending_block_overflow = false
    end
  end

  start_pending_block = lambda do |key, indent|
    if secret_name?(key)
      pending_block_key = key
      pending_block_indent = indent
      pending_block_lines = []
      pending_block_bytes = 0
      pending_block_overflow = false
    end
  end

  norm_text = if text.include?("\r") || text.include?("\u0085") || text.include?("\u2028") || text.include?("\u2029")
                text.gsub(/\r\n?|\u0085|\u2028|\u2029/, "\n")
              else
                text
              end

  norm_text.each_line do |line|
    raw_line = line.sub(/\A[\uFEFF\uFFFD]+/, "").chomp
    leading_indent = 0
    raw_len = raw_line.length
    leading_indent += 1 while leading_indent < raw_len && raw_line.getbyte(leading_indent) == 32
    stripped = raw_line.strip

    is_doc_marker = whole_line && leading_indent == 0 && raw_len >= 3 &&
                    (raw_line.start_with?("---") || raw_line.start_with?("...")) &&
                    (raw_len == 3 || raw_line.getbyte(3) == 32 || raw_line.getbyte(3) == 9)

    if whole_line && pending_block_key
      if stripped.empty?
        next
      elsif !is_doc_marker && leading_indent > pending_block_indent
        if !pending_block_overflow
          if pending_block_bytes + stripped.bytesize > 4096
            pending_block_overflow = true
          else
            pending_block_lines << stripped
            pending_block_bytes += stripped.bytesize + 1
          end
        end
        next
      else
        flush_pending_block.call
      end
    end

    if whole_line && pending_explicit_key_block
      if stripped.empty?
        next
      elsif !is_doc_marker && leading_indent > pending_explicit_indent
        if pending_explicit_key_bytes < 256
          pending_explicit_key_lines << stripped
          pending_explicit_key_bytes += stripped.bytesize + 1
        end
        next
      else
        pending_explicit_key = yaml_stage3_unquote_key(pending_explicit_key_lines.join(" "))
        pending_explicit_key = nil if pending_explicit_key.empty?
        pending_explicit_key_block = false
        pending_explicit_key_lines = nil
        pending_explicit_key_bytes = 0
      end
    end

    next if stripped.empty? || stripped.start_with?("#", ";", "//")

    if is_doc_marker
      pending_nextline_key = nil
      pending_nextline_is_space_key = false
      pending_explicit_key = nil
      next
    end

    clean = strip_unquoted_inline_comment(stripped).strip
    next if clean.empty?

    whole_line_verified_placeholder = false
    consumed_nextline = false

    if whole_line && pending_nextline_key
      if leading_indent > pending_nextline_indent
        nk = pending_nextline_key
        ni = pending_nextline_indent
        nk_space = pending_nextline_is_space_key
        pending_nextline_key = nil
        pending_nextline_indent = -1
        pending_nextline_is_space_key = false
        val_no_props = clean.sub(YAML_NODE_PROP_PREFIX_RE, "")
        if val_no_props.match?(YAML_BLOCK_SCALAR_MARKER_RE)
          start_pending_block.call(nk, ni)
          next
        elsif !yaml_stage3_nested_structure_line?(clean)
          is_prose = nk_space && yaml_stage3_space_key_prose?(nk, val_no_props)
          if clean.match?(YAML_PLAIN_BOOL_RE)
            whole_line_verified_placeholder = true
          elsif !is_prose && !secret_value_placeholder?(clean)
            found_keys << nk
          end
          consumed_nextline = true
        end
      else
        pending_nextline_key = nil
        pending_nextline_indent = -1
        pending_nextline_is_space_key = false
      end
    end

    if whole_line && !consumed_nextline
      dash_match = clean.match(/\A(?>-[ \t]+)+/)
      key_indent = dash_match ? leading_indent + dash_match[0].length : leading_indent
      line_body = dash_match ? clean[dash_match[0].length..] : clean
      consumed_explicit_val = false

      if pending_explicit_key
        if leading_indent == pending_explicit_indent &&
           (line_body == ":" || line_body.start_with?(": ", ":\t"))
          exp_key = pending_explicit_key
          pending_explicit_key = nil
          pending_explicit_indent = -1
          consumed_explicit_val = true
          raw_val = line_body.sub(/\A:[ \t]*/, "").strip.sub(/,\z/, "").rstrip
          val_no_props = raw_val.sub(YAML_NODE_PROP_PREFIX_RE, "")
          if val_no_props.empty?
            if secret_name?(exp_key)
              pending_nextline_key = exp_key
              pending_nextline_indent = key_indent
              pending_nextline_is_space_key = false
            end
            next
          elsif val_no_props.match?(YAML_BLOCK_SCALAR_MARKER_RE)
            start_pending_block.call(exp_key, key_indent)
            next
          elsif !raw_val.match?(YAML_FLOW_CONTAINER_PREFIX_RE) && !YAML_NON_SCALAR_MARKERS.include?(raw_val)
            if secret_name?(exp_key)
              if raw_val.match?(YAML_PLAIN_BOOL_RE)
                whole_line_verified_placeholder = true
              elsif !secret_value_placeholder?(raw_val)
                found_keys << exp_key
              end
            end
          end
        elsif leading_indent <= pending_explicit_indent
          pending_explicit_key = nil
          pending_explicit_indent = -1
        end
      end

      if !consumed_explicit_val && (line_body == "?" || line_body.start_with?("? ", "?\t"))
        raw_exp = line_body.sub(/\A\?[ \t]*/, "").strip
        exp_no_props = raw_exp.sub(YAML_NODE_PROP_PREFIX_RE, "")
        if exp_no_props.empty? || exp_no_props.match?(YAML_BLOCK_SCALAR_MARKER_RE)
          pending_explicit_key_block = true
          pending_explicit_indent = key_indent
          pending_explicit_key_lines = []
          pending_explicit_key_bytes = 0
        else
          exp_k = yaml_stage3_unquote_key(exp_no_props)
          unless exp_k.empty?
            pending_explicit_key = exp_k
            pending_explicit_indent = key_indent
          end
        end
        next
      elsif !consumed_explicit_val && (m = line_body.match(LINE_KV_RE))
        is_export = !m[1].nil?
        raw_key = if m[2] || m[4]
                    decode_quoted_kv_key(m[2] || m[4]).strip
                  else
                    m[6] || m[8]
                  end
        op = m[3] || m[5] || m[7] || m[9]
        raw_val = m[10].strip.sub(/,\z/, "").rstrip
        val_no_props = op == ":" ? raw_val.sub(YAML_NODE_PROP_PREFIX_RE, "") : raw_val

        if op == ":" && val_no_props.match?(YAML_BLOCK_SCALAR_MARKER_RE)
          start_pending_block.call(raw_key, key_indent)
          next
        end

        skip_whole_line = ((op == "=" || op == "+=" || is_export) && raw_val.match?(SHELL_PLACEHOLDER_CMD_RE)) ||
                          raw_val.match?(YAML_FLOW_CONTAINER_PREFIX_RE)
        unless skip_whole_line || raw_val.empty? || YAML_NON_SCALAR_MARKERS.include?(raw_val)
          if secret_name?(raw_key)
            if op == ":" && raw_val.match?(YAML_PLAIN_BOOL_RE)
              whole_line_verified_placeholder = true
            elsif !secret_value_placeholder?(raw_val)
              found_keys << raw_key
            end
          end
        end
      elsif !consumed_explicit_val && (em = line_body.match(YAML_EMPTY_KEY_LINE_RE))
        raw_key = if em[1] || em[2]
                    decode_quoted_kv_key(em[1] || em[2]).strip
                  else
                    em[3]
                  end
        if secret_name?(raw_key)
          pending_nextline_key = raw_key
          pending_nextline_indent = key_indent
          pending_nextline_is_space_key = false
        end
        next
      elsif !consumed_explicit_val && (sp = parse_stage3_space_yaml_line(line_body))
        sp_kind, raw_key, raw_val = sp
        if sp_kind == :block
          start_pending_block.call(raw_key, key_indent)
          next
        elsif sp_kind == :empty
          if secret_name?(raw_key)
            pending_nextline_key = raw_key
            pending_nextline_indent = key_indent
            pending_nextline_is_space_key = true
          end
          next
        else
          skip_whole_line = raw_val.match?(YAML_FLOW_CONTAINER_PREFIX_RE)
          unless skip_whole_line || raw_val.empty? || YAML_NON_SCALAR_MARKERS.include?(raw_val)
            if secret_name?(raw_key)
              if raw_val.match?(YAML_PLAIN_BOOL_RE)
                whole_line_verified_placeholder = true
              elsif !secret_value_placeholder?(raw_val)
                found_keys << raw_key
              end
            end
          end
        end
      end
    end

    next if whole_line_verified_placeholder
    next unless clean.include?("=") || clean.include?(":")

    balanced_checks = 0
    clean.scan(INLINE_KV_RE) do |qkey_dq, qkey_sq, eqkey, colkey, dq, sq, bare|
      lm = Regexp.last_match
      raw_key = if qkey_dq || qkey_sq
                  decode_quoted_kv_key(qkey_dq || qkey_sq).strip
                else
                  eqkey || colkey
                end
      val = dq || sq || bare.to_s
      next if val.empty? || YAML_NON_SCALAR_MARKERS.include?(val)

      if secret_name?(raw_key)
        # 厳密 O(1) 有界窓・回数上限付きで "$(echo -n "$VAR")" / $(cat /run/secrets/...) を完全取得
        is_ph = secret_value_placeholder?(val)
        if !is_ph && (dq || bare) && (val.start_with?("$(") || val.start_with?("${")) && balanced_checks < 64
          val_start = dq ? lm.begin(5) : lm.begin(7)
          if val_start
            win = clean[val_start, 512]
            close_ch = win && win[1] == "(" ? ")" : "}"
            if win && win.include?(close_ch)
              balanced_checks += 1
              st = { unbalanced: false }
              end_i = read_balanced_dollar(win, 0, String.new, [], st, in_outer_dq: !dq.nil? && win[1] == "{")
              if !st[:unbalanced] && end_i > 0
                after = clean[val_start + end_i]
                valid_end = dq ? (after == '"') : (after.nil? || after.match?(/[\s,}\];"')&]/))
                is_ph = secret_value_placeholder?(win[0...end_i]) if valid_end
              end
            end
          end
        end
        found_keys << raw_key unless is_ph
      elsif inner_depth < 2 && val.bytesize <= MAX_NESTED_LEAF_BYTES
        if (dq || sq) && (val.include?("=") || val.include?(":"))
          inner = dq ? val.gsub('\\"', '"').gsub("\\\\", "\\") : val
          scan_text_lines_and_inline_kv(inner, found_keys, inner_depth + 1, whole_line: whole_line)
        elsif bare && (val.include?("=") || (val.start_with?("{", "[") && val.include?(":")))
          scan_text_lines_and_inline_kv(val, found_keys, inner_depth + 1, whole_line: false)
        end
      end
    end
  end

  flush_pending_block.call
end

def scan_structured_string_leaf(str, found_keys, value_rules, depth, state)
  return if str.empty?

  if str.bytesize >= 7
    rules = secret_value_rules(str)
    value_rules.concat(rules) unless rules.empty?
  end

  nested_parsed_cleanly = false
  if depth < MAX_LEAF_NEST_DEPTH && str.bytesize <= MAX_NESTED_LEAF_BYTES && !state[:truncated]
    trimmed = str.lstrip
    looks_nested_struct = trimmed.start_with?("{", "[") || (str.include?("\n") && str.include?(":"))
    if looks_nested_struct
      nested_parsed_cleanly = parse_and_walk_yaml_stream(str, found_keys, value_rules, depth + 1, state)
    end
  end

  if !nested_parsed_cleanly && (str.include?("=") || str.include?(":"))
    scan_text_lines_and_inline_kv(str, found_keys)
  end
end

def walk_yaml_ast_node(node, found_keys, value_rules, depth, state)
  return if node.nil? || state[:truncated]

  if depth > MAX_AST_DEPTH
    state[:truncated] = true
    return
  end

  state[:nodes] += 1
  if state[:nodes] > MAX_AST_NODES
    state[:truncated] = true
    return
  end

  case node
  when Psych::Nodes::Mapping
    (node.children || []).each_slice(2) do |k_node, v_node|
      break if state[:truncated]
      next if k_node.nil?

      resolved_k = k_node.is_a?(Psych::Nodes::Alias) ? state[:scalar_anchors][k_node.anchor] : k_node

      if k_node.is_a?(Psych::Nodes::Mapping) || k_node.is_a?(Psych::Nodes::Sequence)
        walk_yaml_ast_node(k_node, found_keys, value_rules, depth + 1, state)
        k_valid = false
        norm_k = nil
      elsif k_node.is_a?(Psych::Nodes::Alias) && resolved_k.nil?
        k_valid = false
        norm_k = nil
      else
        if resolved_k.is_a?(Psych::Nodes::Scalar)
          k_str = resolved_k.value.to_s
          if k_str.bytesize >= 7
            kr = secret_value_rules(k_str)
            value_rules.concat(kr) unless kr.empty?
          end
          break unless record_scalar_anchor(resolved_k, state)
        end
        k_valid, norm_k = extract_valid_yaml_ast_key(resolved_k, v_node)
        state[:had_invalid_key] = true unless k_valid
      end

      break if state[:truncated]
      next if v_node.nil?

      case v_node
      when Psych::Nodes::Scalar
        state[:nodes] += 1
        if state[:nodes] > MAX_AST_NODES
          state[:truncated] = true
          break
        end
        break unless record_scalar_anchor(v_node, state)
        val = v_node.value.to_s
        found_keys << norm_k if k_valid && secret_name?(norm_k) && !yaml_scalar_placeholder?(v_node)
        scan_structured_string_leaf(val, found_keys, value_rules, depth + 1, state)
      when Psych::Nodes::Alias
        # コレクション Alias は展開せず O(1) でスキップ（YAML アンカー爆弾対策）。
        # スカラー単体アンカーのみ O(1) 参照し、password: *pw 経由の秘匿値も捕捉する。
        anchored = state[:scalar_anchors][v_node.anchor]
        if anchored.is_a?(Psych::Nodes::Scalar) && k_valid && secret_name?(norm_k) && !yaml_scalar_placeholder?(anchored)
          found_keys << norm_k
        end
      when Psych::Nodes::Mapping, Psych::Nodes::Sequence
        walk_yaml_ast_node(v_node, found_keys, value_rules, depth + 1, state)
      end
    end
  when Psych::Nodes::Sequence
    (node.children || []).each do |el|
      break if state[:truncated]

      case el
      when Psych::Nodes::Scalar
        state[:nodes] += 1
        if state[:nodes] > MAX_AST_NODES
          state[:truncated] = true
          break
        end
        break unless record_scalar_anchor(el, state)
        scan_structured_string_leaf(el.value.to_s, found_keys, value_rules, depth + 1, state)
      when Psych::Nodes::Alias
        next
      when Psych::Nodes::Mapping, Psych::Nodes::Sequence
        walk_yaml_ast_node(el, found_keys, value_rules, depth + 1, state)
      end
    end
  end
end

def parse_and_walk_yaml_stream(text, found_keys, value_rules, depth, state)
  stream = parse_yaml_stream_bounded(
    text,
    max_depth: 64,
    max_flow_depth: 64,
    max_nodes: MAX_AST_NODES * 3,
    max_docs: 2_000,
    max_flow_work: 500_000,
    max_tag_directives: MAX_YAML_TAG_DIRECTIVES
  )
  return false unless stream.is_a?(Psych::Nodes::Stream) && stream.children && !stream.children.empty?

  local_state = {
    nodes: state[:nodes],
    truncated: state[:truncated],
    had_invalid_key: false,
    scalar_anchors: {}
  }

  structured_docs = 0
  all_structured_or_empty = true
  stream.children.each do |doc|
    break if local_state[:truncated]
    next unless doc.is_a?(Psych::Nodes::Document)

    root = doc.root
    if root.nil?
      next
    elsif root.is_a?(Psych::Nodes::Mapping) || root.is_a?(Psych::Nodes::Sequence)
      structured_docs += 1
      walk_yaml_ast_node(root, found_keys, value_rules, depth, local_state)
    elsif root.is_a?(Psych::Nodes::Scalar)
      all_structured_or_empty = false
      v = root.value.to_s
      if v.bytesize >= 7
        vr = secret_value_rules(v)
        value_rules.concat(vr) unless vr.empty?
      end
    else
      all_structured_or_empty = false
    end
  end

  state[:nodes] = local_state[:nodes]
  state[:truncated] = true if local_state[:truncated]

  structured_docs > 0 && all_structured_or_empty && !local_state[:truncated] && !local_state[:had_invalid_key]
rescue Psych::Exception, StandardError, SystemStackError
  false
end

def scan_json_obj_fallback(obj, found_keys, value_rules, depth, state)
  return if state[:truncated]

  if depth > MAX_AST_DEPTH
    state[:truncated] = true
    return
  end

  state[:nodes] += 1
  if state[:nodes] > MAX_AST_NODES
    state[:truncated] = true
    return
  end

  case obj
  when Hash
    obj.each do |k, v|
      break if state[:truncated]

      state[:nodes] += 1
      if state[:nodes] > MAX_AST_NODES
        state[:truncated] = true
        break
      end

      ks = k.to_s
      if ks.bytesize >= 7
        kr = secret_value_rules(ks)
        value_rules.concat(kr) unless kr.empty?
      end
      if v.is_a?(String)
        next if v.empty?

        found_keys << ks if secret_name?(ks) && !secret_value_placeholder?(v)
        scan_structured_string_leaf(v, found_keys, value_rules, depth + 1, state)
      elsif v.is_a?(Numeric)
        found_keys << ks if secret_name?(ks)
      elsif v.is_a?(Hash) || v.is_a?(Array)
        scan_json_obj_fallback(v, found_keys, value_rules, depth + 1, state)
      end
    end
  when Array
    obj.each do |el|
      break if state[:truncated]

      state[:nodes] += 1
      if state[:nodes] > MAX_AST_NODES
        state[:truncated] = true
        break
      end

      if el.is_a?(String)
        scan_structured_string_leaf(el, found_keys, value_rules, depth + 1, state) unless el.empty?
      elsif el.is_a?(Hash) || el.is_a?(Array)
        scan_json_obj_fallback(el, found_keys, value_rules, depth + 1, state)
      end
    end
  end
end

def dotenv_secret_rules(str, redact_keys: true)
  return [] unless str.is_a?(String) && !str.empty?

  text = normalize_utf8(str)
  return [] unless text.include?("{") || text.include?("[") || text.include?(":") || text.include?("=")

  found_keys = []
  value_rules = []
  state = { nodes: 0, truncated: false }
  parsed_structured = false

  # 1. Psych.parse_stream AST 走査（JSON / YAML 1.2 を重複キー落ち無し・アンカー爆弾耐性付きで統一走査）
  if text.bytesize <= MAX_YAML_AST_BYTES
    parsed_structured = parse_and_walk_yaml_stream(text, found_keys, value_rules, 0, state)
  end

  # 2. >262 KiB の大規模 JSON や UTF-16 サロゲート対を含む JSON 向けフォールバック
  #    （parsed_structured は false のままにし、Step 3 で重複キーも確実に補完走査する）
  if !parsed_structured && text.bytesize <= MAX_LARGE_JSON_BYTES
    trimmed = text.lstrip
    if trimmed.start_with?("{", "[")
      begin
        parsed_json = JSON.parse(text, max_nesting: MAX_AST_DEPTH)
        if parsed_json.is_a?(Hash) || parsed_json.is_a?(Array)
          scan_json_obj_fallback(parsed_json, found_keys, value_rules, 0, state)
        end
      rescue JSON::ParserError, JSON::NestingError, SystemStackError
        # Step 3 にフォールバック
      end
    end
  end

  # 3. コメント除去・バランス済みプレースホルダ対応の行＆インライン KV 走査
  scan_text_lines_and_inline_kv(text, found_keys) unless parsed_structured

  return (value_rules.uniq + found_keys.uniq) unless redact_keys

  (value_rules.uniq + found_keys.uniq.map { |k| "設定テキスト内の機密項目 (#{redact_secret_label(k)})" }).uniq
end

SHELL_CMD_RE = /\A(?:.*\/)?(?:sh|bash|ash|dash|zsh|ksh|csh|tcsh|fish|su|eval)\z/
PYTHON_CMD_RE = /\A(?:.*\/)?python(?:\d+(?:\.\d+)*)?\z/
RUBY_CMD_RE = /\A(?:.*\/)?ruby(?:\d+(?:\.\d+)*)?\z/
NODE_CMD_RE = /\A(?:.*\/)?node(?:js)?\z/
PERL_CMD_RE = /\A(?:.*\/)?perl(?:\d+(?:\.\d+)*)?\z/
PHP_CMD_RE = /\A(?:.*\/)?php(?:\d+(?:\.\d+)*)?\z/
LUA_CMD_RE = /\A(?:.*\/)?lua(?:\d+(?:\.\d+)*)?\z/
AWK_CMD_RE = /\A(?:.*\/)?(?:g|m)?awk\z/
JQ_CMD_RE = /\A(?:.*\/)?jq\z/
CURL_CMD_RE = /\A(?:.*\/)?curl\z/
TRANSPARENT_CMD_PREFIX_RE = /\A(?:.*\/)?(?:env|exec|nohup|nice|ionice|timeout|setsid|stdbuf|chroot|gosu|su-exec|tini|dumb-init|busybox|time|command|builtin|xargs|sudo)\z/
SHELL_C_FLAG_RE = /\A(?:-[A-Za-z]*c|--command)\z/
HTTP_HEADER_FLAG_RE = /\A(?:-(?>[A-GI-Za-z0-9]*)H|--?(?:proxy-)?header)\z/
USER_AUTH_FLAG_RE = /\A(?:-(?>[A-TV-Za-tv-z0-9]*)[uU]|--?(?:proxy-)?user)\z/
CLI_FLAG_TOKEN_RE = /\A--?[A-Za-z0-9_][A-Za-z0-9_.-]*\z/
BENIGN_NEXT_FLAG_RE = /\A(?:-[A-Za-z]|--[a-z][a-z0-9-]+|--)\z/
FORM_URLENCODED_RE = /\A[A-Za-z_][A-Za-z0-9_.-]*=[^&\s]+(?:&[A-Za-z_][A-Za-z0-9_.-]*=[^&\s]*)+\z/
LEVEL0_SHELL_PLACEHOLDER_CMD_RE = /\A(?:"(?:\$\{(?>(?:(?!\$\()[^}\s{`]){1,128})\}|\$\([A-Za-z_][A-Za-z0-9_.-]*\)|\$[A-Za-z_][A-Za-z0-9_]*)"|(?:\$\{(?>(?:(?!\$\()[^}\s{`]){1,128})\}|\$\([A-Za-z_][A-Za-z0-9_.-]*\)|\$[A-Za-z_][A-Za-z0-9_]*))\s+\S/
CMD_BOUNDARY_OPS = %w[; | || & && ( ) ;;].to_set.add("\n").freeze
SHELL_CMD_START_KEYWORDS = %w[if then else elif do while until case ! {].to_set.freeze
MAX_SHELL_DEPTH = 6
MAX_SHELL_WORK_BYTES = 1_048_576

CLI_FLAG_SPACE_RE = /(?:^|(?<=[\s;|&('"=`]))--?([A-Za-z_][A-Za-z0-9_.-]*)\s+(?:"((?>[^"\\]*(?:\\.[^"\\]*)*))"|'([^']*)'|((?:\$\([^)\r\n(]{1,128}\)|\$\{[^}\s{]{1,128}\})(?=$|[\s"'`;|&)])|[^\s\-"';|&)][^\s"';|&)]*))/
CLI_FLAG_EQ_RE = /(?:^|(?<=[\s;|&('"=`]))(--?)([A-Za-z0-9][A-Za-z0-9._-]*)=(?:"((?>[^"\\]*(?:\\.[^"\\]*)*))"|'([^']*)'|((?:\$\([^)\r\n(]{1,128}\)|\$\{[^}\s{]{1,128}\})(?=$|[\s"'`;|&)])|[^\s"'`;|&)]+))/
CLI_USER_AUTH_RE = /(?:^|(?<=[\s;|&('"=`]))(?:(?:-(?>[A-TV-Za-tv-z0-9]*)[uU]|--?(?:proxy-)?user)(?>\s+|=)(?:"((?>[^"\\]*(?:\\.[^"\\]*)*))"|'([^']*)'|([^\s"'`;|&)]+))|-(?>[A-TV-Za-tv-z0-9]*)[uU](?:"((?>[^"\\]*(?:\\.[^"\\]*)*))"|'([^']*)'|((?>[^:\s="'`;|&)]*):[^\s"'`;|&)]+)))/
CLI_HTTP_HEADER_RE = /(?:^|(?<=[\s;|&('"=`]))(?:(?:-(?>[A-GI-Za-z0-9]*)H|--?(?:proxy-)?header)(?>\s+|=)(?:"((?>[^"\\]*(?:\\.[^"\\]*)*))"|'([^']*)'|((?>[^\s"'`;|&):]+):[^\s"'`;|&)]*))|-(?>[A-GI-Za-z0-9]*)H([A-Za-z](?>[A-Za-z0-9_.-]*):[^\s"'`;|&)]+))|(?<=")-(?>[A-GI-Za-z0-9]*)H([A-Za-z](?>[A-Za-z0-9_.-]*)(?>[ \t]*):[^"\\\r\n]+)|(?<=')-(?>[A-GI-Za-z0-9]*)H([A-Za-z](?>[A-Za-z0-9_.-]*)(?>[ \t]*):[^'\r\n]+)/
SCRIPT_SUBSCRIPT_ASSIGN_RE = /(?:\[\s*(?:(?::|[fFrRbBuU]{0,2})"([A-Za-z_:\\][A-Za-z0-9_. \t\/:\\-]{0,63})"|(?::|[fFrRbBuU]{0,2})'([A-Za-z_:\\][A-Za-z0-9_. \t\/:\\-]{0,63})'|`([A-Za-z_:\\][A-Za-z0-9_. \t\/:\\-]{0,63})`|:\s*([A-Za-z_][A-Za-z0-9_.-]{0,63}))\s*\]|\{\s*(?:[fFrRbBuU]{0,2}"([A-Za-z_:\\][A-Za-z0-9_. \t\/:\\-]{0,63})"|[fFrRbBuU]{0,2}'([A-Za-z_:\\][A-Za-z0-9_. \t\/:\\-]{0,63})'|([A-Za-z_][A-Za-z0-9_.-]{0,63}))\s*\})\s*(?:[:=]|(?:\|\||&&|\?\?|\+)=)(?!=)\s*(?:[fFrRbBuU]{0,2}(?:"((?>[^"\\]*(?:\\.[^"\\]*)*))"|'((?>[^'\\]*(?:\\.[^'\\]*)*))')|`((?>[^`\\]*(?:\\.[^`\\]*)*))`)/
SCRIPT_FAT_COMMA_RE = /(?:(?:^|(?<=[\s{,\(\[;]))(?:"([A-Za-z_:\\][A-Za-z0-9_. \t\/:\\-]{0,63})"|'([A-Za-z_:\\][A-Za-z0-9_. \t\/:\\-]{0,63})')|(?:^|(?<=[\s{,\(\[;])):?([A-Za-z_][A-Za-z0-9_.-]{0,63}))\s*=>\s*(?:"((?>[^"\\]*(?:\\.[^"\\]*)*))"|'((?>[^'\\]*(?:\\.[^'\\]*)*))')/
SCRIPT_QUOTED_KEY_RE = /(?:^|(?<=[\s{,\(\[;]))(?:[fFrRbBuU]{0,2}"([A-Za-z_:\\][A-Za-z0-9_. \t\/:\\-]{0,63})"|[fFrRbBuU]{0,2}'([A-Za-z_:\\][A-Za-z0-9_. \t\/:\\-]{0,63})')\s*[:=](?!=)\s*(?:[fFrRbBuU]{0,2}(?:"((?>[^"\\]*(?:\\.[^"\\]*)*))"|'((?>[^'\\]*(?:\\.[^'\\]*)*))')|`((?>[^`\\]*(?:\\.[^`\\]*)*))`)/
SCRIPT_ARRAY_FLAG_RE = /(?:"(--?)([A-Za-z0-9_][A-Za-z0-9_.-]{0,63})"|'(--?)([A-Za-z0-9_][A-Za-z0-9_.-]{0,63})')\s*,\s*[fFrRbBuU]{0,2}(?:"((?>[^"\\]*(?:\\.[^"\\]*)*))"|'((?>[^'\\]*(?:\\.[^'\\]*)*))')/
MULTILINE_SHELL_HINT_RE = /(?:^|[\s;&|(])(?:(?:\$?['"])?--?(?:[A-Za-z_]|[0-9]+[A-Za-z])|eval\b)|&&|\|\||<<|[;|]/

WRAPPER_POSITIONAL_COUNTS = {
  "timeout" => 1,
  "chroot" => 1,
  "gosu" => 1,
  "su-exec" => 1
}.freeze

def wrapper_opt_takes_arg?(wrapper_kind, flag)
  return false if wrapper_kind.nil? || !flag.is_a?(String) || flag.include?("=")

  case wrapper_kind
  when "env"
    flag.match?(/\A(?:-[i0v]*[uCS]|--(?:unset|chdir|split-string))\z/)
  when "sudo"
    flag.match?(/\A(?:-[AbBEHknPSv]*[ugCDhprtTU]|--(?:user|group|chdir|host|prompt|role|type|command-timeout|other-user))\z/)
  when "timeout"
    flag.match?(/\A(?:-v*[ks]|--(?:kill-after|signal))\z/)
  when "nice"
    flag.match?(/\A(?:-n|--adjustment)\z/)
  when "ionice"
    flag.match?(/\A(?:-[cnp]|--(?:class|classdata|pid))\z/)
  when "stdbuf"
    flag.match?(/\A(?:-[ioe]|--(?:input|output|error))\z/)
  when "exec"
    flag == "-a"
  when "xargs"
    flag.match?(/\A(?:-[ILnPsdE]|--(?:max-args|max-procs|replace|delimiter|eof))\z/)
  when "tini"
    flag == "-e"
  when "dumb-init"
    flag.match?(/\A(?:-r|--rewrite)\z/)
  else
    false
  end
end

def script_interpreter_kind(word)
  return nil unless word.is_a?(String) && !word.empty?

  case word
  when PYTHON_CMD_RE then :python
  when RUBY_CMD_RE then :ruby
  when NODE_CMD_RE then :node
  when PERL_CMD_RE then :perl
  when PHP_CMD_RE then :php
  when LUA_CMD_RE then :lua
  when AWK_CMD_RE then :awk
  when JQ_CMD_RE then :jq
  end
end

def script_code_flag_for?(interp, flag)
  return false unless flag.is_a?(String)

  case interp
  when :python then flag.match?(/\A-[A-Za-z]*c\z/)
  when :ruby then flag.match?(/\A(?:-[A-Za-z0-9]*e|--eval)\z/)
  when :node then flag.match?(/\A(?:-[A-Za-z]*[ep]|--eval|--print)\z/)
  when :perl then flag.match?(/\A-[A-Za-z0-9]*[eE]\z/)
  when :php then flag.match?(/\A-[A-Za-z]*r\z/)
  when :lua then flag.match?(/\A-[A-Za-z0-9]*e\z/)
  when :awk then flag.match?(/\A(?:-e|--source)\z/)
  else false
  end
end

ATTACHED_PYTHON_CODE_RE = /\A-(?>[A-Za-z&&[^c]]*)c(.+)\z/m
ATTACHED_RUBY_LUA_CODE_RE = /\A-(?>[A-Za-z0-9&&[^e]]*)e(.+)\z/m
ATTACHED_NODE_CODE_RE = /\A-(?>[A-Za-z&&[^ep]]*)[ep](.+)\z/m
ATTACHED_PERL_CODE_RE = /\A-(?>[A-Za-z0-9&&[^eE]]*)[eE](.+)\z/m
ATTACHED_PHP_CODE_RE = /\A-(?>[A-Za-z&&[^r]]*)r(.+)\z/m

def extract_attached_script_code(interp, token)
  return nil unless token.is_a?(String) && token.start_with?("-") && !token.start_with?("--")

  re = case interp
       when :python then ATTACHED_PYTHON_CODE_RE
       when :ruby, :lua then ATTACHED_RUBY_LUA_CODE_RE
       when :node then ATTACHED_NODE_CODE_RE
       when :perl then ATTACHED_PERL_CODE_RE
       when :php then ATTACHED_PHP_CODE_RE
       end
  return nil unless re

  m = token.match(re)
  m ? m[1] : nil
end

def attached_script_flag_is_secret_name?(token)
  if (m = token.match(/\A-([A-Za-z0-9][A-Za-z0-9._-]*)=/))
    fk = m[1]
    secret_name?(fk) ||
      %w[header proxy-header user proxy-user].include?(fk) ||
      token.match?(/\A-(?>[A-GI-Za-z0-9]*)H=/) ||
      token.match?(/\A-(?>[A-TV-Za-tv-z0-9]*)[uU]=/)
  elsif token.match?(CLI_FLAG_TOKEN_RE)
    fk = token.sub(/\A--?/, "")
    secret_name?(fk) ||
      %w[header proxy-header user proxy-user].include?(fk) ||
      token.match?(HTTP_HEADER_FLAG_RE) ||
      token.match?(USER_AUTH_FLAG_RE)
  elsif token.match?(/\A-(?>[A-GI-Za-z0-9]*)H[A-Za-z](?>[A-Za-z0-9_.-]*)(?>[ \t]*):/m) ||
        token.match?(/\A-(?>[A-TV-Za-tv-z0-9]*)[uU](?>[A-Za-z0-9._@-]*):/m)
    true
  else
    false
  end
end

def shell_c_cmd?(cmd)
  return false unless cmd.is_a?(Array) && cmd.length >= 2

  last = cmd.last
  return false unless last.is_a?(String) && last.match?(SHELL_C_FLAG_RE)

  mode, = resolve_level0_cmd_mode(cmd, cmd.length - 1)
  mode == :shell
end

def script_code_cmd?(cmd)
  return false unless cmd.is_a?(Array) && cmd.length >= 2

  last = cmd.last
  return false unless last.is_a?(String)

  mode, interp, = resolve_level0_cmd_mode(cmd, cmd.length - 1)
  mode == :script && script_code_flag_for?(interp, last)
end

def pure_json_container?(str)
  trimmed = str.lstrip
  return false unless trimmed.start_with?("{", "[")
  return false if str.bytesize > MAX_LARGE_JSON_BYTES

  parsed = JSON.parse(str, max_nesting: MAX_AST_DEPTH)
  parsed.is_a?(Hash) || parsed.is_a?(Array)
rescue JSON::ParserError, JSON::NestingError, SystemStackError
  false
end

def read_balanced_dollar(str, i, buf, cmd_subs, state, in_outer_dq: false)
  n = str.length
  open_ch = str[i + 1]
  close_ch = open_ch == "(" ? ")" : "}"
  is_cmd_sub = (open_ch == "(")
  start = i
  i += 2
  depth = 1
  in_sq = false
  in_dq = false

  while i < n && depth > 0
    c = str[i]
    if in_sq
      in_sq = false if c == "'"
      i += 1
    elsif in_dq
      if c == "\\" && i + 1 < n
        i += 2
      elsif !is_cmd_sub && c == "$" && i + 1 < n && str[i + 1] == "("
        i = read_balanced_dollar(str, i, String.new, cmd_subs, state)
      elsif !is_cmd_sub && c == "`"
        i = read_backtick(str, i, String.new, cmd_subs, state)
      else
        in_dq = false if c == '"'
        i += 1
      end
    elsif c == "\\" && i + 1 < n
      i += 2
    elsif !is_cmd_sub && c == "$" && i + 1 < n && str[i + 1] == "("
      i = read_balanced_dollar(str, i, String.new, cmd_subs, state)
    elsif !is_cmd_sub && c == "`"
      i = read_backtick(str, i, String.new, cmd_subs, state)
    elsif c == "'" && !in_outer_dq
      in_sq = true
      i += 1
    elsif c == '"'
      in_dq = true
      i += 1
    elsif c == open_ch
      depth += 1
      i += 1
    elsif c == close_ch
      depth -= 1
      i += 1
    else
      i += 1
    end
  end

  state[:unbalanced] = true if depth > 0 || in_sq || in_dq
  buf << str[start...i]
  if is_cmd_sub && depth == 0
    inner = str[(start + 2)...(i - 1)]
    cmd_subs << inner if !inner.empty? && !inner.match?(/\A[A-Za-z_][A-Za-z0-9_.-]*\z/)
  end
  i
end

def read_backtick(str, i, buf, cmd_subs, state)
  n = str.length
  start = i
  i += 1
  inner = String.new
  closed = false
  while i < n
    c = str[i]
    if c == "\\" && i + 1 < n && %w[$ ` \\].include?(str[i + 1])
      inner << str[i + 1]
      i += 2
    elsif c == "`"
      closed = true
      i += 1
      break
    else
      inner << c
      i += 1
    end
  end
  state[:unbalanced] = true unless closed
  buf << str[start...i]
  cmd_subs << inner if closed && !inner.empty?
  i
end

def read_heredoc_body(str, i, delim, strip_tabs)
  n = str.length
  body = String.new
  while i < n
    nl = str.index("\n", i)
    line_end = nl ? nl + 1 : n
    raw_line = str[i...line_end]
    i = line_end
    cmp = raw_line.chomp
    cmp = cmp.sub(/\A\t+/, "") if strip_tabs
    break if cmp == delim

    body << raw_line
  end
  [body, i]
end

def tokenize_shell_command(str)
  n = str.length
  i = 0
  tokens = []
  cmd_subs = []
  pending_heredocs = []
  expect_heredoc_delim = nil
  state = { unbalanced: false }

  buf = String.new
  in_word = false
  had_quotes = false

  flush_word = lambda do
    if in_word
      tokens << [:word, buf, had_quotes]
      if expect_heredoc_delim
        pending_heredocs << [buf, expect_heredoc_delim == :strip_tabs]
        expect_heredoc_delim = nil
      end
      buf = String.new
      in_word = false
      had_quotes = false
    end
  end

  while i < n
    ch = str[i]

    if ch == "\n"
      flush_word.call
      tokens << [:op, "\n", false]
      i += 1
      unless pending_heredocs.empty?
        pending_heredocs.each do |delim, strip_tabs|
          body, i = read_heredoc_body(str, i, delim, strip_tabs)
          tokens << [:heredoc, body, false]
        end
        pending_heredocs.clear
      end
    elsif ch == " " || ch == "\t" || ch == "\r"
      flush_word.call
      i += 1
    elsif ch == "#" && !in_word
      nl = str.index("\n", i + 1)
      i = nl || n
    elsif ch == ";" || ch == "|" || ch == "&" || ch == "(" || ch == ")" || ch == "<" || ch == ">"
      flush_word.call
      if ch == "<" && str[i, 3] == "<<<"
        tokens << [:op, "<<<", false]
        i += 3
      elsif ch == "<" && str[i, 3] == "<<-"
        tokens << [:op, "<<-", false]
        expect_heredoc_delim = :strip_tabs
        i += 3
      elsif ch == "<" && str[i, 2] == "<<"
        tokens << [:op, "<<", false]
        expect_heredoc_delim = :normal
        i += 2
      elsif (two = str[i, 2]) && %w[&& || ;; >> <> >& <&].include?(two)
        tokens << [:op, two, false]
        i += 2
      else
        tokens << [:op, ch, false]
        i += 1
      end
    elsif ch == "'"
      in_word = true
      had_quotes = true
      i += 1
      close = str.index("'", i)
      if close
        buf << str[i...close]
        i = close + 1
      else
        state[:unbalanced] = true
        buf << str[i...n]
        i = n
      end
    elsif ch == '"' || (ch == "$" && i + 1 < n && str[i + 1] == '"')
      in_word = true
      had_quotes = true
      i += (ch == "$" ? 2 : 1)
      closed = false
      while i < n
        c = str[i]
        if c == '"'
          closed = true
          i += 1
          break
        elsif c == "\\" && i + 1 < n
          nxt = str[i + 1]
          if nxt == "\n"
            i += 2
          elsif nxt == "\r" && i + 2 < n && str[i + 2] == "\n"
            i += 3
          elsif nxt == '"' || nxt == "\\" || nxt == "$" || nxt == "`"
            buf << nxt
            i += 2
          else
            buf << "\\" << nxt
            i += 2
          end
        elsif c == "$" && i + 1 < n && (str[i + 1] == "(" || str[i + 1] == "{")
          i = read_balanced_dollar(str, i, buf, cmd_subs, state, in_outer_dq: true)
        elsif c == "`"
          i = read_backtick(str, i, buf, cmd_subs, state)
        else
          next_sp = str.index(/["\\$`]/, i + 1)
          if next_sp
            buf << str[i...next_sp]
            i = next_sp
          else
            buf << str[i...n]
            i = n
          end
        end
      end
      state[:unbalanced] = true unless closed
    elsif ch == "$" && i + 1 < n && str[i + 1] == "'"
      in_word = true
      had_quotes = true
      i += 2
      closed = false
      while i < n
        c = str[i]
        if c == "'"
          closed = true
          i += 1
          break
        elsif c == "\\" && i + 1 < n
          nxt = str[i + 1]
          case nxt
          when "n"
            buf << "\n"
            i += 2
          when "t"
            buf << "\t"
            i += 2
          when "r"
            buf << "\r"
            i += 2
          when "'", '"', "\\"
            buf << nxt
            i += 2
          when "x"
            if i + 3 < n && str[i + 2, 2].match?(/\A[0-9a-fA-F]{2}\z/)
              buf << str[i + 2, 2].to_i(16).chr(Encoding::UTF_8)
              i += 4
            elsif i + 2 < n && str[i + 2].match?(/\A[0-9a-fA-F]\z/)
              buf << str[i + 2].to_i(16).chr(Encoding::UTF_8)
              i += 3
            else
              buf << "\\" << nxt
              i += 2
            end
          when "u"
            hex = str[i + 2, 4].to_s[/\A[0-9a-fA-F]{1,4}/]
            if hex && !hex.empty?
              cp = hex.to_i(16)
              buf << cp.chr(Encoding::UTF_8) if cp <= 0xD7FF || cp.between?(0xE000, 0xFFFF)
              i += 2 + hex.length
            else
              buf << "\\" << nxt
              i += 2
            end
          when "U"
            hex = str[i + 2, 8].to_s[/\A[0-9a-fA-F]{1,8}/]
            if hex && !hex.empty?
              cp = hex.to_i(16)
              buf << cp.chr(Encoding::UTF_8) if cp <= 0xD7FF || cp.between?(0xE000, 0x10FFFF)
              i += 2 + hex.length
            else
              buf << "\\" << nxt
              i += 2
            end
          when "0".."7"
            oct = str[i + 1, 3].to_s[/\A[0-7]{1,3}/]
            buf << (oct.to_i(8) & 0xFF).chr(Encoding::UTF_8)
            i += 1 + oct.length
          else
            buf << nxt
            i += 2
          end
        else
          next_sp = str.index(/['\\]/, i + 1)
          if next_sp
            buf << str[i...next_sp]
            i = next_sp
          else
            buf << str[i...n]
            i = n
          end
        end
      end
      state[:unbalanced] = true unless closed
    elsif ch == "\\"
      if i + 1 < n && str[i + 1] == "\n"
        i += 2
      elsif i + 1 < n && str[i + 1] == "\r" && i + 2 < n && str[i + 2] == "\n"
        i += 3
      elsif i + 1 < n
        in_word = true
        buf << str[i + 1]
        i += 2
      else
        i += 1
      end
    elsif ch == "$" && i + 1 < n && (str[i + 1] == "(" || str[i + 1] == "{")
      in_word = true
      i = read_balanced_dollar(str, i, buf, cmd_subs, state)
    elsif ch == "`"
      in_word = true
      i = read_backtick(str, i, buf, cmd_subs, state)
    else
      in_word = true
      next_sp = str.index(/[\s;|&()<>'"\\$`]/, i + 1)
      if next_sp
        buf << str[i...next_sp]
        i = next_sp
      else
        buf << str[i...n]
        i = n
      end
    end
  end

  flush_word.call
  [tokens, cmd_subs, state[:unbalanced]]
end

def secret_value_placeholder?(val, depth = 0)
  s = val.to_s.strip
  return true if s.empty?
  return false if depth > 4

  unwrapped = if s.start_with?('"') && s.end_with?('"') && s.length >= 2
                s[1..-2].strip
              else
                s
              end

  if unwrapped.start_with?("${") && unwrapped.end_with?("}")
    st = { unbalanced: false }
    end_i = read_balanced_dollar(unwrapped, 0, String.new, [], st)
    if end_i == unwrapped.length && !st[:unbalanced]
      inner_param = unwrapped[2...-1]
      if (pm = inner_param.match(/\A[A-Za-z_][A-Za-z0-9_]*:?[-+=?]\s*(.+)\z/m))
        rhs = pm[1].strip
        return true if rhs.empty?
        return secret_value_placeholder?(rhs, depth + 1) if rhs.include?("$(") || rhs.include?("`")
      end
    end
  end

  if unwrapped.start_with?("$(") && unwrapped.end_with?(")")
    st = { unbalanced: false }
    end_i = read_balanced_dollar(unwrapped, 0, String.new, [], st)
    if end_i == unwrapped.length && !st[:unbalanced]
      inner = unwrapped[2...-1].strip
      return true if inner.match?(/\A[A-Za-z_][A-Za-z0-9_.-]*\z/)

      inner_tokens, inner_subs, inner_unbalanced = tokenize_shell_command(inner)
      return false if inner_unbalanced || inner_tokens.empty?

      cmd_tok = inner_tokens[0]
      return false unless cmd_tok[0] == :word

      cmd_name = cmd_tok[1]
      rest = inner_tokens[1..]

      if cmd_name.match?(/\A(?:.*\/)?echo\z/)
        return false unless rest.all? { |k, _, _| k == :word }

        idx = 0
        while idx < rest.length
          _, w, q = rest[idx]
          if !q && w.match?(/\A-[neE]+\z/)
            idx += 1
          else
            break
          end
        end
        words = rest[idx..].map { |_, w, _| w }
        return false if words.empty?

        return words.all? { |w| secret_value_placeholder?(w, depth + 1) }
      elsif cmd_name.match?(/\A(?:.*\/)?printf\z/)
        return false unless rest.all? { |k, _, _| k == :word }

        idx = 0
        idx += 1 if idx < rest.length && !rest[idx][2] && rest[idx][1] == "--"
        words = rest[idx..].map { |_, w, _| w }
        return false if words.empty?

        if words.length >= 2 && words[0].match?(/\A(?:%[0-9.*+-]*[a-zA-Z%]|\\[nrt])+\z/)
          words = words[1..]
        end
        return false if words.empty?

        return words.all? { |w| secret_value_placeholder?(w, depth + 1) }
      elsif cmd_name.match?(/\A(?:.*\/)?cat\z/)
        return false unless inner_subs.empty?

        idx = 0
        idx += 1 if idx < rest.length && rest[idx][0] == :word && !rest[idx][2] && rest[idx][1] == "--"
        idx += 1 if idx < rest.length && rest[idx][0] == :op && rest[idx][1] == "<"
        file_toks = rest[idx..]
        return false if file_toks.empty? || !file_toks.all? { |k, _, _| k == :word }

        return file_toks.all? do |_, w, _|
          w.match?(/\A(?:\$\{?[A-Za-z_][A-Za-z0-9_]*\}?(?:\/[A-Za-z0-9._\/-]+)?|\/[A-Za-z0-9._\/-]+)\z/)
        end
      end

      return false
    end
  end

  secret_placeholder?(s)
end

def auth_header_placeholder?(hname, hval)
  v = hval.to_s.strip
  return true if secret_value_placeholder?(v)

  if hname.match?(/\A(?:proxy[-_.])?authorization\z/i)
    if (m = v.match(/\A(?:Bearer|Basic|Token|Digest|ApiKey)(?>\s+)(.+)\z/im))
      return secret_value_placeholder?(m[1])
    end
  elsif hname.match?(/\Acookie\z/i)
    pairs = v.split(";").map(&:strip).reject(&:empty?)
    if !pairs.empty? && pairs.all? { |p| p.include?("=") }
      return pairs.all? { |p| secret_value_placeholder?(p.split("=", 2)[1]) }
    end
  end
  false
end

def scan_http_header_string(hdr, rules, depth, budget)
  s = hdr.to_s
  return if s.empty?

  if (m = s.match(/\A([A-Za-z](?>[A-Za-z0-9_.-]*))(?>[ \t]*):(?>\s*)(.*)\z/m))
    hname = m[1]
    hval = m[2]
    sensitive = secret_name?(hname) || hname.match?(SECRET_HTTP_HEADER_RE)
    if sensitive
      rules << "HTTP ヘッダ #{redact_secret_label(hname)} が機密を表す" unless auth_header_placeholder?(hname, hval)
    else
      scan_token_payload(hval, rules, depth, budget, had_quotes: false)
    end
  else
    scan_token_payload(s, rules, depth, budget, had_quotes: false)
  end
end

def scan_user_auth_string(val, rules)
  s = val.to_s.strip
  return if s.empty? || secret_value_placeholder?(s)
  return if s.match?(/\A[A-Za-z][A-Za-z0-9+.-]*:\/\//)

  idx = s.index(":")
  return unless idx

  pass = s[(idx + 1)..].to_s
  return if pass.empty? || secret_value_placeholder?(pass)

  rules << "認証引数 (-u/--user) に平文パスワードが含まれています"
end

def attached_u_with_eq_value?(dash, fk, fv)
  return false unless dash == "-" && fv.include?(":")
  return true if fk.match?(/\A[0-9][A-TV-Za-tv-z0-9]*[uU].+\z/)
  return false unless fk.match?(/\A[uU][A-Za-z0-9._@-]+\z/)
  return false if fv.match?(/\A[A-Za-z][A-Za-z0-9+.-]*:\/\//)
  return false if fv.match?(/\A[A-Za-z0-9._-]+:\d{1,5}(?:\/[^\s]*)?\z/)

  true
end

def scan_cli_flag_patterns(str, rules)
  return if str.empty?

  str.scan(CLI_FLAG_SPACE_RE) do |fk, dq, sq, bare|
    val = dq || sq || bare
    next if val.nil? || val.empty?

    rules << "引数フラグ #{redact_secret_label(fk)} が機密を表す" if secret_name?(fk) && !secret_value_placeholder?(val)
  end
  str.scan(CLI_FLAG_EQ_RE) do |dash, fk, dq, sq, bare|
    val = dq || sq || bare
    next if val.nil? || val.empty?

    if fk == "header" || fk == "proxy-header" || (dash == "-" && fk.match?(/\A(?>[A-GI-Za-z0-9]*)H\z/))
      scan_http_header_string(val, rules, 0, { bytes: 0 }) if val.include?(":")
    elsif fk == "user" || fk == "proxy-user" || (dash == "-" && fk.match?(/\A(?>[A-TV-Za-tv-z0-9]*)[uU]\z/)) ||
          attached_u_with_eq_value?(dash, fk, val)
      scan_user_auth_string(val, rules)
    elsif secret_name?(fk) && !secret_value_placeholder?(val)
      rules << "引数フラグ #{redact_secret_label(fk)} が機密を表す"
    end
  end
  str.scan(CLI_USER_AUTH_RE) do |dq1, sq1, bare1, dq2, sq2, bare2|
    val = dq1 || sq1 || bare1 || dq2 || sq2 || bare2
    next if val.nil? || val.empty?

    scan_user_auth_string(val, rules)
  end
  str.scan(CLI_HTTP_HEADER_RE) do |dq1, sq1, bare1, bare2, dq2, sq2|
    val = dq1 || sq1 || bare1 || bare2 || dq2 || sq2
    next if val.nil? || val.empty?

    scan_http_header_string(val, rules, 0, { bytes: 0 })
  end
end

REGEX_PREFIX_KEYWORDS = %w[
  return case in of typeof void delete throw new yield await else do
  if unless while until when elsif and or not print puts warn match
].to_set.freeze
PERL_REGEX_KEYWORDS = %w[m qr].to_set.freeze
PERL_SUBST_KEYWORDS = %w[s tr y].to_set.freeze

def regex_start_context?(code, idx, interp)
  k = idx - 1
  while k >= 0 && ((ch = code[k]) == " " || ch == "\t" || ch == "\r")
    k -= 1
  end
  return :regex if k < 0

  ch = code[k]
  return :regex if "\n;([{,=:?!&|~*%<>^".include?(ch)
  return (k == 0 || code[k - 1] != ch) ? :regex : nil if ch == "-" || ch == "+"

  if ch.match?(/[A-Za-z0-9_$]/)
    ws = k
    ws -= 1 while ws > 0 && code[ws - 1].match?(/[A-Za-z0-9_$]/)
    return nil if ws > 0 && code[ws - 1] == "."

    word = code[ws..k]
    return :regex if REGEX_PREFIX_KEYWORDS.include?(word)
    if interp == :perl || (interp.nil? && k == idx - 1)
      return :subst if PERL_SUBST_KEYWORDS.include?(word)
      return :regex if PERL_REGEX_KEYWORDS.include?(word)
    end
  end
  nil
end

def scan_regex_literal_end(code, idx, line_end, is_subst: false)
  j = idx + 1
  in_class = false
  closed_first = false
  while j < line_end
    c = code[j]
    if c == "\\"
      j += 2
      next
    elsif in_class
      in_class = false if c == "]"
      j += 1
    elsif c == "["
      in_class = true
      j += 1
    elsif c == "/"
      closed_first = true
      j += 1
      break
    else
      j += 1
    end
  end
  return nil unless closed_first
  return j unless is_subst

  while j < line_end
    c = code[j]
    if c == "\\"
      j += 2
      next
    elsif c == "/"
      return j + 1
    else
      j += 1
    end
  end
  nil
end

def extract_escaped_script_strings(code, interp: nil, allow_slash_line_comment: true, allow_lua_line_comment: true)
  strings = []
  n = code.length
  i = 0
  total_bytes = 0
  allow_c_block_comment = interp.nil? || interp == :node || interp == :php
  allow_slash_comment = interp == :node || interp == :php || (interp.nil? && allow_slash_line_comment)
  allow_regex_literal = interp.nil? || interp == :node || interp == :ruby || interp == :perl
  allow_lua_comment = interp == :lua || interp.nil?
  allow_triple_quote = interp == :python || interp.nil?
  allow_hash_comment = interp != :node && interp != :lua
  scan_re = case interp
            when nil then /["'`#\/-]/
            when :node then /["'`#\/]/
            when :php, :ruby, :perl then /["'#\/]/
            when :lua then /["'#-]/
            else /["'#]/
            end
  next_nl = :unset
  next_esc_q = :unset
  next_block_close = :unset
  regex_fail_line_end = -1
  lua_unclosed_eqs = nil
  while i < n && total_bytes < MAX_YAML_AST_BYTES
    idx = code.index(scan_re, i)
    break unless idx

    q = code[idx]
    if q == "#"
      if (allow_hash_comment && (idx == 0 || !code[idx - 1].match?(/[.$]/))) ||
         (idx == 0 && n > 1 && code[1] == "!")
        nl = code.index("\n", idx + 1)
        i = nl ? nl + 1 : n
        next
      end
      i = idx + 1
      next
    elsif q == "/"
      nxt_c = idx + 1 < n ? code[idx + 1] : nil
      if allow_c_block_comment && nxt_c == "*"
        if next_block_close == :unset || (next_block_close && next_block_close < idx + 2)
          next_block_close = code.index("*/", idx + 2)
        end
        i = next_block_close ? next_block_close + 2 : idx + 2
        next
      elsif nxt_c == "/"
        if interp == :node || interp == :php
          nl = code.index("\n", idx + 2)
          i = nl ? nl + 1 : n
          next
        elsif allow_slash_comment && interp.nil?
          if next_nl == :unset || (next_nl && next_nl < idx + 2)
            next_nl = code.index("\n", idx + 2)
          end
          line_end = next_nl || n
          if next_esc_q == :unset || (next_esc_q && next_esc_q < idx + 2)
            next_esc_q = code.index(/\\["'`]/, idx + 2)
          end
          if next_esc_q && next_esc_q < line_end
            sub_strs = extract_escaped_script_strings(
              code[(idx + 2)...line_end],
              interp: nil,
              allow_slash_line_comment: false,
              allow_lua_line_comment: false
            )
            sub_strs.each do |s|
              break if total_bytes >= MAX_YAML_AST_BYTES

              total_bytes += s.bytesize
              strings << s
            end
          end
          i = next_nl ? next_nl + 1 : n
          next
        else
          i = idx + 2
          next
        end
      elsif allow_regex_literal && idx >= regex_fail_line_end && !nxt_c.nil? &&
            (ctx = regex_start_context?(code, idx, interp))
        if next_nl == :unset || (next_nl && next_nl < idx + 1)
          next_nl = code.index("\n", idx + 1)
        end
        line_end = next_nl || n
        end_pos = scan_regex_literal_end(code, idx, line_end, is_subst: (ctx == :subst))
        if end_pos
          i = end_pos
        else
          regex_fail_line_end = line_end
          i = idx + 1
        end
        next
      else
        i = idx + 1
        next
      end
    elsif q == "-"
      if allow_lua_comment && idx + 1 < n && code[idx + 1] == "-"
        p_idx = idx + 2
        if p_idx < n && code[p_idx] == "["
          eq_cnt = 0
          q2 = p_idx + 1
          while q2 < n && code[q2] == "="
            eq_cnt += 1
            q2 += 1
          end
          if q2 < n && code[q2] == "["
            lua_unclosed_eqs ||= Set.new
            if lua_unclosed_eqs.include?(eq_cnt)
              i = q2 + 1
            else
              close_marker = "]#{'=' * eq_cnt}]"
              close_idx = code.index(close_marker, q2 + 1)
              if close_idx
                i = close_idx + close_marker.length
              else
                lua_unclosed_eqs.add(eq_cnt)
                i = q2 + 1
              end
            end
            next
          end
        end
        if interp == :lua
          nl = code.index("\n", idx + 2)
          i = nl ? nl + 1 : n
          next
        elsif interp.nil? && allow_lua_line_comment && (idx == 0 || code[idx - 1].match?(/[\s;]/))
          if next_nl == :unset || (next_nl && next_nl < idx + 2)
            next_nl = code.index("\n", idx + 2)
          end
          line_end = next_nl || n
          if next_esc_q == :unset || (next_esc_q && next_esc_q < idx + 2)
            next_esc_q = code.index(/\\["'`]/, idx + 2)
          end
          if next_esc_q && next_esc_q < line_end
            sub_strs = extract_escaped_script_strings(
              code[(idx + 2)...line_end],
              interp: nil,
              allow_slash_line_comment: false,
              allow_lua_line_comment: false
            )
            sub_strs.each do |s|
              break if total_bytes >= MAX_YAML_AST_BYTES

              total_bytes += s.bytesize
              strings << s
            end
          end
          i = next_nl ? next_nl + 1 : n
          next
        else
          i = idx + 2
          next
        end
      end
      i = idx + 1
      next
    elsif idx > 0 && code[idx - 1] == "\\"
      bs = 0
      bp = idx - 1
      while bp >= 0 && code[bp] == "\\"
        bs += 1
        bp -= 1
      end
      if bs.odd?
        i = idx + 1
        next
      end
    elsif q == "'" && idx > 0 && code[idx - 1].match?(/[A-Za-z0-9_]/)
      prefix_start = idx - 1
      prefix_start -= 1 if prefix_start > 0 && code[prefix_start - 1].match?(/[A-Za-z0-9_]/)
      is_py_prefix = (prefix_start == 0 || !code[prefix_start - 1].match?(/[A-Za-z0-9_]/)) &&
                     code[prefix_start...idx].match?(/\A(?:[fFrRbBuU]|fr|rf|br|rb)\z/i)
      unless is_py_prefix
        i = idx + 1
        next
      end
    end

    if allow_triple_quote && (q == '"' || q == "'") && idx + 2 < n && code[idx + 1] == q && code[idx + 2] == q
      j = idx + 3
      has_escaped_q = false
      buf = String.new
      closed = false
      tq_pat = q == '"' ? /["\\]/ : /['\\]/
      while j < n
        c = code[j]
        if c == q && j + 2 < n && code[j + 1] == q && code[j + 2] == q
          while j + 3 < n && code[j + 3] == q
            buf << q
            j += 1
          end
          closed = true
          j += 3
          break
        elsif c == "\\" && j + 1 < n
          nxt = code[j + 1]
          has_escaped_q = true if nxt == '"' || nxt == "'" || nxt == "`"
          case nxt
          when '"', "'", "`", "\\" then buf << nxt
          when "n" then buf << "\n"
          when "t" then buf << "\t"
          when "r" then buf << "\r"
          else buf << "\\" << nxt
          end
          j += 2
        elsif c == q
          buf << q
          j += 1
        else
          next_sp = code.index(tq_pat, j + 1)
          if next_sp
            buf << code[j...next_sp]
            j = next_sp
          else
            buf << code[j...n]
            j = n
          end
        end
      end
      if has_escaped_q && !buf.empty? && (buf.include?("=") || buf.include?(":") || buf.include?("-"))
        total_bytes += buf.bytesize
        strings << buf
      end
      i = closed ? j : n
      next
    end

    j = idx + 1
    has_escaped_q = false
    buf = String.new
    closed = false
    q_pat = q == '"' ? /["\\]/ : (q == "'" ? /['\\]/ : /[`\\]/)
    while j < n
      c = code[j]
      if c == q
        closed = true
        j += 1
        break
      elsif c == "\\" && j + 1 < n
        nxt = code[j + 1]
        has_escaped_q = true if nxt == '"' || nxt == "'" || nxt == "`"
        case nxt
        when '"', "'", "`", "\\" then buf << nxt
        when "n" then buf << "\n"
        when "t" then buf << "\t"
        when "r" then buf << "\r"
        else buf << "\\" << nxt
        end
        j += 2
      else
        next_sp = code.index(q_pat, j + 1)
        if next_sp
          buf << code[j...next_sp]
          j = next_sp
        else
          buf << code[j...n]
          j = n
        end
      end
    end
    if has_escaped_q && !buf.empty? && (buf.include?("=") || buf.include?(":") || buf.include?("-"))
      total_bytes += buf.bytesize
      strings << buf
    end
    i = closed ? j : n
  end
  strings
end

def scan_script_payload(code, rules, depth = 0, interp: nil)
  return if code.empty? || depth > 2

  rules.concat(secret_value_rules(code))
  rules.concat(dotenv_secret_rules(code))
  found = []
  scan_text_lines_and_inline_kv(code, found, whole_line: false)
  found.uniq.each { |k| rules << "設定テキスト内の機密項目 (#{redact_secret_label(k)})" }
  scan_cli_flag_patterns(code, rules)

  if code.include?("=") || code.include?(":")
    code.scan(SCRIPT_SUBSCRIPT_ASSIGN_RE) do |k1, k2, k3, k4, k5, k6, k7, dq, sq, bt|
      raw_k = decode_quoted_kv_key(k1 || k2 || k3 || k4 || k5 || k6 || k7).strip
      val = dq || sq || bt
      next if val.nil? || val.empty?

      rules << "設定テキスト内の機密項目 (#{redact_secret_label(raw_k)})" if secret_name?(raw_k) && !secret_value_placeholder?(val)
    end
  end

  if code.include?("=>")
    code.scan(SCRIPT_FAT_COMMA_RE) do |k1, k2, k3, dq, sq|
      raw_k = decode_quoted_kv_key(k1 || k2 || k3).strip
      val = dq || sq
      next if val.nil? || val.empty?

      rules << "設定テキスト内の機密項目 (#{redact_secret_label(raw_k)})" if secret_name?(raw_k) && !secret_value_placeholder?(val)
    end
  end

  if code.include?(":") || code.include?("=")
    code.scan(SCRIPT_QUOTED_KEY_RE) do |k1, k2, dq, sq, bt|
      raw_k = decode_quoted_kv_key(k1 || k2).strip
      val = dq || sq || bt
      next if val.nil? || val.empty?

      rules << "設定テキスト内の機密項目 (#{redact_secret_label(raw_k)})" if secret_name?(raw_k) && !secret_value_placeholder?(val)
    end
  end

  if code.include?(",") && code.include?("-")
    code.scan(SCRIPT_ARRAY_FLAG_RE) do |d1, fk1, d2, fk2, dq, sq|
      dash = d1 || d2
      fk = fk1 || fk2
      val = dq || sq
      next if val.nil? || val.empty?

      if (dash == "-" && fk.match?(/\A(?>[A-GI-Za-z0-9]*)H\z/)) || fk == "header" || fk == "proxy-header"
        scan_http_header_string(val, rules, 0, { bytes: 0 }) if val.include?(":")
      elsif (dash == "-" && fk.match?(/\A(?>[A-TV-Za-tv-z0-9]*)[uU]\z/)) || fk == "user" || fk == "proxy-user"
        scan_user_auth_string(val, rules) if val.include?(":")
      elsif secret_name?(fk) && !val.match?(BENIGN_NEXT_FLAG_RE) && !secret_value_placeholder?(val)
        rules << "引数フラグ #{redact_secret_label(fk)} が機密を表す"
      end
    end
  end

  if depth == 0 && (code.include?('\"') || code.include?("\\'") || code.include?('\`'))
    extract_escaped_script_strings(code, interp: interp).each do |inner|
      scan_script_payload(inner, rules, depth + 1, interp: interp)
    end
  end
end

def scan_unbalanced_fallback(str, rules)
  found = []
  scan_text_lines_and_inline_kv(str, found, whole_line: false)
  found.uniq.each { |k| rules << "設定テキスト内の機密項目 (#{redact_secret_label(k)})" }
  scan_cli_flag_patterns(str, rules)
end

def scan_token_payload(val, rules, depth, budget, had_quotes: false)
  return if val.empty?

  if val.include?("\n") || val.lstrip.start_with?("{", "[")
    rules.concat(dotenv_secret_rules(val))
    if had_quotes && depth < MAX_SHELL_DEPTH && !pure_json_container?(val) &&
       val.match?(/(?:^|[\s;&|(])--?(?:[A-Za-z_]|[0-9]+[A-Za-z])[A-Za-z0-9_.-]*(?:=|\s)|&&|\|\||[;|]/)
      scan_shell_command_str(val, rules, depth: depth + 1, budget: budget)
    end
    return
  end

  if val.include?('\\n') && (val.include?("=") || val.include?(":"))
    rules.concat(dotenv_secret_rules(val.gsub('\\n', "\n")))
    return
  end

  if (m = val.match(/\A([A-Za-z_][A-Za-z0-9_.-]*)(?>[ \t]*):(?>[ \t]*)(.+)\z/))
    hname = m[1]
    hval = m[2]
    has_space = val.match?(/\A[A-Za-z_][A-Za-z0-9_.-]*\s*:\s+/)
    if hname.match?(SECRET_HTTP_HEADER_RE) || (has_space && secret_name?(hname))
      rules << "設定テキスト内の機密項目 (#{redact_secret_label(hname)})" unless auth_header_placeholder?(hname, hval)
      return
    end
  end

  if val.include?("=") || val.include?(":")
    found = []
    scan_text_lines_and_inline_kv(val, found, whole_line: false)
    found.uniq.each { |k| rules << "設定テキスト内の機密項目 (#{redact_secret_label(k)})" }
  end

  return unless had_quotes && depth < MAX_SHELL_DEPTH && val.match?(/\s/) &&
                val.match?(/(?:^|[\s;&|(])(?:(?:\$?['"])?--?(?:[A-Za-z_]|[0-9]+[A-Za-z])[A-Za-z0-9_.-]*|eval\b|[A-Za-z_][A-Za-z0-9_.-]*\+?=)/)

  scan_shell_command_str(val, rules, depth: depth + 1, budget: budget)
end

def scan_form_urlencoded(str, rules, depth, budget)
  rules.concat(secret_value_rules(str))
  str.split("&").each do |pair|
    fk, fv = pair.split("=", 2)
    next if fk.nil? || fv.nil? || fv.empty?

    rules.concat(secret_value_rules(fv))
    if secret_name?(fk)
      rules << "引数内の代入 #{redact_secret_label(fk)} が機密を表す" unless secret_value_placeholder?(fv)
    elsif fv.include?("=") || fv.include?(":")
      scan_token_payload(fv, rules, depth, budget, had_quotes: false)
    end
  end
end

def scan_shell_command_str(str, rules, depth: 0, budget: nil)
  budget ||= { bytes: 0 }
  return if str.empty?

  if depth > MAX_SHELL_DEPTH || budget[:bytes] > MAX_SHELL_WORK_BYTES
    scan_unbalanced_fallback(str, rules)
    return
  end
  budget[:bytes] += str.bytesize

  tokens, cmd_subs, unbalanced = tokenize_shell_command(str)
  scan_unbalanced_fallback(str, rules) if unbalanced

  cmd_mode = nil
  script_interp = nil
  cmd_is_curl = false
  prev_line_cmd_mode = nil
  prev_line_script_interp = nil
  heredoc_modes = []
  pipeline_heredoc_indices = []
  pending_hd_delim = false
  at_cmd_start = true
  wrapper_kind = nil
  wrapper_pos_left = 0
  wrapper_expect_opt_arg = false
  consumed = Set.new

  tokens.each_with_index do |(kind, val, had_quotes), i|
    if kind == :op
      if val == "<<" || val == "<<-"
        pending_hd_delim = true
      elsif CMD_BOUNDARY_OPS.include?(val)
        if val == "\n"
          prev_line_cmd_mode = cmd_mode
          prev_line_script_interp = script_interp
        else
          prev_line_cmd_mode = nil
          prev_line_script_interp = nil
        end
        pipeline_heredoc_indices.clear unless val == "|"
        cmd_mode = nil
        script_interp = nil
        cmd_is_curl = false
        at_cmd_start = true
        wrapper_kind = nil
        wrapper_pos_left = 0
        wrapper_expect_opt_arg = false
        pending_hd_delim = false
      end
      next
    end

    if kind == :heredoc
      if !heredoc_modes.empty?
        hd_entry = heredoc_modes.shift
        hd_mode = hd_entry ? hd_entry[0] : nil
        hd_interp = hd_entry ? hd_entry[1] : nil
      else
        hd_mode = prev_line_cmd_mode
        hd_interp = prev_line_script_interp
      end
      next if val.empty?

      rules.concat(secret_value_rules(val))
      rules.concat(dotenv_secret_rules(val))
      scan_cli_flag_patterns(val, rules)
      if hd_mode == :script
        scan_script_payload(val, rules, interp: hd_interp)
      elsif hd_mode == :shell
        scan_shell_command_str(val, rules, depth: depth + 1, budget: budget)
      else
        if val.include?("=>") || val.include?('\"') || val.include?("\\'") || val.include?('\`') ||
           (val.include?("[") && val.match?(/\](?>\s*)(?:[:=]|(?:\|\||&&|\?\?|\+)=)/)) ||
           (val.include?(",") && val.include?("-") && val.match?(/(?:"--?[A-Za-z0-9_]|'--?[A-Za-z0-9_])/)) ||
           (val.include?("`") && (val.include?(":") || val.include?("="))) ||
           ((val.include?(":") || val.include?("=")) && val.match?(/(?:^|[\s{,\(\[;])[fFrRbBuU]{1,2}["']/)) ||
           val.match?(/\{[A-Za-z0-9_'"` \t-]{1,64}\}\s*=/)
          scan_script_payload(val, rules)
        end
        if !pure_json_container?(val) && val.match?(MULTILINE_SHELL_HINT_RE)
          scan_shell_command_str(val, rules, depth: depth + 1, budget: budget)
        end
      end
      next
    end

    if pending_hd_delim
      pending_hd_delim = false
      pipeline_heredoc_indices << heredoc_modes.length
      heredoc_modes << (cmd_mode ? [cmd_mode, script_interp] : nil)
      next
    end

    if consumed.include?(i)
      wrapper_expect_opt_arg = false
      next
    end

    if at_cmd_start && !had_quotes && SHELL_CMD_START_KEYWORDS.include?(val)
      cmd_mode = nil
      script_interp = nil
      cmd_is_curl = false
      wrapper_kind = nil
      wrapper_pos_left = 0
      wrapper_expect_opt_arg = false
      next
    end

    is_eval_cmd = false
    if at_cmd_start
      if wrapper_expect_opt_arg
        wrapper_expect_opt_arg = false
      elsif val == "--"
        wrapper_kind = nil
      elsif val.start_with?("-")
        wrapper_expect_opt_arg = true if wrapper_opt_takes_arg?(wrapper_kind, val)
      elsif val.match?(/\A[A-Za-z_][A-Za-z0-9_.-]*\+?=/)
        # leading env assignment keeps at_cmd_start true
      elsif wrapper_pos_left > 0
        wrapper_pos_left -= 1
      elsif val.match?(TRANSPARENT_CMD_PREFIX_RE)
        wrapper_kind = val.sub(/\A.*\//, "")
        wrapper_pos_left = WRAPPER_POSITIONAL_COUNTS.fetch(wrapper_kind, 0)
        wrapper_expect_opt_arg = false
      else
        is_eval_cmd = (val == "eval")
        cmd_is_curl = val.match?(CURL_CMD_RE)
        if (sk = script_interpreter_kind(val))
          cmd_mode = :script
          script_interp = sk
        elsif val.match?(SHELL_CMD_RE)
          cmd_mode = :shell
          script_interp = nil
        end
        pipeline_heredoc_indices.each { |hi| heredoc_modes[hi] ||= [cmd_mode, script_interp] } if cmd_mode
        at_cmd_start = false
        wrapper_kind = nil
        wrapper_pos_left = 0
        wrapper_expect_opt_arg = false
      end
    elsif cmd_mode.nil? && !val.start_with?("-") && !val.match?(/\A[A-Za-z_][A-Za-z0-9_.-]*\+?=/)
      if (sk = script_interpreter_kind(val))
        cmd_mode = :script
        script_interp = sk
      elsif val.match?(SHELL_CMD_RE)
        cmd_mode = :shell
        script_interp = nil
      end
      pipeline_heredoc_indices.each { |hi| heredoc_modes[hi] ||= [cmd_mode, script_interp] } if cmd_mode
    end

    if cmd_mode == :script && (attached_code = extract_attached_script_code(script_interp, val))
      scan_script_payload(attached_code, rules, interp: script_interp)
      next unless attached_script_flag_is_secret_name?(val)
    end

    if cmd_is_curl
      if (m = val.match(/\A-(?>[012346BGIJLMNORSZafgijklnpqsv]*)H([A-Za-z](?>[A-Za-z0-9_.-]*)(?>[ \t]*):.*)\z/m))
        scan_http_header_string(m[1], rules, depth, budget)
        next
      end
      if (m = val.match(/\A-(?>[012346BGIJLMNORSZafgijklnpqsv]*)[uU]((?>[^:\s]*):.+)\z/m))
        scan_user_auth_string(m[1], rules)
        next
      end
    end

    if (m = val.match(/\A(--?)([A-Za-z0-9][A-Za-z0-9._-]*)=(.+)\z/m))
      dash = m[1]
      fk = m[2]
      fv = m[3]
      flag_tok = "#{dash}#{fk}"
      if fk == "header" || fk == "proxy-header" || val.match?(/\A-(?>[A-GI-Za-z0-9]*)H=/)
        scan_http_header_string(fv, rules, depth, budget)
      elsif fk == "user" || fk == "proxy-user" || val.match?(/\A-(?>[A-TV-Za-tv-z0-9]*)[uU]=/) ||
            attached_u_with_eq_value?(dash, fk, fv)
        scan_user_auth_string(fv, rules)
      elsif cmd_mode == :script && script_code_flag_for?(script_interp, flag_tok)
        scan_script_payload(fv, rules, interp: script_interp)
      elsif fk == "command" && cmd_mode == :shell
        rules.concat(dotenv_secret_rules(fv)) if fv.lstrip.start_with?("{", "[")
        scan_shell_command_str(fv, rules, depth: depth + 1, budget: budget)
      elsif secret_name?(fk)
        rules << "引数フラグ #{redact_secret_label(fk)} が機密を表す" unless secret_value_placeholder?(fv)
      else
        scan_token_payload(fv, rules, depth, budget, had_quotes: had_quotes)
      end
      next
    end

    if (m = val.match(/\A-(?>[A-GI-Za-z0-9]*)H([A-Za-z](?>[A-Za-z0-9_.-]*)(?>[ \t]*):.*)\z/m))
      scan_http_header_string(m[1], rules, depth, budget)
      next
    end

    if (m = val.match(/\A-(?>[A-TV-Za-tv-z0-9]*)[uU]((?>[^:\s=]*):.+)\z/m))
      scan_user_auth_string(m[1], rules)
      next
    end

    if (m = val.match(/\A([A-Za-z_][A-Za-z0-9_.-]*)\+?=(.+)\z/m))
      k = m[1]
      v = m[2]
      if val.match?(FORM_URLENCODED_RE)
        scan_form_urlencoded(val, rules, depth, budget)
      elsif secret_name?(k)
        rules << "引数内の代入 #{redact_secret_label(k)} が機密を表す" unless secret_value_placeholder?(v)
      else
        scan_token_payload(v, rules, depth, budget, had_quotes: had_quotes)
      end
      next
    end

    next_tok = tokens[i + 1]
    if next_tok && next_tok[0] == :word
      next_val = next_tok[1]
      next_quoted = next_tok[2]
      next_is_unquoted_flag = !next_quoted && (next_val == "--" || next_val.match?(CLI_FLAG_TOKEN_RE))

      if is_eval_cmd
        j = i + 1
        parts = []
        while j < tokens.length && tokens[j][0] == :word
          parts << tokens[j][1]
          consumed.add(j)
          j += 1
        end
        scan_shell_command_str(parts.join(" "), rules, depth: depth + 1, budget: budget)
        next
      elsif val.match?(HTTP_HEADER_FLAG_RE) && !next_is_unquoted_flag && next_val.include?(":")
        scan_http_header_string(next_val, rules, depth, budget)
        consumed.add(i + 1)
        next
      elsif val.match?(USER_AUTH_FLAG_RE) && !next_is_unquoted_flag && next_val.include?(":")
        scan_user_auth_string(next_val, rules)
        consumed.add(i + 1)
        next
      elsif cmd_mode == :script && script_code_flag_for?(script_interp, val) && !next_is_unquoted_flag
        scan_script_payload(next_val, rules, interp: script_interp)
        consumed.add(i + 1)
        next
      elsif val.match?(SHELL_C_FLAG_RE) && cmd_mode == :shell && !next_is_unquoted_flag
        rules.concat(dotenv_secret_rules(next_val)) if next_val.lstrip.start_with?("{", "[")
        scan_shell_command_str(next_val, rules, depth: depth + 1, budget: budget)
        consumed.add(i + 1)
        next
      elsif val.match?(SHELL_C_FLAG_RE) && cmd_mode.nil? && !next_is_unquoted_flag
        looks_cfg = next_val.include?("\n") ||
                    next_val.lstrip.start_with?("{", "[") ||
                    next_val.match?(/\A[A-Za-z_][A-Za-z0-9_.-]*\s*:\s+/)
        rules.concat(dotenv_secret_rules(next_val)) if looks_cfg
        unless looks_cfg && pure_json_container?(next_val)
          scan_shell_command_str(next_val, rules, depth: depth + 1, budget: budget)
        end
        consumed.add(i + 1)
        next
      elsif (m = val.match(/\A--?([A-Za-z_][A-Za-z0-9_.-]*)\z/)) && secret_name?(m[1])
        if !next_val.empty? && (next_quoted || !next_val.match?(BENIGN_NEXT_FLAG_RE)) && !secret_value_placeholder?(next_val)
          rules << "引数フラグ #{redact_secret_label(m[1])} が機密を表す"
        end
        next
      end
    end

    next if val.match?(CLI_FLAG_TOKEN_RE)

    scan_token_payload(val, rules, depth, budget, had_quotes: had_quotes)
  end

  cmd_subs.each do |sub|
    scan_shell_command_str(sub, rules, depth: depth + 1, budget: budget)
  end
end

def resolve_level0_cmd_mode(argv, upto, prev_cmd: nil)
  mode = nil
  interp = nil
  is_eval = false
  is_curl = false
  at_start = true
  wrapper_kind = nil
  wrapper_pos_left = 0
  wrapper_expect_opt_arg = false

  step = lambda do |a|
    next unless a.is_a?(String) && !a.empty?

    if at_start
      if wrapper_expect_opt_arg
        wrapper_expect_opt_arg = false
      elsif a == "--"
        wrapper_kind = nil
      elsif a.start_with?("-")
        wrapper_expect_opt_arg = true if wrapper_opt_takes_arg?(wrapper_kind, a)
      elsif a.match?(/\A[A-Za-z_][A-Za-z0-9_.-]*\+?=/)
        # leading env assignment keeps at_start true
      elsif wrapper_pos_left > 0
        wrapper_pos_left -= 1
      elsif a.match?(TRANSPARENT_CMD_PREFIX_RE)
        wrapper_kind = a.sub(/\A.*\//, "")
        wrapper_pos_left = WRAPPER_POSITIONAL_COUNTS.fetch(wrapper_kind, 0)
        wrapper_expect_opt_arg = false
      else
        is_curl = a.match?(CURL_CMD_RE)
        if a == "eval"
          is_eval = true
          mode = :shell
          interp = nil
        elsif (sk = script_interpreter_kind(a))
          mode = :script
          interp = sk
        elsif a.match?(SHELL_CMD_RE)
          mode = :shell
          interp = nil
        end
        at_start = false
        wrapper_kind = nil
        wrapper_pos_left = 0
        wrapper_expect_opt_arg = false
      end
    elsif mode.nil? && !a.start_with?("-") && !a.match?(/\A[A-Za-z_][A-Za-z0-9_.-]*\+?=/)
      if (sk = script_interpreter_kind(a))
        mode = :script
        interp = sk
      elsif a.match?(SHELL_CMD_RE)
        mode = :shell
        interp = nil
      end
    end
  end

  prev_cmd.each { |a| step.call(a) } if prev_cmd.is_a?(Array)
  i = 0
  while i < upto
    step.call(argv[i])
    i += 1
  end
  [mode, interp, is_eval, is_curl]
end

def scan_argv_for_secrets(argv, field_label, target, scope_name, hits, scanned_argv_ids: nil, shell_script_first_arg: false, script_code_first_arg: false, prev_cmd: nil)
  return unless argv.is_a?(Array)

  scanned_argv_ids&.add(argv.object_id)

  prev_trailing = prev_cmd.is_a?(Array) && !prev_cmd.empty? && prev_cmd.last.is_a?(String) ? prev_cmd.last : nil
  prev_cmd_mode = if prev_trailing && prev_trailing.match?(SHELL_C_FLAG_RE) && !shell_script_first_arg && !script_code_first_arg
                    resolve_level0_cmd_mode(prev_cmd, prev_cmd.length - 1)[0]
                  end

  eval_joined_scanned = false
  i = 0
  while i < argv.length
    arg = argv[i]
    unless arg.is_a?(String) && !arg.empty?
      i += 1
      next
    end

    text = normalize_utf8(arg)
    rules = secret_value_rules(text)
    budget = { bytes: 0 }

    prev_arg = i > 0 && argv[i - 1].is_a?(String) ? argv[i - 1] : nil
    l0_mode, l0_interp, l0_eval, l0_curl = resolve_level0_cmd_mode(argv, i, prev_cmd: prev_cmd)
    text_is_cli_flag = (text == "--" || text.match?(CLI_FLAG_TOKEN_RE))

    if i == 0 && prev_trailing
      if (tm = prev_trailing.match(/\A--?([A-Za-z_][A-Za-z0-9_.-]*)\z/)) && secret_name?(tm[1])
        if !text.match?(BENIGN_NEXT_FLAG_RE) && !secret_value_placeholder?(text)
          rules << "引数フラグ #{redact_secret_label(tm[1])} が機密を表す"
        end
      end
    end

    if l0_eval && !eval_joined_scanned
      eval_joined_scanned = true
      joined = argv[i..].select { |x| x.is_a?(String) }.map { |x| normalize_utf8(x) }.join(" ")
      scan_shell_command_str(joined, rules, depth: 0, budget: budget) unless joined.empty?
    end

    prev_is_shell_c = prev_arg&.match?(SHELL_C_FLAG_RE) && !text_is_cli_flag
    is_explicit_shell = (shell_script_first_arg && i == 0) ||
                        (prev_is_shell_c && l0_mode == :shell) ||
                        l0_eval
    is_unknown_c_arg = !is_explicit_shell &&
                       ((prev_is_shell_c && l0_mode.nil?) ||
                        (i == 0 && prev_trailing&.match?(SHELL_C_FLAG_RE) && !script_code_first_arg && prev_cmd_mode.nil? && !text_is_cli_flag))
    is_script_code = !is_explicit_shell && !is_unknown_c_arg &&
                     ((script_code_first_arg && i == 0) ||
                      (l0_mode == :script && prev_arg && script_code_flag_for?(l0_interp, prev_arg) && !text_is_cli_flag))
    eff_hdr_flag = (i == 0 && prev_trailing&.match?(HTTP_HEADER_FLAG_RE)) || prev_arg&.match?(HTTP_HEADER_FLAG_RE)
    eff_user_flag = (i == 0 && prev_trailing&.match?(USER_AUTH_FLAG_RE)) || prev_arg&.match?(USER_AUTH_FLAG_RE)
    is_http_header = !is_explicit_shell && !is_unknown_c_arg && !is_script_code && eff_hdr_flag && !text_is_cli_flag && text.include?(":")
    is_user_auth = !is_explicit_shell && !is_unknown_c_arg && !is_script_code && !is_http_header && eff_user_flag && !text_is_cli_flag && text.include?(":")

    attached_handled = false
    if !is_explicit_shell && !is_unknown_c_arg && !is_script_code && !is_http_header && !is_user_auth &&
       l0_mode == :script && (attached_code = extract_attached_script_code(l0_interp, text))
      scan_script_payload(attached_code, rules, interp: l0_interp)
      attached_handled = !attached_script_flag_is_secret_name?(text)
    end

    if attached_handled
      # 連結スクリプトコード引数 (-c<code> / -e<code> / -r<code>) として検査済み
    elsif is_explicit_shell
      rules.concat(dotenv_secret_rules(text)) if text.lstrip.start_with?("{", "[")
      scan_shell_command_str(text, rules, depth: 0, budget: budget)
    elsif is_unknown_c_arg
      looks_cfg = text.include?("\n") ||
                  text.lstrip.start_with?("{", "[") ||
                  text.match?(/\A[A-Za-z_][A-Za-z0-9_.-]*\s*:\s+/)
      rules.concat(dotenv_secret_rules(text)) if looks_cfg
      unless looks_cfg && pure_json_container?(text)
        scan_shell_command_str(text, rules, depth: 0, budget: budget)
      end
    elsif is_script_code
      scan_script_payload(text, rules, interp: l0_interp)
    elsif is_http_header
      scan_http_header_string(text, rules, 0, budget)
    elsif is_user_auth
      scan_user_auth_string(text, rules)
    elsif l0_curl && (m = text.match(/\A-(?>[012346BGIJLMNORSZafgijklnpqsv]*)H([A-Za-z](?>[A-Za-z0-9_.-]*)(?>[ \t]*):.*)\z/m))
      scan_http_header_string(m[1], rules, 0, budget)
    elsif l0_curl && (m = text.match(/\A-(?>[012346BGIJLMNORSZafgijklnpqsv]*)[uU]((?>[^:\s]*):.+)\z/m))
      scan_user_auth_string(m[1], rules)
    elsif (m = text.match(/\A(--?)([A-Za-z0-9][A-Za-z0-9._-]*)=(.+)\z/m))
      dash = m[1]
      fk = m[2]
      fv = m[3]
      flag_tok = "#{dash}#{fk}"
      if fk == "header" || fk == "proxy-header" || text.match?(/\A-(?>[A-GI-Za-z0-9]*)H=/)
        scan_http_header_string(fv, rules, 0, budget)
      elsif fk == "user" || fk == "proxy-user" || text.match?(/\A-(?>[A-TV-Za-tv-z0-9]*)[uU]=/) ||
            attached_u_with_eq_value?(dash, fk, fv)
        scan_user_auth_string(fv, rules)
      elsif l0_mode == :script && script_code_flag_for?(l0_interp, flag_tok)
        scan_script_payload(fv, rules, interp: l0_interp)
      elsif l0_mode == :shell && fk == "command"
        rules.concat(dotenv_secret_rules(fv)) if fv.lstrip.start_with?("{", "[")
        scan_shell_command_str(fv, rules, depth: 0, budget: budget)
      elsif secret_name?(fk)
        rules << "引数フラグ #{redact_secret_label(fk)} が機密を表す" unless secret_value_placeholder?(fv)
      else
        scan_token_payload(fv, rules, 0, budget, had_quotes: false)
        scan_shell_command_str(fv, rules, depth: 0, budget: budget) if fv.match?(/(?:\A|[\s;&|(])--?(?:[A-Za-z_]|[0-9]+[A-Za-z])/)
      end
    elsif (m = text.match(/\A-(?>[A-GI-Za-z0-9]*)H([A-Za-z](?>[A-Za-z0-9_.-]*)(?>[ \t]*):.*)\z/m))
      scan_http_header_string(m[1], rules, 0, budget)
    elsif (m = text.match(/\A-(?>[A-TV-Za-tv-z0-9]*)[uU]((?>[^:\s=]*):.+)\z/m))
      scan_user_auth_string(m[1], rules)
    elsif (m = text.match(/\A([A-Za-z_][A-Za-z0-9_.-]*)\+?=(.+)\z/m))
      k = m[1]
      v = m[2]
      if text.include?("\n")
        rules.concat(dotenv_secret_rules(text))
        if text.match?(MULTILINE_SHELL_HINT_RE)
          scan_shell_command_str(text, rules, depth: 0, budget: budget)
        end
      elsif text.match?(FORM_URLENCODED_RE)
        scan_form_urlencoded(text, rules, 0, budget)
      elsif secret_name?(k)
        if v.match?(LEVEL0_SHELL_PLACEHOLDER_CMD_RE)
          scan_shell_command_str(text, rules, depth: 0, budget: budget)
        else
          rules << "引数内の代入 #{redact_secret_label(k)} が機密を表す" unless secret_value_placeholder?(v)
        end
      elsif text.match?(/&&|\|\||[;|]/)
        scan_shell_command_str(text, rules, depth: 0, budget: budget)
      else
        scan_token_payload(v, rules, 0, budget, had_quotes: false)
        scan_shell_command_str(text, rules, depth: 0, budget: budget) if v.match?(/[\s;&|()<>'"]/)
      end
    elsif (m = text.match(/\A--?([A-Za-z_][A-Za-z0-9_.-]*)\z/))
      if secret_name?(m[1])
        next_arg = argv[i + 1]
        if next_arg.is_a?(String) && !next_arg.empty?
          norm_next = normalize_utf8(next_arg)
          if !norm_next.match?(BENIGN_NEXT_FLAG_RE) && !secret_value_placeholder?(norm_next)
            rules << "引数フラグ #{redact_secret_label(m[1])} が機密を表す"
          end
        end
      end
    elsif text.lstrip.start_with?("{", "[")
      rules.concat(dotenv_secret_rules(text))
      if !pure_json_container?(text) &&
         text.match?(/&&|\|\||[;|]|(?:^|[\s{\[(])--?(?:[A-Za-z_]|[0-9]+[A-Za-z])[A-Za-z0-9_.-]*(?:=|\s)/)
        scan_shell_command_str(text, rules, depth: 0, budget: budget)
      end
    elsif text.match?(/\A[A-Za-z_][A-Za-z0-9_.-]*\s*:(?:\s|\z)/)
      if text.include?("\n")
        rules.concat(dotenv_secret_rules(text))
        if text.match?(MULTILINE_SHELL_HINT_RE)
          scan_shell_command_str(text, rules, depth: 0, budget: budget)
        end
      else
        scan_http_header_string(text, rules, 0, budget)
        if text.match?(/[;&|]|(?:^|\s)--?(?:[A-Za-z_]|[0-9]+[A-Za-z])/)
          scan_shell_command_str(text, rules, depth: 0, budget: budget)
        end
      end
    elsif text.match?(/[\s;&|()<>'"]/)
      scan_shell_command_str(text, rules, depth: 0, budget: budget)
    else
      scan_token_payload(text, rules, 0, budget, had_quotes: false)
    end

    rules.uniq!
    hits << [target, "#{scope_name} の #{field_label}[#{i}]", rules] unless rules.empty?
    i += 1
  end
end

def scan_env_array_for_secrets(env_arr, target, scope_name, hits)
  return unless env_arr.is_a?(Array)

  env_arr.each do |e|
    next unless e.is_a?(Hash) && e["name"].is_a?(String)

    ename = e["name"]
    nr = (secret_value_rules(ename) + dotenv_secret_rules(ename)).uniq
    safe_ename = nr.empty? ? redact_secret_label(ename, replacement: "<redacted-key>") : "<redacted-key>"
    hits << [target, "#{scope_name} 環境変数名（伏字）", nr] unless nr.empty?

    val = e["value"]
    if val.is_a?(String)
      next if val.empty?

      rules = secret_value_rules(val)
      rules << "変数名が機密を表す" if secret_name?(ename)
      hits << [target, "#{scope_name} 環境変数 #{safe_ename}", rules] unless rules.empty?
    elsif val.is_a?(Numeric)
      hits << [target, "#{scope_name} 環境変数 #{safe_ename}", ["変数名が機密を表す"]] if secret_name?(ename)
    end
  end
end

def scan_env_hash_for_secrets(env_hash, target, scope_name, hits)
  return unless env_hash.is_a?(Hash)

  env_hash.each do |k, v|
    ks = k.is_a?(String) || k.is_a?(Symbol) || k.is_a?(Numeric) ? k.to_s : ""
    kr = ks.empty? ? [] : (secret_value_rules(ks) + dotenv_secret_rules(ks)).uniq
    safe_k = kr.empty? ? redact_secret_label(k, replacement: "<redacted-key>") : "<redacted-key>"
    hits << [target, "#{scope_name} env trait キー（伏字）", kr] unless kr.empty?
    if v.is_a?(String)
      next if v.empty?

      rules = secret_value_rules(v)
      rules << "変数名が機密を表す" if secret_name?(ks)
      hits << [target, "#{scope_name} env trait #{safe_k}", rules] unless rules.empty?
    elsif v.is_a?(Numeric)
      hits << [target, "#{scope_name} env trait #{safe_k}", ["変数名が機密を表す"]] if secret_name?(ks)
    end
  end
end

def scan_probe_for_secrets(probe, target, scope_name, hits, scanned_argv_ids: nil)
  return unless probe.is_a?(Hash)

  scan_argv_for_secrets(safe_dig(probe, "exec", "command"), "probe.exec.command", target, scope_name, hits, scanned_argv_ids: scanned_argv_ids)
  safe_array(safe_dig(probe, "httpGet", "httpHeaders")).each do |h|
    next unless h.is_a?(Hash)

    raw_hname = h["name"]
    if raw_hname.is_a?(String)
      hname = raw_hname
      hr = (secret_value_rules(hname) + dotenv_secret_rules(hname)).uniq
      safe_hname = hr.empty? ? redact_secret_label(hname, replacement: "<redacted-key>") : "<redacted-key>"
      hits << [target, "#{scope_name} HTTP ヘッダ名（伏字）", hr] unless hr.empty?
      sensitive_header = secret_name?(hname) || hname.match?(SECRET_HTTP_HEADER_RE)
    else
      hname = ""
      safe_hname = "<non-string-header>"
      sensitive_header = false
    end
    hval = h["value"]
    if hval.is_a?(String)
      next if hval.empty?

      rules = (secret_value_rules(hval) + dotenv_secret_rules(hval)).uniq
      rules = (rules + secret_value_rules("#{hname}: #{hval}")).uniq unless hname.empty?
      rules << "HTTP ヘッダ名が機密を表す" if sensitive_header && !auth_header_placeholder?(hname, hval)
      hits << [target, "#{scope_name} HTTP ヘッダ #{safe_hname}", rules] unless rules.empty?
    elsif hval.is_a?(Numeric)
      hits << [target, "#{scope_name} HTTP ヘッダ #{safe_hname}", ["HTTP ヘッダ名が機密を表す"]] if sensitive_header
    end
  end
end

def scan_storage_trait_for_secrets(props, target, scope_name, hits)
  return unless props.is_a?(Hash)

  safe_array(props["secret"]).each_with_index do |s, idx|
    next unless s.is_a?(Hash)

    sname = redact_secret_label(non_empty_str(s["name"]) || "secret[#{idx}]")
    has_inline = (s.key?("data") && !s["data"].nil? && (!s["data"].is_a?(Hash) || !s["data"].empty?)) ||
                 (s.key?("stringData") && !s["stringData"].nil? && (!s["stringData"].is_a?(Hash) || !s["stringData"].empty?))
    if has_inline
      hits << [target, "#{scope_name} storage.secret #{sname}", ["storage.secret にインライン機密データ (data / stringData) が含まれています"]]
    end
  end

  safe_array(props["configMap"]).each_with_index do |cm, idx|
    next unless cm.is_a?(Hash) && cm["data"].is_a?(Hash)

    cm_name = redact_secret_label(non_empty_str(cm["name"]) || "configMap[#{idx}]")
    cm["data"].each do |k, v|
      ks = k.is_a?(String) || k.is_a?(Symbol) || k.is_a?(Numeric) ? k.to_s : ""
      kr = ks.empty? ? [] : (secret_value_rules(ks) + dotenv_secret_rules(ks)).uniq
      safe_k = kr.empty? ? redact_secret_label(k, replacement: "<redacted-key>") : "<redacted-key>"
      hits << [target, "#{scope_name} storage.configMap #{cm_name} キー（伏字）", kr] unless kr.empty?
      if v.is_a?(String)
        next if v.empty?

        rules = (secret_value_rules(v) + dotenv_secret_rules(v)).uniq
        rules << "キー名が機密を表す" if secret_name?(ks) && !secret_value_placeholder?(v)
        hits << [target, "#{scope_name} storage.configMap #{cm_name} キー #{safe_k}", rules] unless rules.empty?
      elsif v.is_a?(Numeric)
        hits << [target, "#{scope_name} storage.configMap #{cm_name} キー #{safe_k}", ["キー名が機密を表す"]] if secret_name?(ks)
      end
    end
  end
end

def compute_command_trait_patch_state(cur_st, patch)
  cur_cmd = cur_st[:cmd]
  cur_args = cur_st[:args]
  new_cmd = if patch["command"].is_a?(Array)
              patch["command"].empty? ? nil : patch["command"].dup
            else
              cur_cmd
            end
  has_args_op = patch["args"].is_a?(Array) || patch["addArgs"].is_a?(Array) || patch["delArgs"].is_a?(Array)
  new_args = if has_args_op
               del_set = patch["delArgs"].is_a?(Array) ? patch["delArgs"].to_set : Set.new
               src_args = patch["args"].is_a?(Array) ? patch["args"] : (cur_args || [])
               src_set = src_args.to_set
               add_arr = patch["addArgs"].is_a?(Array) ? patch["addArgs"] : []
               kept = src_args.reject { |a| del_set.include?(a) }
               added = add_arr.reject { |a| del_set.include?(a) || src_set.include?(a) }
               res = kept + added
               res.empty? ? nil : res
             else
               cur_args
             end
  [new_cmd, new_args]
end

def apply_and_scan_command_patch(st, patch, target, scope, hits, scanned_argv_ids:)
  eff_cmd = if patch["command"].is_a?(Array)
              patch["command"].empty? ? nil : patch["command"]
            else
              st[:cmd]
            end
  base_args_for_add = patch["args"].is_a?(Array) ? patch["args"] : st[:args]
  combined_prior = (eff_cmd.is_a?(Array) ? eff_cmd : []) + (base_args_for_add.is_a?(Array) ? base_args_for_add : [])
  combined_prior = nil if combined_prior.empty?

  %w[command args addArgs delArgs].each do |f|
    prev_for_f = if f == "args"
                   eff_cmd
                 elsif f == "addArgs"
                   combined_prior
                 end
    scan_argv_for_secrets(patch[f], "command.#{f}", target, scope, hits,
                          scanned_argv_ids: scanned_argv_ids,
                          shell_script_first_arg: prev_for_f ? shell_c_cmd?(prev_for_f) : false,
                          script_code_first_arg: prev_for_f ? script_code_cmd?(prev_for_f) : false,
                          prev_cmd: prev_for_f)
  end

  new_cmd, new_args = compute_command_trait_patch_state(st, patch)
  if new_args.is_a?(Array) && !new_args.empty? &&
     (new_cmd != st[:cmd] || patch["delArgs"].is_a?(Array) ||
      (patch["addArgs"].is_a?(Array) && new_args != patch["addArgs"]))
    scan_argv_for_secrets(new_args, "command.effective_args", target, scope, hits,
                          scanned_argv_ids: nil,
                          shell_script_first_arg: shell_c_cmd?(new_cmd),
                          script_code_first_arg: script_code_cmd?(new_cmd),
                          prev_cmd: new_cmd)
  end

  st[:cmd] = new_cmd
  st[:args] = new_args
end

def apply_component_cmd_state_only!(comp, comp_state, default_ctr: nil)
  return unless comp.is_a?(Hash) && comp_state.is_a?(Hash)

  eff_ctr = non_empty_str(comp["name"]) || default_ctr || "(default)"
  main_st = (comp_state[eff_ctr] ||= { cmd: nil, args: nil })
  props = comp["properties"]
  if props.is_a?(Hash)
    main_st[:cmd] = props["cmd"].empty? ? nil : props["cmd"].dup if props["cmd"].is_a?(Array)
    main_st[:args] = props["args"].empty? ? nil : props["args"].dup if props["args"].is_a?(Array)
  end

  safe_array(comp["traits"]).each do |t|
    next unless t.is_a?(Hash) && t["disable"] != true

    tprops = t["properties"]
    next unless tprops.is_a?(Hash)

    case t["type"].to_s
    when "command"
      if tprops.key?("command") || tprops.key?("args") || tprops.key?("addArgs") || tprops.key?("delArgs")
        top_ctr = non_empty_str(tprops["containerName"]) || eff_ctr
        st = (comp_state[top_ctr] ||= { cmd: nil, args: nil })
        st[:cmd], st[:args] = compute_command_trait_patch_state(st, tprops)
      end
      safe_array(tprops["containers"]).each do |c|
        next unless c.is_a?(Hash)

        c_ctr = non_empty_str(c["containerName"]) || eff_ctr
        c_st = (comp_state[c_ctr] ||= { cmd: nil, args: nil })
        c_st[:cmd], c_st[:args] = compute_command_trait_patch_state(c_st, c)
      end
    when "sidecar"
      raw_sname = non_empty_str(tprops["name"])
      next unless raw_sname

      sc_st = (comp_state[raw_sname] ||= { cmd: nil, args: nil })
      sc_st[:cmd] = tprops["cmd"].empty? ? nil : tprops["cmd"].dup if tprops["cmd"].is_a?(Array)
      sc_st[:args] = tprops["args"].empty? ? nil : tprops["args"].dup if tprops["args"].is_a?(Array)
    end
  end
end

def clone_comp_cmd_states(states)
  states.each_with_object({}) do |(comp_name, ctrs), copy|
    copy[comp_name] = ctrs.each_with_object({}) do |(ctr_name, st), c_copy|
      c_copy[ctr_name] = {
        cmd: st[:cmd] ? st[:cmd].dup : nil,
        args: st[:args] ? st[:args].dup : nil
      }
    end
  end
end

def collect_deploy_policy_sequences(steps, out, depth = 0)
  return if depth > 4 || !steps.is_a?(Array)

  steps.each do |st|
    next unless st.is_a?(Hash)

    if st["type"] == "deploy" && st["properties"].is_a?(Hash) && st["properties"]["policies"].is_a?(Array)
      pols = st["properties"]["policies"].select { |pn| non_empty_str(pn) }
      out << pols unless pols.empty?
    end
    collect_deploy_policy_sequences(st["subSteps"], out, depth + 1) if st["subSteps"].is_a?(Array)
  end
end

def scan_component_for_secrets(comp, target, scope_prefix, hits, scanned_argv_ids: nil,
                               comp_state: nil, default_ctr: nil)
  return unless comp.is_a?(Hash)

  raw_cname = non_empty_str(comp["name"])
  cname = raw_cname ? redact_secret_label(raw_cname) : "(無名)"
  eff_ctr = raw_cname || default_ctr || "(default)"
  comp_state ||= {}
  main_st = (comp_state[eff_ctr] ||= { cmd: nil, args: nil })
  scope = "#{scope_prefix}コンポーネント #{cname}"
  props = comp["properties"]
  if props.is_a?(Hash)
    scan_env_array_for_secrets(props["env"], target, scope, hits)
    prev_main_cmd = main_st[:cmd]
    if props["cmd"].is_a?(Array)
      scan_argv_for_secrets(props["cmd"], "cmd", target, scope, hits, scanned_argv_ids: scanned_argv_ids)
      main_st[:cmd] = props["cmd"].empty? ? nil : props["cmd"].dup
    end
    if props["args"].is_a?(Array)
      scan_argv_for_secrets(props["args"], "args", target, scope, hits,
                            scanned_argv_ids: scanned_argv_ids,
                            shell_script_first_arg: shell_c_cmd?(main_st[:cmd]),
                            script_code_first_arg: script_code_cmd?(main_st[:cmd]),
                            prev_cmd: main_st[:cmd])
      main_st[:args] = props["args"].empty? ? nil : props["args"].dup
    elsif main_st[:cmd] != prev_main_cmd && main_st[:args].is_a?(Array) && !main_st[:args].empty?
      scan_argv_for_secrets(main_st[:args], "args", target, scope, hits,
                            scanned_argv_ids: nil,
                            shell_script_first_arg: shell_c_cmd?(main_st[:cmd]),
                            script_code_first_arg: script_code_cmd?(main_st[:cmd]),
                            prev_cmd: main_st[:cmd])
    end
    scan_probe_for_secrets(props["livenessProbe"], target, "#{scope} livenessProbe", hits, scanned_argv_ids: scanned_argv_ids)
    scan_probe_for_secrets(props["readinessProbe"], target, "#{scope} readinessProbe", hits, scanned_argv_ids: scanned_argv_ids)
  end

  safe_array(comp["traits"]).each do |t|
    next unless t.is_a?(Hash)

    ttype = t["type"].to_s
    tprops = t["properties"]
    next unless tprops.is_a?(Hash)

    disabled = (t["disable"] == true)

    case ttype
    when "env"
      scan_env_hash_for_secrets(tprops["env"], target, scope, hits)
      safe_array(tprops["containers"]).each do |c|
        next unless c.is_a?(Hash)

        ctr_name = non_empty_str(c["containerName"])
        safe_ctr = redact_secret_label(ctr_name || "(container)")
        scan_env_hash_for_secrets(c["env"], target, "#{scope}/#{safe_ctr}", hits)
      end
    when "command"
      if tprops.key?("command") || tprops.key?("args") || tprops.key?("addArgs") || tprops.key?("delArgs")
        raw_top_ctr = non_empty_str(tprops["containerName"])
        top_ctr = raw_top_ctr || eff_ctr
        top_scope = raw_top_ctr ? "#{scope}/#{redact_secret_label(raw_top_ctr)}" : scope
        st = disabled ? { cmd: nil, args: nil } : (comp_state[top_ctr] ||= { cmd: nil, args: nil })
        apply_and_scan_command_patch(st, tprops, target, top_scope, hits, scanned_argv_ids: scanned_argv_ids)
      end
      safe_array(tprops["containers"]).each do |c|
        next unless c.is_a?(Hash)

        ctr_name = non_empty_str(c["containerName"])
        safe_ctr = redact_secret_label(ctr_name || "(container)")
        target_ctr = ctr_name || eff_ctr
        c_st = disabled ? { cmd: nil, args: nil } : (comp_state[target_ctr] ||= { cmd: nil, args: nil })
        apply_and_scan_command_patch(c_st, c, target, "#{scope}/#{safe_ctr}", hits, scanned_argv_ids: scanned_argv_ids)
      end
    when "init-container", "sidecar"
      raw_sname = non_empty_str(tprops["name"])
      sname = redact_secret_label(raw_sname || ttype)
      sub_scope = "#{scope} #{ttype}(#{sname})"
      scan_env_array_for_secrets(tprops["env"], target, sub_scope, hits)
      sc_st = if ttype == "sidecar" && raw_sname && !disabled
                (comp_state[raw_sname] ||= { cmd: nil, args: nil })
              end
      prev_sc_cmd = sc_st ? sc_st[:cmd] : nil
      eff_sc_cmd = if tprops["cmd"].is_a?(Array)
                     tprops["cmd"].empty? ? nil : tprops["cmd"].dup
                   else
                     prev_sc_cmd
                   end
      scan_argv_for_secrets(tprops["cmd"], "cmd", target, sub_scope, hits, scanned_argv_ids: scanned_argv_ids)
      sc_st[:cmd] = eff_sc_cmd if sc_st && tprops["cmd"].is_a?(Array)
      if tprops["args"].is_a?(Array)
        scan_argv_for_secrets(tprops["args"], "args", target, sub_scope, hits,
                              scanned_argv_ids: scanned_argv_ids,
                              shell_script_first_arg: shell_c_cmd?(eff_sc_cmd),
                              script_code_first_arg: script_code_cmd?(eff_sc_cmd),
                              prev_cmd: eff_sc_cmd)
        sc_st[:args] = tprops["args"].empty? ? nil : tprops["args"].dup if sc_st
      elsif sc_st && sc_st[:cmd] != prev_sc_cmd && sc_st[:args].is_a?(Array) && !sc_st[:args].empty?
        scan_argv_for_secrets(sc_st[:args], "args", target, sub_scope, hits,
                              scanned_argv_ids: nil,
                              shell_script_first_arg: shell_c_cmd?(sc_st[:cmd]),
                              script_code_first_arg: script_code_cmd?(sc_st[:cmd]),
                              prev_cmd: sc_st[:cmd])
      end
      scan_probe_for_secrets(tprops["livenessProbe"], target, "#{sub_scope} livenessProbe", hits, scanned_argv_ids: scanned_argv_ids)
      scan_probe_for_secrets(tprops["readinessProbe"], target, "#{sub_scope} readinessProbe", hits, scanned_argv_ids: scanned_argv_ids)
    when "startup-probe"
      scan_probe_for_secrets(tprops, target, "#{scope} startup-probe", hits, scanned_argv_ids: scanned_argv_ids)
      safe_array(tprops["probes"]).each_with_index do |pr, idx|
        scan_probe_for_secrets(pr, target, "#{scope} startup-probe[#{idx}]", hits, scanned_argv_ids: scanned_argv_ids)
      end
    when "lifecycle"
      scan_probe_for_secrets(tprops["postStart"], target, "#{scope} lifecycle.postStart", hits, scanned_argv_ids: scanned_argv_ids)
      scan_probe_for_secrets(tprops["preStop"], target, "#{scope} lifecycle.preStop", hits, scanned_argv_ids: scanned_argv_ids)
    when "storage"
      scan_storage_trait_for_secrets(tprops, target, scope, hits)
    end
  end
end

def scan_arbitrary_tree(obj, target, path, hits, depth = 0, skip_dotenv_obj_ids: nil)
  abort "機密検査のネストが深すぎます (#{target}: #{path})" if depth > 64

  case obj
  when Hash
    obj.each do |k, v|
      ks = k.is_a?(String) || k.is_a?(Symbol) || k.is_a?(Numeric) ? k.to_s : ""
      kr = ks.empty? ? [] : (secret_value_rules(ks) + dotenv_secret_rules(ks)).uniq
      safe_ks = kr.empty? ? redact_secret_label(k, replacement: "<redacted-key>") : "<redacted-key>"
      child_path = path.empty? ? safe_ks : "#{path}.#{safe_ks}"
      hits << [target, "#{child_path}（キー名）", kr] unless kr.empty?
      if v.is_a?(String) || v.is_a?(Symbol)
        vs = v.to_s
        next if vs.empty?

        rules = (secret_value_rules(vs) + dotenv_secret_rules(vs)).uniq
        if !SAFE_REF_META_KEYS.include?(ks) && secret_name?(ks) && !secret_value_placeholder?(vs)
          rules << "項目名 #{safe_ks} が機密を表す"
        end
        hits << [target, child_path, rules] unless rules.empty?
      elsif v.is_a?(Numeric)
        if !SAFE_REF_META_KEYS.include?(ks) && secret_name?(ks)
          hits << [target, child_path, ["項目名 #{safe_ks} が機密を表す"]]
        end
      elsif v.is_a?(Hash) || v.is_a?(Array)
        scan_arbitrary_tree(v, target, child_path, hits, depth + 1, skip_dotenv_obj_ids: skip_dotenv_obj_ids)
      end
    end
  when Array
    skip_dotenv = skip_dotenv_obj_ids&.include?(obj.object_id)
    obj.each_with_index do |el, idx|
      child_path = "#{path}[#{idx}]"
      if el.is_a?(String) || el.is_a?(Symbol)
        es = el.to_s
        next if es.empty?

        rules = skip_dotenv ? secret_value_rules(es) : (secret_value_rules(es) + dotenv_secret_rules(es)).uniq
        hits << [target, child_path, rules] unless rules.empty?
      elsif el.is_a?(Hash) || el.is_a?(Array)
        scan_arbitrary_tree(el, target, child_path, hits, depth + 1, skip_dotenv_obj_ids: skip_dotenv_obj_ids)
      end
    end
  end
end

# 昇格対象の全リソースから、機密らしい箇所を集める。[対象（Kind/名前）, 場所, 当たったルール]
def secret_like_hits(resources)
  hits = []
  resources.each do |r|
    next unless r.is_a?(Hash)

    raw_meta_name = safe_dig(r, "metadata", "name")
    name_rules = raw_meta_name.is_a?(String) && !raw_meta_name.empty? ? (secret_value_rules(raw_meta_name) + dotenv_secret_rules(raw_meta_name)).uniq : []
    safe_meta_name = name_rules.empty? ? redact_secret_label(raw_meta_name) : "<redacted>"
    target = "#{r['kind']}/#{safe_meta_name}"
    meta = r["metadata"]
    if meta.is_a?(Hash)
      scan_arbitrary_tree(meta["annotations"], target, "metadata.annotations", hits) if meta["annotations"].is_a?(Hash)
      scan_arbitrary_tree(meta["labels"], target, "metadata.labels", hits) if meta["labels"].is_a?(Hash)
      hits << [target, "metadata.name", name_rules] unless name_rules.empty?
      extra_meta = meta.reject { |k, _| %w[name annotations labels].include?(k) }
      scan_arbitrary_tree(extra_meta, target, "metadata", hits) unless extra_meta.empty?
    end
    if r["apiVersion"].is_a?(String) && !r["apiVersion"].empty?
      av_rules = (secret_value_rules(r["apiVersion"]) + dotenv_secret_rules(r["apiVersion"])).uniq
      hits << [target, "apiVersion", av_rules] unless av_rules.empty?
    end

    if r["kind"] == "ConfigMap"
      if r["data"].is_a?(Hash)
        r["data"].each do |key, val|
          ks = key.is_a?(String) || key.is_a?(Symbol) || key.is_a?(Numeric) ? key.to_s : ""
          kr = ks.empty? ? [] : (secret_value_rules(ks) + dotenv_secret_rules(ks)).uniq
          safe_key = kr.empty? ? redact_secret_label(key, replacement: "<redacted-key>") : "<redacted-key>"
          hits << [target, "キー（伏字）", kr] unless kr.empty?
          if val.is_a?(String)
            rules = (secret_value_rules(val) + dotenv_secret_rules(val)).uniq
            rules << "キー名が機密を表す" if secret_name?(ks) && !secret_value_placeholder?(val)
            hits << [target, "キー #{safe_key}", rules] unless rules.empty?
          elsif val.is_a?(Numeric)
            hits << [target, "キー #{safe_key}", ["キー名が機密を表す"]] if secret_name?(ks)
          end
        end
      end
      if r["binaryData"].is_a?(Hash)
        r["binaryData"].each do |key, val|
          ks = key.is_a?(String) || key.is_a?(Symbol) || key.is_a?(Numeric) ? key.to_s : ""
          kr = ks.empty? ? [] : (secret_value_rules(ks) + dotenv_secret_rules(ks)).uniq
          safe_key = kr.empty? ? redact_secret_label(key, replacement: "<redacted-key>") : "<redacted-key>"
          hits << [target, "キー（伏字・binaryData）", kr] unless kr.empty?
          rules = secret_binary_rules(val)
          if secret_name?(ks) && ((val.is_a?(String) && !val.empty?) || val.is_a?(Numeric))
            raw_bytes = val.is_a?(String) ? decode_strict_base64(val) : nil
            utf8 = raw_bytes ? String.new(raw_bytes, encoding: Encoding::UTF_8) : nil
            is_placeholder = utf8 && utf8.valid_encoding? && !utf8.include?("\x00") && secret_value_placeholder?(utf8)
            rules = (rules + ["キー名が機密を表す"]).uniq unless is_placeholder
          end
          hits << [target, "キー #{safe_key}（binaryData）", rules] unless rules.empty?
        end
      end
      extra_cm = r.reject { |k, _| %w[apiVersion kind metadata data binaryData].include?(k) }
      scan_arbitrary_tree(extra_cm, target, "", hits) unless extra_cm.empty?
    elsif r["kind"] == "Application"
      spec = r["spec"]
      if spec.is_a?(Hash)
        scanned_argv_ids = Set.new
        base_comp_states = {}
        base_comp_names = []
        base_comp_type_by_name = {}
        safe_array(spec["components"]).each do |comp|
          next unless comp.is_a?(Hash)

          cname = non_empty_str(comp["name"])
          comp_st = {}
          if cname
            base_comp_names << cname
            base_comp_type_by_name[cname] = non_empty_str(comp["type"])
            base_comp_states[cname] = comp_st
          end
          scan_component_for_secrets(comp, target, "", hits,
                                     scanned_argv_ids: scanned_argv_ids,
                                     comp_state: comp_st,
                                     default_ctr: cname)
        end

        run_override_sequence = lambda do |seq_entries, states|
          seq_entries.each do |pol, idx|
            next unless pol.is_a?(Hash) && pol["type"] == "override" && pol["properties"].is_a?(Hash)

            pname = redact_secret_label(non_empty_str(pol["name"]) || "policies[#{idx}]")
            raw_sel = pol["properties"]["selector"]
            selected_names = if raw_sel.is_a?(Array) && !raw_sel.empty?
                               base_comp_names.select { |n| raw_sel.include?(n) }
                             else
                               base_comp_names
                             end
            safe_array(pol["properties"]["components"]).each do |oc|
              next unless oc.is_a?(Hash)

              oc_name = non_empty_str(oc["name"])
              if oc_name
                st_map = (states[oc_name] ||= {})
                scan_component_for_secrets(oc, target, "override(#{pname}) ", hits,
                                           scanned_argv_ids: scanned_argv_ids,
                                           comp_state: st_map,
                                           default_ctr: oc_name)
              else
                oc_type = non_empty_str(oc["type"])
                cands = oc_type ? selected_names.select { |n| base_comp_type_by_name[n] == oc_type } : selected_names
                if cands.empty?
                  scan_component_for_secrets(oc, target, "override(#{pname}) ", hits,
                                             scanned_argv_ids: scanned_argv_ids,
                                             comp_state: {},
                                             default_ctr: nil)
                else
                  seen_fps = Set.new
                  cands.each do |tb|
                    st_map = (states[tb] ||= {})
                    fp = st_map.map { |k, v| [k == tb ? :__primary__ : k, v[:cmd], v[:args]] }
                               .sort_by { |e| [e[0].is_a?(Symbol) ? 0 : 1, e[0].to_s] }
                    if seen_fps.add?(fp)
                      scan_component_for_secrets(oc, target, "override(#{pname}) ", hits,
                                                 scanned_argv_ids: scanned_argv_ids,
                                                 comp_state: st_map,
                                                 default_ctr: tb)
                    else
                      apply_component_cmd_state_only!(oc, st_map, default_ctr: tb)
                    end
                  end
                end
              end
            end
          end
        end

        all_pol_entries = safe_array(spec["policies"]).each_with_index.to_a
        run_override_sequence.call(all_pol_entries, clone_comp_cmd_states(base_comp_states))

        wf_steps = safe_dig(spec, "workflow", "steps")
        if wf_steps.is_a?(Array) && !all_pol_entries.empty?
          override_by_name = {}
          default_override_names = []
          all_pol_entries.each do |pol, idx|
            next unless pol.is_a?(Hash) && pol["type"] == "override"

            pn = non_empty_str(pol["name"])
            if pn
              override_by_name[pn] ||= [pol, idx]
              default_override_names << pn
            end
          end
          unless override_by_name.empty?
            raw_deploy_seqs = []
            collect_deploy_policy_sequences(wf_steps, raw_deploy_seqs)
            seen_seqs = Set.new([default_override_names])
            extra_runs = 0
            raw_deploy_seqs.each do |pnames|
              break if extra_runs >= 16

              ov_names = pnames.select { |pn| override_by_name.key?(pn) }
              next if ov_names.empty? || !seen_seqs.add?(ov_names)

              extra_runs += 1
              seq = ov_names.map { |pn| override_by_name[pn] }
              run_override_sequence.call(seq, clone_comp_cmd_states(base_comp_states))
            end
          end
        end

        scan_arbitrary_tree(spec, target, "spec", hits, skip_dotenv_obj_ids: scanned_argv_ids)
      end
      extra_app = r.reject { |k, _| %w[apiVersion kind metadata spec].include?(k) }
      scan_arbitrary_tree(extra_app, target, "", hits) unless extra_app.empty?
    else
      rest = r.reject { |k, _| %w[apiVersion kind metadata].include?(k) }
      scan_arbitrary_tree(rest, target, "", hits) unless rest.empty?
    end
  end
  $gateway_secret_refs.each do |sn|
    sr = (secret_value_rules(sn) + dotenv_secret_rules(sn)).uniq
    hits << ["gateway", "secretName（伏字）", sr] unless sr.empty?
  end
  $gateway_existing_services.each do |svc_name, _|
    sr = (secret_value_rules(svc_name) + dotenv_secret_rules(svc_name)).uniq
    hits << ["gateway", "existingServiceName（伏字）", sr] unless sr.empty?
  end
  hits.uniq
end
