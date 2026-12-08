# frozen_string_literal: true

# 安全な YAML ローダ（エイリアス爆弾・重複キー・不正タグ・深さ/ノード数上限防御）と
# Prettier 3.10.1 互換の YAML レンダラ。
# promote.rb と update_apps_kustomization.rb の両方から共有する。
require "yaml"
require "json"
require "date"

MAX_YAML_FLOW_PREGUARD = 512
MAX_YAML_TAG_DIRECTIVES = 32

def yaml_redact_label(val)
  respond_to?(:redact_secret_label, true) ? redact_secret_label(val) : val.to_s
end

def yaml_redact_inspect(val)
  respond_to?(:redact_inspect, true) ? redact_inspect(val) : val.inspect
end

def normalize_utf8(str)
  if str.encoding == Encoding::UTF_8
    str.valid_encoding? ? str : str.scrub
  elsif str.encoding == Encoding::ASCII_8BIT
    u = String.new(str, encoding: Encoding::UTF_8)
    u.valid_encoding? ? u : str.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
  else
    str.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
  end
end

# libyaml (Psych::Parser) は (1) flow_level が深い入力で yaml_parser_stale_simple_keys が O(N^2)、
# (2) 多数の一意な %TAG ディレクティブで yaml_parser_append_tag_directive が O(K^2) となる。
# ただし libyaml のトークン先読みは simple_key の 1024 文字・同一行上限で厳密に打ち切られるため、
# %TAG 件数の O(N) 事前検査＋Psych::Parser 直結の BoundedYamlTreeBuilder（深さ・ノード数・
# 文書数・flow_depth>8 の累積作業量をイベント単位で即時遮断）により、libyaml 自身と完全に同一の
# 字句・構文解釈でパーサ差分ゼロかつ誤検知ゼロの DoS 対策を実現する。
class YamlStreamLimitError < StandardError; end
class YamlNestingDepthError < YamlStreamLimitError; end
class YamlNodeLimitError < YamlStreamLimitError; end
class YamlDirectiveLimitError < YamlStreamLimitError; end

def exceeds_yaml_tag_directive_limit?(text, max_tags = MAX_YAML_TAG_DIRECTIVES)
  return false unless text.is_a?(String)
  return false unless text.b.include?("%TAG")

  norm = text.encoding == Encoding::UTF_8 && text.valid_encoding? ? text : normalize_utf8(text)
  if norm.include?("\r") || norm.include?("\u0085") || norm.include?("\u2028") || norm.include?("\u2029")
    norm = norm.gsub(/\r\n?|\u0085|\u2028|\u2029/, "\n")
  end
  b = norm.b
  count = 0
  pos = 0
  len = b.bytesize
  while pos < len
    line_end = b.index("\n", pos) || len
    p = pos
    while p + 2 < line_end &&
          b.getbyte(p) == 0xEF &&
          b.getbyte(p + 1) == 0xBB &&
          b.getbyte(p + 2) == 0xBF
      p += 3
    end
    if p + 4 < line_end &&
       b.getbyte(p) == 37 && b.getbyte(p + 1) == 84 && b.getbyte(p + 2) == 65 && b.getbyte(p + 3) == 71 &&
       ((sep = b.getbyte(p + 4)) == 32 || sep == 9)
      count += 1
      return true if count > max_tags
    end
    pos = line_end + 1
  end
  false
end

class BoundedYamlTreeBuilder < Psych::TreeBuilder
  def initialize(max_depth:, max_flow_depth: max_depth, max_nodes:, max_docs:, max_flow_work:)
    super()
    @max_depth = max_depth
    @max_flow_depth = max_flow_depth
    @max_nodes = max_nodes
    @max_docs = max_docs
    @max_flow_work = max_flow_work
    @depth = 0
    @flow_depth = 0
    @nodes = 0
    @docs = 0
    @flow_work = 0
    @flow_stack = []
    @doc_has_root = false
  end

  def start_document(version, tag_directives, implicit)
    @docs += 1
    raise YamlNodeLimitError, "YAML document count limit exceeded" if @docs > @max_docs

    @doc_has_root = false
    super
  end

  def end_document(implicit_end = !streaming?)
    unless @doc_has_root
      @nodes += 1
      raise YamlNodeLimitError, "YAML node limit exceeded" if @nodes > @max_nodes
    end
    super
  end

  def start_mapping(anchor, tag, implicit, style)
    @depth += 1
    raise YamlNestingDepthError, "YAML nesting depth limit exceeded" if @depth > @max_depth

    is_flow = (style == Psych::Nodes::Mapping::FLOW)
    @flow_stack.push(is_flow)
    if is_flow
      @flow_depth += 1
      raise YamlNestingDepthError, "YAML flow depth limit exceeded" if @flow_depth > @max_flow_depth
    end
    charge_node!
    super
  end

  def end_mapping
    @depth -= 1
    @flow_depth -= 1 if @flow_stack.pop
    charge_flow_work!
    super
  end

  def start_sequence(anchor, tag, implicit, style)
    @depth += 1
    raise YamlNestingDepthError, "YAML nesting depth limit exceeded" if @depth > @max_depth

    is_flow = (style == Psych::Nodes::Sequence::FLOW)
    @flow_stack.push(is_flow)
    if is_flow
      @flow_depth += 1
      raise YamlNestingDepthError, "YAML flow depth limit exceeded" if @flow_depth > @max_flow_depth
    end
    charge_node!
    super
  end

  def end_sequence
    @depth -= 1
    @flow_depth -= 1 if @flow_stack.pop
    charge_flow_work!
    super
  end

  def scalar(value, anchor, tag, plain, quoted, style)
    charge_node!
    super
  end

  def alias(anchor)
    charge_node!
    super
  end

  private

  def charge_node!
    @doc_has_root = true
    @nodes += 1
    raise YamlNodeLimitError, "YAML node limit exceeded" if @nodes > @max_nodes

    charge_flow_work!
  end

  def charge_flow_work!
    return unless @flow_depth > 8

    @flow_work += @flow_depth
    raise YamlNestingDepthError, "YAML flow work limit exceeded" if @flow_work > @max_flow_work
  end
