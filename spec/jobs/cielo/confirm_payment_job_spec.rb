# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Cielo::ConfirmPaymentJob, type: :job do
  let(:conversation) { create(:conversation) }

  it 'confirma no MCP e envia mensagem de confirmação no WhatsApp da conversa' do
    allow(HTTParty).to receive(:post).and_return(
      instance_double(
        HTTParty::Response,
        success?: true,
        code: 200,
        body: {
          confirmado: true,
          already_confirmed: false,
          pedido_id: '45233',
          valor_centavos: 18550
        }.to_json
      )
    )
    allow(Redis::Alfred).to receive(:set).and_return(true)
    allow(Redis::Alfred).to receive(:get).with('kaiabi:order_conv:45233').and_return(conversation.id.to_s)

    builder = instance_double(Messages::MessageBuilder, perform: true)
    expect(Messages::MessageBuilder).to receive(:new).with(
      nil,
      conversation,
      hash_including(message_type: 'outgoing', private: false)
    ).and_return(builder)

    described_class.perform_now('ord-paid-1')
  end

  it 'não notifica WhatsApp quando pagamento ainda está pendente ou já foi confirmado antes' do
    allow(HTTParty).to receive(:post).and_return(
      instance_double(
        HTTParty::Response,
        success?: true,
        code: 200,
        body: { confirmado: true, already_confirmed: true, pedido_id: '45233' }.to_json
      )
    )

    expect(Messages::MessageBuilder).not_to receive(:new)
    described_class.perform_now('ord-paid-2')
  end
end
