# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'WhatsApp Flows checkout send and nfm_reply parsing' do
  let(:whatsapp_channel) { create(:channel_whatsapp, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false) }
  let(:service) { Whatsapp::Providers::WhatsappCloudService.new(whatsapp_channel: whatsapp_channel) }
  let(:success_response) do
    instance_double(
      HTTParty::Response,
      success?: true,
      parsed_response: { 'messages' => [{ 'id' => 'wamid.flow123' }] }
    )
  end

  it 'envia interactive type flow quando encontra [CHECKOUT_FLOW:<token>] com META_CHECKOUT_FLOW_ID' do
    ENV['META_CHECKOUT_FLOW_ID'] = '999888777'

    message = instance_double(
      Message,
      id: 401,
      attachments: [],
      content_type: 'text',
      content_attributes: {},
      content: "Toque abaixo para escolher entrega e pagamento!\n\n[CHECKOUT_FLOW:kaiabi_abc123]"
    )

    expect(HTTParty).to receive(:post) do |_url, options|
      payload = JSON.parse(options[:body])
      expect(payload['type']).to eq('interactive')
      expect(payload.dig('interactive', 'type')).to eq('flow')
      expect(payload.dig('interactive', 'action', 'name')).to eq('flow')
      expect(payload.dig('interactive', 'action', 'parameters', 'flow_id')).to eq('999888777')
      expect(payload.dig('interactive', 'action', 'parameters', 'flow_token')).to eq('kaiabi_abc123')
      expect(payload.dig('interactive', 'action', 'parameters', 'flow_cta')).to eq('Finalizar pedido')
      success_response
    end

    expect(service.send_message('+5562991730552', message)).to eq('wamid.flow123')
  ensure
    ENV.delete('META_CHECKOUT_FLOW_ID')
  end

  it 'interpreta resposta nfm_reply do Flow em formato estruturado com confirmado_pelo_cliente: true' do
    helper = Object.new.extend(Whatsapp::IncomingMessageServiceHelpers)
    text = helper.message_content(
      type: 'interactive',
      interactive: {
        type: 'nfm_reply',
        nfm_reply: {
          name: 'flow',
          body: 'Sent',
          response_json: {
            flow_token: 'kaiabi_abc123',
            cliente_id: '2631',
            tipo_id: '101',
            endereco_entrega_id: '5720',
            loja_id: '4',
            frete_codigo: 'correios.03298',
            metodo_pagamento: 'cielo_pix',
            confirmado: true
          }.to_json
        }
      }
    )

    expect(text).to include('Checkout confirmado pelo cliente no WhatsApp Flow')
    expect(text).to include('endereco_entrega_id: 5720')
    expect(text).to include('loja_id: 4')
    expect(text).to include('frete_codigo: correios.03298')
    expect(text).to include('metodo_pagamento: cielo_pix')
    expect(text).to include('confirmado_pelo_cliente: true')
  end
end
