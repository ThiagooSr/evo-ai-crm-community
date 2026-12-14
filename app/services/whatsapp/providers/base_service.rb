#######################################
# To create a whatsapp provider
# - Inherit this as the base class.
# - Implement `send_message` method in your child class.
# - Implement `send_template_message` method in your child class.
# - Implement `sync_templates` method in your child class.
# - Implement `validate_provider_config` method in your child class.
# - Use Childclass.new(whatsapp_channel: channel).perform.
######################################

class Whatsapp::Providers::BaseService
  pattr_initialize [:whatsapp_channel!]

  # Reason of the last failed send, for the caller to persist on the message.
  attr_reader :last_delivery_error

  def send_message(_phone_number, _message)
    raise 'Overwrite this method in child class'
  end

  def send_template(_phone_number, _template_info)
    raise 'Overwrite this method in child class'
  end

  def sync_template
    raise 'Overwrite this method in child class'
  end

  def validate_provider_config
    raise 'Overwrite this method in child class'
  end

  # Meta Graph shape as the default; a non-JSON body (proxy 502) parses to a
  # String, which has no #dig — fall back to the raw body.
  def error_message(response)
    parsed = response.parsed_response
    return response.body.to_s.truncate(300).presence unless parsed.is_a?(Hash)

    error = parsed['error']
    error.is_a?(Hash) ? error['message'] : error.presence
  end

  def process_response(response)
    parsed_response = response.parsed_response
    if response.success? && parsed_response['error'].blank?
      parsed_response['messages'].first['id']
    else
      handle_error(response)
      nil
    end
  end

  def handle_error(response)
    Rails.logger.error response.body
    # Records only; SendOnWhatsappService owns the status marking.
    # https://developers.facebook.com/docs/whatsapp/cloud-api/support/error-codes/#sample-response
    @last_delivery_error = error_message(response)
  end

  # Meta WhatsApp Cloud API interactive message limits.
  INTERACTIVE_BODY_MAX_LENGTH = 1024
  INTERACTIVE_BUTTON_MAX_ITEMS = 3
  INTERACTIVE_BUTTON_TITLE_MAX_LENGTH = 20
  INTERACTIVE_BUTTON_ID_MAX_LENGTH = 256
  INTERACTIVE_LIST_MAX_ITEMS = 10
  INTERACTIVE_LIST_BUTTON_MAX_LENGTH = 20
  INTERACTIVE_LIST_SECTION_TITLE_MAX_LENGTH = 24
  INTERACTIVE_LIST_ROW_TITLE_MAX_LENGTH = 24
  INTERACTIVE_LIST_ROW_DESC_MAX_LENGTH = 72
  INTERACTIVE_LIST_ROW_ID_MAX_LENGTH = 200

  def sanitize_interactive_items(raw_items)
    Array(raw_items).filter_map do |item|
      next unless item.is_a?(Hash)

      title = (item['title'] || item[:title]).to_s.strip
      next if title.blank?

      value = (item['value'] || item[:value]).to_s.strip
      description = (item['description'] || item[:description]).to_s.strip

      entry = { 'title' => title, 'value' => value }
      entry['description'] = description if description.present?
      entry
    end
  end

  def extract_interactive_items(message)
    attrs = message.content_attributes
    raw = attrs.is_a?(Hash) ? (attrs['items'] || attrs[:items]) : nil
    sanitize_interactive_items(raw)
  end

  def interactive_payload_eligible?(message, items = nil)
    resolved_items = items || extract_interactive_items(message)
    body = interactive_body_text(message)
    resolved_items.any? && body.present? && body.length <= INTERACTIVE_BODY_MAX_LENGTH
  end

  def create_buttons(items)
    used_ids = {}
    items.first(INTERACTIVE_BUTTON_MAX_ITEMS).each_with_index.map do |item, idx|
      button_id = unique_interactive_id(item['value'], idx + 1, used_ids, INTERACTIVE_BUTTON_ID_MAX_LENGTH)
      button_title = item['title'].to_s.strip.truncate(INTERACTIVE_BUTTON_TITLE_MAX_LENGTH, omission: '…')
      { 'type' => 'reply', 'reply' => { 'id' => button_id, 'title' => button_title } }
    end
  end

  def create_rows(items)
    if items.length > INTERACTIVE_LIST_MAX_ITEMS
      Rails.logger.warn "[WhatsApp] Interactive list truncated from #{items.length} to #{INTERACTIVE_LIST_MAX_ITEMS} rows"
    end

    used_ids = {}
    items.first(INTERACTIVE_LIST_MAX_ITEMS).each_with_index.map do |item, idx|
      row_id = unique_interactive_id(item['value'], idx + 1, used_ids, INTERACTIVE_LIST_ROW_ID_MAX_LENGTH)
      raw_title = item['title'].to_s.strip
      raw_desc = item['description'].to_s.strip
      resolved_title, resolved_desc = split_long_row_title(raw_title, raw_desc)

      row_title = resolved_title.truncate(INTERACTIVE_LIST_ROW_TITLE_MAX_LENGTH, omission: '…')
      row = { 'id' => row_id, 'title' => row_title }
      row['description'] = resolved_desc.truncate(INTERACTIVE_LIST_ROW_DESC_MAX_LENGTH, omission: '…') if resolved_desc.present?
      row
    end
  end

  def split_long_row_title(raw_title, raw_desc)
    return [raw_title, raw_desc] if raw_desc.present? || raw_title.length <= INTERACTIVE_LIST_ROW_TITLE_MAX_LENGTH

    parts = raw_title.split(/\s+-\s+/).map(&:strip).reject(&:blank?)
    if parts.length >= 2 && parts.last.match?(%r{/[A-Za-z]{2}\z}) && parts.last.length <= INTERACTIVE_LIST_ROW_TITLE_MAX_LENGTH
      city_uf = parts.pop
      return [city_uf, parts.join(' - ')]
    end

    [raw_title, raw_title]
  end

  def unique_interactive_id(raw_value, fallback_index, used_ids, max_length)
    base = raw_value.to_s.strip
    base = "opt_#{fallback_index}" if base.blank?
    candidate = base[0, max_length]

    suffix = 2
    while used_ids.key?(candidate)
      tag = "_#{suffix}"
      candidate = "#{base[0, max_length - tag.length]}#{tag}"
      suffix += 1
    end

    used_ids[candidate] = true
    candidate
  end

  def format_interactive_fallback_text(message, items)
    base_text = html_to_whatsapp(message.content.to_s)
    return base_text if items.blank?

    last_line = base_text.split("\n").last.to_s.strip
    return base_text if last_line.match?(/^\d+\.\s+\S/)

    options_block = items.each_with_index.map do |item, index|
      line = "#{index + 1}. #{item['title']}"
      line = "#{line} — #{item['description']}" if item['description'].present?
      line
    end.join("\n")

    base_text.present? ? "#{base_text}\n\n#{options_block}" : options_block
  end

  def html_to_whatsapp(text)
    return '' if text.blank?

    result = text.dup
    result.gsub!(%r{<br\s*/?>}i, "\n")
    result.gsub!(%r{</p>\s*<p[^>]*>}i, "\n\n")
    result.gsub!(%r{<li[^>]*>}i, "- ")
    result.gsub!(%r{</li>}i, "\n")
    result.gsub!(%r{</?[uo]l[^>]*>}i, "\n")
    result.gsub!(%r{</?(p|div)[^>]*>}i, "\n")
    result.gsub!(%r{<strong[^>]*>(.*?)</strong>}im, '*\1*')
    result.gsub!(%r{<b[^>]*>(.*?)</b>}im, '*\1*')
    result.gsub!(%r{<em[^>]*>(.*?)</em>}im, '_\1_')
    result.gsub!(%r{<i[^>]*>(.*?)</i>}im, '_\1_')
    result.gsub!(%r{<code[^>]*>(.*?)</code>}im, '`\1`')
    result.gsub!(%r{<s[^>]*>(.*?)</s>}im, '~\1~')
    result.gsub!(%r{<strike[^>]*>(.*?)</strike>}im, '~\1~')
    result.gsub!(%r{<del[^>]*>(.*?)</del>}im, '~\1~')
    result = ActionController::Base.helpers.strip_tags(result)
    result.gsub!(/[ \t]+/, ' ')
    result.gsub!(/\n{3,}/, "\n\n")
    result.strip
  end

  def create_payload(type, message_content, action)
    {
      'type' => type,
      'body' => {
        'text' => message_content
      },
      'action' => action
    }
  end

  def create_payload_based_on_items(message, items = nil)
    resolved_items = items || extract_interactive_items(message)
    if resolved_items.length <= INTERACTIVE_BUTTON_MAX_ITEMS
      create_button_payload(message, resolved_items)
    else
      create_list_payload(message, resolved_items)
    end
  end

  def interactive_body_text(message)
    content = html_to_whatsapp(message.content.to_s)
    return content if content.blank?

    lines = content.split("\n")
    removed_any = false

    while lines.any? && lines.last.strip.match?(/^\d+\.\s+\S/)
      lines.pop
      removed_any = true
    end

    pruned = lines.join("\n").strip
    return content unless removed_any
    pruned.presence || content
  end

  def create_button_payload(message, items = nil)
    resolved_items = items || extract_interactive_items(message)
    action = { 'buttons' => create_buttons(resolved_items) }
    create_payload('button', interactive_body_text(message), action)
  end

  def create_list_payload(message, items = nil)
    resolved_items = items || extract_interactive_items(message)
    button_label = I18n.t('whatsapp.interactive.list_button', default: 'Ver opções')
                       .to_s.strip.truncate(INTERACTIVE_LIST_BUTTON_MAX_LENGTH, omission: '…')
    section_title = I18n.t('whatsapp.interactive.list_section', default: 'Opções')
                        .to_s.strip.truncate(INTERACTIVE_LIST_SECTION_TITLE_MAX_LENGTH, omission: '…')
    action = {
      'button' => button_label,
      'sections' => [{ 'title' => section_title, 'rows' => create_rows(resolved_items) }]
    }
    create_payload('list', interactive_body_text(message), action)
  end
end
