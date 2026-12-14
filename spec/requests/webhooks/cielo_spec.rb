# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Webhooks::Cielo', type: :request do
  before do
    ActiveJob::Base.queue_adapter = :test
  end

  after do
    ENV.delete('CIELO_WEBHOOK_SECRET')
  end

  describe 'POST /webhooks/cielo' do
    it 'enfileira Cielo::ConfirmPaymentJob quando recebe checkout_cielo_order_number' do
      expect do
        post '/webhooks/cielo', params: { checkout_cielo_order_number: 'ord-cielo-123', payment_status: '2' }
      end.to have_enqueued_job(Cielo::ConfirmPaymentJob).with('ord-cielo-123')

      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)).to eq({ 'ok' => true, 'queued' => true })
    end

    it 'retorna 200 sem enfileirar quando recebe ping sem order number' do
      expect do
        post '/webhooks/cielo', params: {}
      end.not_to have_enqueued_job(Cielo::ConfirmPaymentJob)

      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)).to eq({ 'ok' => true, 'ignored' => true })
    end

    it 'valida CIELO_WEBHOOK_SECRET quando configurado' do
      ENV['CIELO_WEBHOOK_SECRET'] = 'segredo-cielo'

      post '/webhooks/cielo', params: { checkout_cielo_order_number: 'ord-1' }
      expect(response).to have_http_status(:unauthorized)

      expect do
        post '/webhooks/cielo', params: { checkout_cielo_order_number: 'ord-1', secret: 'segredo-cielo' }
      end.to have_enqueued_job(Cielo::ConfirmPaymentJob).with('ord-1')
      expect(response).to have_http_status(:ok)
    end
  end
end
