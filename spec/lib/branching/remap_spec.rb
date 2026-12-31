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