end

class YamlFlowDepthProbe < Psych::Handler
  def initialize(max_flow_depth:, max_flow_work: 1_000_000)
    super()
    @max_flow_depth = max_flow_depth
    @max_flow_work = max_flow_work
    @flow_depth = 0
    @flow_work = 0
    @flow_stack = []
  end

  def start_mapping(_anchor, _tag, _implicit, style)
    is_flow = (style == Psych::Nodes::Mapping::FLOW)
    @flow_stack.push(is_flow)
    if is_flow
      @flow_depth += 1
      raise YamlNestingDepthError if @flow_depth > @max_flow_depth

      charge_flow_work!
    end
  end

  def end_mapping
    @flow_depth -= 1 if @flow_stack.pop
    charge_flow_work!
  end

  def start_sequence(_anchor, _tag, _implicit, style)
    is_flow = (style == Psych::Nodes::Sequence::FLOW)
    @flow_stack.push(is_flow)
    if is_flow
      @flow_depth += 1
      raise YamlNestingDepthError if @flow_depth > @max_flow_depth

      charge_flow_work!
    end
  end

  def end_sequence
    @flow_depth -= 1 if @flow_stack.pop
    charge_flow_work!
  end

  def scalar(_value, _anchor, _tag, _plain, _quoted, _style)
    charge_flow_work!
  end

  def alias(_anchor)
    charge_flow_work!
  end

  private

  def charge_flow_work!
    return unless @flow_depth > 8

    @flow_work += @flow_depth
    raise YamlNestingDepthError if @flow_work > @max_flow_work
  end
end

def parse_yaml_stream_bounded(text, max_depth: 65, max_flow_depth: max_depth, max_nodes: 200_000, max_docs: 10_000, max_flow_work: 1_000_000, max_tag_directives: MAX_YAML_TAG_DIRECTIVES)
  return Psych::Nodes::Stream.new unless text.is_a?(String)
  raise YamlDirectiveLimitError, "YAML %TAG directive limit exceeded" if exceeds_yaml_tag_directive_limit?(text, max_tag_directives)

  builder = BoundedYamlTreeBuilder.new(
    max_depth: max_depth,
    max_flow_depth: max_flow_depth,
    max_nodes: max_nodes,
    max_docs: max_docs,
    max_flow_work: max_flow_work
  )
  Psych::Parser.new(builder).parse(text)
  builder.root
end

def exceeds_yaml_flow_depth?(text, max_depth = MAX_YAML_FLOW_PREGUARD)
  return false unless text.is_a?(String)
  return false if text.b.count("{[") <= max_depth
  return true if exceeds_yaml_tag_directive_limit?(text, MAX_YAML_TAG_DIRECTIVES)

  norm = text.encoding == Encoding::UTF_8 && text.valid_encoding? ? text : normalize_utf8(text)
  probe = YamlFlowDepthProbe.new(max_flow_depth: max_depth)
  Psych::Parser.new(probe).parse(norm)
  false
rescue YamlNestingDepthError
  true
rescue Psych::Exception, StandardError, SystemStackError
  false
end

# ---------------------------------------------------------------------------
# YAML の出力（Prettier 3.10.1 の 2 スペース配列インデント・クォート規則に揃える）
# ---------------------------------------------------------------------------

YAML_BLOCK_FORBIDDEN_RE = /[\x00-\x09\x0B-\x1F\x7F\u0080-\u009F\u2028\u2029\uFEFF\uFFFE\uFFFF]/
YAML_INLINE_FORBIDDEN_RE = /[\x00-\x1F\x7F\u0080-\u009F\u2028\u2029\uFEFF\uFFFE\uFFFF]/
YAML_ESCAPE_RE = /[\x7F\u0080-\u009F\u2028\u2029\uFEFF\uFFFE\uFFFF]/

YAML_AMBIGUOUS_RE = /\A(?:y|n|yes|no|on|off|true|false|null|~|\.nan|[-+]?\.inf|
  [-+]?(?:0|[1-9][0-9_]*|0x[0-9a-fA-F_]+|0o?[0-7_]+|0b[01_]+|
  [0-9][0-9_]*\.[0-9_]*(?:[eE][-+]?[0-9]+)?|\.[0-9_]+(?:[eE][-+]?[0-9]+)?|[0-9_]+[eE][-+]?[0-9]+))\z/ix

