# frozen_string_literal: true

class Public::CatalogFeedController < ActionController::API
  MCP_TIMEOUT_SECONDS = 25

  def meta_csv
    response = HTTParty.get(
      "#{mcp_base_url}/internal/catalogo/meta.csv",
      timeout: MCP_TIMEOUT_SECONDS
    )

    if response.success?
      headers['Cache-Control'] = 'public, max-age=600'
      send_data response.body,
                filename: 'kaiabi-meta-catalog.csv',
                type: 'text/csv; charset=utf-8',
                disposition: 'inline'
    else
      render plain: 'Catalog feed temporarily unavailable', status: :service_unavailable
    end
  rescue StandardError => e
    Rails.logger.error "[Public::CatalogFeed] Failed to fetch Meta CSV feed: #{e.class} - #{e.message}"
    render plain: 'Catalog feed temporarily unavailable', status: :service_unavailable
  end

  private

  def mcp_base_url
    ENV.fetch('KAIABI_MCP_PEDIDOS_URL', 'http://evo-mcp-pedidos:3007').sub(%r{/*$}, '')
  end
end
