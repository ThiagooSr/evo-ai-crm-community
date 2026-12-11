# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Public::OrderPayments', type: :request do
  describe 'GET /api/v1/public/pagar/:pedido_id' do
    it 'renders the Kaiabi landing page when signature is valid without calling Maxnivel' do
      ok_resp = instance_double(HTTParty::Response, success?: true, code: 200, parsed_response: { 'ok' => true, 'pedido_id' => '45240' })
      allow(HTTParty).to receive(:get).and_return(ok_resp)

      get '/api/v1/public/pagar/45240', params: { exp: '1900000000', sig: 'abcdef1234567890abcdef1234567890' }

      expect(response).to have_http_status(:ok)
      expect(response.body).to include('Ir para pagamento do Pedido #45240')
      expect(response.body).to include('method="POST"')
    end

    it 'accepts clean path token without ampersands and HTML-escaped &amp;sig links' do
      ok_resp = instance_double(HTTParty::Response, success?: true, code: 200, parsed_response: { 'ok' => true, 'pedido_id' => '45240' })
      allow(HTTParty).to receive(:get).and_return(ok_resp)

      get '/api/v1/public/pagar/45240/1900000000-abcdef1234567890abcdef1234567890'
      expect(response).to have_http_status(:ok)

      get '/api/v1/public/pagar/45240?exp=1900000000&amp;sig=abcdef1234567890abcdef1234567890'
      expect(response).to have_http_status(:ok)
    end

    it 'returns 410 when signature is expired' do
      gone_resp = instance_double(HTTParty::Response, success?: false, code: 410, parsed_response: { 'ok' => false, 'error' => 'Expirado' })
      allow(HTTParty).to receive(:get).and_return(gone_resp)

      get '/api/v1/public/pagar/45240', params: { exp: '100', sig: 'abcdef1234567890abcdef1234567890' }

      expect(response).to have_http_status(:gone)
      expect(response.body).to include('Expirado')
    end
  end

  describe 'POST /api/v1/public/pagar/:pedido_id' do
    it 'redirects with 303 to the fresh kaiabi.com LoginComToken URL' do
      fresh_url = 'https://kaiabi.com/publico/Autenticar/LoginComToken/logar/fresh123'
      ok_resp = instance_double(HTTParty::Response, success?: true, code: 200, parsed_response: { 'ok' => true, 'redirect_url' => fresh_url })
      allow(HTTParty).to receive(:post).and_return(ok_resp)

      post '/api/v1/public/pagar/45240', params: { exp: '1900000000', sig: 'abcdef1234567890abcdef1234567890' }

      expect(response).to have_http_status(:see_other)
      expect(response.headers['Location']).to eq(fresh_url)
    end

    it 'blocks non-kaiabi.com redirect URLs (open redirect protection)' do
      evil_resp = instance_double(HTTParty::Response, success?: true, code: 200, parsed_response: { 'ok' => true, 'redirect_url' => 'https://evil.example.com/phish' })
      allow(HTTParty).to receive(:post).and_return(evil_resp)

      post '/api/v1/public/pagar/45240', params: { exp: '1900000000', sig: 'abcdef1234567890abcdef1234567890' }

      expect(response).to have_http_status(:bad_gateway)
    end
  end
end
