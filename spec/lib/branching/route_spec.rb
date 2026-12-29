# frozen_string_literal: true

require_relative '../../../lib/branching/route'
require_relative '../../../lib/branching/option_identity'

RSpec.describe Branching::Route do
  let(:documents) { { 'questionnaire' => 4, 'tin_form' => 1 } }
  let(:fields) do
    [
      { 'uuid' => 'type', 'type' => 'radio',
        'areas' => [{ 'attachment_uuid' => 'questionnaire', 'page' => 0,
                      'x' => 0.1, 'y' => 0.1, 'w' => 0.1, 'h' => 0.1 }],
        'options' => [{ 'uuid' => 'individual', 'value' => 'Individual' },
                      { 'uuid' => 'entity', 'value' => 'Entity' }] },
      { 'uuid' => 'signature_type', 'type' => 'select',
        'areas' => [{ 'attachment_uuid' => 'questionnaire', 'page' => 0,
                      'x' => 0.1, 'y' => 0.1, 'w' => 0.1, 'h' => 0.1 }],
        'options' => [{ 'uuid' => 'ssn', 'value' => 'SSN' }, { 'uuid' => 'tin', 'value' => 'TIN' }] },
      { 'uuid' => 'qualifications', 'type' => 'multiple',
        'areas' => [{ 'attachment_uuid' => 'questionnaire', 'page' => 1 }],
        'options' => [{ 'uuid' => 'income' }, { 'uuid' => 'worth' }] }
    ]
  end
  let(:graph) do
    {
      'entry' => 'common',
      'nodes' => {
        'common' => page('questionnaire', 0, 'type_choice'),
        'type_choice' => choice('type', 'individual' => 'individual_page', 'entity' => 'entity_page'),
        'individual_page' => page('questionnaire', 1, 'signature_choice'),
        'entity_page' => page('questionnaire', 2, 'signature_choice'),
        'signature_choice' => choice('signature_type', 'ssn' => 'ssn_page', 'tin' => 'tin_page'),
        'ssn_page' => page('questionnaire', 3, nil),
        'tin_page' => page('tin_form', 0, nil)
      }
    }
  end

  def source(document, index)
    { 'attachment_uuid' => document, 'page' => index }
  end

  def page(document, index, following)
    { 'type' => 'page', 'page' => source(document, index), 'next' => following }
  end

  def choice(field, targets)
    { 'type' => 'choice', 'field_uuid' => field, 'choices' => targets }
  end

  def build_route
    described_class.new(graph, fields: fields, documents: documents)
  end

  it 'selects only the configured pages, supports another choice, and pauses at unanswered anchors' do
    route = build_route
    expect(route.resolve({})).to eq('pages' => [source('questionnaire', 0)], 'pending_field' => 'type')
    expect(route.resolve('type' => 'individual', 'signature_type' => 'ssn')).to eq(
      'pages' => [source('questionnaire', 0), source('questionnaire', 1), source('questionnaire', 3)],
      'pending_field' => nil
    )
    expect(route.resolve('type' => 'entity', 'signature_type' => 'tin')['pages']).to eq(
      [source('questionnaire', 0), source('questionnaire', 2), source('tin_form', 0)]
    )
    expect(route.resolve('type' => 'entity')['pending_field']).to eq('signature_type')
  end

  it 'allows separate endings and paths that rejoin' do
    graph['nodes']['type_choice']['choices']['individual'] = nil
    graph['nodes'].delete('individual_page')
    expect(build_route.resolve('type' => 'individual')).to eq(
      'pages' => [source('questionnaire', 0)], 'pending_field' => nil
    )

    graph['nodes']['type_choice']['choices']['individual'] = 'entity_page'
    route = build_route
    expect(route.resolve('type' => 'individual', 'signature_type' => 'ssn')).to eq(
      route.resolve('type' => 'entity', 'signature_type' => 'ssn')
    )
  end

  it 'keeps the route instance and answers independent from later mutations' do
    route = build_route
    graph['nodes']['individual_page']['page']['page'] = 2
    fields[0]['options'].clear
    documents['questionnaire'] = 1
    answers = { 'type' => 'individual', 'signature_type' => 'ssn', 'qualifications' => %w[income worth] }
    pages = route.resolve(answers)['pages']
    expect(pages[1]['page']).to eq(1)
    pages[0]['attachment_uuid'].replace('changed')
    expect(route.resolve(answers)['pages'][0]['attachment_uuid']).to eq('questionnaire')
    expect(answers['qualifications']).to eq(%w[income worth])
  end

  it 'rejects incomplete choices, missing pages, missing destinations, and cycles' do
    graph['nodes']['type_choice']['choices'].delete('entity')
    expect { build_route }.to raise_error(Branching::InvalidRoute)
    graph['nodes']['type_choice']['choices']['entity'] = 'missing'
    expect { build_route }.to raise_error(Branching::InvalidRoute)
    graph['nodes']['type_choice']['choices']['entity'] = 'entity_page'
    graph['nodes']['entity_page']['page']['page'] = 4
    expect { build_route }.to raise_error(Branching::InvalidRoute)
    graph['nodes']['entity_page']['page']['page'] = 2
    graph['nodes']['entity_page']['next'] = 'common'
    expect { build_route }.to raise_error(Branching::InvalidRoute)
  end

  it 'distinguishes an explicit end from a page with a missing next step' do
    graph['nodes']['ssn_page'].delete('next')
    expect { build_route }.to raise_error(Branching::InvalidRoute, /Missing page destination/)
    graph['nodes']['ssn_page']['next'] = nil
    expect(build_route.resolve('type' => 'individual', 'signature_type' => 'ssn')['pending_field']).to be_nil
  end

  it 'requires single-choice anchors to appear on every path reaching the decision' do
    fields[1]['areas'] =
      [{ 'attachment_uuid' => 'questionnaire', 'page' => 1, 'x' => 0.1, 'y' => 0.1, 'w' => 0.1, 'h' => 0.1 }]
    expect { build_route }.to raise_error(Branching::InvalidRoute, /preceding path/)
    fields[1]['areas'] << { 'attachment_uuid' => 'questionnaire', 'page' => 2, 'x' => 0.1, 'y' => 0.1, 'w' => 0.1,
                            'h' => 0.1 }
    expect(build_route.resolve('type' => 'entity')['pending_field']).to eq('signature_type')
    graph['nodes']['type_choice']['field_uuid'] = 'qualifications'
    expect { build_route }.to raise_error(Branching::InvalidRoute, /single-choice/)
  end

  it 'rejects missing or zero-sized option areas on the anchor page' do
    fields[0]['areas'] = [{ 'attachment_uuid' => 'questionnaire', 'page' => 0,
                            'option_uuid' => 'individual', 'x' => 0.1, 'y' => 0.1, 'w' => 0.1, 'h' => 0.1 }]
    expect { build_route }.to raise_error(Branching::InvalidRoute, /preceding path/)
    fields[0]['areas'] << { 'attachment_uuid' => 'questionnaire', 'page' => 0,
                            'option_uuid' => 'entity', 'x' => 0.1, 'y' => 0.1, 'w' => 0.1, 'h' => 0 }
    expect { build_route }.to raise_error(Branching::InvalidRoute, /invalid area/)
    fields[0]['areas'][1]['h'] = 0.1
    expect(build_route.resolve('type' => 'entity')['pending_field']).to eq('signature_type')
  end

  it 'rejects unknown answers, multiple answers, and unreachable nodes' do
    route = build_route
    expect { route.resolve('type' => 'other') }.to raise_error(Branching::InvalidRoute)
    expect { route.resolve('type' => %w[individual entity]) }.to raise_error(Branching::InvalidRoute)
    graph['nodes']['orphan'] = page('questionnaire', 0, nil)
    expect { build_route }.to raise_error(Branching::InvalidRoute, /unreachable/)
  end
end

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
