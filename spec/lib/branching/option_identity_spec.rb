# frozen_string_literal: true

require_relative '../../../lib/branching/option_identity'

RSpec.describe Branching::OptionIdentity do
  let(:field) do
    { 'type' => 'radio', 'options' => [{ 'uuid' => 'one', 'value' => 'Individual' },
                                       { 'uuid' => 'two', 'value' => 'Entity' }] }
  end

  it 'maps the selected display label to its stable option identifier' do
    expect(described_class.from_label(field, 'Entity', fallback_word: 'Option')).to eq('two')
    expect(described_class.from_label(field, nil, fallback_word: 'Option')).to be_nil
  end

  it 'handles localized fallback labels and rejects ambiguous labels' do
    field['options'][0]['value'] = ''
    field['options'][1]['value'] = ''
    expect(described_class.from_label(field, 'Opción 2', fallback_word: 'Opción')).to eq('two')
    expect { described_class.from_label(field, 'Option 2', fallback_word: 'Opción') }
      .to raise_error(Branching::InvalidRoute)
    field['options'][1]['value'] = 'Opción 1'
    expect { described_class.from_label(field, 'Opción 1', fallback_word: 'Opción') }
      .to raise_error(Branching::InvalidRoute, /Ambiguous/)
  end
end
