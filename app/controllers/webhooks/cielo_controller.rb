# frozen_string_literal: true

class Webhooks::CieloController < ActionController::API
  before_action :validate_webhook_secret

  def receive
    order_number = extract_order_number
    if order_number.blank?
      Rails.logger.info '[Webhooks::Cielo] Ping ou payload sem checkout_cielo_order_number ignorado'
      render json: { ok: true, ignored: true }, status: :ok
      return
    end

    Cielo::ConfirmPaymentJob.perform_later(order_number)
    Rails.logger.info "[Webhooks::Cielo] Notificação enfileirada: order_number=#{order_number}"
    render json: { ok: true, queued: true }, status: :ok
  end

  private

  def extract_order_number
    (
      params[:checkout_cielo_order_number] ||
      params[:CheckoutCieloOrderNumber] ||
      params[:order_number]
    ).to_s.strip
  end

  def validate_webhook_secret
    expected = ENV['CIELO_WEBHOOK_SECRET'].to_s.strip
    return if expected.blank?

    provided = (
      request.headers['X-Cielo-Webhook-Secret'] ||
      params[:secret]
    ).to_s.strip

    return if provided.present? && ActiveSupport::SecurityUtils.secure_compare(provided, expected)

    render json: { error: 'Unauthorized' }, status: :unauthorized
  end
end
