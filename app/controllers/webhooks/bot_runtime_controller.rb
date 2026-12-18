# frozen_string_literal: true

class Webhooks::BotRuntimeController < ActionController::API
  before_action :validate_secret

  def postback
    conversation = Conversation.find_by(display_id: params[:conversation_display_id])
    unless conversation
      render json: { error: 'Conversation not found' }, status: :not_found
      return
    end

    agent_bot = find_active_agent_bot(conversation)
    unless agent_bot
      render json: { error: 'No active agent bot for this conversation' }, status: :not_found
      return
    end

    content = params[:content].to_s

    # Resolve media attachments. Prefer the structured attachments the bot_runtime
    # sends; fall back to extracting media URLs from the text (older bot_runtime
    # or other callers). The CRM is the safety net for media detection.
    media = resolve_media(content)
    content = strip_media_urls(content, media) if media.present? && params[:attachments].blank?

    if media.blank? && system_placeholder_reply?(content, agent_bot)
      Rails.logger.warn "[BotRuntime::Postback] Suppressing system placeholder reply for conversation=#{conversation.display_id}: #{content.inspect}"
      render json: { status: 'skipped', reason: 'system_placeholder' }, status: :ok
      return
    end

    content_type = params[:content_type].presence || 'text'
    raw_items    = params[:items]
    content_attributes = nil

    if content_type == 'input_select' && raw_items.present?
      items = normalize_structured_items(raw_items)
      if items.present?
        content_attributes = { items: items }
      else
        content_type = 'text'
      end
    else
      extracted = AgentBots::InteractiveOptionsExtractor.call(content)
      content = extracted[:text]
      if extracted[:items].present? && media.blank?
        content_type = 'input_select'
        content_attributes = { items: extracted[:items] }
      end
    end

    if content.blank? && media.blank?
      render json: { error: 'Content is required' }, status: :bad_request
      return
    end

    message = AgentBots::MessageCreator.new(agent_bot).create_bot_reply(
      content, conversation,
      content_type: content_type,
      content_attributes: content_attributes,
      media: media
    )

    if message
      record_order_conversation(content, conversation)
      Rails.logger.info "[BotRuntime::Postback] Message created: #{message.id} conversation=#{conversation.display_id}"
      render json: { status: 'sent' }, status: :ok
    else
      Rails.logger.warn "[BotRuntime::Postback] Message creation failed: conversation=#{conversation.display_id}"
      render json: { error: 'Message creation failed' }, status: :unprocessable_entity
    end
  end

  private

  VALID_MEDIA_FILE_TYPES = %w[image audio video file].freeze
  SYSTEM_PLACEHOLDER_REPLIES = [
    'no content to process',
    'no response captured.',
    'no response captured'
  ].freeze

  def system_placeholder_reply?(raw_content, agent_bot)
    text = raw_content.to_s.strip
    sig = agent_bot.message_signature.to_s.strip
    if sig.present?
      text = text.sub(/\A\*?#{Regexp.escape(sig)}\*?\s*/i, '').strip
    end
    SYSTEM_PLACEHOLDER_REPLIES.include?(text.downcase)
  end

  def record_order_conversation(content, conversation)
    text = content.to_s
    return if text.blank?

    pedido_ids = text.scan(%r{(?:pedido(?:\s*(?:n[º°o]\.?|n[uú]mero))?\s*[*_~]*\s*#?\s*[*_~]*|/pagar/|\[PIX_PEDIDO:)(\d{3,10})}i).flatten.uniq
    return if pedido_ids.empty?

    pedido_ids.each do |pedido_id|
      Redis::Alfred.setex("kaiabi:order_conv:#{pedido_id}", conversation.id.to_s, 7.days)
    end
  rescue StandardError => e
    Rails.logger.warn "[BotRuntime::Postback] Failed to cache order->conversation mapping: #{e.message}"
  end

  # Returns [{ url:, file_type: }] from the structured payload (bot_runtime) or,
  # as a fallback, extracted from the text content (MediaUrlExtractor).
  def normalize_structured_items(raw_items)
    Array(raw_items).filter_map do |item|
      next unless item.respond_to?(:[])

      title = item[:title].to_s.strip
      next if title.blank?

      entry = { title: title, value: item[:value].to_s.strip }
      desc = item[:description].to_s.strip
      entry[:description] = desc if desc.present?
      entry
    end
  end

  def resolve_media(content)
    if params[:attachments].present?
      Array(params[:attachments]).filter_map do |att|
        url = att[:url].to_s
        file_type = att[:file_type].to_s
        next if url.blank?
        next unless VALID_MEDIA_FILE_TYPES.include?(file_type) # F6: drop invalid file_type

        { url: url, file_type: file_type }
      end
    else
      # Deixa tags nativas [ARQUIVO:tipo|url|nome] intactas para o WhatsappCloudService enviar com legenda/filename.
      return [] if content.match?(/\[\s*ARQUIVO\s*:/i)

      AgentBots::MediaUrlExtractor.call(content)[:media]
    end
  end

  # When media came from text extraction, remove those URLs from the text so the
  # link is not duplicated as plain text alongside the rendered media.
  def strip_media_urls(content, media)
    AgentBots::MediaUrlExtractor.call(content)[:text]
  end

  def validate_secret
    expected_secret = BotRuntime::Config.secret

    # Skip validation when no secret is configured (development/testing)
    return if expected_secret.blank?

    provided_secret = request.headers['X-Bot-Runtime-Secret']
    return if provided_secret == expected_secret

    render json: { error: 'Unauthorized' }, status: :unauthorized
  end

  def find_active_agent_bot(conversation)
    inbox = conversation.inbox
    agent_bot_inbox = inbox.agent_bot_inbox
    return nil unless agent_bot_inbox&.active?

    agent_bot_inbox.agent_bot
  end
end
