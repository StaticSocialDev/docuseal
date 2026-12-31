# frozen_string_literal: true

RSpec.describe TemplatesController do
  def permitted_template(value)
    instance = described_class.new
    instance.params = ActionController::Parameters.new(template: { page_branching: value, unrelated: 'ignored' })
    instance.send(:template_params).to_h
  end

  it 'preserves nested route data, including an explicit end-of-path choice' do
    graph = {
      'entry' => 'common',
      'nodes' => {
        'common' => { 'type' => 'page', 'page' => { 'attachment_uuid' => 'doc', 'page' => 0 }, 'next' => 'choice' },
        'choice' => { 'type' => 'choice', 'field_uuid' => 'field', 'choices' => { 'one' => 'common', 'two' => nil } }
      }
    }

    expect(permitted_template(graph)).to eq('page_branching' => graph)
  end

  it 'allows a template to clear its branch configuration' do
    expect(permitted_template(nil)).to eq('page_branching' => nil)
  end
end
