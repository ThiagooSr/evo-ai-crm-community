# frozen_string_literal: true

require 'rails_helper'

RSpec.describe AgentBots::InteractiveOptionsExtractor do
  describe '.call' do
    it 'extracts [OPCOES] block with bullets into clean text and items' do
      content = <<~TEXT.strip
        Qual tipo de pedido você deseja fazer?

        [OPCOES]
        - Consumo inteligente
        - Ativação
        [/OPCOES]
      TEXT

      result = described_class.call(content)

      expect(result[:text]).to eq('Qual tipo de pedido você deseja fazer?')
      expect(result[:items]).to eq([
                                     { title: 'Consumo inteligente', value: 'consumo_inteligente' },
                                     { title: 'Ativação', value: 'ativacao' }
                                   ])
    end

    it 'accepts [BOTOES] and accented tags with optional descriptions' do
      content = <<~TEXT.strip
        Escolha o frete:
        [BOTÕES]
        1. SEDEX - R$ 51,61 | Entrega em até 6 dias úteis
        2. PAC - R$ 28,90 | Entrega em até 12 dias úteis
        [/BOTÕES]
      TEXT

      result = described_class.call(content)

      expect(result[:text]).to eq('Escolha o frete:')
      expect(result[:items]).to eq([
                                     {
                                       title: 'SEDEX - R$ 51,61',
                                       value: 'sedex_r_51_61',
                                       description: 'Entrega em até 6 dias úteis'
                                     },
                                     {
                                       title: 'PAC - R$ 28,90',
                                       value: 'pac_r_28_90',
                                       description: 'Entrega em até 12 dias úteis'
                                     }
                                   ])
    end

    it 'deduplicates identical option values and caps at 10 items' do
      lines = (1..12).map { |i| i <= 2 ? '- Mesmo nome' : "- Opção #{i}" }.join("\n")
      result = described_class.call("Escolha:\n[OPCOES]\n#{lines}\n[/OPCOES]")

      expect(result[:items].size).to eq(10)
      expect(result[:items][0][:value]).to eq('mesmo_nome')
      expect(result[:items][1][:value]).to eq('mesmo_nome_2')
    end

    it 'falls back to numbered text when body text would be empty' do
      content = "[OPCOES]\n- Sim\n- Não\n[/OPCOES]"
      result = described_class.call(content)

      expect(result[:items]).to be_empty
      expect(result[:text]).to eq("1. Sim\n2. Não")
    end

    it 'strips empty [OPCOES] tags without breaking text' do
      result = described_class.call("Olá!\n[OPCOES]\n[/OPCOES]")

      expect(result[:text]).to eq('Olá!')
      expect(result[:items]).to be_empty
    end

    it 'returns original content untouched when no tags exist' do
      result = described_class.call('Mensagem comum sem botões.')

      expect(result[:text]).to eq('Mensagem comum sem botões.')
      expect(result[:items]).to be_empty
    end
  end
end
