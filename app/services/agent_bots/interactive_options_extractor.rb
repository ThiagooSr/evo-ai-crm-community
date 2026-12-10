# frozen_string_literal: true

# Extracts interactive quick-reply buttons / list options from an AI agent reply.
#
# Supported syntax (case-insensitive, accented or unaccented):
#
#   Qual tipo de pedido você deseja fazer?
#
#   [OPCOES]
#   - Consumo inteligente
#   - Ativação
#   [/OPCOES]
#
# Optional description per row (useful for interactive lists with 4-10 items):
#
#   [BOTOES]
#   - SEDEX - R$ 51,61 | Entrega em até 6 dias úteis
#   - PAC - R$ 28,90 | Entrega em até 12 dias úteis
#   [/BOTOES]
#
# Returns: { text: <clean text without block>, items: [{ title:, value:, (description:) }] }
class AgentBots::InteractiveOptionsExtractor
  BLOCK_REGEX = /\[(?:OP[CÇ][OÕ]ES|BOT[OÕ]ES)\](.*?)\[\/(?:OP[CÇ][OÕ]ES|BOT[OÕ]ES)\]/im
  MAX_ITEMS = 10
  MAX_VALUE_LENGTH = 100

  def self.call(content)
    new(content).call
  end

  def initialize(content)
    @content = content.to_s
  end

  def call
    match = @content.match(BLOCK_REGEX)
    return { text: @content, items: [] } unless match

    raw_block = match[1].to_s
    clean_text = strip_blocks(@content)
    items = parse_items(raw_block)

    # Meta Cloud API requires non-empty body text for interactive messages.
    if clean_text.blank? && items.any?
      fallback_text = items.each_with_index.map do |item, idx|
        line = "#{idx + 1}. #{item[:title]}"
        line = "#{line} — #{item[:description]}" if item[:description].present?
        line
      end.join("\n")
      return { text: fallback_text, items: [] }
    end

    { text: clean_text, items: items }
  end

  private

  def strip_blocks(text)
    text.gsub(BLOCK_REGEX, '')
        .gsub(/[ \t]+\n/, "\n")
        .gsub(/\n{3,}/, "\n\n")
        .strip
  end

  def parse_items(raw_block)
    used_values = {}
    items = []

    raw_block.each_line do |line|
      break if items.length >= MAX_ITEMS

      cleaned = line.to_s.strip.sub(/\A(?:[-*•]+|\d+[.)])\s*/, '').strip
      next if cleaned.blank?

      raw_title, raw_desc = cleaned.split('|', 2)
      title = raw_title.to_s.strip
      next if title.blank?

      value = build_unique_value(title, items.length + 1, used_values)
      item = { title: title, value: value }

      desc = raw_desc.to_s.strip
      item[:description] = desc if desc.present?

      items << item
    end

    items
  end

  def build_unique_value(title, index, used_values)
    slug = title.unicode_normalize(:nfkd)
                .encode('ASCII', invalid: :replace, undef: :replace, replace: '')
                .downcase
                .gsub(/[^a-z0-9]+/, '_')
                .gsub(/\A_+|_+\z/, '')
    base = slug.present? ? slug[0, MAX_VALUE_LENGTH] : "opt_#{index}"
    candidate = base
    suffix = 2

    while used_values.key?(candidate)
      tag = "_#{suffix}"
      candidate = "#{base[0, MAX_VALUE_LENGTH - tag.length]}#{tag}"
      suffix += 1
    end

    used_values[candidate] = true
    candidate
  end
end
