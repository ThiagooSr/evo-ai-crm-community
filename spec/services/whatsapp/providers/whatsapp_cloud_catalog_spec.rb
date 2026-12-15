# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'WhatsApp Catalog send and Cart (order) parsing' do
  let(:whatsapp_channel) { create(:channel_whatsapp, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false) }
  let(:service) { Whatsapp::Providers::WhatsappCloudService.new(whatsapp_channel: whatsapp_channel) }
  let(:success_response) do
    instance_double(
      HTTParty::Response,
      success?: true,
      parsed_response: { 'messages' => [{ 'id' => 'wamid.cat123' }] }
    )
  end

  it 'envia interactive catalog_message quando encontra [CATALOGO] e remove a tag do texto' do
    message = instance_double(
      Message,
      id: 201,
      attachments: [],
      content_type: 'text',
      content_attributes: {},
      content: "Escolha os produtos direto no nosso catálogo ou me diga o nome e quantidade! 😊\n\n[CATALOGO:20]"
    )

    expect(HTTParty).to receive(:post) do |_url, options|
      payload = JSON.parse(options[:body])
      expect(payload['type']).to eq('interactive')
      expect(payload.dig('interactive', 'type')).to eq('catalog_message')
      expect(payload.dig('interactive', 'body', 'text')).not_to include('[CATALOGO')
      expect(payload.dig('interactive', 'action', 'name')).to eq('catalog_message')
      expect(payload.dig('interactive', 'action', 'parameters', 'thumbnail_product_retailer_id')).to eq('20')
      success_response
    end

    expect(service.send_message('+5562991730552', message)).to eq('wamid.cat123')
  end

  it 'formata carrinho recebido (type: order) com produto_id e quantidade exatos' do
    helper = Object.new.extend(Whatsapp::IncomingMessageServiceHelpers)
    text = helper.message_content(
      type: 'order',
      order: {
        catalog_id: 'cat-1',
        text: 'Pode enviar rápido',
        product_items: [
          { product_retailer_id: '20', quantity: 2, item_price: 118.0, currency: 'BRL' },
          { product_retailer_id: '22', quantity: 1, item_price: 227.0, currency: 'BRL' }
        ]
      }
    )

    expect(text).to include('Carrinho enviado pelo catálogo do WhatsApp')
    expect(text).to include('2x produto_id=20 (R$ 118,00 un.)')
    expect(text).to include('1x produto_id=22 (R$ 227,00 un.)')
    expect(text).to include('Observação do cliente: Pode enviar rápido')
  end

  it 'envia interactive product_list quando encontra [VITRINE:Perfumes] com META_CATALOG_ID configurado' do
    ENV['META_CATALOG_ID'] = '1354548986214290'
    allow(HTTParty).to receive(:get).and_return(
      instance_double(
        HTTParty::Response,
        success?: true,
        body: {
          ok: true,
          sections: [{ title: 'Perfumes', product_items: [{ product_retailer_id: '30' }, { product_retailer_id: '31' }] }]
        }.to_json
      )
    )

    message = instance_double(
      Message,
      id: 202,
      attachments: [],
      content_type: 'text',
      content_attributes: {},
      content: "Aqui está nossa linha de Perfumes! 😊\n\n[VITRINE:Perfumes]"
    )

    expect(HTTParty).to receive(:post) do |_url, options|
      payload = JSON.parse(options[:body])
      expect(payload['type']).to eq('interactive')
      expect(payload.dig('interactive', 'type')).to eq('product_list')
      expect(payload.dig('interactive', 'header', 'text')).to eq('Vitrine — Perfumes')
      expect(payload.dig('interactive', 'action', 'catalog_id')).to eq('1354548986214290')
      expect(payload.dig('interactive', 'action', 'sections', 0, 'title')).to eq('Perfumes')
      success_response
    end

    expect(service.send_message('+5562991730552', message)).to eq('wamid.cat123')
  ensure
    ENV.delete('META_CATALOG_ID')
  end

  it 'envia interactive product (card único) quando encontra [PRODUTO:20] com META_CATALOG_ID configurado' do
    ENV['META_CATALOG_ID'] = '1354548986214290'

    message = instance_double(
      Message,
      id: 203,
      attachments: [],
      content_type: 'text',
      content_attributes: {},
      content: "O *DextroMalic 144g* combina ácido málico e polidextrose para seu dia a dia! 🌿\n\n[PRODUTO:20]"
    )

    expect(HTTParty).to receive(:post) do |_url, options|
      payload = JSON.parse(options[:body])
      expect(payload['type']).to eq('interactive')
      expect(payload.dig('interactive', 'type')).to eq('product')
      expect(payload.dig('interactive', 'body', 'text')).not_to include('[PRODUTO:')
      expect(payload.dig('interactive', 'action', 'catalog_id')).to eq('1354548986214290')
      expect(payload.dig('interactive', 'action', 'product_retailer_id')).to eq('20')
      success_response
    end

    expect(service.send_message('+5562991730552', message)).to eq('wamid.cat123')
  ensure
    ENV.delete('META_CATALOG_ID')
  end
end
