# frozen_string_literal: true

class Cielo::CheckPixStatusJob < ApplicationJob
  queue_as :default

  MCP_TIMEOUT_SECONDS = 25
  MAX_POLL_ATTEMPTS = 35

  def perform(payment_id, pedido_id = nil, conversation_id = nil, attempt = 1)
    pid = payment_id.to_s.strip
    return if pid.blank?

    response = HTTParty.post(
      "#{mcp_base_url}/internal/cielo/pix/confirmar",
      headers: { 'Content-Type' => 'application/json' },
      body: { payment_id: pid }.to_json,
      timeout: MCP_TIMEOUT_SECONDS
    )

    body = parsed_json(response.body)
    if response.success? && body['confirmado'] == true
      resolved_pedido_id = (body['pedido_id'].presence || pedido_id).to_s.strip
      Rails.logger.info "[Cielo::CheckPixStatusJob] Pix confirmado para pedido ##{resolved_pedido_id} (already_confirmed=#{body['already_confirmed']})"
      return if body['already_confirmed'] == true || resolved_pedido_id.blank?

      notify_whatsapp(resolved_pedido_id, conversation_id, body['valor_centavos'])
      return
    end

    schedule_next_check(pid, pedido_id, conversation_id, attempt.to_i)
  rescue StandardError => e
    Rails.logger.warn "[Cielo::CheckPixStatusJob] Erro ao consultar Pix #{pid} (attempt=#{attempt}): #{e.message}"
    schedule_next_check(pid, pedido_id, conversation_id, attempt.to_i)
  end

  private

  def schedule_next_check(payment_id, pedido_id, conversation_id, attempt)
    return if attempt >= MAX_POLL_ATTEMPTS

    wait_time = if attempt <= 6
                  20.seconds
                elsif attempt <= 15
                  45.seconds
                else
                  90.seconds
                end

    self.class.set(wait: wait_time).perform_later(payment_id, pedido_id, conversation_id, attempt + 1)
  end

  def notify_whatsapp(pedido_id, conversation_id, valor_centavos)
    lock_key = "kaiabi:order_paid_notified:#{pedido_id}"
    acquired = Redis::Alfred.set(lock_key, '1', nx: true, ex: 30.days.to_i)
    return unless acquired

    conv_id = conversation_id.presence || Redis::Alfred.get("kaiabi:order_conv:#{pedido_id}")
    return if conv_id.blank?

    conversation = Conversation.find_by(id: conv_id)
    return unless conversation

    valor_formatado = format_currency_brl(valor_centavos)
    valor_trecho = valor_formatado ? " (#{valor_formatado})" : ''
    content = "✅ Pagamento via Pix confirmado para o pedido ##{pedido_id}#{valor_trecho}! Seu pedido já foi liberado para separação e envio na loja Kaiabí. Qualquer dúvida, estamos por aqui! 😊"

    Messages::MessageBuilder.new(
      nil,
      conversation,
      { content: content, message_type: 'outgoing', private: false }
    ).perform
  rescue StandardError => e
    Rails.logger.warn "[Cielo::CheckPixStatusJob] Falha ao notificar WhatsApp do pedido ##{pedido_id}: #{e.message}"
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
