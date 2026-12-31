# frozen_string_literal: true

require_relative '../../../lib/branching/checkbox_group'

RSpec.describe Branching::CheckboxGroup do
  let(:fields) do
    [checkbox('individual', 0.10), checkbox('entity', 0.25),
     { 'uuid' => 'other', 'submitter_uuid' => 'customer', 'name' => 'Other', 'type' => 'checkbox', 'areas' => [] }]
  end
  let(:selections) do
    [{ 'field_uuid' => 'individual', 'value' => 'Individual' },
     { 'field_uuid' => 'entity', 'value' => 'Entity or trust' }]
  end

  def checkbox(id, y_position)
    { 'uuid' => id, 'submitter_uuid' => 'customer', 'name' => id, 'type' => 'checkbox', 'required' => false,
      'preferences' => {}, 'areas' => [{ 'attachment_uuid' => 'document', 'page' => 0,
                                         'x' => 0.1, 'y' => y_position, 'w' => 0.02, 'h' => 0.02 }] }
  end

  def convert(**overrides)
    counter = 0
    described_class.convert(fields: fields, selections: selections, name: 'Purchaser type',
                            required: true, references: [],
                            uuid_generator: lambda {
                              counter += 1
                              "new-#{counter}"
                            }, **overrides)
  end

  it 'combines selected checkboxes into one radio field while preserving their coordinates and other fields' do
    result = convert
    group = result.first
    expect(result.map { |field| field.fetch('uuid') }).to eq(%w[new-1 other])
    expect(group.slice('type', 'name', 'required', 'submitter_uuid')).to eq(
      'type' => 'radio', 'name' => 'Purchaser type', 'required' => true, 'submitter_uuid' => 'customer'
    )
    expect(group['options']).to eq([{ 'uuid' => 'new-2', 'value' => 'Individual' },
                                    { 'uuid' => 'new-3', 'value' => 'Entity or trust' }])
    expect(group['areas']).to eq([fields[0]['areas'][0].merge('option_uuid' => 'new-2'),
                                  fields[1]['areas'][0].merge('option_uuid' => 'new-3')])
    result[1]['name'].replace('Changed')
    group['areas'][0]['attachment_uuid'].replace('changed')
    expect(fields[2]['name']).to eq('Other')
    expect(fields[0]['areas'][0]['attachment_uuid']).to eq('document')
  end

  it 'rejects ambiguous labels, different signers, and invalid checkbox areas' do
    selections[1]['value'] = 'Individual'
    expect { convert }.to raise_error(Branching::InvalidRoute, /different label/)
    selections[1]['value'] = 'Entity'
    fields[1]['submitter_uuid'] = 'other-signer'
    expect { convert }.to raise_error(Branching::InvalidRoute, /one signer/)
    fields[1]['submitter_uuid'] = 'customer'
    fields[1]['areas'][0]['h'] = 0
    expect { convert }.to raise_error(Branching::InvalidRoute, /invalid position/)
    fields[1]['areas'][0]['h'] = 0.02
    fields[1]['areas'][0]['x'] = 1.0
    expect { convert }.to raise_error(Branching::InvalidRoute, /invalid position/)
  end

  it 'preserves the positions of a four-option purchaser question' do
    fields.insert(1, checkbox('joint', 0.15))
    fields.insert(3, checkbox('custodial', 0.30))
    four_choices = [{ 'field_uuid' => 'individual', 'value' => 'Individual' },
                    { 'field_uuid' => 'joint', 'value' => 'Joint purchasers' },
                    { 'field_uuid' => 'entity', 'value' => 'Entity or trust' },
                    { 'field_uuid' => 'custodial', 'value' => 'Custodial or other' }]
    group = convert(selections: four_choices).first
    expect(group['options'].map { |option| option.fetch('value') }).to eq(
      four_choices.map { |item| item.fetch('value') }
    )
    expect(group['areas'].map { |area| [area['y'], area['option_uuid']] }).to eq(
      [[0.10, 'new-2'], [0.15, 'new-3'], [0.25, 'new-4'], [0.30, 'new-5']]
    )
  end

  it 'rejects checkbox settings and dependencies that would be lost' do
    expect { convert(references: nil) }.to raise_error(Branching::InvalidRoute, /references must be provided/)
    fields[0]['unknown_setting'] = 'value'
    expect { convert }.to raise_error(Branching::InvalidRoute, /settings/)
    fields[0].delete('unknown_setting')
    fields[0]['default_value'] = true
    expect { convert }.to raise_error(Branching::InvalidRoute, /settings/)
    fields[0].delete('default_value')
    fields[2]['conditions'] = [{ 'field_uuid' => 'individual' }]
    expect { convert }.to raise_error(Branching::InvalidRoute, /used elsewhere/)
    fields[2].delete('conditions')
    fields[2]['preferences'] = { 'formula' => '1 + {{ entity }}' }
    expect { convert }.to raise_error(Branching::InvalidRoute, /used elsewhere/)
    fields[2].delete('preferences')
    expect { convert(references: [{ 'invite_via_field_uuid' => 'entity' }]) }
      .to raise_error(Branching::InvalidRoute, /used elsewhere/)
  end

  it 'rejects duplicate generated IDs and duplicate group names for the same signer' do
    expect { convert(uuid_generator: -> { 'same' }) }.to raise_error(Branching::InvalidRoute, /unique field IDs/)
    fields[2]['name'] = 'purchaser type'
    expect { convert }.to raise_error(Branching::InvalidRoute, /already exists/)
  end
end
