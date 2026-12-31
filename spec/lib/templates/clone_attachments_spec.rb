# frozen_string_literal: true

require 'active_support/all'
require 'securerandom'
require_relative '../../../lib/branching/remap'
require_relative '../../../lib/templates/clone'
require_relative '../../../lib/templates/clone_attachments'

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
