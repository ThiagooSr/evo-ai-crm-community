# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Whatsapp::Providers::WhatsappCloudService CTA URL payment button' do
  let(:whatsapp_channel) { create(:channel_whatsapp, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false) }
  let(:service) { Whatsapp::Providers::WhatsappCloudService.new(whatsapp_channel: whatsapp_channel) }
  let(:success_response) do
    instance_double(
      HTTParty::Response,
      success?: true,
      parsed_response: { 'messages' => [{ 'id' => 'wamid.cta123' }] }
    )
  end

  it 'envia botão interativo cta_url quando a mensagem contém link de pagamento da Cielo' do
    message = instance_double(
      Message,
      id: 101,
      attachments: [],
      content_type: 'text',
      content_attributes: {},
      content: "Pedido #45300 criado!\nValor total: *R$ 210,50* (em até 3x sem juros)\nLink para pagamento:\nhttps://cieloecommerce.cielo.com.br/Pagar/abc123"
    )

    expect(HTTParty).to receive(:post) do |_url, options|
      payload = JSON.parse(options[:body])
      expect(payload['type']).to eq('interactive')
      expect(payload.dig('interactive', 'type')).to eq('cta_url')
      expect(payload.dig('interactive', 'header', 'text')).to eq('Pedido #45300')
      expect(payload.dig('interactive', 'footer', 'text')).to eq('Pagamento seguro Kaiabí')
      expect(payload.dig('interactive', 'action', 'name')).to eq('cta_url')
      expect(payload.dig('interactive', 'action', 'parameters', 'display_text')).to eq('Pagar agora')
      expect(payload.dig('interactive', 'action', 'parameters', 'url')).to eq('https://cieloecommerce.cielo.com.br/Pagar/abc123')
      expect(payload.dig('interactive', 'body', 'text')).not_to include('cieloecommerce.cielo.com.br')
      success_response
    end

    expect(service.send_message('+5562991730552', message)).to eq('wamid.cta123')
  end

  it 'envia botão cta_url para link assinado da loja e mantém texto normal para outros links' do
    payment_msg = instance_double(
      Message,
      id: 102,
      attachments: [],
      content_type: 'text',
      content_attributes: {},
      content: 'Finalize seu pedido #45301 em https://crm.kaiabi.com/api/v1/public/pagar/45301/1797999999-abcdef1234'
    )

    expect(HTTParty).to receive(:post) do |_url, options|
      payload = JSON.parse(options[:body])
      expect(payload['type']).to eq('interactive')
      expect(payload.dig('interactive', 'header', 'text')).to eq('Pedido #45301')
      expect(payload.dig('interactive', 'action', 'parameters', 'url')).to eq('https://crm.kaiabi.com/api/v1/public/pagar/45301/1797999999-abcdef1234')
      success_response
    end

    expect(service.send_message('+5562991730552', payment_msg)).to eq('wamid.cta123')

    normal_msg = instance_double(
      Message,
      id: 103,
      attachments: [],
      content_type: 'text',
      content_attributes: {},
      content: 'Cadastre-se em https://kaiabi.com/loja'
    )

    expect(HTTParty).to receive(:post) do |_url, options|
      payload = JSON.parse(options[:body])
      expect(payload['type']).to eq('text')
      success_response
    end

    expect(service.send_message('+5562991730552', normal_msg)).to eq('wamid.cta123')
  end
end
