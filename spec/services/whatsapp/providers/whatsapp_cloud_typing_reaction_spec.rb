# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Whatsapp::Providers::WhatsappCloudService typing indicator and reactions' do
  let(:whatsapp_channel) { create(:channel_whatsapp, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false) }
  let(:service) { Whatsapp::Providers::WhatsappCloudService.new(whatsapp_channel: whatsapp_channel) }
  let(:ok_response) { instance_double(HTTParty::Response, success?: true) }

  it 'envia typing_indicator oficial marcando a mensagem como lida' do
    expect(HTTParty).to receive(:post) do |_url, options|
      payload = JSON.parse(options[:body])
      expect(payload['messaging_product']).to eq('whatsapp')
      expect(payload['status']).to eq('read')
      expect(payload['message_id']).to eq('wamid.abc123')
      expect(payload.dig('typing_indicator', 'type')).to eq('text')
      ok_response
    end

    expect(service.send_typing_indicator('wamid.abc123')).to eq(true)
  end

  it 'envia reaction oficial com emoji para o wamid da mensagem' do
    expect(HTTParty).to receive(:post) do |_url, options|
      payload = JSON.parse(options[:body])
      expect(payload['messaging_product']).to eq('whatsapp')
      expect(payload['type']).to eq('reaction')
      expect(payload.dig('reaction', 'message_id')).to eq('wamid.order99')
      expect(payload.dig('reaction', 'emoji')).to eq('🛒')
      ok_response
    end

    expect(service.send_reaction('5562991730552', 'wamid.order99', '🛒')).to eq(true)
  end
end
