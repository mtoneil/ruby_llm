# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Client-side tools' do
  include_context 'with configured RubyLLM'

  class ConfirmAction < RubyLLM::Tool # rubocop:disable Lint/ConstantDefinitionInBlock,RSpec/LeakyConstantDeclaration
    description 'Ask the user to confirm an action'
    param :action, desc: 'The action to confirm'
    client_side
  end

  class ServerWeather < RubyLLM::Tool # rubocop:disable Lint/ConstantDefinitionInBlock,RSpec/LeakyConstantDeclaration
    description 'Gets current weather for a location'
    param :latitude, desc: 'Latitude'
    param :longitude, desc: 'Longitude'

    def execute(latitude:, longitude:)
      "Weather at #{latitude}, #{longitude}: 15°C"
    end
  end

  describe 'Tool.client_side?' do
    it 'returns false by default' do
      expect(ServerWeather.client_side?).to be false
      expect(ServerWeather.new.client_side?).to be false
    end

    it 'returns true when client_side is declared' do
      expect(ConfirmAction.client_side?).to be true
      expect(ConfirmAction.new.client_side?).to be true
    end
  end

  describe 'Tool::Pause' do
    it 'holds pending tool calls and response' do
      tool_call = RubyLLM::ToolCall.new(id: 'call_1', name: 'confirm_action', arguments: { action: 'delete' })
      response = RubyLLM::Message.new(role: :assistant, content: '')

      result = RubyLLM::Tool::Pause.new(
        client_tool_calls: { 'call_1' => tool_call },
        response: response
      )

      expect(result.client_tool_calls).to eq({ 'call_1' => tool_call })
      expect(result.response).to eq(response)
    end
  end

  describe 'Chat integration' do
    let(:chat) { RubyLLM.chat.with_tools(ConfirmAction, ServerWeather) }
    let(:provider) { chat.instance_variable_get(:@provider) }

    context 'with only client-side tool calls' do
      let(:tool_call) do
        RubyLLM::ToolCall.new(id: 'call_1', name: 'confirm_action', arguments: { 'action' => 'delete files' })
      end

      before do
        allow(provider).to receive(:complete).and_return(
          RubyLLM::Message.new(
            role: :assistant,
            content: '',
            tool_calls: { tool_call.id => tool_call }
          )
        )
      end

      it 'returns a Pause instead of continuing' do
        result = chat.ask('Please confirm deleting files')

        expect(result).to be_a(RubyLLM::Tool::Pause)
        expect(result.client_tool_calls).to have_key('call_1')
        expect(result.client_tool_calls['call_1'].name).to eq('confirm_action')
      end

      it 'does not add tool result messages for client-side calls' do
        chat.ask('Please confirm deleting files')

        tool_messages = chat.messages.select { |m| m.role == :tool }
        expect(tool_messages).to be_empty
      end

      it 'does not fire on_tool_call callback for client-side tools' do
        tool_calls_received = []
        chat.on_tool_call { |tc| tool_calls_received << tc }

        chat.ask('Please confirm deleting files')

        expect(tool_calls_received).to be_empty
      end

      it 'allows resuming with add_message and complete' do
        result = chat.ask('Please confirm deleting files')
        expect(result).to be_a(RubyLLM::Tool::Pause)

        # Simulate the caller adding the user's response
        chat.add_message(role: :tool, content: 'confirmed', tool_call_id: 'call_1')

        # Now the provider returns a final answer
        allow(provider).to receive(:complete).and_return(
          RubyLLM::Message.new(role: :assistant, content: 'Files deleted successfully.')
        )

        response = chat.complete
        expect(response.content).to eq('Files deleted successfully.')
      end
    end

    context 'with mixed server and client tool calls' do
      let(:server_call) do
        RubyLLM::ToolCall.new(id: 'call_1', name: 'server_weather', arguments: { 'latitude' => '52.52', 'longitude' => '13.40' })
      end
      let(:client_call) do
        RubyLLM::ToolCall.new(id: 'call_2', name: 'confirm_action', arguments: { 'action' => 'send report' })
      end

      before do
        allow(provider).to receive(:complete).and_return(
          RubyLLM::Message.new(
            role: :assistant,
            content: '',
            tool_calls: { server_call.id => server_call, client_call.id => client_call }
          )
        )
      end

      it 'executes server-side tools and returns Pause for client-side' do
        result = chat.ask('Get weather and confirm sending report')

        expect(result).to be_a(RubyLLM::Tool::Pause)
        expect(result.client_tool_calls).to have_key('call_2')

        # Server-side tool result should be in messages
        tool_messages = chat.messages.select { |m| m.role == :tool }
        expect(tool_messages.size).to eq(1)
        expect(tool_messages.first.content).to include('15°C')
        expect(tool_messages.first.tool_call_id).to eq('call_1')
      end

      it 'fires on_tool_call only for server-side tools' do
        tool_calls_received = []
        chat.on_tool_call { |tc| tool_calls_received << tc }

        chat.ask('Get weather and confirm sending report')

        expect(tool_calls_received.map(&:name)).to eq(['server_weather'])
      end

      it 'fires on_tool_result only for server-side tools' do
        tool_results_received = []
        chat.on_tool_result { |r| tool_results_received << r }

        chat.ask('Get weather and confirm sending report')

        expect(tool_results_received.size).to eq(1)
        expect(tool_results_received.first).to include('15°C')
      end
    end

    context 'with halt and client-side calls in same response' do
      let(:halt_tool_class) do
        Class.new(RubyLLM::Tool) do
          description 'A tool that halts'

          def execute
            halt 'Halted!'
          end
        end
      end

      let(:halt_call) do
        RubyLLM::ToolCall.new(id: 'call_1', name: 'halter', arguments: {})
      end
      let(:client_call) do
        RubyLLM::ToolCall.new(id: 'call_2', name: 'confirm_action', arguments: { 'action' => 'test' })
      end

      it 'returns Pause (takes precedence over halt)' do
        stub_const('Halter', halt_tool_class)
        mixed_chat = RubyLLM.chat.with_tools(halt_tool_class, ConfirmAction)
        prov = mixed_chat.instance_variable_get(:@provider)

        allow(prov).to receive(:complete).and_return(
          RubyLLM::Message.new(
            role: :assistant,
            content: '',
            tool_calls: { halt_call.id => halt_call, client_call.id => client_call }
          )
        )

        result = mixed_chat.ask('Do both')
        expect(result).to be_a(RubyLLM::Tool::Pause)

        # Halt tool result should still be in messages
        tool_messages = mixed_chat.messages.select { |m| m.role == :tool }
        expect(tool_messages.size).to eq(1)
        expect(tool_messages.first.content).to eq('Halted!')
      end
    end

    context 'with unknown tool calls' do
      let(:unknown_call) do
        RubyLLM::ToolCall.new(id: 'call_1', name: 'nonexistent_tool', arguments: {})
      end

      it 'routes unknown tools to server-side partition for error handling' do
        allow(provider).to receive(:complete).and_return(
          RubyLLM::Message.new(
            role: :assistant,
            content: '',
            tool_calls: { unknown_call.id => unknown_call }
          ),
          RubyLLM::Message.new(
            role: :assistant,
            content: 'Sorry, that tool is not available.'
          )
        )

        result = chat.ask('Use nonexistent tool')
        expect(result).to be_a(RubyLLM::Message)

        tool_messages = chat.messages.select { |m| m.role == :tool }
        expect(tool_messages.first.content).to include('unavailable tool')
      end
    end
  end
end
