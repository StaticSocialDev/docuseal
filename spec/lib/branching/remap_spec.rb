# frozen_string_literal: true

require 'active_support/all'
require 'securerandom'
require_relative '../../../lib/branching/remap'
require_relative '../../../lib/templates/clone'
require_relative '../../../lib/templates/clone_attachments'

RSpec.describe Branching::Remap do
  it 'remaps referenced fields and documents without changing the original graph' do
    graph = { 'entry' => 'page', 'nodes' => {
      'page' => { 'type' => 'page', 'page' => { 'attachment_uuid' => 'old_doc', 'page' => 0 }, 'next' => 'choice' },
      'choice' => { 'type' => 'choice', 'field_uuid' => 'old_field', 'choices' => { 'option' => nil } }
    } }
    remapped = described_class.document_ids(described_class.field_ids(graph, 'old_field' => 'new_field'),
                                            'old_doc' => 'new_doc')

    expect(remapped['nodes']['choice']['field_uuid']).to eq('new_field')
    expect(remapped['nodes']['page']['page']['attachment_uuid']).to eq('new_doc')
    expect(remapped['nodes']['choice']['choices']).to eq('option' => nil)
    expect(graph['nodes']['choice']['field_uuid']).to eq('old_field')
    expect(graph['nodes']['page']['page']['attachment_uuid']).to eq('old_doc')
  end

  it 'keeps missing references for validation rather than silently choosing a replacement' do
    graph = { 'nodes' => { 'page' => { 'type' => 'page', 'page' => { 'attachment_uuid' => 'missing' } } } }
    expect(described_class.document_ids(graph, {})['nodes']['page']['page']['attachment_uuid']).to eq('missing')
    expect(described_class.field_ids(nil, {})).to be_nil
  end
end

RSpec.describe Templates::Clone do
  it 'updates route field IDs when cloning the template fields' do
    result = Struct.new(:external_id, :shared_link, :variables_schema, :author, :name, :folder_id,
                        :submitters, :fields, :schema, :preferences, :page_branching).new
    account = double(id: 1, templates: double(new: result))
    author = double(account: account, account_id: 1)
    graph = { 'nodes' => { 'decision' => { 'type' => 'choice', 'field_uuid' => 'old_field' } } }
    original = double(shared_link: false, variables_schema: nil, name: 'Original', account_id: 1, folder_id: 2,
                      submitters: [{ 'uuid' => 'old_role' }],
                      fields: [{ 'uuid' => 'old_field', 'submitter_uuid' => 'old_role' }],
                      schema: [], preferences: {}, page_branching: graph, template_accesses: [])

    clone = described_class.call(original, author: author, name: 'Copy')

    expect(clone.fields.first['uuid']).not_to eq('old_field')
    expect(clone.page_branching['nodes']['decision']['field_uuid']).to eq(clone.fields.first['uuid'])
    expect(graph['nodes']['decision']['field_uuid']).to eq('old_field')
  end
end

RSpec.describe Templates::CloneAttachments do
  it 'updates route page IDs along with schema and field areas' do
    graph = { 'nodes' => { 'page' => { 'type' => 'page', 'page' => { 'attachment_uuid' => 'old_doc', 'page' => 0 } } } }
    template = Struct.new(:schema, :fields, :page_branching).new(
      [{ 'attachment_uuid' => 'old_doc' }], [{ 'areas' => [{ 'attachment_uuid' => 'old_doc' }] }], graph
    )
    original = double(schema_documents: [])

    described_class.call(template: template, original_template: original, save: false)

    new_id = template.schema.first['attachment_uuid']
    expect(new_id).not_to eq('old_doc')
    expect(template.fields.first['areas'].first['attachment_uuid']).to eq(new_id)
    expect(template.page_branching['nodes']['page']['page']['attachment_uuid']).to eq(new_id)
    expect(graph['nodes']['page']['page']['attachment_uuid']).to eq('old_doc')
  end
end
