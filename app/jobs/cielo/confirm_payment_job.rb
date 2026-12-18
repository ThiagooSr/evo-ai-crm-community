# frozen_string_literal: true

class Cielo::ConfirmPaymentJob < ApplicationJob
  queue_as :default

  MCP_TIMEOUT_SECONDS = 25

  def perform(checkout_cielo_order_number)
    order_number = checkout_cielo_order_number.to_s.strip
    return if order_number.blank?

    response = HTTParty.post(
      "#{mcp_base_url}/internal/cielo/confirmar",
      headers: { 'Content-Type' => 'application/json' },
      body: { checkout_cielo_order_number: order_number }.to_json,
      timeout: MCP_TIMEOUT_SECONDS
    )

    body = parsed_json(response.body)
    unless response.success? && body['confirmado'] == true
      Rails.logger.info "[Cielo::ConfirmPaymentJob] Transação #{order_number} ainda não confirmada (status_http=#{response.code}, motivo=#{body['motivo']})"
      return
    end

    pedido_id = body['pedido_id'].to_s.strip
    return if pedido_id.blank?

    Rails.logger.info "[Cielo::ConfirmPaymentJob] Pagamento confirmado para pedido ##{pedido_id} (already_confirmed=#{body['already_confirmed']})"
    return if body['already_confirmed'] == true

    notify_whatsapp(pedido_id, body['valor_centavos'])
  rescue StandardError => e
    Rails.logger.error "[Cielo::ConfirmPaymentJob] Erro ao processar #{order_number}: #{e.class} - #{e.message}"
    raise
  end

  private

  def notify_whatsapp(pedido_id, valor_centavos)
    conv_id = Redis::Alfred.get("kaiabi:order_conv:#{pedido_id}")
    if conv_id.blank?
      conv_id = Message.where(message_type: :outgoing)
                       .where('content LIKE ?', "%##{pedido_id}%")
                       .order(created_at: :desc)
                       .limit(1)
                       .pick(:conversation_id)
    end
    if conv_id.blank?
      Rails.logger.warn "[Cielo::ConfirmPaymentJob] Conversa não encontrada para notificar pedido ##{pedido_id}"
      return
    end

    conversation = Conversation.find_by(id: conv_id)
    return unless conversation

    lock_key = "kaiabi:order_paid_notified:#{pedido_id}"
    acquired = Redis::Alfred.set(lock_key, '1', nx: true, ex: 30.days.to_i)
    return unless acquired

    valor_formatado = format_currency_brl(valor_centavos)
    valor_trecho = valor_formatado ? " (#{valor_formatado})" : ''
    content = "✅ Pagamento confirmado para o pedido ##{pedido_id}#{valor_trecho}! Seu pedido já foi liberado para separação e envio na loja Kaiabí. Qualquer dúvida, estamos por aqui! 😊"

    Messages::MessageBuilder.new(
      nil,
      conversation,
      { content: content, message_type: 'outgoing', private: false }
    ).perform
  rescue StandardError => e
    Rails.logger.warn "[Cielo::ConfirmPaymentJob] Falha ao notificar WhatsApp do pedido ##{pedido_id}: #{e.message}"
  end

  def format_currency_brl(valor_centavos)
    cents = valor_centavos.to_i
    return nil unless cents.positive?

    reais = format('%.2f', cents / 100.0).tr('.', ',')
    "R$ #{reais}"
  end

  def parsed_json(raw)
    JSON.parse(raw.to_s)
  rescue JSON::ParserError
    {}
  end

  def mcp_base_url
    ENV.fetch('KAIABI_MCP_PEDIDOS_URL', 'http://evo-mcp-pedidos:3007').sub(%r{/*$}, '')
  end
end
