# frozen_string_literal: true

class Public::OrderPaymentsController < ActionController::Base
  skip_before_action :verify_authenticity_token, only: [:redirect]

  DEFAULT_MCP_PEDIDOS_URL = 'http://evo-mcp-pedidos:3007'
  ALLOWED_REDIRECT_HOST_REGEX = /\A(?:[a-z0-9-]+\.)*kaiabi\.com\z/i

  def show
    set_no_cache_headers
    pedido_id = params[:pedido_id].to_s.strip
    exp, sig = extract_exp_and_sig

    validation = validate_signed_link(pedido_id, exp, sig)
    if validation[:ok]
      render html: render_landing_html(pedido_id, exp, sig, request.path).html_safe, status: :ok
    else
      render html: render_error_html(pedido_id, validation[:error]).html_safe, status: validation[:status]
    end
  end

  def redirect
    set_no_cache_headers
    pedido_id = params[:pedido_id].to_s.strip
    exp, sig = extract_exp_and_sig

    result = fetch_fresh_payment_url(pedido_id, exp, sig)
    if result[:ok] && allowed_redirect_url?(result[:redirect_url])
      redirect_to result[:redirect_url], status: :see_other, allow_other_host: true
    else
      message = result[:error].presence || 'Não foi possível abrir o link de pagamento agora. Tente novamente em instantes.'
      render html: render_error_html(pedido_id, message).html_safe, status: result[:status] || :bad_gateway
    end
  end

  private

  def extract_exp_and_sig
    token = params[:token].to_s.strip
    if token.include?('-')
      exp_part, sig_part = token.split('-', 2)
      return [exp_part.to_s.strip, sig_part.to_s.strip]
    end

    exp = params[:exp].to_s.strip
    sig = (params[:sig].presence || params['amp;sig'].presence).to_s.strip
    [exp, sig]
  end

  def mcp_pedidos_base_url
    ENV.fetch('KAIABI_MCP_PEDIDOS_URL', DEFAULT_MCP_PEDIDOS_URL).to_s.sub(%r{/+\z}, '')
  end

  def set_no_cache_headers
    response.headers['Cache-Control'] = 'no-store, no-cache, must-revalidate'
    response.headers['Pragma'] = 'no-cache'
    response.headers['X-Robots-Tag'] = 'noindex, nofollow'
  end

  def validate_signed_link(pedido_id, exp, sig)
    return { ok: false, status: :forbidden, error: 'Link de pagamento inválido.' } if exp.blank? || sig.blank?

    resp = HTTParty.get(
      "#{mcp_pedidos_base_url}/internal/pagar/#{ERB::Util.url_encode(pedido_id)}/validar",
      query: { exp: exp, sig: sig },
      timeout: 10
    )
    parsed = resp.parsed_response.is_a?(Hash) ? resp.parsed_response : {}

    return { ok: true } if resp.success? && parsed['ok'] == true

    status = resp.code == 410 ? :gone : :forbidden
    { ok: false, status: status, error: parsed['error'].presence || 'Link de pagamento inválido ou expirado.' }
  rescue StandardError => e
    Rails.logger.error "[OrderPayments] Erro ao validar link do pedido #{pedido_id}: #{e.message}"
    { ok: false, status: :bad_gateway, error: 'Serviço temporariamente indisponível. Tente novamente em instantes.' }
  end

  def fetch_fresh_payment_url(pedido_id, exp, sig)
    return { ok: false, status: :forbidden, error: 'Link de pagamento inválido.' } if exp.blank? || sig.blank?

    resp = HTTParty.post(
      "#{mcp_pedidos_base_url}/internal/pagar/#{ERB::Util.url_encode(pedido_id)}",
      headers: { 'Content-Type' => 'application/json' },
      body: { exp: exp, sig: sig }.to_json,
      timeout: 25
    )
    parsed = resp.parsed_response.is_a?(Hash) ? resp.parsed_response : {}

    if resp.success? && parsed['ok'] == true && parsed['redirect_url'].present?
      return { ok: true, redirect_url: parsed['redirect_url'].to_s }
    end

    status = case resp.code
             when 410 then :gone
             when 403 then :forbidden
             when 404 then :not_found
             else :bad_gateway
             end
    { ok: false, status: status, error: parsed['error'].presence || 'Não foi possível gerar o acesso ao pagamento agora.' }
  rescue StandardError => e
    Rails.logger.error "[OrderPayments] Erro ao gerar link fresco do pedido #{pedido_id}: #{e.message}"
    { ok: false, status: :bad_gateway, error: 'Não foi possível conectar à loja virtual agora. Tente novamente em instantes.' }
  end

  def allowed_redirect_url?(raw_url)
    uri = URI.parse(raw_url.to_s)
    uri.is_a?(URI::HTTPS) && uri.host.present? && uri.host.match?(ALLOWED_REDIRECT_HOST_REGEX)
  rescue URI::InvalidURIError
    false
  end

  def h(text)
    ERB::Util.html_escape(text.to_s)
  end

  def render_landing_html(pedido_id, exp, sig, action_path)
    safe_id = h(pedido_id)
    safe_exp = h(exp)
    safe_sig = h(sig)
    safe_action = h(action_path)

    <<~HTML
      <!DOCTYPE html>
      <html lang="pt-BR">
      <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>Pagamento Pedido ##{safe_id} — Kaiabí</title>
        <meta property="og:title" content="Pagamento Seguro — Pedido ##{safe_id} | Kaiabí">
        <meta property="og:description" content="Toque para abrir a tela oficial de pagamento do seu pedido Kaiabí (PIX, Cartão, Boleto ou Bônus).">
        <meta property="og:type" content="website">
        <style>
          * { box-sizing: border-box; margin: 0; padding: 0; }
          body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; background: #2d1638; color: #222; min-height: 100vh; display: flex; align-items: center; justify-content: center; padding: 20px; }
          .card { background: #fff; border-radius: 16px; max-width: 420px; width: 100%; overflow: hidden; box-shadow: 0 20px 50px rgba(0,0,0,.35); text-align: center; }
          .header { background: #5B2B6F; padding: 28px 24px 22px; border-bottom: 4px solid #C9B37E; }
          .brand { color: #E5D5A8; font-size: 26px; font-weight: 700; letter-spacing: 3px; }
          .subtitle { color: #f3e9f8; font-size: 13px; margin-top: 6px; opacity: .9; }
          .body { padding: 28px 24px 30px; }
          .badge { display: inline-block; background: #f3eaf7; color: #5B2B6F; font-weight: 700; font-size: 14px; padding: 6px 14px; border-radius: 999px; margin-bottom: 14px; }
          h1 { font-size: 20px; color: #2d1638; margin-bottom: 10px; }
          p { font-size: 14px; color: #555; line-height: 1.5; margin-bottom: 24px; }
          .btn { display: block; width: 100%; border: 0; border-radius: 10px; background: #2E9E5B; color: #fff; font-size: 16px; font-weight: 700; padding: 15px 18px; cursor: pointer; transition: background .15s; }
          .btn:hover, .btn:active { background: #25844b; }
          .btn:disabled { opacity: .7; cursor: wait; }
          .note { margin-top: 16px; font-size: 12px; color: #777; }
        </style>
      </head>
      <body>
        <main class="card">
          <div class="header">
            <div class="brand">KAIABÍ</div>
            <div class="subtitle">Pagamento Oficial do Pedido</div>
          </div>
          <div class="body">
            <div class="badge">Pedido ##{safe_id}</div>
            <h1>Tudo pronto para finalizar!</h1>
            <p>Toque no botão abaixo para abrir a tela oficial da Kaiabí e escolher sua forma de pagamento (<strong>PIX, Cartão de Crédito, Boleto ou Bônus</strong>).</p>
            <form method="POST" action="#{safe_action}" onsubmit="var b=this.querySelector('button');b.disabled=true;b.textContent='Abrindo pagamento...';">
              <input type="hidden" name="exp" value="#{safe_exp}">
              <input type="hidden" name="sig" value="#{safe_sig}">
              <button type="submit" class="btn">Ir para pagamento do Pedido ##{safe_id}</button>
            </form>
            <div class="note">Ambiente seguro • Redirecionamento direto para kaiabi.com</div>
          </div>
        </main>
      </body>
      </html>
    HTML
  end

  def render_error_html(pedido_id, message)
    safe_id = h(pedido_id)
    safe_msg = h(message)

    <<~HTML
      <!DOCTYPE html>
      <html lang="pt-BR">
      <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>Kaiabí — Pagamento Pedido ##{safe_id}</title>
        <style>
          * { box-sizing: border-box; margin: 0; padding: 0; }
          body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; background: #2d1638; color: #222; min-height: 100vh; display: flex; align-items: center; justify-content: center; padding: 20px; }
          .card { background: #fff; border-radius: 16px; max-width: 420px; width: 100%; overflow: hidden; box-shadow: 0 20px 50px rgba(0,0,0,.35); text-align: center; }
          .header { background: #5B2B6F; padding: 26px 24px 20px; border-bottom: 4px solid #C9B37E; }
          .brand { color: #E5D5A8; font-size: 24px; font-weight: 700; letter-spacing: 3px; }
          .body { padding: 28px 24px 30px; }
          h1 { font-size: 19px; color: #2d1638; margin-bottom: 12px; }
          p { font-size: 14px; color: #555; line-height: 1.5; margin-bottom: 22px; }
          .link { display: inline-block; background: #5B2B6F; color: #fff; text-decoration: none; font-weight: 600; font-size: 14px; padding: 12px 20px; border-radius: 10px; }
        </style>
      </head>
      <body>
        <main class="card">
          <div class="header"><div class="brand">KAIABÍ</div></div>
          <div class="body">
            <h1>Link indisponível</h1>
            <p>#{safe_msg}</p>
            <a class="link" href="https://kaiabi.com/loja">Acessar loja Kaiabí</a>
          </div>
        </main>
      </body>
      </html>
    HTML
  end
end