YAML_PLAIN_FORBIDDEN_RE = /[:#\[\]{},&*!|>'"%@`]|\A(?:[-?=]|---|\.\.\.)|\A[[:space:]]|[[:space:]]\z/
YAML_ZERO_RANGES_B36 =
  "0:v,2n:w,gw:33,7n:6,7b:18,1,1:1,1:1,1,20:a,1c:k,g,2t:6,2:5,2:1,1:3,z,u:q,2j:a," \
  "1m:8,9,o:3,1:8,1:2,1:4,17:2,1n:8,16:n,1:v,1j,1,4:7,4,3:6,a:1,t,1m,4:3,8,k:1,q," \
  "2:1,1l,4:1,4:1,2:2,3,u:1,3,b:1,1l,4:4,1:1,4,k:1,m:5,1,1m,2,1:3,8,7:1,b:1,u,1p," \
  "c,1e,3,1j,1:2,5:2,1:3,7:1,b:1,t,1m,2,6,5:1,k:1,s:1,1l:1,4:3,8,k:1,t,20,7:2,1," \
  "2i,2:6,c:7,2q,2:8,b:6,21:1,r,1,1,1j:d,1:4,1:1,5:a,1:z,9,2u:3,1:5,1:1,2:1,p:1," \
  "4:2,g:3,d,2:1,6,f,jj:2,qa:2,t:1,u:1,u:1,1s:1,1:6,8,2:a,9,19:2,1,39:1,y,3a:2," \
  "4:1,9,6:2,63:1,2,1m,1:6,1,1,2:7,6:9,2,1c:19,2:b,k:3,1c,1:4,1,5,14:8,c:1,w:3," \
  "2:1,1:2,1k,1:1,3,1:2,1m:7,2:1,48:2,1:c,1:6,4,6,3:1,5i:1r,k0:w,2da:2,3x,2o:v," \
  "fe:3,2z:1,n9w:3,1:9,w:1,28:1,7k,3,4,p:1,5,47:1,q:h,d,12:7,p:a,1a:2,1c,2:3,2:1," \
  "13,1v:5,2:1,2:1,c,8,1b,1f,1:2,2:1,5:1,1,16:1,8,6m,2,4,fn4,kh:f,g:f,r1,6a,45:4," \
  "1ae:2,1:1,5:3,14:2,4,4l:1,fx:3,1t:4,8t:1,25:5,1y:a,1d:3,3f,1i:e,15,2:1,a:2," \
  "1d:3,2:1,7,1p:2,10:4,1:7,1q,c:1,1g:8,a:3,2,2n:2,2,1:1,6,2,4d,3:7,l:1,1l:1,3," \
  "11:6,3:4,1y:5,d,1,1,e:1,2d:7,2:2,1,n,2c:5,1,4:1,1:1,6m:3,6:1,1:1,r:1,2d:7,2," \
  "1:1,2y,1,2:5,1,2t,1,2:3,1:4,77:8,1:1,74:1,1,4,40:3,2:1,4,w:9,14:5,2:3,8,9:5," \
  "2:2,1a:c,1:1,5i,1:2,1,5l:6,1:5,1,2a:l,2:6,1:1,1:1,3e:5,3,1:1,1:6,1,20:1,3,1," \
  "9n:1,b:1,1g:4,5,1,n,44l,6:e,8ug:b,3:2,1xc:4,1n:6,t4,1r:3,29,f5k:1,3mp:19,2:m," \
  "f4:2,h:7,2:6,u:3,44:2,1iz:1i,4:1d,8,e,m:4,1:e,11s:6,1:g,2:6,1:1,1:4,2s,4g:6," \
  "af,1p:3,e4:3,72:1,6r,2,7:1,5,d6:6,31:6,gzhx:6n"

YAML_WIDE_RANGES_B36 =
  "3cw:2n,3i2:1,d:1,5a:3,3,2,eh:1,l:1,7,i:7,g:b,17,a:5,3,d,8:1,h:1,5:1,8,5,l,7:1," \
  "1,3:1,2,7,4:3,q,z,1,4:2,1,1p:2,o,e,nv:1,1f,4,mi:p,1:2g,c:5x,q:1l,4:g,2:2d,4:2s," \
  "5:16,1:2l,1:2d,9:1b,1:13,8:mkc,3:1i,wp:s,hv:8mb,6l8:e7,ls:9,m:y,1:i,1:3,45:2n," \
  "3j:6,m49:3,c:6,9:5p6,10:x,2n:36,d:pd,e:1e,5y5:3,1:6,1:1,1:88,9,t:2,2,e:4,7:az," \
  "6bo:2e,9:m,5n1,5m,5a,2:9,j,29:2,d:17,4:8,7:1,e:5,4a:w,c:8,1:1x,1:l,c:18,2:4," \
  "c:g,3,3:1y,1,1:56,2:1q,d:3,1:n,c:1,4,l,4:1,d,2e:2c,1c:1x,6,3:2,2:4,2:3,b:1," \
  "7:8,65,5:b,4,7v:1a,1:9,1:54,34:c,3:1y,1,3:h,1:c,3:b,zp:1ekd,2:1ekd"

YAML_CP_WIDTH_TABLE = begin
  tbl = "\x01".b * 0x110000
  [[YAML_ZERO_RANGES_B36, "\x00".b], [YAML_WIDE_RANGES_B36, "\x02".b]].each do |spec, byte|
    pos = 0
    spec.split(",").each do |tok|
      g_s, l_s = tok.split(":")
      s = pos + g_s.to_i(36)
      len = l_s ? l_s.to_i(36) + 1 : 1
      tbl[s, len] = byte * len
      pos = s + len
    end
  end
  tbl.freeze
end

YAML_EMOJI_SEQ_RE = begin
  st = "[\\u{1F3FB}-\\u{1F3FF}]"
  gen = "\\u200D[\\u2640\\u2642]\\uFE0F?"
  prof = "[\\u2695\\u2696\\u2708]\\uFE0F?|" \
         "[\\u{1F33E}\\u{1F373}\\u{1F37C}\\u{1F393}\\u{1F3A4}\\u{1F3A8}\\u{1F3EB}\\u{1F3ED}" \
         "\\u{1F4BB}\\u{1F4BC}\\u{1F527}\\u{1F52C}\\u{1F680}\\u{1F692}\\u{1F9B0}-\\u{1F9B3}]|" \
         "[\\u{1F9AF}\\u{1F9BC}\\u{1F9BD}](?:\\u200D\\u27A1\\uFE0F?)?"
  kids = "\\u{1F466}(?:\\u200D\\u{1F466})?|\\u{1F467}(?:\\u200D[\\u{1F466}\\u{1F467}])?"
  c1 = "[\\u00A9\\u00AE\\u203C\\u2049\\u2122\\u2139\\u2194-\\u2199\\u21A9\\u21AA\\u2328\\u23CF" \
       "\\u23ED-\\u23EF\\u23F1\\u23F2\\u23F8-\\u23FA\\u24C2\\u25AA\\u25AB\\u25B6\\u25C0\\u25FB" \
       "\\u25FC\\u2600-\\u2604\\u260E\\u2611\\u2618\\u2620\\u2622\\u2623\\u2626\\u262A\\u262E" \
       "\\u262F\\u2638-\\u263A\\u2640\\u2642\\u265F\\u2660\\u2663\\u2665\\u2666\\u2668\\u267B" \
       "\\u267E\\u2692\\u2694-\\u2697\\u2699\\u269B\\u269C\\u26A0\\u26A7\\u26B0\\u26B1\\u26C8" \
       "\\u26CF\\u26D1\\u26E9\\u26F0\\u26F1\\u26F4\\u26F7\\u26F8\\u2702\\u2708\\u2709\\u270F" \
       "\\u2712\\u2714\\u2716\\u271D\\u2721\\u2733\\u2734\\u2744\\u2747\\u2763\\u27A1\\u2934" \
       "\\u2935\\u2B05-\\u2B07\\u{1F170}\\u{1F171}\\u{1F17E}\\u{1F17F}\\u{1F321}\\u{1F324}-\\u{1F32C}" \
       "\\u{1F336}\\u{1F37D}\\u{1F396}\\u{1F397}\\u{1F399}-\\u{1F39B}\\u{1F39E}\\u{1F39F}\\u{1F3CD}" \
       "\\u{1F3CE}\\u{1F3D4}-\\u{1F3DF}\\u{1F3F5}\\u{1F3F7}\\u{1F43F}\\u{1F4FD}\\u{1F549}\\u{1F54A}" \
       "\\u{1F56F}\\u{1F570}\\u{1F573}\\u{1F576}-\\u{1F579}\\u{1F587}\\u{1F58A}-\\u{1F58D}\\u{1F5A5}" \
       "\\u{1F5A8}\\u{1F5B1}\\u{1F5B2}\\u{1F5BC}\\u{1F5C2}-\\u{1F5C4}\\u{1F5D1}-\\u{1F5D3}" \
       "\\u{1F5DC}-\\u{1F5DE}\\u{1F5E1}\\u{1F5E3}\\u{1F5E8}\\u{1F5EF}\\u{1F5F3}\\u{1F5FA}\\u{1F6CB}" \
       "\\u{1F6CD}-\\u{1F6CF}\\u{1F6E0}-\\u{1F6E5}\\u{1F6E9}\\u{1F6F0}\\u{1F6F3}]"
  c2 = "[\\u261D\\u270A-\\u270D\\u{1F385}\\u{1F3C2}\\u{1F3C7}\\u{1F442}\\u{1F443}\\u{1F446}-\\u{1F450}" \
       "\\u{1F466}\\u{1F467}\\u{1F46B}-\\u{1F46D}\\u{1F472}\\u{1F474}-\\u{1F476}\\u{1F478}\\u{1F47C}" \
       "\\u{1F483}\\u{1F485}\\u{1F48F}\\u{1F491}\\u{1F4AA}\\u{1F574}\\u{1F57A}\\u{1F590}\\u{1F595}" \
       "\\u{1F596}\\u{1F64C}\\u{1F64F}\\u{1F6C0}\\u{1F6CC}\\u{1F90C}\\u{1F90F}\\u{1F918}-\\u{1F91F}" \
       "\\u{1F930}-\\u{1F934}\\u{1F936}\\u{1F977}\\u{1F9B5}\\u{1F9B6}\\u{1F9BB}\\u{1F9D2}\\u{1F9D3}" \
       "\\u{1F9D5}\\u{1FAC3}-\\u{1FAC5}\\u{1FAF0}\\u{1FAF2}-\\u{1FAFA}]"
  c6 = "[\\u{1F3C4}\\u{1F3CA}\\u{1F46E}-\\u{1F471}\\u{1F473}\\u{1F477}\\u{1F481}\\u{1F482}\\u{1F486}" \
       "\\u{1F487}\\u{1F645}-\\u{1F647}\\u{1F64B}\\u{1F64D}\\u{1F64E}\\u{1F6A3}\\u{1F6B4}\\u{1F6B5}" \
       "\\u{1F926}\\u{1F935}\\u{1F937}-\\u{1F939}\\u{1F93C}-\\u{1F93E}\\u{1F9B8}\\u{1F9B9}\\u{1F9CD}" \
       "\\u{1F9CF}\\u{1F9D4}\\u{1F9D6}-\\u{1F9DD}]"
  dir = "\\u200D(?:[\\u2640\\u2642]\\uFE0F?(?:\\u200D\\u27A1\\uFE0F?)?|\\u27A1\\uFE0F?)"
  Regexp.new(
    "[\\x23*0-9]\\uFE0F?\\u20E3|#{c1}\\uFE0F|#{c2}#{st}|" \
    "\\u26D3(?:\\uFE0F(?:\\u200D\\u{1F4A5})?|\\u200D\\u{1F4A5})|" \
    "[\\u26F9\\u{1F3CB}\\u{1F3CC}\\u{1F575}](?:#{st}(?:#{gen})?|\\uFE0F?#{gen})|" \
    "\\u2764(?:\\uFE0F(?:\\u200D[\\u{1F525}\\u{1FA79}])?|\\u200D[\\u{1F525}\\u{1FA79}])|" \
    "#{c6}(?:#{st}(?:#{gen})?|#{gen})|\\u{1F344}\\u200D\\u{1F7EB}|\\u{1F34B}\\u200D\\u{1F7E9}|" \
    "[\\u{1F3C3}\\u{1F6B6}\\u{1F9CE}](?:#{st}(?:#{dir})?|#{dir})|" \
    "\\u{1F3F3}(?:\\uFE0F(?:\\u200D(?:\\u26A7\\uFE0F?|\\u{1F308}))?|\\u200D(?:\\u26A7\\uFE0F?|\\u{1F308}))|" \
    "\\u{1F3F4}(?:\\u200D\\u2620\\uFE0F?|\\u{E0067}\\u{E0062}(?:\\u{E0065}\\u{E006E}\\u{E0067}|" \
    "\\u{E0073}\\u{E0063}\\u{E0074}|\\u{E0077}\\u{E006C}\\u{E0073})\\u{E007F})|" \
    "\\u{1F408}\\u200D\\u2B1B|\\u{1F415}\\u200D\\u{1F9BA}|\\u{1F426}\\u200D[\\u2B1B\\u{1F525}]|" \
    "\\u{1F43B}\\u200D\\u2744\\uFE0F?|\\u{1F441}(?:\\uFE0F(?:\\u200D\\u{1F5E8}\\uFE0F?)?|\\u200D\\u{1F5E8}\\uFE0F?)|" \
    "\\u{1F468}(?:\\u200D(?:#{prof}|\\u2764\\uFE0F?\\u200D(?:\\u{1F48B}\\u200D)?\\u{1F468}|" \
    "[\\u{1F468}\\u{1F469}]\\u200D(?:#{kids})|#{kids})|(#{st})(?:\\u200D(?:#{prof}|" \
    "\\u2764\\uFE0F?\\u200D(?:\\u{1F48B}\\u200D)?\\u{1F468}#{st}|" \
    "[\\u{1F430}\\u{1F91D}\\u{1FAEF}]\\u200D\\u{1F468}(?!\\1)#{st}))?)|" \
    "\\u{1F469}(?:\\u200D(?:#{prof}|\\u2764\\uFE0F?\\u200D(?:\\u{1F48B}\\u200D)?[\\u{1F468}\\u{1F469}]|" \
    "\\u{1F469}\\u200D(?:#{kids})|#{kids})|(#{st})(?:\\u200D(?:#{prof}|" \
    "\\u2764\\uFE0F?\\u200D(?:\\u{1F48B}\\u200D)?[\\u{1F468}\\u{1F469}]#{st}|" \
    "\\u{1F91D}\\u200D[\\u{1F468}\\u{1F469}](?!\\2)#{st}|" \
    "[\\u{1F430}\\u{1FAEF}]\\u200D\\u{1F469}(?!\\2)#{st}))?)|" \
    "\\u{1F62E}\\u200D\\u{1F4A8}|\\u{1F635}\\u200D\\u{1F4AB}|\\u{1F636}\\u200D\\u{1F32B}\\uFE0F?|" \
    "\\u{1F642}\\u200D[\\u2194\\u2195]\\uFE0F?|[\\u{1F9DE}\\u{1F9DF}]#{gen}|" \
    "\\u{1F9D1}(?:\\u200D(?:#{prof}|[\\u{1F384}\\u{1FA70}]|\\u{1F91D}\\u200D\\u{1F9D1}|" \
    "\\u{1F9D1}\\u200D\\u{1F9D2}(?:\\u200D\\u{1F9D2})?|\\u{1F9D2}(?:\\u200D\\u{1F9D2})?)|" \
    "(#{st})(?:\\u200D(?:#{prof}|[\\u{1F384}\\u{1FA70}]|\\u{1F91D}\\u200D\\u{1F9D1}#{st}|" \
    "(?:\\u2764\\uFE0F?\\u200D(?:\\u{1F48B}\\u200D)?|[\\u{1F430}\\u{1FAEF}]\\u200D)\\u{1F9D1}(?!\\3)#{st}))?)|" \
    "\\u{1FAF1}(#{st})(?:\\u200D\\u{1FAF2}(?!\\4)#{st})?"
  )
end

def yaml_display_width(str)
  str = normalize_utf8(str) unless str.encoding == Encoding::UTF_8 && str.valid_encoding?
  return str.length if str.match?(/\A[\x20-\x7F]*\z/)

  w = 0
  rem = str.gsub(YAML_EMOJI_SEQ_RE) do
    w += 2
    ""
  end
  rem.each_codepoint { |cp| w += YAML_CP_WIDTH_TABLE.getbyte(cp) }
  w
end

def yaml_double_quote(str)
  JSON.dump(str).gsub(YAML_ESCAPE_RE) { |ch| format("\\u%04x", ch.ord) }
end

def yaml_quoted_str(str)
  if str.include?("\"") && !str.match?(YAML_INLINE_FORBIDDEN_RE) && !str.include?("\\")
    "'#{str.gsub("'", "''")}'"
  else
    yaml_double_quote(str)
  end
end

def yaml_scalar_key_id(val)
  case val
  when Integer, TrueClass, FalseClass, NilClass
    [val.class, val]
  when Date
    abort "YAML に非対応のスカラ型が含まれています: #{val.class}" if defined?(DateTime) && val.is_a?(DateTime)
    abort "YAML の日付年が範囲外です: #{val.year}" unless (0..9999).cover?(val.year)
    [Date, format("%04d-%02d-%02d", val.year, val.month, val.day)]
  when Float
    val.nan? ? [:float_nan] : [Float, val == 0.0 ? 0.0 : val]
  when Time
    u = val.getutc
    unless (-9999..9999).cover?(u.year) || ((-9999..9999).cover?(val.year) && (val.utc_offset % 60).zero?)
      abort "YAML のタイムスタンプ年が範囲外です: #{val.year}"
    end
    [Time, u.tv_sec, u.subsec.to_r]
  when String
    [String, normalize_utf8(val)]
  when Symbol
    [Symbol, normalize_utf8(val.to_s)]
  else
    abort "YAML に非対応のスカラ型が含まれています: #{val.class}"
  end
end

def format_yaml_time(val)
  u = val.getutc
  if (-9999..9999).cover?(u.year)
    t = u
    tz = "Z"
  elsif (-9999..9999).cover?(val.year) && (val.utc_offset % 60).zero?
    t = val
    tz = val.utc_offset.zero? ? "Z" : val.strftime("%:z")
  else
    abort "YAML のタイムスタンプ年が範囲外です: #{val.year}"
  end
  yr = t.year < 0 ? format("-%04d", -t.year) : format("%04d", t.year)
  base_ts = "#{yr}#{t.strftime('-%m-%dT%H:%M:%S')}"
  sub = t.subsec
  return "#{base_ts}#{tz}" if sub.zero?

  r = sub.to_r
  den = r.denominator
  abort "YAML のタイムスタンプ精度が上限を超えています" if den.bit_length > 4096
  a = 0
  while den.even?
    den >>= 1
    a += 1
  end
  b = 0
  while (den % 5).zero?
    den /= 5
    b += 1
  end
  frac = if den == 1
           k = a > b ? a : b
           abort "YAML のタイムスタンプ精度が上限を超えています" if k > 1000
           digits = (r.numerator * (5**[a - b, 0].max) * (2**[b - a, 0].max)).to_s.rjust(k, "0").sub(/(?<!0)0+\z/, "")
           ".#{digits}"
         else
           format(".%09d", t.nsec).sub(/(?<!0)\.?0+\z/, "")
         end
  "#{base_ts}#{frac}#{tz}"
end

def yaml_scalar(val, indent = 0, allow_block: true)
  case val
  when Integer, TrueClass, FalseClass then val.to_s
  when Float
    if val.nan?
      ".nan"
    elsif val.infinite? == 1
      ".inf"
    elsif val.infinite? == -1
      "-.inf"
    else
      val.to_s
    end
  when NilClass then "null"
  when Date
    abort "YAML に非対応のスカラ型が含まれています: #{val.class}" if defined?(DateTime) && val.is_a?(DateTime)
    abort "YAML の日付年が範囲外です: #{val.year}" unless (0..9999).cover?(val.year)
    format("%04d-%02d-%02d", val.year, val.month, val.day)
  when Time
    format_yaml_time(val)
  when Symbol
    s = normalize_utf8(val.to_s)
    !s.empty? && s.match?(/\A[A-Za-z0-9._\/-]+\z/) ? ":#{s}" : "!ruby/symbol #{yaml_quoted_str(s)}"
  when String
    val = normalize_utf8(val)
    if allow_block &&
       val.include?("\n") &&
       val.end_with?("\n") &&
       !val.end_with?("\n\n") &&
       !val.start_with?(" ", "\n") &&
       !val.match?(YAML_BLOCK_FORBIDDEN_RE) &&
       val.lines.none? { |l| l.chomp("\n").end_with?(" ") }
      pad = " " * (indent + 2)
      "|\n#{val.lines.map { |l| l == "\n" ? "\n" : "#{pad}#{l}" }.join.chomp}"
    elsif !val.empty? &&
          !val.match?(YAML_INLINE_FORBIDDEN_RE) &&
          !val.match?(YAML_AMBIGUOUS_RE) &&
          !val.match?(YAML_PLAIN_FORBIDDEN_RE) &&
          Psych.parse_stream({ "k" => val }.to_yaml(line_width: -1)).children[0].children[0].children[1].style == Psych::Nodes::Scalar::PLAIN
      val
    else
      yaml_quoted_str(val)
    end
  else
    abort "YAML に非対応のスカラ型が含まれています: #{val.class}"
  end
end

def render_yaml(obj, indent = 0)
  abort "YAML のネストが深すぎます" if indent >= 78
  pad = " " * indent
  case obj
  when Hash
    return "{}" if obj.empty?

    seen_out_id = {}
    seen_out_ks = {}
    obj.map do |k, v|
      abort "YAML に複合マッピングキーが含まれています: #{k.class}" if k.is_a?(Hash) || k.is_a?(Array)
      out_kid = yaml_scalar_key_id(k)
      abort "YAML の出力マッピングキーが衝突しています: #{yaml_redact_inspect(k)}" if seen_out_id[out_kid]
      seen_out_id[out_kid] = true
      key_s = if k.is_a?(String)
                k_str = out_kid[1]
                k_str == "<<" && (v.is_a?(Hash) || v.is_a?(Array)) ? '!!str "<<"' : yaml_scalar(k_str, indent, allow_block: false)
              else
                yaml_scalar(k, indent, allow_block: false)
              end
      abort "YAML の出力マッピングキーが衝突しています: #{yaml_redact_label(key_s)}" if seen_out_ks[key_s]
      seen_out_ks[key_s] = true
      abort "YAML のマッピングキーが 1024 文字（UTF-16 コード単位）を超えています" if key_s.encode(Encoding::UTF_16LE).bytesize > 2048
      key_w = indent + yaml_display_width(key_s)
      case v
      when Hash
        if v.empty?
          key_w + 4 <= 80 ? "#{pad}#{key_s}: {}" : "#{pad}#{key_s}:\n#{pad}  {}"
        else
          "#{pad}#{key_s}:\n#{render_yaml(v, indent + 2)}"
        end
      when Array
        if v.empty?
          key_w + 4 <= 80 ? "#{pad}#{key_s}: []" : "#{pad}#{key_s}:\n#{pad}  []"
        else
          "#{pad}#{key_s}:\n#{render_yaml(v, indent + 2)}"
        end
      else
        "#{pad}#{key_s}: #{yaml_scalar(v, indent, allow_block: key_w + 3 <= 80)}"
      end
    end.join("\n")
  when Array
    return "[]" if obj.empty?

    obj.map do |item|
      case item
      when Hash, Array
        if item.empty?
          "#{pad}- #{item.is_a?(Hash) ? '{}' : '[]'}"
        else
          lines = render_yaml(item, indent + 2).split("\n", -1)
          first = lines.shift.sub(/\A {#{indent + 2}}/, "#{pad}- ")
          ([first] + lines).join("\n")
        end
      else
        "#{pad}- #{yaml_scalar(item, indent, allow_block: indent + 3 <= 80)}"
      end
    end.join("\n")
  else
    "#{pad}#{yaml_scalar(obj, indent, allow_block: indent + 1 <= 80)}"
  end
end

def yaml_doc(hash)
  "#{render_yaml(hash)}\n"
end

# ---------------------------------------------------------------------------
# 安全な YAML ローダ（エイリアス爆弾・重複キー・不正タグ防御）
# ---------------------------------------------------------------------------

def resolve_yaml_scalar_node(s_node)
  return s_node.value if (s_node.quoted && s_node.tag.nil?) || s_node.tag == "tag:yaml.org,2002:str"

  if s_node.tag.nil? &&
     !s_node.value.empty? &&
     s_node.value.match?(/\A[A-Za-z_][A-Za-z0-9_\/.-]*\z/) &&
     !s_node.value.match?(/\A(?:y|n|yes|no|on|off|true|false|null)\z/i)
    return s_node.value
  end

  sc = s_node.dup
  sc.anchor = nil
  d = Psych::Nodes::Document.new
  d.children << sc
  st = Psych::Nodes::Stream.new
  st.children << d
  YAML.safe_load(st.to_yaml, permitted_classes: [Time, Date, Symbol])
end

YAML_SCALAR_INVALID = Object.new.freeze

def resolve_yaml_scalar_node_safe(s_node)
  resolve_yaml_scalar_node(s_node)
rescue ArgumentError, TypeError, RangeError, Psych::Exception
  YAML_SCALAR_INVALID
end

def validate_yaml_scalar_node(s_node)
  case s_node.tag
  when nil, "!", "tag:yaml.org,2002:str", "!ruby/symbol", "!ruby/sym"
    true
  when "tag:yaml.org,2002:binary"
    begin
      s_node.value.gsub(/\s+/, "").unpack1("m0")
    rescue ArgumentError
      abort "YAML に不正な !!binary 値が含まれています"
    end
    true
  when "tag:yaml.org,2002:int"
    v = resolve_yaml_scalar_node_safe(s_node)
    abort "YAML に不正な !!int 値が含まれています: #{yaml_redact_inspect(s_node.value)}" unless v.is_a?(Integer)
  when "tag:yaml.org,2002:float"
    v = resolve_yaml_scalar_node_safe(s_node)
    abort "YAML に不正な !!float 値が含まれています: #{yaml_redact_inspect(s_node.value)}" unless v.is_a?(Float)
  when "tag:yaml.org,2002:bool"
    v = resolve_yaml_scalar_node_safe(s_node)
    abort "YAML に不正な !!bool 値が含まれています: #{yaml_redact_inspect(s_node.value)}" unless v == true || v == false
  when "tag:yaml.org,2002:null"
    v = resolve_yaml_scalar_node_safe(s_node)
    abort "YAML に不正な !!null 値が含まれています: #{yaml_redact_inspect(s_node.value)}" unless v.nil?
  when "tag:yaml.org,2002:timestamp"
    v = resolve_yaml_scalar_node_safe(s_node)
    abort "YAML に不正な !!timestamp 値が含まれています: #{yaml_redact_inspect(s_node.value)}" unless v.is_a?(Time) || v.is_a?(Date)
  when "tag:yaml.org,2002:merge"
    abort "YAML に不正な !!merge 値が含まれています: #{yaml_redact_inspect(s_node.value)}" unless s_node.value == "<<"
  when "tag:yaml.org,2002:value"
    abort "YAML に不正な !!value 値が含まれています: #{yaml_redact_inspect(s_node.value)}" unless s_node.value == "="
  else
    abort "YAML に非対応のスカラタグが含まれています: #{yaml_redact_label(s_node.tag)}"
  end
end

def safe_load_yaml_docs(yaml_text)
  yaml_text = String.new(yaml_text, encoding: Encoding::UTF_8) if yaml_text.encoding == Encoding::ASCII_8BIT
  abort "YAML に不正な UTF-8 バイト列が含まれています" unless yaml_text.valid_encoding?
  stream_total_expanded = 0
  parsed_stream = begin
    parse_yaml_stream_bounded(
      yaml_text,
      max_depth: 65,
      max_flow_depth: 65,
      max_nodes: 200_000,
      max_docs: 10_000,
      max_flow_work: 1_000_000,
      max_tag_directives: MAX_YAML_TAG_DIRECTIVES
    )
  rescue YamlNestingDepthError
    abort "YAML のネストが深すぎます"
  rescue YamlNodeLimitError
    abort "YAML のノード展開数が上限を超えています"
  rescue YamlDirectiveLimitError
    abort "YAML のディレクティブ数が上限を超えています"
  end
  parsed_stream.children.map do |doc|
    if (doc_root = doc.root)
      anchors = {}
      active_nodes = {}
      subtree_weight = {}
      mapping_keys = {}
      seq_targets = {}
      total_expanded = 0

      unwrap_node = lambda do |n|
        cur = n
        seen_al = {}
        while cur.is_a?(Psych::Nodes::Alias)
          al = cur.anchor
          abort "YAML に循環参照エイリアスが含まれています: *#{yaml_redact_label(al)}" if seen_al[al]
          seen_al[al] = true
          cur = anchors[al]
          abort "YAML に未定義のエイリアスが含まれています: *#{yaml_redact_label(al)}" unless cur
          abort "YAML に循環参照エイリアスが含まれています: *#{yaml_redact_label(al)}" if active_nodes[cur.object_id]
        end
        cur
      end

      visit_ast = lambda do |node, depth = 0|
        abort "YAML のネストが深すぎます" if depth > 64
        if node.is_a?(Psych::Nodes::Alias)
          target = unwrap_node.call(node)
          w = subtree_weight.fetch(target.object_id, 1)
          total_expanded += w
          stream_total_expanded += w
          abort "YAML のエイリアス展開数が上限を超えています" if total_expanded > 100_000 || stream_total_expanded > 200_000
          next w
        end

        anc = node.respond_to?(:anchor) ? node.anchor : nil
        anchors[anc] = node if anc && !anc.empty?
        active_nodes[node.object_id] = true

        w = 1
        if node.is_a?(Psych::Nodes::Mapping)
          abort "YAML に非対応のマッピングタグが含まれています: #{yaml_redact_label(node.tag)}" if node.tag && node.tag != "tag:yaml.org,2002:map"
          explicit_keys = {}
          merged_keys = {}
          seen_merge_dir = false
          node.children.each_slice(2) do |k_node, v_node|
            w += visit_ast.call(k_node, depth + 1)
            abort "YAML のノード展開数が上限を超えています" if w > 100_000
            k_target = unwrap_node.call(k_node)
            abort "YAML に複合マッピングキーが含まれています" if k_target.is_a?(Psych::Nodes::Mapping) || k_target.is_a?(Psych::Nodes::Sequence)
            k_val = resolve_yaml_scalar_node(k_target)
            kid = yaml_scalar_key_id(k_val)
            k_tag = k_node.is_a?(Psych::Nodes::Scalar) ? k_node.tag : nil

            w += visit_ast.call(v_node, depth + 1)
            abort "YAML のノード展開数が上限を超えています" if w > 100_000
            v_target = unwrap_node.call(v_node)

            merge_maps = if kid == [String, "<<"] && k_tag != "tag:yaml.org,2002:str"
                           if v_target.is_a?(Psych::Nodes::Mapping)
                             [v_target]
                           elsif v_node.is_a?(Psych::Nodes::Sequence)
                             elems = seq_targets[v_node.object_id]
                             elems if elems && elems.all? { |el| el.is_a?(Psych::Nodes::Mapping) }
                           end
                         end

            if merge_maps
              abort "YAML に重複したマージキー << が含まれています" if seen_merge_dir
              seen_merge_dir = true
              merge_maps.each do |mm|
                (mapping_keys[mm.object_id] || {}).each_key do |mk|
                  if explicit_keys.key?(mk) || merged_keys.key?(mk)
                    mk_display = case mk[0]
                                 when :float_nan then ".nan"
                                 when Symbol then mk[1].to_sym
                                 when Time then "Time(#{mk[1]})"
                                 else mk[1]
                                 end
                    abort "YAML のマージキー << によりキーが衝突しています: #{yaml_redact_inspect(mk_display)}"
                  end
                  merged_keys[mk] = true
                end
              end
            else
              abort "YAML に重複したマッピングキーが含まれています: #{yaml_redact_inspect(k_val)}" if explicit_keys.key?(kid)
              abort "YAML のマージキー << によりキーが衝突しています: #{yaml_redact_inspect(k_val)}" if merged_keys.key?(kid)
              explicit_keys[kid] = true
            end
          end
          mapping_keys[node.object_id] = explicit_keys.merge(merged_keys)
        elsif node.is_a?(Psych::Nodes::Sequence)
          abort "YAML に非対応のシーケンスタグが含まれています: #{yaml_redact_label(node.tag)}" if node.tag && node.tag != "tag:yaml.org,2002:seq"
          elems = []
          node.children.each do |ch|
            w += visit_ast.call(ch, depth + 1)
            abort "YAML のノード展開数が上限を超えています" if w > 100_000
            elems << unwrap_node.call(ch)
          end
          seq_targets[node.object_id] = elems
        elsif node.is_a?(Psych::Nodes::Scalar)
          validate_yaml_scalar_node(node)
        elsif node.respond_to?(:children) && node.children
          node.children.each do |ch|
            w += visit_ast.call(ch, depth + 1)
            abort "YAML のノード展開数が上限を超えています" if w > 100_000
          end
        end

        active_nodes.delete(node.object_id)
        subtree_weight[node.object_id] = w
        total_expanded += 1
        stream_total_expanded += 1
        abort "YAML のノード展開数が上限を超えています" if total_expanded > 100_000 || stream_total_expanded > 200_000
        w
      end

      visit_ast.call(doc_root)
    else
      stream_total_expanded += 1
      abort "YAML のノード展開数が上限を超えています" if stream_total_expanded > 200_000
    end
    stream = Psych::Nodes::Stream.new
    stream.children << doc
    deep_copy(YAML.safe_load(stream.to_yaml, permitted_classes: [Time, Date, Symbol], aliases: true))
  end
rescue Psych::SyntaxError => e
  abort "YAML の解析に失敗しました: #{yaml_redact_label(e.message)}"
rescue Psych::Exception, StandardError, SystemStackError => e
  abort "YAML の解析に失敗しました (#{e.class})"
end

def deep_copy(obj, depth = 0)
  abort "YAML のネストが深すぎます" if depth > 64
  case obj
  when Hash
    obj.each_with_object({}) { |(k, v), copy| copy[deep_copy(k, depth + 1)] = deep_copy(v, depth + 1) }
  when Array
    obj.map { |v| deep_copy(v, depth + 1) }
  when Time, String
    obj.dup
  else
    obj
  end
end
