# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Whatsapp::Providers::WhatsappCloudService Native Pix Order Details' do
  let(:whatsapp_channel) { create(:channel_whatsapp, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false) }
  let(:service) { Whatsapp::Providers::WhatsappCloudService.new(whatsapp_channel: whatsapp_channel) }
  let(:success_response) do
    instance_double(
      HTTParty::Response,
      success?: true,
      parsed_response: { 'messages' => [{ 'id' => 'wamid.pix123' }] }
    )
  end

  before do
    ActiveJob::Base.queue_adapter = :test
  end

  it 'envia interactive order_details com pix_dynamic_code e agenda CheckPixStatusJob' do
    allow(HTTParty).to receive(:get).and_return(
      instance_double(
        HTTParty::Response,
        success?: true,
        body: {
          ok: true,
          pedido_id: '45435',
          payment_id: 'pay-pix-1',
          qr_code_string: '00020101021226910014br.gov.bcb.pix...',
          valor_centavos: 12971,
          pix_key: '58919984000199',
          pix_key_type: 'CNPJ',
          merchant_name: 'Kaiabi'
        }.to_json
      )
    )

    message = instance_double(
      Message,
      id: 301,
      conversation_id: 99,
      attachments: [],
      content_type: 'text',
      content_attributes: {},
      content: "Pedido #45435 criado!\nValor oficial: *R$ 129,71*\n\n[PIX_PEDIDO:45435]"
    )

    expect(HTTParty).to receive(:post) do |_url, options|
      payload = JSON.parse(options[:body])
      expect(payload['type']).to eq('interactive')
      expect(payload.dig('interactive', 'type')).to eq('order_details')
      expect(payload.dig('interactive', 'action', 'name')).to eq('review_and_pay')
      expect(payload.dig('interactive', 'action', 'parameters', 'payment_type')).to eq('br')
      expect(payload.dig('interactive', 'action', 'parameters', 'total_amount', 'value')).to eq(12971)
      pix_cfg = payload.dig('interactive', 'action', 'parameters', 'payment_settings', 0, 'pix_dynamic_code')
      expect(pix_cfg['code']).to eq('00020101021226910014br.gov.bcb.pix...')
      expect(pix_cfg['key']).to eq('58919984000199')
      expect(pix_cfg['key_type']).to eq('CNPJ')
      success_response
    end

    expect do
      expect(service.send_message('+5562991730552', message)).to eq('wamid.pix123')
    end.to have_enqueued_job(Cielo::CheckPixStatusJob).with('pay-pix-1', '45435', 99, 1)
  end
end
