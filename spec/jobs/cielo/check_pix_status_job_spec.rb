# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Cielo::CheckPixStatusJob, type: :job do
  let(:conversation) { create(:conversation) }

  before do
    ActiveJob::Base.queue_adapter = :test
  end

  it 'notifica WhatsApp quando Pix é confirmado' do
    allow(HTTParty).to receive(:post).and_return(
      instance_double(
        HTTParty::Response,
        success?: true,
        code: 200,
        body: { confirmado: true, already_confirmed: false, pedido_id: '45435', valor_centavos: 12971 }.to_json
      )
    )
    allow(Redis::Alfred).to receive(:set).and_return(true)

    builder = instance_double(Messages::MessageBuilder, perform: true)
    expect(Messages::MessageBuilder).to receive(:new).with(
      nil,
      conversation,
      hash_including(message_type: 'outgoing', private: false)
    ).and_return(builder)

    described_class.perform_now('pay-pix-1', '45435', conversation.id, 1)
  end

  it 'reagenda nova verificação quando Pix ainda está pendente' do
    allow(HTTParty).to receive(:post).and_return(
      instance_double(
        HTTParty::Response,
        success?: true,
        code: 200,
        body: { confirmado: false, pago: false, status_cielo: 12 }.to_json
      )
    )

    expect do
      described_class.perform_now('pay-pix-1', '45435', conversation.id, 1)
    end.to have_enqueued_job(described_class).with('pay-pix-1', '45435', conversation.id, 2)
  end
end
