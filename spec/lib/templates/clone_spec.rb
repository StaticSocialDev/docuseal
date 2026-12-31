# frozen_string_literal: true

require 'active_support/all'
require 'securerandom'
require_relative '../../../lib/branching/remap'
require_relative '../../../lib/templates/clone'
require_relative '../../../lib/templates/clone_attachments'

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
