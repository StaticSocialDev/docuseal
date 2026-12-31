# frozen_string_literal: true

require_relative '../../../lib/branching/convert_checkbox_group'

RSpec.describe Branching::ConvertCheckboxGroup do
  let(:author) { create(:user) }
  let(:template) { create(:template, account: author.account, author:, attachment_count: 0) }
  let(:draft) { { 'entry' => 'page', 'nodes' => { 'page' => { 'type' => 'page', 'page' => {}, 'next' => nil } } } }
  let(:selections) do
    [{ 'field_uuid' => 'individual', 'value' => 'Individual' },
     { 'field_uuid' => 'entity', 'value' => 'Entity or trust' }]
  end
  let(:fields) do
    %w[individual entity].each_with_index.map do |id, index|
      { 'uuid' => id, 'submitter_uuid' => 'customer', 'name' => id, 'type' => 'checkbox',
        'preferences' => {}, 'areas' => [{ 'attachment_uuid' => 'doc', 'page' => 0,
                                           'x' => 0.1, 'y' => 0.1 + (index * 0.1), 'w' => 0.05, 'h' => 0.05 }] }
    end
  end

  before { template.update!(fields: fields, schema: [{ 'attachment_uuid' => 'doc' }]) }

  def convert(revision: described_class.revision(template), choices: selections, graph: draft,
              field_id: 'a0000000-0000-4000-8000-000000000001')
    described_class.call(template: template, expected_revision: revision, selections: choices,
                         name: 'Purchaser type', required: true, draft: graph,
                         field_id: field_id,
                         option_ids: %w[a0000000-0000-4000-8000-000000000002 a0000000-0000-4000-8000-000000000003])
  end

  it 'converts and enables a draft in one transaction while preserving an older request' do
    submission = Submission.create!(template: template, account: template.account)
    converted = convert

    expect(converted.page_branching).to eq(draft)
    expect(converted.fields.size).to eq(1)
    expect(converted.fields.first['type']).to eq('radio')
    expect(converted.fields.first['options'].pluck('value')).to eq(['Individual', 'Entity or trust'])
    expect(submission.reload.template_fields).to eq(fields)
    expect(submission.template_schema).to eq([{ 'attachment_uuid' => 'doc' }])
    expect(submission.template_page_branching).to be_nil
  end

  it 'rejects a stale revision without converting or enabling branching' do
    old_revision = described_class.revision(template)
    template.update!(fields: fields + [{ 'uuid' => 'new', 'type' => 'text' }])

    expect { convert(revision: old_revision) }.to raise_error(Branching::ConvertCheckboxGroup::StaleTemplate)
    expect(template.reload.page_branching).to be_nil
    expect(template.fields.pluck('uuid')).to eq(%w[individual entity new])
  end

  it 'rejects an unsafe dependency without changing the template or older request' do
    submission = Submission.create!(template: template, account: template.account)
    template.update!(preferences: { 'trigger' => { 'field_uuid' => 'individual' } })

    expect { convert }.to raise_error(Branching::InvalidRoute, /used elsewhere/)
    expect(template.reload.page_branching).to be_nil
    expect(template.fields).to eq(fields)
    expect(submission.reload.template_fields).to be_nil
  end

  it 'rejects malformed client-proposed identifiers before changing anything' do
    expect { convert(field_id: 'not-a-uuid') }.to raise_error(Branching::InvalidRoute, /field IDs/)
    expect(template.reload.page_branching).to be_nil
    expect(template.fields).to eq(fields)
  end
end
