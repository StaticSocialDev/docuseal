# frozen_string_literal: true

require 'active_support/core_ext/object/blank'
require_relative '../../../lib/branching/signature_coverage'

RSpec.describe Branching::SignatureCoverage do
  let(:roles) { [{ 'uuid' => 'customer', 'name' => 'Customer' }, { 'uuid' => 'second', 'name' => 'Second' }] }
  let(:page) { ->(document, index) { { 'attachment_uuid' => document, 'page' => index } } }
  let(:area) do
    lambda { |document, index|
      page.call(document, index).merge('x' => 0.1, 'y' => 0.2, 'w' => 0.3, 'h' => 0.1)
    }
  end
  let(:fields) do
    [{ 'type' => 'signature', 'submitter_uuid' => 'customer', 'required' => true,
       'areas' => [area.call('a', 0)] },
     { 'type' => 'signature', 'submitter_uuid' => 'second', 'required' => true,
       'areas' => [area.call('a', 1), area.call('b', 1)] }]
  end

  it 'rejects malformed or off-page selected signature areas' do
    [{ 'w' => 0 }, { 'h' => -1 }, { 'x' => -0.1 }, { 'y' => 0.95 }, { 'w' => Float::INFINITY }].each do |bad|
      fields.last['areas'].first.merge!(bad)
      expect { described_class.call(fields:, roles:, pages: [page.call('a', 0), page.call('a', 1)]) }
        .to raise_error(Branching::InvalidRoute, /invalid page placement/)
      fields.last['areas'][0] = area.call('a', 1)
    end
  end

  it 'accepts either selected signature variant' do
    %w[a b].each do |id|
      expect(described_class.call(fields:, roles:, pages: [page.call('a', 0), page.call(id, 1)])).to be true
    end
  end

  it 'does not require signatures that occur only on an excluded route' do
    expect(described_class.call(fields:, roles:, pages: [page.call('a', 0)])).to be true
  end

  it 'does not invent signatures for viewers or roles without a required signature' do
    fields.last['required'] = false
    expect(described_class.call(fields:, roles:, pages: [page.call('a', 0)])).to be true
    fields.last['required'] = true
    roles.last['is_viewer'] = true
    expect(described_class.call(fields:, roles:, pages: [page.call('a', 0)])).to be true
  end
end
