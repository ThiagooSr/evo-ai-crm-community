# frozen_string_literal: true

module Whatsapp
  module Providers
    class WhatsappCloudService < Whatsapp::Providers::BaseService
      include Whatsapp::Providers::Concerns::TemplateSync
      class MediaUploadError < StandardError; end
      # Kept for callers and specs written when only audio went through upload.
      AudioUploadError = MediaUploadError

      # Audio MIME types the WhatsApp Cloud Media API accepts as-is (voice notes).
      WHATSAPP_ACCEPTED_AUDIO_MIME = %w[audio/aac audio/mp4 audio/mpeg audio/amr audio/ogg].freeze

      # Meta rejects audio/video uploads over 16 MB.
      WHATSAPP_MAX_MEDIA_BYTES = 16.megabytes

      # Per-type upload limits documented by the Cloud API Media endpoint.
      WHATSAPP_MAX_BYTES_BY_TYPE = {
        'image' => 5.megabytes,
        'video' => 16.megabytes,
        'document' => 100.megabytes
      }.freeze

      # Meta answers a revoked or invalid token with OAuthException 190 over
      # HTTP 400, so the status alone cannot tell a dead credential from a
      # provider that is merely unavailable. Rate limits (4, 17, 32, 613) and
      # transient errors (1, 2) are deliberately absent.
      REJECTED_ERROR_CODES = [10, 102, 190].freeze
      REJECTED_ERROR_CODE_RANGE = (200..299)

      PAYMENT_CTA_URL_REGEX = %r{https://(?:(?:www\.)?cielolink\.com\.br/[^\s<>"'\)\]]+|(?:sandbox\.)?cieloecommerce\.cielo\.com\.br/[^\s<>"'\)\]]+|(?:crm|atendimento)\.kaiabi\.com/(?:api/v1/public/)?pagar/\d+(?:/[0-9a-f-]+|\?[^\s<>"'\)\]]+)?)}i
      CATALOG_TAG_REGEX = /`?\[\s*CATALOGO(?:\s*:\s*(\d+))?\s*\]`?/i
      VITRINE_TAG_REGEX = /`?\[\s*VITRINE(?:\s*:\s*([^\]]+?))?\s*\]`?/i
      PRODUCT_TAG_REGEX = /`?\[\s*PRODUTO\s*:\s*(\d+)\s*\]`?/i
      PIX_ORDER_TAG_REGEX = /`?\[\s*PIX_PEDIDO\s*:\s*(\d+)\s*\]`?/i
      CHECKOUT_FLOW_TAG_REGEX = /`?\[\s*CHECKOUT_FLOW\s*:\s*([a-zA-Z0-9_-]+)\s*\]`?/i
      MEDIA_TOKEN_TAG_REGEX = /`?\[\s*ARQUIVO\s*:\s*(mat_[a-zA-Z0-9_-]+)\s*\]`?/i
      MEDIA_FILE_TAG_REGEX = /`?\[\s*ARQUIVO\s*:\s*(imagem|image|pdf|documento|document|video)\s*\|\s*(https?:\/\/[^\|\s\]`]+)(?:\s*\|\s*([^\]]+?))?\s*\]`?/i

      def send_message(phone_number, message)
        if message.attachments.present?
          send_attachment_message(phone_number, message)
        elsif message.content_type == 'input_select'
          send_interactive_text_message(phone_number, message)
        elsif (flow_msg = extract_checkout_flow_message(message))
          send_checkout_flow_message(phone_number, message, flow_msg)
        elsif (pix_order = extract_pix_order_message(message))
          send_pix_order_details_message(phone_number, message, pix_order)
        elsif (media_files = extract_media_file_messages(message))
          send_media_file_messages(phone_number, message, media_files)
        elsif (product = extract_single_product_message(message))
          send_single_product_message(phone_number, message, product)
        elsif (vitrine = extract_vitrine_message(message))
          send_vitrine_message(phone_number, message, vitrine)
        elsif (catalog = extract_catalog_message(message))
          send_catalog_message(phone_number, message, catalog)
        elsif (cta = extract_payment_cta_url(message))
          send_cta_url_message(phone_number, message, cta)
        else
          send_text_message(phone_number, message)
        end
      end

      def send_template(phone_number, template_info)
        response = HTTParty.post(
          "#{phone_id_path}/messages",
          headers: api_headers,
          body: {
            messaging_product: 'whatsapp',
            **build_recipient_field(phone_number),
            template: template_body_parameters(template_info),
            type: 'template'
          }.to_json
        )

        process_response(response)
      end

      def send_typing_indicator(message_id)
        return false if message_id.blank?

        response = HTTParty.post(
          "#{phone_id_path}/messages",
          headers: api_headers,
          body: {
            messaging_product: 'whatsapp',
            status: 'read',
            message_id: message_id.to_s,
            typing_indicator: { type: 'text' }
          }.to_json,
          timeout: 5
        )
        response.success?
      rescue StandardError => e
        Rails.logger.warn "[WhatsApp Cloud] Typing indicator failed for #{message_id}: #{e.message}"
        false
      end

      def send_reaction(phone_number, message_id, emoji)
        return false if phone_number.blank? || message_id.blank? || emoji.blank?

        response = HTTParty.post(
          "#{phone_id_path}/messages",
          headers: api_headers,
          body: {
            messaging_product: 'whatsapp',
            **build_recipient_field(phone_number),
            type: 'reaction',
            reaction: {
              message_id: message_id.to_s,
              emoji: emoji.to_s
            }
          }.to_json,
          timeout: 5
        )
        response.success?
      rescue StandardError => e
        Rails.logger.warn "[WhatsApp Cloud] Reaction failed for #{message_id}: #{e.message}"
        false
      end

      def sync_templates
        # Expected blank-credential path: `after_create :sync_templates` runs
        # before the Hub `channel_connected` webhook delivers the credentials.
        # Skip quietly (info, not warn) so the real warn below keeps signal value.
        waba_id = whatsapp_channel.provider_config['waba_id'].presence ||
                  whatsapp_channel.provider_config['business_account_id'].presence
        api_key = whatsapp_channel.provider_config['api_key'].presence
        channel_token = whatsapp_channel.provider_config.dig('evolution_hub', 'channel_token').presence
        # In Hub mode the Bearer header carries channel_token (or api_key as fallback);
        # in non-Hub mode the ?access_token= query param needs api_key. Either way,
        # at least one of api_key / channel_token must be present.
        if waba_id.blank? || (api_key.blank? && channel_token.blank?)
          Rails.logger.info(
            "WhatsApp Cloud sync_templates: skipping for channel #{whatsapp_channel.id} — " \
            "credentials not yet available " \
            "(waba_id_present=#{waba_id.present?} api_key_present=#{api_key.present?} channel_token_present=#{channel_token.present?})"
          )
          return
        end

        # When EvoHub proxy is active, authenticate via Authorization: Bearer header.
        # Falling back to ?access_token= query param breaks the Hub's proxy auth.
        url = if MetaBaseUrl.enabled?
                "#{business_account_path}/message_templates"
              else
                "#{business_account_path}/message_templates?access_token=#{api_key}"
              end
        templates = fetch_whatsapp_templates(url)
        if templates.blank?
          Rails.logger.warn(
            "WhatsApp Cloud sync_templates: no templates returned for channel #{whatsapp_channel.id} " \
            "(credentials present — anomaly, expected approved templates from Meta)"
          )
          return
        end

        templates.each do |template_data|
          sync_template_to_database(template_data)
        end
      rescue StandardError => e
        Rails.logger.error "WhatsApp Cloud sync_templates error: #{e.message}"
        Rails.logger.error e.backtrace.join("\n")
      end

      def subscribe_to_webhooks
        return if whatsapp_channel.provider_config['waba_id'].blank?

        HTTParty.post(
          "#{api_base_path}/#{whatsapp_channel.provider_config['waba_id']}/subscribed_apps",
          headers: api_headers
        )
      end

      def unsubscribe_from_webhooks
        return if whatsapp_channel.provider_config['waba_id'].blank?

        HTTParty.delete(
          "#{api_base_path}/#{whatsapp_channel.provider_config['waba_id']}/subscribed_apps",
          headers: api_headers
        )
      end

      def fetch_whatsapp_templates(url)
        response = HTTParty.get(url, headers: api_headers)
        unless response.success?
          Rails.logger.error(
            "WhatsApp Cloud fetch_whatsapp_templates: non-success response " \
            "channel=#{whatsapp_channel.id} status=#{response.code} body=#{response.body.to_s.truncate(500)}"
          )
          return []
        end

        next_url = next_url(response)

        return response['data'] + fetch_whatsapp_templates(next_url) if next_url.present?

        response['data']
      end

      def next_url(response)
        response['paging'] ? response['paging']['next'] : ''
      end

      # Outcome of the credential check: :ok, :rejected (the provider says the
      # credential is bad) or :inconclusive (we could not ask). Raises on a
      # network failure, which the caller classifies.
      def probe_credential
        # Neither the URL nor the config can be logged: the query string
        # carries the access_token and the config is nothing but credentials.
        Rails.logger.info "WhatsApp Cloud validation for channel #{whatsapp_channel.id}"

        response = HTTParty.get(validation_url, headers: api_headers)
        return :ok if response.success?

        Rails.logger.info "WhatsApp Cloud validation failed for channel #{whatsapp_channel.id}: " \
                          "status=#{response.code} body=#{response.body}"
        credential_rejected?(response) ? :rejected : :inconclusive
      end

      def validate_provider_config?
        probe_credential == :ok
      end

      def api_headers
        { 'Authorization' => "Bearer #{meta_bearer_token}",
          'Content-Type' => 'application/json' }
      end

      # When the Evolution Hub is enabled, all Meta calls go through the Hub's
      # transparent proxy at api.evohub.ai/meta/*. The Hub identifies the
      # channel by the channel_token (returned at create time, stored under
      # provider_config['evolution_hub']['channel_token']) and swaps it for
      # the real Meta access_token internally. So we never need to persist
      # the Meta token locally in Hub mode — and we couldn't, since the Hub
      # doesn't expose it.
      def meta_bearer_token
        if MetaBaseUrl.enabled?
          hub_channel_token.presence || whatsapp_channel.provider_config['api_key']
        else
          whatsapp_channel.provider_config['api_key']
        end
      end

      # Returns the Hub channel_token used to authenticate against the Hub's
      # /meta/* proxy. If the stored channel_token is blank (e.g. clobbered to
      # nil by a nested-shape connect webhook), consult EvoHub via
      # get_channel(channel_id) to recover the durable token, persist it back
      # into provider_config (fetch-once, not per-send), and return it. Any
      # failure falls through to nil so the caller can degrade gracefully.
      def hub_channel_token
        token = whatsapp_channel.provider_config.dig('evolution_hub', 'channel_token')
        return token if token.present?

        channel_id = whatsapp_channel.provider_config.dig('evolution_hub', 'channel_id')
        return nil if channel_id.blank?

        fetched = EvolutionHub::Client.new.get_channel(channel_id)['token']
        if fetched.present?
          cfg = whatsapp_channel.provider_config.deep_dup
          (cfg['evolution_hub'] ||= {})['channel_token'] = fetched
          whatsapp_channel.update_column(:provider_config, cfg)
        end
        fetched
      rescue StandardError => e
        Rails.logger.error("[WhatsappCloud] hub channel_token fetch failed: #{e.message}")
        nil
      end

      def media_url(media_id)
        "#{api_base_path}/#{media_id}"
      end

      # Returns the URL prefix INCLUDING the API version (e.g. `.../v23.0`).
      # When the Evolution Hub feature is enabled and configured, returns the
      # Hub's transparent proxy URL instead of graph.facebook.com.
      def api_base_path
        MetaBaseUrl.for(:whatsapp)
      end

      # TODO: See if we can unify the API versions and for both paths and make it consistent with out facebook app API versions
      def phone_id_path
        "#{api_base_path}/#{whatsapp_channel.provider_config['phone_number_id']}"
      end

      def business_account_path
        # Use waba_id for accessing message_templates, fallback to business_account_id for backward compatibility
        waba_id = whatsapp_channel.provider_config['waba_id'] || whatsapp_channel.provider_config['business_account_id']
        "#{api_base_path}/#{waba_id}"
      end

      def send_text_message(phone_number, message)
        body_text = html_to_whatsapp(message.content)
        text_payload = { body: body_text }
        text_payload[:preview_url] = false if body_text.include?('LoginComToken')

        response = HTTParty.post(
          "#{phone_id_path}/messages",
          headers: api_headers,
          body: {
            messaging_product: 'whatsapp',
            context: whatsapp_reply_context(message),
            **build_recipient_field(phone_number),
            text: text_payload,
            type: 'text'
          }.to_json
        )

        process_response(response)
      end

      def send_attachment_message(phone_number, message)
        attachment = message.attachments.first
        type = %w[image audio video].include?(attachment.file_type) ? attachment.file_type : 'document'

        # Audio files are sent via media upload with voice: true
        if type == 'audio'
          send_audio_via_media_upload(phone_number, message, attachment)
        elsif attachment.file.attached?
          send_attachment_via_media_upload(phone_number, message, attachment, type)
        else
          send_attachment_via_link(phone_number, message, attachment, type)
        end
      end

      def template_body_parameters(template_info)
        {
          name: template_info[:name],
          language: {
            policy: 'deterministic',
            code: template_info[:lang_code]
          },
          components: [
            { type: 'body', parameters: template_info[:parameters] },
            *Array(template_info[:button_components])
          ]
        }
      end

      def whatsapp_reply_context(message)
        reply_to = message.content_attributes[:in_reply_to_external_id]
        return nil if reply_to.blank?

        {
          message_id: reply_to
        }
      end

      def send_interactive_text_message(phone_number, message)
        items = extract_interactive_items(message)
        unless interactive_payload_eligible?(message, items)
          Rails.logger.warn(
            "[WhatsApp Cloud] Interactive message #{message.id} not eligible " \
            "(items=#{items.size}, body_len=#{interactive_body_text(message).length}); falling back to text"
          )
          return send_text_fallback_for_interactive(phone_number, message, items)
        end

        payload = create_payload_based_on_items(message, items)
        request_body = {
          messaging_product: 'whatsapp',
          **build_recipient_field(phone_number),
          interactive: payload,
          type: 'interactive'
        }
        reply_context = whatsapp_reply_context(message)
        request_body[:context] = reply_context if reply_context.present?

        response = HTTParty.post(
          "#{phone_id_path}/messages",
          headers: api_headers,
          body: request_body.to_json
        )

        message_id = process_response(response)
        return message_id if message_id.present?

        Rails.logger.warn(
          "[WhatsApp Cloud] Interactive send failed for message #{message.id} " \
          "(#{@last_delivery_error}); falling back to text"
        )
        @last_delivery_error = nil
        send_text_fallback_for_interactive(phone_number, message, items)
      end

      def extract_payment_cta_url(message)
        raw = html_to_whatsapp(message.content.to_s)
        return nil if raw.blank?

        match = raw.match(PAYMENT_CTA_URL_REGEX)
        return nil unless match

        url = match[0].sub(/[.,;!?]+\z/, '')
        cleaned = raw
                  .gsub(/\[[^\]]+\]\(\s*#{Regexp.escape(url)}\s*\)/, '')
                  .gsub(/`?#{Regexp.escape(url)}`?/, '')
                  .gsub(/^[ \t]*(?:🔗|💳|👉)?[ \t]*\*?(?:link(?:\s+clic[aá]vel)?\s+(?:de|para)\s+pagamento|acesse\s+o\s+link(?:\s+para\s+pagar)?|clique\s+no\s+link(?:\s+abaixo)?)\*?[ \t]*:?[ \t]*$/i, '')
                  .gsub(/\n{3,}/, "\n\n")
                  .strip

        cleaned = 'Toque no botão abaixo para finalizar o pagamento do seu pedido com segurança.' if cleaned.blank?
        return nil if cleaned.length > 1024

        pedido_match = raw.match(%r{(?:pedido\s*#?\s*|/pagar/)(\d{3,10})}i)
        header = pedido_match ? "Pedido ##{pedido_match[1]}" : 'Pagamento Kaiabí'

        {
          url: url,
          header: header.truncate(60),
          body: cleaned,
          footer: 'Pagamento seguro Kaiabí',
          display_text: 'Pagar agora'
        }
      end

      def send_cta_url_message(phone_number, message, cta)
        interactive = {
          type: 'cta_url',
          header: { type: 'text', text: cta[:header] },
          body: { text: cta[:body] },
          footer: { text: cta[:footer] },
          action: {
            name: 'cta_url',
            parameters: {
              display_text: cta[:display_text],
              url: cta[:url]
            }
          }
        }

        request_body = {
          messaging_product: 'whatsapp',
          **build_recipient_field(phone_number),
          interactive: interactive,
          type: 'interactive'
        }
        reply_context = whatsapp_reply_context(message)
        request_body[:context] = reply_context if reply_context.present?

        response = HTTParty.post(
          "#{phone_id_path}/messages",
          headers: api_headers,
          body: request_body.to_json
        )

        message_id = process_response(response)
        return message_id if message_id.present?

        Rails.logger.warn(
          "[WhatsApp Cloud] CTA URL send failed for message #{message.id} " \
          "(#{@last_delivery_error}); falling back to text"
        )
        @last_delivery_error = nil
        send_text_message(phone_number, message)
      end

      def extract_catalog_message(message)
        raw = html_to_whatsapp(message.content.to_s)
        match = raw.match(CATALOG_TAG_REGEX)
        return nil unless match

        body = raw.gsub(CATALOG_TAG_REGEX, '').gsub(/\n{3,}/, "\n\n").strip
        body = 'Confira nossos produtos no catálogo abaixo e adicione ao carrinho o que desejar! 😊' if body.blank?
        return nil if body.length > 1024

        {
          body: body,
          footer: 'Loja oficial Kaiabí',
          thumbnail_product_retailer_id: match[1].presence
        }
      end

      def send_catalog_message(phone_number, message, catalog)
        action = { name: 'catalog_message' }
        if catalog[:thumbnail_product_retailer_id].present?
          action[:parameters] = { thumbnail_product_retailer_id: catalog[:thumbnail_product_retailer_id] }
        end

        interactive = {
          type: 'catalog_message',
          body: { text: catalog[:body] },
          footer: { text: catalog[:footer] },
          action: action
        }

        request_body = {
          messaging_product: 'whatsapp',
          **build_recipient_field(phone_number),
          interactive: interactive,
          type: 'interactive'
        }
        reply_context = whatsapp_reply_context(message)
        request_body[:context] = reply_context if reply_context.present?

        response = HTTParty.post(
          "#{phone_id_path}/messages",
          headers: api_headers,
          body: request_body.to_json
        )

        message_id = process_response(response)
        return message_id if message_id.present?

        Rails.logger.warn(
          "[WhatsApp Cloud] Catalog message send failed for message #{message.id} " \
          "(#{@last_delivery_error}); falling back to text"
        )
        @last_delivery_error = nil
        send_plain_text_fallback(phone_number, message, catalog[:body])
      end

      def send_plain_text_fallback(phone_number, message, body_text)
        response = HTTParty.post(
          "#{phone_id_path}/messages",
          headers: api_headers,
          body: {
            messaging_product: 'whatsapp',
            context: whatsapp_reply_context(message),
            **build_recipient_field(phone_number),
            text: { body: body_text },
            type: 'text'
          }.to_json
        )

        process_response(response)
      end

      def extract_vitrine_message(message)
        raw = html_to_whatsapp(message.content.to_s)
        match = raw.match(VITRINE_TAG_REGEX)
        return nil unless match

        categoria = match[1].to_s.strip
        body = raw.gsub(VITRINE_TAG_REGEX, '').gsub(/\n{3,}/, "\n\n").strip
        body = "Confira os produtos da linha #{categoria.presence || 'Kaiabí'} abaixo e adicione ao carrinho! 😊" if body.blank?
        return nil if body.length > 1024

        header = categoria.present? ? "Vitrine — #{categoria}".truncate(60) : 'Vitrine Kaiabí'
        {
          categoria: categoria,
          header: header,
          body: body,
          footer: 'Loja oficial Kaiabí'
        }
      end

      def send_vitrine_message(phone_number, message, vitrine)
        catalog_id = ENV['META_CATALOG_ID'].to_s.strip.presence ||
                     whatsapp_channel.provider_config['catalog_id'].to_s.strip.presence
        sections = catalog_id.present? ? fetch_vitrine_sections(vitrine[:categoria]) : []

        if catalog_id.blank? || sections.empty?
          Rails.logger.info "[WhatsApp Cloud] Vitrine fallback to catalog_message (catalog_id=#{catalog_id.present?}, sections=#{sections.size})"
          return send_catalog_message(phone_number, message, { body: vitrine[:body], footer: vitrine[:footer], thumbnail_product_retailer_id: nil })
        end

        interactive = {
          type: 'product_list',
          header: { type: 'text', text: vitrine[:header] },
          body: { text: vitrine[:body] },
          footer: { text: vitrine[:footer] },
          action: {
            catalog_id: catalog_id,
            sections: sections
          }
        }

        request_body = {
          messaging_product: 'whatsapp',
          **build_recipient_field(phone_number),
          interactive: interactive,
          type: 'interactive'
        }
        reply_context = whatsapp_reply_context(message)
        request_body[:context] = reply_context if reply_context.present?

        response = HTTParty.post(
          "#{phone_id_path}/messages",
          headers: api_headers,
          body: request_body.to_json
        )

        message_id = process_response(response)
        return message_id if message_id.present?

        Rails.logger.warn(
          "[WhatsApp Cloud] Vitrine product_list failed for message #{message.id} " \
          "(#{@last_delivery_error}); falling back to catalog_message"
        )
        @last_delivery_error = nil
        send_catalog_message(phone_number, message, { body: vitrine[:body], footer: vitrine[:footer], thumbnail_product_retailer_id: nil })
      end

      def fetch_vitrine_sections(categoria)
        base_url = ENV.fetch('KAIABI_MCP_PEDIDOS_URL', 'http://evo-mcp-pedidos:3007').sub(%r{/*$}, '')
        resp = HTTParty.get(
          "#{base_url}/internal/catalogo/vitrine",
          query: { categoria: categoria },
          timeout: 15
        )
        return [] unless resp.success?

        parsed = JSON.parse(resp.body.to_s)
        Array(parsed['sections'])
      rescue StandardError => e
        Rails.logger.warn "[WhatsApp Cloud] Failed to fetch vitrine sections (#{categoria}): #{e.message}"
        []
      end

      def extract_single_product_message(message)
        raw = html_to_whatsapp(message.content.to_s)
        match = raw.match(PRODUCT_TAG_REGEX)
        return nil unless match

        product_id = match[1].to_s.strip
        body = raw.gsub(PRODUCT_TAG_REGEX, '').gsub(/\n{3,}/, "\n\n").strip
        body = 'Confira os detalhes deste produto abaixo e adicione ao carrinho se desejar! 😊' if body.blank?

        {
          product_retailer_id: product_id,
          body: body,
          footer: 'Loja oficial Kaiabí'
        }
      end

      def send_single_product_message(phone_number, message, product)
        catalog_id = ENV['META_CATALOG_ID'].to_s.strip.presence ||
                     whatsapp_channel.provider_config['catalog_id'].to_s.strip.presence

        if catalog_id.blank? || product[:body].length > 1024
          return send_plain_text_fallback(phone_number, message, product[:body])
        end

        interactive = {
          type: 'product',
          body: { text: product[:body] },
          footer: { text: product[:footer] },
          action: {
            catalog_id: catalog_id,
            product_retailer_id: product[:product_retailer_id]
          }
        }

        request_body = {
          messaging_product: 'whatsapp',
          **build_recipient_field(phone_number),
          interactive: interactive,
          type: 'interactive'
        }
        reply_context = whatsapp_reply_context(message)
        request_body[:context] = reply_context if reply_context.present?

        response = HTTParty.post(
          "#{phone_id_path}/messages",
          headers: api_headers,
          body: request_body.to_json
        )

        message_id = process_response(response)
        return message_id if message_id.present?

        Rails.logger.warn(
          "[WhatsApp Cloud] Single product card failed for message #{message.id} " \
          "(sku=#{product[:product_retailer_id]}, err=#{@last_delivery_error}); falling back to text"
        )
        @last_delivery_error = nil
        send_plain_text_fallback(phone_number, message, product[:body])
      end

      def extract_pix_order_message(message)
        raw = html_to_whatsapp(message.content.to_s)
        match = raw.match(PIX_ORDER_TAG_REGEX)
        return nil unless match

        pedido_id = match[1].to_s.strip
        body = raw.gsub(PIX_ORDER_TAG_REGEX, '').gsub(/\n{3,}/, "\n\n").strip
        body = "Pedido ##{pedido_id} criado! Toque no botão abaixo para copiar o código Pix e finalizar o pagamento. 😊" if body.blank?
        return nil if body.length > 1024

        { pedido_id: pedido_id, body: body }
      end

      def fetch_pix_order_payload(pedido_id)
        base_url = ENV.fetch('KAIABI_MCP_PEDIDOS_URL', 'http://evo-mcp-pedidos:3007').sub(%r{/*$}, '')
        resp = HTTParty.get("#{base_url}/internal/cielo/pix/#{pedido_id}", timeout: 15)
        return nil unless resp.success?

        parsed = JSON.parse(resp.body.to_s)
        parsed['ok'] == true ? parsed : nil
      rescue StandardError => e
        Rails.logger.warn "[WhatsApp Cloud] Failed to fetch Pix payload for pedido ##{pedido_id}: #{e.message}"
        nil
      end

      def send_pix_order_details_message(phone_number, message, pix_order)
        pedido_id = pix_order[:pedido_id]
        dados = fetch_pix_order_payload(pedido_id)
        if dados.blank? || dados['qr_code_string'].blank?
          return send_plain_text_fallback(phone_number, message, pix_order[:body])
        end

        qr_code = dados['qr_code_string'].to_s.strip
        valor_centavos = dados['valor_centavos'].to_i
        payment_id = dados['payment_id'].to_s.strip
        pix_key = (dados['pix_key'].presence || ENV['CIELO_PIX_KEY']).to_s.strip
        pix_key_type = (dados['pix_key_type'].presence || ENV['CIELO_PIX_KEY_TYPE'] || 'CNPJ').to_s.strip.upcase
        merchant_name = (dados['merchant_name'].presence || ENV['CIELO_MERCHANT_NAME'] || 'Kaiabi').to_s.strip

        schedule_pix_status_polling(payment_id, pedido_id, message)

        if pix_key.blank? || valor_centavos <= 0
          return send_plain_text_fallback(phone_number, message, "#{pix_order[:body]}\n\n*Pix Copia e Cola:*\n#{qr_code}")
        end

        interactive = {
          type: 'order_details',
          body: { text: pix_order[:body] },
          footer: { text: 'Pagamento via Pix • Kaiabí' },
          action: {
            name: 'review_and_pay',
            parameters: {
              reference_id: "pedido-#{pedido_id}",
              payment_type: 'br',
              type: 'physical-goods',
              payment_settings: [
                {
                  type: 'pix_dynamic_code',
                  pix_dynamic_code: {
                    code: qr_code,
                    merchant_name: merchant_name,
                    key: pix_key,
                    key_type: pix_key_type
                  }
                }
              ],
              currency: 'BRL',
              total_amount: { value: valor_centavos, offset: 100 },
              order: {
                status: 'pending',
                items: [
                  {
                    name: "Pedido ##{pedido_id} — Kaiabí",
                    amount: { value: valor_centavos, offset: 100 },
                    quantity: 1
                  }
                ],
                subtotal: { value: valor_centavos, offset: 100 }
              }
            }
          }
        }

        request_body = {
          messaging_product: 'whatsapp',
          **build_recipient_field(phone_number),
          interactive: interactive,
          type: 'interactive'
        }
        reply_context = whatsapp_reply_context(message)
        request_body[:context] = reply_context if reply_context.present?

        response = HTTParty.post(
          "#{phone_id_path}/messages",
          headers: api_headers,
          body: request_body.to_json
        )

        message_id = process_response(response)
        return message_id if message_id.present?

        Rails.logger.warn(
          "[WhatsApp Cloud] Order details Pix failed for message #{message.id} " \
          "(#{@last_delivery_error}); falling back to plain Pix Copia e Cola"
        )
        @last_delivery_error = nil
        send_plain_text_fallback(phone_number, message, "#{pix_order[:body]}\n\n*Pix Copia e Cola:*\n#{qr_code}")
      end

      def schedule_pix_status_polling(payment_id, pedido_id, message)
        return if payment_id.blank?

        conv_id = message.respond_to?(:conversation_id) ? message.conversation_id : nil
        Cielo::CheckPixStatusJob.set(wait: 20.seconds).perform_later(payment_id, pedido_id, conv_id, 1)
      rescue StandardError => e
        Rails.logger.warn "[WhatsApp Cloud] Failed to enqueue CheckPixStatusJob for pedido ##{pedido_id}: #{e.message}"
      end

      def extract_checkout_flow_message(message)
        raw = html_to_whatsapp(message.content.to_s)
        match = raw.match(CHECKOUT_FLOW_TAG_REGEX)
        return nil unless match

        flow_token = match[1].to_s.strip
        body = raw.gsub(CHECKOUT_FLOW_TAG_REGEX, '').gsub(/\n{3,}/, "\n\n").strip
        body = 'Toque no botão abaixo para escolher o endereço, frete e forma de pagamento em uma única tela! 😊' if body.blank?

        { flow_token: flow_token, body: body }
      end

      def send_checkout_flow_message(phone_number, message, flow_msg)
        flow_id = ENV['META_CHECKOUT_FLOW_ID'].to_s.strip.presence ||
                  whatsapp_channel.provider_config['checkout_flow_id'].to_s.strip.presence

        if flow_id.blank? || flow_msg[:body].length > 1024
          return send_plain_text_fallback(phone_number, message, flow_msg[:body])
        end

        parameters = {
          flow_message_version: '3',
          flow_token: flow_msg[:flow_token],
          flow_id: flow_id,
          flow_cta: 'Finalizar pedido',
          flow_action: 'data_exchange'
        }
        flow_mode = ENV['META_CHECKOUT_FLOW_MODE'].to_s.strip
        parameters[:mode] = flow_mode if %w[draft published].include?(flow_mode)

        interactive = {
          type: 'flow',
          header: { type: 'text', text: 'Entrega e Pagamento' },
          body: { text: flow_msg[:body] },
          footer: { text: 'Checkout rápido Kaiabí' },
          action: {
            name: 'flow',
            parameters: parameters
          }
        }

        request_body = {
          messaging_product: 'whatsapp',
          **build_recipient_field(phone_number),
          interactive: interactive,
          type: 'interactive'
        }
        reply_context = whatsapp_reply_context(message)
        request_body[:context] = reply_context if reply_context.present?

        response = HTTParty.post(
          "#{phone_id_path}/messages",
          headers: api_headers,
          body: request_body.to_json
        )

        message_id = process_response(response)
        return message_id if message_id.present?

        Rails.logger.warn(
          "[WhatsApp Cloud] Checkout Flow send failed for message #{message.id} " \
          "(#{@last_delivery_error}); falling back to text"
        )
        @last_delivery_error = nil
        send_plain_text_fallback(phone_number, message, flow_msg[:body])
      end

      def extract_media_file_messages(message)
        return nil unless message.outgoing?

        # Message não tem outgoing_content neste CRM: ler content como os outros extratores.
        raw = html_to_whatsapp(message.content.to_s)
        return nil if raw.blank?

        files = []

        # 1. Tokens opacos [ARQUIVO:mat_<hex>] (evita que evo-processor remova URLs da mensagem)
        raw.scan(MEDIA_TOKEN_TAG_REGEX).first(5).each do |match_arr|
          token = match_arr.first.to_s.strip
          resolved = fetch_media_token_from_mcp(token)
          next unless resolved

          files << resolved
        end

        # 2. Fallback legado [ARQUIVO:tipo|url|nome]
        raw.scan(MEDIA_FILE_TAG_REGEX).first(5 - files.size).each do |raw_type, raw_url, raw_name|
          wa_type = case raw_type.to_s.downcase
                    when 'imagem', 'image' then 'image'
                    when 'video' then 'video'
                    else 'document'
                    end
          # strip_tags (em html_to_whatsapp) escapa "&" como "&amp;": desfazer na URL.
          clean_url = CGI.unescapeHTML(raw_url.to_s.strip)
          direct_url = normalize_google_drive_download_url(clean_url)
          filename = raw_name.to_s.strip.presence || default_media_filename(clean_url, wa_type)
          files << { type: wa_type, url: direct_url, original_url: clean_url, filename: filename }
        end

        return nil if files.empty?

        body = raw
               .gsub(MEDIA_TOKEN_TAG_REGEX, '')
               .gsub(MEDIA_FILE_TAG_REGEX, '')
               .gsub(/\n{3,}/, "\n\n")
               .strip
        { body: body, files: files }
      end

      def fetch_media_token_from_mcp(token)
        return nil if token.blank?

        mcp_url = ENV.fetch('KAIABI_MCP_PEDIDOS_URL', 'http://evo-mcp-pedidos:3007').sub(%r{/*$}, '')
        response = HTTParty.get("#{mcp_url}/internal/materiais/arquivo/#{CGI.escape(token)}", timeout: 5)
        return nil unless response.success?

        data = JSON.parse(response.body)
        return nil unless data['ok'] && data['url'].present?

        clean_url = data['url'].to_s.strip
        wa_type = %w[image document video].include?(data['type'].to_s) ? data['type'].to_s : 'document'
        {
          type: wa_type,
          url: normalize_google_drive_download_url(clean_url),
          original_url: clean_url,
          filename: data['filename'].to_s.strip.presence || default_media_filename(clean_url, wa_type)
        }
      rescue StandardError => e
        Rails.logger.warn "[WhatsApp Cloud] Failed to resolve media token #{token}: #{e.class} - #{e.message}"
        nil
      end

      def normalize_google_drive_download_url(url)
        if (m = url.match(%r{https?://drive\.google\.com/file/d/([^/?#]+)}i))
          "https://drive.google.com/uc?export=download&id=#{m[1]}"
        elsif (m = url.match(%r{https?://drive\.google\.com/open\?id=([^&#]+)}i))
          "https://drive.google.com/uc?export=download&id=#{m[1]}"
        else
          url
        end
      end

      def default_media_filename(url, wa_type)
        base = File.basename(URI.parse(url).path.to_s)
        return base if base.present? && base.include?('.')

        wa_type == 'document' ? 'material-kaiabi.pdf' : 'material-kaiabi'
      rescue URI::InvalidURIError
        wa_type == 'document' ? 'material-kaiabi.pdf' : 'material-kaiabi'
      end

      def send_media_file_messages(phone_number, message, media_payload)
        body = media_payload[:body].to_s
        files = media_payload[:files]
        last_message_id = nil

        # Se o texto exceder o limite de 1024 chars da legenda do WhatsApp, envia o texto antes e a mídia sem legenda.
        caption_for_first = body
        if body.length > 1024
          last_message_id = send_plain_text_fallback(phone_number, message, body)
          caption_for_first = ''
        end

        files.each_with_index do |file, idx|
          media_obj = { link: file[:url] }
          caption = idx.zero? ? caption_for_first : ''
          media_obj[:caption] = caption if caption.present?
          media_obj[:filename] = file[:filename] if file[:type] == 'document' && file[:filename].present?

          request_body = {
            messaging_product: 'whatsapp',
            **build_recipient_field(phone_number),
            type: file[:type],
            file[:type] => media_obj
          }
          if idx.zero?
            reply_context = whatsapp_reply_context(message)
            request_body[:context] = reply_context if reply_context.present?
          end

          response = HTTParty.post(
            "#{phone_id_path}/messages",
            headers: api_headers,
            body: request_body.to_json
          )

          msg_id = process_response(response)
          if msg_id.present?
            last_message_id = msg_id
          else
            Rails.logger.warn(
              "[WhatsApp Cloud] Media tag send failed for message #{message.id} " \
              "(type=#{file[:type]}, url=#{file[:url]}, err=#{@last_delivery_error}); falling back to link"
            )
            @last_delivery_error = nil
            fallback_parts = []
            fallback_parts << caption if caption.present?
            fallback_parts << "📎 #{file[:filename]}: #{file[:original_url]}"
            last_message_id = send_plain_text_fallback(phone_number, message, fallback_parts.join("\n\n"))
          end
        end

        last_message_id
      end

      def send_text_fallback_for_interactive(phone_number, message, items)
        fallback_text = format_interactive_fallback_text(message, items)
        request_body = {
          messaging_product: 'whatsapp',
          **build_recipient_field(phone_number),
          text: { body: fallback_text },
          type: 'text'
        }
        reply_context = whatsapp_reply_context(message)
        request_body[:context] = reply_context if reply_context.present?

        response = HTTParty.post(
          "#{phone_id_path}/messages",
          headers: api_headers,
          body: request_body.to_json
        )

        process_response(response)
      end

      def create_template(template_data)
        Rails.logger.info "WhatsApp Cloud create_template request URL: #{business_account_path}/message_templates"
        Rails.logger.info "WhatsApp Cloud create_template request headers: #{api_headers.inspect}"

        # Processar componentes para adicionar examples quando necessário
        processed_components = process_template_components(template_data['components'])

        request_body = {
          name: template_data['name'],
          category: template_data['category'],
          language: template_data['language'],
          components: processed_components
        }

        # Adicionar message_send_ttl_seconds apenas se fornecido
        if template_data['message_send_ttl_seconds'].present?
          request_body[:message_send_ttl_seconds] =
            template_data['message_send_ttl_seconds']
        end

        Rails.logger.info "WhatsApp Cloud create_template request body: #{request_body.to_json}"

        # Garantir encoding UTF-8 correto
        json_body = ensure_utf8_encoding(request_body.to_json)

        response = HTTParty.post(
          "#{business_account_path}/message_templates",
          headers: api_headers,
          body: json_body
        )

        Rails.logger.info "WhatsApp Cloud create_template response status: #{response.code}"
        Rails.logger.info "WhatsApp Cloud create_template response body: #{response.body}"

        unless response.success?
          error_details = parse_whatsapp_error(response)
          Rails.logger.error "WhatsApp template creation failed: #{error_details}"
          raise StandardError, error_details
        end

        # Atualizar a lista de templates após criar um novo
        sync_templates
        whatsapp_channel.message_templates.reload.find_by(name: template_data['name']) ||
          whatsapp_channel.message_templates.order(created_at: :desc).first
      end

      def update_template(template_id, template_data)
        Rails.logger.info '=== UPDATE WHATSAPP TEMPLATE START ==='
        Rails.logger.info "WhatsApp Cloud update_template template_id: #{template_id}"
        Rails.logger.info "WhatsApp Cloud update_template template_data: #{template_data.inspect}"

        template = find_template_by_id(template_id)
        validate_template_editable(template)

        # Para editar templates, usar o endpoint específico do template
        update_url = "#{api_base_path}/#{template_id}"
        Rails.logger.info "WhatsApp Cloud update_template request URL: #{update_url}"
        Rails.logger.info "WhatsApp Cloud update_template request headers: #{api_headers.inspect}"

        request_body = build_update_request_body(template, template_data)
        validate_update_request_body(request_body)

        Rails.logger.info "WhatsApp Cloud update_template request body: #{request_body.to_json}"

        response = send_update_request(update_url, request_body)
        handle_update_response(response, template_id)
      end

      def delete_template(template_id)
        Rails.logger.info '=== DELETE WHATSAPP TEMPLATE START ==='
        Rails.logger.info "WhatsApp Cloud delete_template template_id: #{template_id}"

        template = whatsapp_channel.message_templates.find { |t| t['id'] == template_id }
        if template.blank?
          Rails.logger.warn "Template not found with ID: #{template_id}, considering as already deleted"
          return true
        end

        Rails.logger.info "Found template to delete: #{template['name']} (#{template['language']})"
        Rails.logger.info "WhatsApp Cloud delete_template request URL: #{business_account_path}/message_templates"
        Rails.logger.info "WhatsApp Cloud delete_template request headers: #{api_headers.inspect}"

        request_body = { name: template['name'] }
        Rails.logger.info "WhatsApp Cloud delete_template request body: #{request_body.to_json}"

        response = HTTParty.delete(
          "#{business_account_path}/message_templates",
          headers: api_headers,
          body: request_body.to_json
        )

        handle_delete_response(response)
      end

      private

      def credential_rejected?(response)
        return true if [401, 403].include?(response.code)

        code = meta_error_code(response)
        return false if code.nil?

        REJECTED_ERROR_CODES.include?(code) || REJECTED_ERROR_CODE_RANGE.cover?(code)
      end

      # Parses the body itself when HTTParty did not: an error response without
      # a JSON content-type still carries the code that says whether the
      # credential is dead.
      def meta_error_code(response)
        body = response.parsed_response
        body = JSON.parse(response.body.to_s) unless body.is_a?(Hash)
        code = body.dig('error', 'code')
        code.to_s.match?(/\A\d+\z/) ? code.to_i : nil
      rescue StandardError
        nil
      end

      def validation_url
        return "#{business_account_path}/message_templates" if MetaBaseUrl.enabled?

        "#{business_account_path}/message_templates?access_token=#{whatsapp_channel.provider_config['api_key']}"
      end

      def build_recipient_field(phone_or_bsuid)
        if phone_or_bsuid.present? && phone_or_bsuid.match?(RegexHelper::BSUID_REGEX)
          { recipient: phone_or_bsuid }
        else
          { to: phone_or_bsuid }
        end
      end

      # Send audio message via media upload endpoint with voice: true
      def send_audio_via_media_upload(phone_number, message, attachment)
        started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        mime_type = detect_attachment_mime_type(attachment)
        filename = attachment.file.filename.to_s
        Rails.logger.info(
          "Sending audio via media upload for message #{message.id} " \
          "(mime_type=#{mime_type}, filename=#{filename})"
        )

        # Download attachment to temporary file
        temp_file = download_attachment_to_temp(attachment)
        upload_path = temp_file.path
        upload_mime = mime_type
        converted_path = nil

        begin
          # WhatsApp Cloud rejects browser voice notes (audio/webm): the Media
          # API only accepts aac/mp4/mpeg/amr/ogg. Transcode any non-accepted
          # container to OGG/Opus (the format WhatsApp expects for voice notes)
          # before upload — ffmpeg ships in the image (docker/Dockerfile) and the
          # conversion is done by Whatsapp::AudioConverterService. Accepted
          # formats pass through untouched.
          if transcode_required?(mime_type, temp_file.path)
            converted_path = Whatsapp::AudioConverterService.convert_to_ogg_opus(temp_file.path)
            upload_path = converted_path
            upload_mime = 'audio/ogg'
            Rails.logger.info(
              "Transcoded audio #{mime_type} -> audio/ogg for WhatsApp Cloud (message #{message.id})"
            )
          end

          media_id = upload_media_to_whatsapp(upload_path, upload_mime)
          if media_id.blank?
            record_upload_failure(message, 'WHATSAPP_CLOUD_AUDIO_UPLOAD_FAILED - upload returned no media id')
            return
          end

          # Send message with media_id and voice: true
          response = HTTParty.post(
            "#{phone_id_path}/messages",
            headers: api_headers,
            body: {
              messaging_product: 'whatsapp',
              context: whatsapp_reply_context(message),
              **build_recipient_field(phone_number),
              type: 'audio',
              audio: {
                id: media_id,
                voice: true
              }
            }.to_json
          )

          process_response(response)
        rescue Whatsapp::AudioConverterService::ConversionError => e
          record_upload_failure(message, "WHATSAPP_CLOUD_AUDIO_TRANSCODE_FAILED - #{e.message}")
          nil
        rescue MediaUploadError => e
          record_upload_failure(message, e.message)
          nil
        ensure
          # Clean up temporary files. close! also releases the Tempfile handle,
          # which rm_f on its path alone would leak until GC.
          temp_file&.close!
          FileUtils.rm_f(converted_path) if converted_path

          duration_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at) * 1000).round
          Rails.logger.info("WhatsApp Cloud audio send finished message_id=#{message.id} duration_ms=#{duration_ms}")
        end
      end

      # Send image/video/document by uploading the bytes to Meta first and
      # referencing the returned media id. Sending a link instead makes Meta
      # fetch the file from BACKEND_URL asynchronously, and when that fetch
      # does not complete in time the message fails later with 131053
      # ("Your server hosting media content did not respond back in time")
      # even though our server never saw the request.
      def send_attachment_via_media_upload(phone_number, message, attachment, type)
        mime_type = detect_attachment_mime_type(attachment)
        temp_file = download_attachment_to_temp(attachment)

        media_id = upload_media_to_whatsapp(
          temp_file.path,
          mime_type,
          max_bytes: WHATSAPP_MAX_BYTES_BY_TYPE.fetch(type, WHATSAPP_MAX_MEDIA_BYTES),
          error_prefix: 'WHATSAPP_CLOUD_MEDIA_UPLOAD_FAILED'
        )
        if media_id.blank?
          record_upload_failure(message, 'WHATSAPP_CLOUD_MEDIA_UPLOAD_FAILED - upload returned no media id')
          return
        end

        type_content = { id: media_id }
        type_content[:caption] = html_to_whatsapp(message.content.to_s) if message.content.present?
        type_content[:filename] = attachment.file.filename.to_s if type == 'document'

        response = HTTParty.post(
          "#{phone_id_path}/messages",
          headers: api_headers,
          body: {
            messaging_product: 'whatsapp',
            context: whatsapp_reply_context(message),
            **build_recipient_field(phone_number),
            type: type,
            type.to_sym => type_content
          }.to_json
        )

        process_response(response)
      rescue MediaUploadError => e
        record_upload_failure(message, e.message)
        nil
      ensure
        temp_file&.close!
      end

      # Link-based send, kept for attachments without a stored file.
      def send_attachment_via_link(phone_number, message, attachment, type)
        type_content = {
          'link': attachment.download_url
        }
        type_content['caption'] = html_to_whatsapp(message.content.to_s) unless %w[audio sticker].include?(type)
        type_content['filename'] = attachment.file.filename if type == 'document'

        response = HTTParty.post(
          "#{phone_id_path}/messages",
          headers: api_headers,
          body: {
            messaging_product: 'whatsapp',
            context: whatsapp_reply_context(message),
            **build_recipient_field(phone_number),
            type: type,
            type.to_sym => type_content
          }.to_json
        )

        process_response(response)
      end

      # Download ActiveStorage attachment to temporary file
      def download_attachment_to_temp(attachment)
        require 'tempfile'

        temp_file = Tempfile.new(['attachment', File.extname(attachment.file.filename.to_s)])
        temp_file.binmode

        # Download blob content
        attachment.file.blob.download do |chunk|
          temp_file.write(chunk)
        end

        temp_file.rewind
        temp_file
      end

      # Upload media file to WhatsApp Cloud API
      # Returns media_id for use in messages
      def upload_media_to_whatsapp(file_path, content_type, max_bytes: WHATSAPP_MAX_MEDIA_BYTES,
                                   error_prefix: 'WHATSAPP_CLOUD_AUDIO_UPLOAD_FAILED')
        Rails.logger.info "Uploading media to WhatsApp: #{file_path} (mime_type=#{content_type})"

        validate_media_size!(file_path, max_bytes, error_prefix)

        # Prepare multipart form data
        response = File.open(file_path, 'rb') do |file_io|
          HTTParty.post(
            "#{phone_id_path}/media",
            headers: { 'Authorization' => "Bearer #{meta_bearer_token}" },
            multipart: true,
            body: {
              messaging_product: 'whatsapp',
              type: content_type,
              file: file_io
            }
          )
        end

        Rails.logger.info "Media upload response: #{response.code} - #{response.body}"

        unless response.success?
          error_details = parse_whatsapp_error(response)
          prefixed_error = "#{error_prefix} - #{error_details}"
          Rails.logger.error "Media upload failed: #{prefixed_error}"
          raise MediaUploadError, prefixed_error
        end

        media_id = response.parsed_response['id']
        Rails.logger.info "Media uploaded successfully: #{media_id}"
        media_id
      end

      def detect_attachment_mime_type(attachment)
        attachment&.file&.blob&.content_type.presence || 'application/octet-stream'
      end

      # Fail with an actionable reason instead of Meta's generic error: the
      # transcode can grow the file past the limit.
      def validate_media_size!(file_path, max_bytes, error_prefix)
        size = File.size(file_path)
        return if size <= max_bytes

        raise MediaUploadError, "#{error_prefix} - file is #{size} bytes, over the #{max_bytes} byte limit"
      end

      def whatsapp_accepted_audio?(mime_type)
        WHATSAPP_ACCEPTED_AUDIO_MIME.include?(base_mime_type(mime_type))
      end

      def base_mime_type(mime_type)
        mime_type.to_s.split(';').first.to_s.strip.downcase
      end

      # Of the accepted containers, Meta takes OGG only with the Opus codec, so
      # an OGG carrying Vorbis is still rejected with (#100). Probe it and
      # transcode when it is not Opus. A probe that comes back empty keeps the
      # pass-through it has today rather than re-encoding a working file.
      def transcode_required?(mime_type, path)
        return true unless whatsapp_accepted_audio?(mime_type)
        return false unless base_mime_type(mime_type) == 'audio/ogg'

        codec = Whatsapp::AudioConverterService.audio_codec(path)
        codec.present? && codec != 'opus'
      end

      # Only records the reason; SendOnWhatsappService marks the status, like
      # every other failure path in this provider.
      def record_upload_failure(message, error_message)
        Rails.logger.error("WhatsApp Cloud media send failed for message #{message&.id}: #{error_message}")
        @last_delivery_error = error_message
      end

      def find_template_by_id(template_id)
        template = whatsapp_channel.message_templates.find { |t| t['id'] == template_id }
        if template.blank?
          Rails.logger.error "Template not found with ID: #{template_id}"
          raise StandardError, "Template not found with ID: #{template_id}"
        end
        template
      end

      def validate_template_editable(template)
        Rails.logger.info "Found template: #{template['name']} (#{template['language']}) - Status: #{template['status']}"

        editable_statuses = %w[APPROVED REJECTED PAUSED]
        return if editable_statuses.include?(template['status'])

        error_msg = "Template cannot be edited. Current status: #{template['status']}. " \
                    'Only templates with status APPROVED, REJECTED, or PAUSED can be edited.'
        Rails.logger.error error_msg
        raise StandardError, error_msg
      end

      def build_update_request_body(template, template_data)
        request_body = {}

        # Só incluir category se foi fornecida e é diferente da atual
        if template_data['category'].present? && template_data['category'] != template['category']
          if template['status'] == 'APPROVED'
            Rails.logger.warn 'Cannot change category of approved template. Skipping category update.'
          else
            request_body[:category] = template_data['category']
          end
        end

        # Sempre incluir components se fornecidos
        if template_data['components'].present?
          processed_components = process_template_components(template_data['components'])
          request_body[:components] = processed_components
        end

        # Adicionar message_send_ttl_seconds apenas se fornecido
        if template_data['message_send_ttl_seconds'].present?
          request_body[:message_send_ttl_seconds] =
            template_data['message_send_ttl_seconds']
        end

        request_body
      end

      def validate_update_request_body(request_body)
        return unless request_body.empty?

        error_msg = 'No valid fields to update. You can only update category (for non-approved templates) and components.'
        Rails.logger.warn error_msg
        raise StandardError, error_msg
      end

      def send_update_request(update_url, request_body)
        json_body = ensure_utf8_encoding(request_body.to_json)

        HTTParty.post(
          update_url,
          headers: api_headers,
          body: json_body
        )
      end

      def handle_update_response(response, template_id)
        Rails.logger.info "WhatsApp Cloud update_template response status: #{response.code}"
        Rails.logger.info "WhatsApp Cloud update_template response body: #{response.body}"

        unless response.success?
          error_details = parse_whatsapp_error(response)
          Rails.logger.error "WhatsApp template update failed: #{error_details}"

          # Tratar erro específico de conteúdo existente no idioma
          if response.body.include?('2388024') || response.body.include?('existe conte')
            error_msg = 'Cannot update template: Content already exists in this language. ' \
                        'WhatsApp templates with the same name and language cannot be modified. ' \
                        'Consider creating a new template with a different name.'
            raise StandardError, error_msg
          end

          raise StandardError, error_details
        end

        # Atualizar a lista de templates após a atualização
        Rails.logger.info 'Syncing templates after update...'
        sync_templates
        updated_template = whatsapp_channel.message_templates.find { |t| t['id'] == template_id }
        Rails.logger.info '=== UPDATE WHATSAPP TEMPLATE END ==='
        updated_template
      end

      def handle_delete_response(response)
        Rails.logger.info "WhatsApp Cloud delete_template response status: #{response.code}"
        Rails.logger.info "WhatsApp Cloud delete_template response body: #{response.body}"

        unless response.success?
          error_details = parse_whatsapp_error(response)
          Rails.logger.error "WhatsApp template deletion failed: #{error_details}"
          raise StandardError, error_details
        end

        Rails.logger.info 'Syncing templates after delete...'
        sync_templates
        Rails.logger.info '=== DELETE WHATSAPP TEMPLATE END ==='
        true
      end

      def process_template_components(components)
        return [] if components.blank?

        components.map do |component|
          processed_component = component.dup

          case component['type']
          when 'HEADER'
            # Se o texto do header contém variáveis {{1}}, adicionar example
            if component['format'] == 'TEXT' && component['text'].present? && component['text'].include?('{{')
              processed_component['example'] = {
                'header_text' => [component['text'].gsub(/\{\{\d+\}\}/, 'Example')]
              }
            end
          when 'BODY'
            if component['text'].present? && component['text'].include?('{{')
              # Se o texto do body contém variáveis, adicionar example
              example_text = component['text'].gsub(/\{\{\d+\}\}/, 'Example')
              processed_component['example'] = {
                'body_text' => [[example_text]]
              }
            end
          when 'BUTTONS'
            # Processar botões se necessário
            if component['buttons'].present?
              processed_component['buttons'] = component['buttons'].map do |button|
                process_button_component(button)
              end
            end
          end

          processed_component
        end
      end

      def process_button_component(button)
        processed_button = button.dup

        case button['type']
        when 'URL'
          if button['url'].present? && button['url'].include?('{{')
            # Para botões URL com variáveis, adicionar example
            processed_button['example'] = [button['url'].gsub(/\{\{\d+\}\}/, 'example')]
          end
        when 'PHONE_NUMBER'
          # Garantir que phone_number está no formato correto
          if button['phone_number'].present? && !button['phone_number'].start_with?('+')
            processed_button['phone_number'] =
              "+#{button['phone_number']}"
          end
        end

        processed_button
      end

      def parse_whatsapp_error(response)
        begin
          error_data = response.parsed_response
          if error_data && error_data['error']
            error_info = error_data['error']
            message = error_info['message'] || 'Unknown error'
            error_code = error_info['code'] || response.code
            error_subcode = error_info['error_subcode']

            error_details = "WhatsApp API Error (#{error_code})"
            error_details += " - Subcode: #{error_subcode}" if error_subcode
            error_details += " - #{message}"

            return error_details
          end
        rescue StandardError => e
          Rails.logger.error "Error parsing WhatsApp response: #{e.message}"
        end

        "Error creating template. Status: #{response.code}, Body: #{response.body}"
      end

      def ensure_utf8_encoding(json_string)
        # Garantir que a string está em UTF-8 e é válida
        json_string.force_encoding('UTF-8')

        # Verificar se a string é válida UTF-8
        unless json_string.valid_encoding?
          # Se não for válida, tentar corrigir removendo caracteres inválidos
          json_string = json_string.encode('UTF-8', invalid: :replace, undef: :replace, replace: '')
        end

        json_string
      end
    end
  end
end
