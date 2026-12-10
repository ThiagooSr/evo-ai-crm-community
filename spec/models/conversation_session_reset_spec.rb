# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Conversation, '#sync_session_delete_on_resolve' do
  let(:inbox) { instance_double(Inbox, active_bot?: true) }
  let(:conversation) { described_class.new }

  before do
    allow(conversation).to receive(:inbox).and_return(inbox)
    allow(AgentBots::SessionSyncService).to receive(:delete_session_for_conversation)
  end

  it 'deletes the AI processor session when status transitions to resolved' do
    allow(conversation).to receive(:saved_change_to_status?).and_return(true)
    allow(conversation).to receive(:resolved?).and_return(true)

    conversation.send(:sync_session_delete_on_resolve)

    expect(AgentBots::SessionSyncService).to have_received(:delete_session_for_conversation).with(conversation)
  end

  it 'does not delete the session when status changes to open or pending' do
    allow(conversation).to receive(:saved_change_to_status?).and_return(true)
    allow(conversation).to receive(:resolved?).and_return(false)

    conversation.send(:sync_session_delete_on_resolve)

    expect(AgentBots::SessionSyncService).not_to have_received(:delete_session_for_conversation)
  end

  it 'does not delete the session on unrelated updates while already resolved' do
    allow(conversation).to receive(:saved_change_to_status?).and_return(false)
    allow(conversation).to receive(:resolved?).and_return(true)

    conversation.send(:sync_session_delete_on_resolve)

    expect(AgentBots::SessionSyncService).not_to have_received(:delete_session_for_conversation)
  end
end
