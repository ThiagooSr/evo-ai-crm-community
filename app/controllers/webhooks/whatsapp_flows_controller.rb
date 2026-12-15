# frozen_string_literal: true

class Webhooks::WhatsappFlowsController < ActionController::API
  MCP_TIMEOUT_SECONDS = 25

  def receive
    raw_body = request.raw_post.to_s
    response = HTTParty.post(
      "#{mcp_base_url}/internal/whatsapp/flow",
      headers: { 'Content-Type' => 'application/json' },
      body: raw_body,
      timeout: MCP_TIMEOUT_SECONDS
    )

    render plain: response.body.to_s, content_type: 'text/plain', status: response.code
  rescue StandardError => e
    Rails.logger.error "[Webhooks::WhatsappFlows] Proxy error: #{e.class} - #{e.message}"
    render plain: 'Internal Server Error', content_type: 'text/plain', status: :internal_server_error
  end

  private

  def mcp_base_url
    ENV.fetch('KAIABI_MCP_PEDIDOS_URL', 'http://evo-mcp-pedidos:3007').sub(%r{/*$}, '')
  end
end
