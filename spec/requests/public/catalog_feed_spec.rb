# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Public::CatalogFeed', type: :request do
  describe 'GET /api/v1/public/catalogo/meta.csv' do
    it 'retorna o CSV do catálogo com Content-Type text/csv' do
      csv_body = "id,title,description,availability,condition,price,link,image_link,brand,additional_image_link\n20,DextroMalic 144g,Suplemento,in stock,new,118.00 BRL,https://kaiabi.com/loja,https://sistema.kaiabi.com/storage/produtos/a.png,Kaiabí,\n"
      allow(HTTParty).to receive(:get).and_return(
        instance_double(HTTParty::Response, success?: true, body: csv_body)
      )

      get '/api/v1/public/catalogo/meta.csv'

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq('text/csv')
      expect(response.body).to include('DextroMalic 144g')
    end
  end
end
