# frozen_string_literal: true

# バックアップ用 Ruby スクリプト（targets.rb / clean-manifests.rb / watchdog.rb）の共通ヘルパー。

def safe_dig(obj, *keys)
  cur = obj
  keys.each do |k|
    return nil unless cur.is_a?(Hash)

    cur = cur[k]
  end
  cur
end

def safe_hash(val)
  val.is_a?(Hash) ? val : {}
end

def safe_array(val)
  val.is_a?(Array) ? val : []
end
