# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Webhooks::WhatsappFlows', type: :request do
  describe 'POST /webhooks/whatsapp_flows' do
    it 'repassa payload criptografado ao MCP e responde text/plain Base64 com mesmo status' do
      allow(HTTParty).to receive(:post).and_return(
        instance_double(HTTParty::Response, code: 200, body: 'ZW5jcnlwdGVkX2Jhc2U2NA==')
      )

      post '/webhooks/whatsapp_flows',
           params: { encrypted_flow_data: 'a', encrypted_aes_key: 'b', initial_vector: 'c' }.to_json,
           headers: { 'CONTENT_TYPE' => 'application/json' }

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq('text/plain')
      expect(response.body).to eq('ZW5jcnlwdGVkX2Jhc2U2NA==')
    end
  end
end
