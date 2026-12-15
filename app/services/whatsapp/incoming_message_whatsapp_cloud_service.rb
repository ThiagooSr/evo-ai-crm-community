# https://docs.360dialog.com/whatsapp-api/whatsapp-api/media
# https://developers.facebook.com/docs/whatsapp/api/media/

class Whatsapp::IncomingMessageWhatsappCloudService < Whatsapp::IncomingMessageBaseService
  private

  def processed_params
    @processed_params ||= params[:entry].try(:first).try(:[], 'changes').try(:first).try(:[], 'value')
  end

  def create_regular_message(message)
    super
    trigger_bot_ux_feedback(message)
  end

  def trigger_bot_ux_feedback(message)
    return unless @conversation&.pending?

    wamid = message[:id].to_s.strip
    return if wamid.blank?

    provider = inbox.channel.provider_service
    provider.send_typing_indicator(wamid) if provider.respond_to?(:send_typing_indicator)

    emoji = auto_reaction_emoji(message)
    return if emoji.blank? || !provider.respond_to?(:send_reaction)

    recipient = message[:from].to_s.strip.presence || @contact&.phone_number.to_s.strip
    provider.send_reaction(recipient, wamid, emoji) if recipient.present?
  rescue StandardError => e
    Rails.logger.warn "[WhatsApp Cloud] Bot UX feedback failed: #{e.message}"
  end

  def auto_reaction_emoji(message)
    return '🛒' if message_type == 'order' || message[:order].present?

    text = message_content(message).to_s.strip
    return '✅' if text.match?(/\Aconfirmar\s+pedido\z/i)

    nil
  end

  def download_attachment_file(attachment_payload)
    url_response = HTTParty.get(inbox.channel.media_url(attachment_payload[:id]), headers: inbox.channel.api_headers)
    # This url response will be failure if the access token has expired.
    inbox.channel.authorization_error! if url_response.unauthorized?
    Down.download(url_response.parsed_response['url'], headers: inbox.channel.api_headers) if url_response.success?
  end
end
