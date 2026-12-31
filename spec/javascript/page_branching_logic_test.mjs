import test from 'node:test'
import assert from 'node:assert/strict'
import { addQuestion, buildPageLists, createInitialRoute, draftIssues, expandMatchingDocument, expandPageSelection, listDocuments, listPages, previewRoute, readPageLists, stageCheckboxGroup, suggestMatchingDocument } from '../../app/javascript/template_builder/page_branching_logic.mjs'

function fixture () {
  const pages = listPages(
    [{ attachment_uuid: 'form', name: 'Questionnaire' }, { attachment_uuid: 'variant', name: 'Signature' }],
    [{ uuid: 'form', metadata: { pdf: { number_of_pages: 3 } }, preview_images: [] },
      { uuid: 'variant', metadata: {}, preview_images: [{}] }]
  )
  const field = {
    uuid: 'type', submitter_uuid: 'customer', name: 'Purchaser type', type: 'radio',
    options: [{ uuid: 'individual', value: 'Individual' }, { uuid: 'entity', value: 'Entity' }],
    areas: [{ attachment_uuid: 'form', page: 0, x: 0.1, y: 0.1, w: 0.2, h: 0.1 }]
  }
  let count = 0
  const newId = () => `node-${++count}`
  return { pages, field, newId }
}

test('adding a document expands its remaining pages in source order', () => {
  const schema = [{ attachment_uuid: 'form', name: 'Questionnaire' }, { attachment_uuid: 'variant', name: 'Questionnaire' }]
  const documents = [{ uuid: 'form', metadata: { pdf: { number_of_pages: 3 } } },
    { uuid: 'variant', metadata: { pdf: { number_of_pages: 2 } } }]
  const pages = listPages(schema, documents)
  assert.deepEqual(listDocuments(schema, documents).map((document) => document.label), ['1. Questionnaire', '2. Questionnaire'])
  const common = JSON.stringify(['form', 0])
  const alreadyAdded = JSON.stringify(['form', 1])
  assert.deepEqual(expandPageSelection(JSON.stringify(['document', 'form']), pages, [common, alreadyAdded]),
    [JSON.stringify(['form', 2])])
  assert.deepEqual(expandPageSelection(JSON.stringify(['document', 'variant']), pages),
    [JSON.stringify(['variant', 0]), JSON.stringify(['variant', 1])])
  assert.deepEqual(expandPageSelection(JSON.stringify(['form', 1]), pages, [common]), [alreadyAdded])
  assert.deepEqual(expandPageSelection(JSON.stringify(['form', 1]), pages, [alreadyAdded]), [])
  assert.deepEqual(expandPageSelection('invalid', pages), [])
})

test('explicitly matching a whole document reuses its common page and adds the remaining pages', () => {
  const pages = listPages(
    [{ attachment_uuid: 'ssn', name: 'SSN' }, { attachment_uuid: 'tin', name: 'TIN' }],
    [{ uuid: 'ssn', metadata: { pdf: { number_of_pages: 4 } } }, { uuid: 'tin', metadata: { pdf: { number_of_pages: 4 } } }]
  )
  const key = (id, number) => JSON.stringify([id, number])
  const result = expandMatchingDocument(JSON.stringify(['document', 'tin']), pages, [key('ssn', 0)], [])
  assert.deepEqual(result.pages, [key('tin', 1), key('tin', 2), key('tin', 3)])
  assert.deepEqual(result.sharedReplacements, [{ from: { attachment_uuid: 'ssn', page: 0 }, to: { attachment_uuid: 'tin', page: 0 } }])
  const same = expandMatchingDocument(JSON.stringify(['document', 'ssn']), pages, [key('ssn', 0)], [])
  assert.deepEqual(same.pages, [key('ssn', 1), key('ssn', 2), key('ssn', 3)])
  assert.deepEqual(same.sharedReplacements, [])
  assert.throws(() => expandMatchingDocument(JSON.stringify(['document', 'missing']), pages, [key('ssn', 0)], []), /branch_matching_missing/)
  assert.throws(() => expandMatchingDocument(key('tin', 0), pages, [key('ssn', 0)], []), /branch_matching_missing/)
})

test('suggests matching the first selected alternate document only when corresponding page positions exist', () => {
  const pages = listPages(
    [{ attachment_uuid: 'ssn', name: 'SSN' }, { attachment_uuid: 'tin', name: 'TIN' }],
    [{ uuid: 'ssn', metadata: { pdf: { number_of_pages: 4 } } }, { uuid: 'tin', metadata: { pdf: { number_of_pages: 4 } } }]
  )
  const key = (id, number) => JSON.stringify([id, number])
  const document = (id) => JSON.stringify(['document', id])
  assert.equal(suggestMatchingDocument(document('tin'), pages, [key('ssn', 0)], []), true)
  assert.equal(suggestMatchingDocument(document('ssn'), pages, [key('ssn', 0)], []), false)
  assert.equal(suggestMatchingDocument(key('tin', 0), pages, [key('ssn', 0)], []), false)
  assert.equal(suggestMatchingDocument(document('tin'), pages, [key('ssn', 0)], [key('tin', 1)]), false)
  assert.equal(suggestMatchingDocument(document('tin'), pages.filter((page) => !(page.attachment_uuid === 'tin' && page.page === 0)), [key('ssn', 0)], []), false)
  assert.equal(suggestMatchingDocument(document('tin'), [...pages, { attachment_uuid: 'third', page: 0 }], [key('ssn', 0)], []), false)
  assert.equal(suggestMatchingDocument(document('tin'), pages, [key('ssn', 0), key('missing', 0)], []), false)
  assert.equal(suggestMatchingDocument('invalid', pages, [key('ssn', 0)], []), false)
})

test('distinguishes page choices for documents with the same name', () => {
  const pages = listPages(
    [{ attachment_uuid: 'first', name: 'Questionnaire' }, { attachment_uuid: 'second', name: 'Questionnaire' }],
    [{ uuid: 'first', metadata: { pdf: { number_of_pages: 2 } } },
      { uuid: 'second', metadata: { pdf: { number_of_pages: 2 } } }]
  )
  assert.deepEqual(pages.map((page) => page.label), [
    '1. Questionnaire — 1', '1. Questionnaire — 2', '2. Questionnaire — 1', '2. Questionnaire — 2'
  ])
  const field = { uuid: 'type', type: 'radio', options: [{ uuid: 'a' }, { uuid: 'b' }],
    areas: [{ attachment_uuid: 'first', page: 0, x: 0.1, y: 0.1, w: 0.2, h: 0.1 }] }
  let counter = 0
  const route = buildPageLists(field, [pages[0]], {
    a: { pages: [pages[1]], finish: false }, b: { pages: [pages[3]], finish: false }
  }, pages, () => `choice-${++counter}`)
  assert.equal(previewRoute(route, { type: 'a' }).pages[1].attachment_uuid, 'first')
  assert.equal(previewRoute(route, { type: 'b' }).pages[1].attachment_uuid, 'second')
})

test('builds ordered page lists with shared and independent endings', () => {
  const { pages, field, newId } = fixture()
  const answers = {
    individual: { pages: [pages[1], pages[3]], finish: false },
    entity: { pages: [pages[2], pages[3]], finish: false }
  }
  const route = buildPageLists(field, [pages[0]], answers, pages, newId)
  assert.deepEqual(draftIssues(route, [field], pages), [])
  assert.deepEqual(previewRoute(route, { type: 'individual' }).pages.map((p) => [p.attachment_uuid, p.page]),
    [['form', 0], ['form', 1], ['variant', 0]])
  assert.deepEqual(previewRoute(route, { type: 'entity' }).pages.map((p) => [p.attachment_uuid, p.page]),
    [['form', 0], ['form', 2], ['variant', 0]])
  assert.equal(Object.values(route.nodes).filter((n) => n.type === 'page' && n.page.attachment_uuid === 'variant').length, 1)
  answers.entity = { pages: [], finish: true }
  const separate = buildPageLists(field, [pages[0]], answers, pages, newId)
  assert.deepEqual(previewRoute(separate, { type: 'entity' }).pages.map((p) => [p.attachment_uuid, p.page]), [['form', 0]])
  assert.equal(previewRoute(separate, { type: 'entity' }).complete, true)
})

test('page lists require a visible anchor and explicit, nonduplicated choices', () => {
  const { pages, field, newId } = fixture()
  const answers = { individual: { pages: [pages[1]], finish: false }, entity: { pages: [pages[2]], finish: false } }
  assert.throws(() => buildPageLists(field, [pages[1]], answers, pages, newId), /branch_simple_anchor_missing/)
  assert.throws(() => buildPageLists(field, [pages[0]], { ...answers, entity: { pages: [], finish: false } }, pages, newId), /branch_simple_answer_required/)
  assert.throws(() => buildPageLists(field, [pages[0]], { ...answers, entity: { pages: [pages[0]], finish: false } }, pages, newId), /branch_simple_answer_required/)
  assert.throws(() => buildPageLists(field, [pages[0]], { ...answers, entity: { pages: [pages[2], pages[2]], finish: false } }, pages, newId), /branch_simple_answer_required/)
  field.areas = [{ attachment_uuid: 'form', page: 0, x: 0.1, y: 0.1, w: 0.1, h: 0.1, option_uuid: 'individual' }]
  assert.throws(() => buildPageLists(field, [pages[0]], answers, pages, newId), /branch_simple_anchor_missing/)
})

test('the same page may lead to different later pages on different answers', () => {
  const { pages, field, newId } = fixture()
  const route = buildPageLists(field, [pages[0]], {
    individual: { pages: [pages[1], pages[3], pages[2]], finish: false },
    entity: { pages: [pages[3]], finish: false }
  }, pages, newId)
  assert.deepEqual(draftIssues(route, [field], pages), [])
  assert.equal(Object.values(route.nodes).filter((n) => n.type === 'page' && n.page.attachment_uuid === 'variant').length, 2)
  assert.deepEqual(previewRoute(route, { type: 'individual' }).pages.map((p) => [p.attachment_uuid, p.page]),
    [['form', 0], ['form', 1], ['variant', 0], ['form', 2]])
  assert.deepEqual(previewRoute(route, { type: 'entity' }).pages.map((p) => [p.attachment_uuid, p.page]),
    [['form', 0], ['variant', 0]])
})

test('reopens a simple route as editable page lists without changing its order', () => {
  const { pages, field, newId } = fixture()
  const answers = { individual: { pages: [pages[1], pages[3]], finish: false }, entity: { pages: [], finish: true } }
  const graph = buildPageLists(field, [pages[0]], answers, pages, newId)
  const restored = readPageLists(graph, [field], pages)
  assert.equal(restored.fieldUuid, 'type')
  assert.deepEqual(restored.sharedPages, [{ attachment_uuid: 'form', page: 0 }])
  assert.deepEqual(restored.answers.individual.pages, [{ attachment_uuid: 'form', page: 1 }, { attachment_uuid: 'variant', page: 0 }])
  assert.deepEqual(restored.answers.entity, { pages: [], finish: true })
  const rebuilt = buildPageLists(field, restored.sharedPages, restored.answers, pages, newId)
  for (const answer of ['individual', 'entity']) {
    assert.deepEqual(previewRoute(rebuilt, { type: answer }).pages, previewRoute(graph, { type: answer }).pages)
  }
})

test('preserves matching common output pages when a simple route is reopened and saved', () => {
  const { pages, field, newId } = fixture()
  const common = pages[0]
  const counterpart = pages[3]
  const answers = {
    individual: { pages: [pages[1]], finish: false, sharedReplacements: [] },
    entity: { pages: [pages[2]], finish: false, sharedReplacements: [{ from: common, to: counterpart }] }
  }
  const graph = buildPageLists(field, [common], answers, pages, newId)
  const restored = readPageLists(graph, [field], pages)
  assert.deepEqual(restored.answers.entity.sharedReplacements, [{
    from: { attachment_uuid: 'form', page: 0 }, to: { attachment_uuid: 'variant', page: 0 }
  }])
  const rebuilt = buildPageLists(field, restored.sharedPages, restored.answers, pages, newId)
  assert.deepEqual(Object.values(rebuilt.nodes).find((node) => node.type === 'choice').output_overrides,
    Object.values(graph.nodes).find((node) => node.type === 'choice').output_overrides)
  assert.deepEqual(previewRoute(rebuilt, { type: 'entity' }).outputPages,
    [{ attachment_uuid: 'variant', page: 0 }, { attachment_uuid: 'form', page: 2 }])
})

test('does not silently discard invalid or duplicate matching output pages', () => {
  const { pages, field, newId } = fixture()
  const answers = {
    individual: { pages: [pages[1]], finish: false },
    entity: { pages: [pages[2]], finish: false, sharedReplacements: [{ from: pages[0], to: pages[2] }] }
  }
  assert.throws(() => buildPageLists(field, [pages[0]], answers, pages, newId), /branch_simple_answer_required/)
  answers.entity.sharedReplacements[0].to = pages[3]
  const graph = buildPageLists(field, [pages[0]], answers, pages, newId)
  Object.values(graph.nodes).find((node) => node.type === 'choice').output_overrides.entity[0].from.page = 2
  assert.equal(readPageLists(graph, [field], pages), null)
  Object.values(graph.nodes).find((node) => node.type === 'choice').output_overrides = null
  assert.equal(readPageLists(graph, [field], pages), null)
})

test('preview flags a repeated or unavailable matching page in a later edited route', () => {
  const { pages, field, newId } = fixture()
  const graph = buildPageLists(field, [pages[0]], {
    individual: { pages: [pages[1]], finish: false },
    entity: { pages: [pages[2]], finish: false, sharedReplacements: [{ from: pages[0], to: pages[3] }] }
  }, pages, newId)
  const choice = Object.values(graph.nodes).find((node) => node.type === 'choice')
  const branch = graph.nodes[choice.choices.entity]
  branch.page = { attachment_uuid: 'variant', page: 0 }
  assert.equal(previewRoute(graph, { type: 'entity' }).error, 'branch_matching_duplicate')
  assert.ok(draftIssues(graph, [field], pages).includes('branch_matching_duplicate'))
  branch.page = { attachment_uuid: 'form', page: 2 }
  choice.output_overrides.entity[0].to.page = 99
  assert.ok(draftIssues(graph, [field], pages).includes('branch_missing_page'))
})

test('does not flatten a complex or incomplete route into page lists', () => {
  const { pages, field, newId } = fixture()
  const graph = buildPageLists(field, [pages[0]], {
    individual: { pages: [pages[1]], finish: false }, entity: { pages: [pages[2]], finish: false }
  }, pages, newId)
  const extra = addQuestion(graph, field, newId)
  assert.equal(readPageLists(extra, [field], pages), null)
  const broken = JSON.parse(JSON.stringify(graph))
  broken.nodes.orphan = { type: 'page', page: { attachment_uuid: 'form', page: 3 }, next: null }
  assert.equal(readPageLists(broken, [field], pages), null)
  const duplicate = JSON.parse(JSON.stringify(graph))
  const question = Object.values(duplicate.nodes).find((node) => node.type === 'choice')
  const entityNode = duplicate.nodes[question.choices.entity]
  entityNode.page = { attachment_uuid: 'form', page: 0 }
  assert.equal(readPageLists(duplicate, [field], pages), null)
})

test('builds a route from document pages and inserts an anchor on its page', () => {
  const { pages, field, newId } = fixture()
  const linear = createInitialRoute(pages, newId)
  const route = addQuestion(linear, field, newId)
  assert.deepEqual(pages.map((page) => page.page), [0, 1, 2, 0])
  assert.equal(linear.nodes['node-1'].next, 'node-2')
  assert.equal(route.nodes['node-1'].next, 'node-5')
  assert.deepEqual(route.nodes['node-5'].choices, { individual: 'node-2', entity: 'node-2' })
  assert.deepEqual(previewRoute(route, {}), { pages: [{ attachment_uuid: 'form', page: 0 }], pendingField: 'type' })
})

test('previews alternative paths, rejoining, and selected pages only', () => {
  const { pages, field, newId } = fixture()
  const route = addQuestion(createInitialRoute(pages, newId), field, newId)
  route.nodes['node-5'].choices.entity = 'node-3'
  route.nodes['node-2'].next = 'node-4'
  assert.deepEqual(draftIssues(route, [field], pages), [])
  assert.deepEqual(previewRoute(route, { type: 'individual' }).pages.map((page) => [page.attachment_uuid, page.page]),
    [['form', 0], ['form', 1], ['variant', 0]])
  assert.deepEqual(previewRoute(route, { type: 'entity' }).pages.map((page) => [page.attachment_uuid, page.page]),
    [['form', 0], ['form', 2], ['variant', 0]])
})

test('flags missing choices, unreachable steps, cycles, and zero-size anchor areas', () => {
  const { pages, field, newId } = fixture()
  const route = addQuestion(createInitialRoute(pages, newId), field, newId)
  delete route.nodes['node-5'].choices.entity
  assert.ok(draftIssues(route, [field], pages).includes('branch_missing_choice'))
  route.nodes['node-5'].choices.entity = 'node-3'
  route.nodes['node-2'].next = 'node-4'
  route.nodes['node-4'].next = 'node-1'
  assert.ok(draftIssues(route, [field], pages).includes('branch_cycle'))
  assert.equal(previewRoute(route, { type: 'entity' }).error, 'branch_cycle')
  route.nodes['node-4'].next = null
  field.areas[0].h = 0
  assert.ok(draftIssues(route, [field], pages).includes('branch_invalid_area'))
  field.areas[0].h = 0.1
  route.nodes['node-5'].choices.entity = 'node-2'
  route.nodes['node-2'].next = 'node-4'
  assert.ok(draftIssues(route, [field], pages).includes('branch_unreachable_step'))
})

test('requires the anchor options to appear on every path that reaches the question', () => {
  const { pages, field, newId } = fixture()
  const route = addQuestion(createInitialRoute(pages, newId), field, newId)
  route.nodes['node-5'].choices.entity = 'node-3'
  route.nodes['node-2'].next = 'node-4'
  field.areas = [{ attachment_uuid: 'form', page: 1, x: 0.1, y: 0.1, w: 0.1, h: 0.1 }]
  assert.ok(draftIssues(route, [field], pages).includes('branch_anchor_unavailable'))
})

test('can branch again using an earlier answer after paths rejoin', () => {
  const { pages, field, newId } = fixture()
  let route = addQuestion(createInitialRoute(pages, newId), field, newId)
  route = addQuestion(route, field, newId)
  route.nodes['node-1'].next = 'node-5'
  route.nodes['node-5'].choices = { individual: 'node-2', entity: 'node-3' }
  route.nodes['node-2'].next = 'node-4'
  route.nodes['node-3'].next = 'node-4'
  route.nodes['node-4'].next = 'node-6'
  route.nodes['node-6'].choices = { individual: null, entity: null }

  assert.deepEqual(draftIssues(route, [field], pages), [])
  assert.equal(previewRoute(route, { type: 'entity' }).complete, true)
})

test('previews a second independent anchor after alternative paths rejoin', () => {
  const { pages, field, newId } = fixture()
  pages.push({ attachment_uuid: 'variant', page: 1 }, { attachment_uuid: 'variant', page: 2 })
  const second = {
    uuid: 'delivery', submitter_uuid: 'customer', name: 'Delivery', type: 'select',
    options: [{ uuid: 'mail', value: 'Mail' }, { uuid: 'pickup', value: 'Pickup' }],
    areas: [{ attachment_uuid: 'variant', page: 0, x: 0.1, y: 0.1, w: 0.2, h: 0.1 }]
  }
  let route = addQuestion(createInitialRoute(pages, newId), field, newId)
  route = addQuestion(route, second, newId)
  const nodeId = (document, page) => Object.keys(route.nodes).find((id) => {
    const node = route.nodes[id]
    return node.type === 'page' && node.page.attachment_uuid === document && node.page.page === page
  })
  const typeChoice = Object.values(route.nodes).find((node) => node.field_uuid === 'type')
  const deliveryChoice = Object.values(route.nodes).find((node) => node.field_uuid === 'delivery')
  typeChoice.choices = { individual: nodeId('form', 1), entity: nodeId('form', 2) }
  route.nodes[nodeId('form', 1)].next = nodeId('variant', 0)
  route.nodes[nodeId('form', 2)].next = nodeId('variant', 0)
  deliveryChoice.choices = { mail: nodeId('variant', 1), pickup: nodeId('variant', 2) }
  route.nodes[nodeId('variant', 1)].next = null
  route.nodes[nodeId('variant', 2)].next = null

  assert.deepEqual(draftIssues(route, [field, second], pages), [])
  assert.equal(previewRoute(route, { type: 'entity' }).pendingField, 'delivery')
  for (const [type, qualificationPage] of [['individual', 1], ['entity', 2]]) {
    for (const [delivery, finalPage] of [['mail', 1], ['pickup', 2]]) {
      const preview = previewRoute(route, { type, delivery })
      assert.equal(preview.complete, true)
      assert.deepEqual(preview.pages.map((page) => [page.attachment_uuid, page.page]),
        [['form', 0], ['form', qualificationPage], ['variant', 0], ['variant', finalPage]])
    }
  }
  assert.equal(readPageLists(route, [field, second], pages), null)
})

test('warns when a required signature is missing or misplaced on a possible route', () => {
  const { pages, field, newId } = fixture()
  const route = addQuestion(createInitialRoute(pages, newId), field, newId)
  route.nodes['node-5'].choices.entity = 'node-3'
  route.nodes['node-2'].next = 'node-4'
  const placement = (id, page) => ({ attachment_uuid: id, page, x: 0.1, y: 0.2, w: 0.2, h: 0.1 })
  const signature = { uuid: 'signature', submitter_uuid: 'second', type: 'signature', required: true,
    areas: [placement('form', 1)] }
  const roles = [{ uuid: 'customer' }, { uuid: 'second' }]
  assert.ok(draftIssues(route, [field, signature], pages, 'Option', roles).includes('branch_missing_signature'))
  signature.areas.push(placement('form', 2))
  assert.deepEqual(draftIssues(route, [field, signature], pages, 'Option', roles), [])
  signature.areas[1].w = 0
  assert.ok(draftIssues(route, [field, signature], pages, 'Option', roles).includes('branch_invalid_signature_area'))
  roles[1].is_viewer = true
  assert.deepEqual(draftIssues(route, [field, signature], pages, 'Option', roles), [])
})

test('does not invent incompatible answers when an anchor is reused', () => {
  const { pages, field, newId } = fixture()
  let route = addQuestion(createInitialRoute(pages, newId), field, newId)
  route = addQuestion(route, field, newId)
  route.nodes['node-1'].next = 'node-5'
  route.nodes['node-5'].choices = { individual: 'node-2', entity: 'node-3' }
  route.nodes['node-2'].next = 'node-6'
  route.nodes['node-3'].next = 'node-6'
  route.nodes['node-6'].choices = { individual: 'node-4', entity: null }
  route.nodes['node-4'].next = null
  const signature = { uuid: 'signature', submitter_uuid: 'second', type: 'signature', required: true,
    areas: [{ attachment_uuid: 'form', page: 1, x: 0.1, y: 0.2, w: 0.2, h: 0.1 },
      { attachment_uuid: 'form', page: 2, x: 0.1, y: 0.2, w: 0.2, h: 0.1 }] }
  assert.deepEqual(draftIssues(route, [field, signature], pages, 'Option', [{ uuid: 'customer' }, { uuid: 'second' }]), [])
})

test('flags ambiguous answer labels and option areas for missing options', () => {
  const { pages, field, newId } = fixture()
  const route = addQuestion(createInitialRoute(pages, newId), field, newId)
  field.options[1].value = field.options[0].value
  assert.ok(draftIssues(route, [field], pages).includes('branch_ambiguous_answers'))
  field.options[1].value = 'Entity'
  field.areas.push({ attachment_uuid: 'form', page: 0, x: 0.1, y: 0.1, w: 0.1, h: 0.1, option_uuid: 'missing' })
  assert.ok(draftIssues(route, [field], pages).includes('branch_invalid_area'))
})

test('warns when an anchor cannot be answered by its assigned recipient', () => {
  const { pages, field, newId } = fixture()
  field.submitter_uuid = 'customer'
  const route = addQuestion(createInitialRoute(pages, newId), field, newId)
  const roles = [{ uuid: 'customer', name: 'Customer' }]
  assert.deepEqual(draftIssues(route, [field], pages, 'Option', roles), [])

  roles[0].is_viewer = true
  assert.ok(draftIssues(route, [field], pages, 'Option', roles).includes('branch_anchor_viewer'))
  roles[0].is_viewer = false
  field.readonly = true
  assert.ok(draftIssues(route, [field], pages, 'Option', roles).includes('branch_anchor_readonly'))
  field.readonly = false
  assert.ok(draftIssues(route, [field], pages, 'Option', []).includes('branch_anchor_owner_missing'))
  assert.ok(draftIssues(route, [field], pages, 'Option', [roles[0], roles[0]]).includes('branch_anchor_owner_missing'))
})

test('accepts an explicit valid default for a read-only anchor in the draft', () => {
  const { pages, field, newId } = fixture()
  const route = addQuestion(createInitialRoute(pages, newId), field, newId)
  const roles = [{ uuid: 'customer' }]
  field.readonly = true
  field.default_value = 'Individual'
  assert.ok(!draftIssues(route, [field], pages, 'Option', roles).includes('branch_anchor_readonly'))

  field.default_value = 'Unknown'
  assert.ok(draftIssues(route, [field], pages, 'Option', roles).includes('branch_anchor_readonly'))
  field.default_value = ''
  assert.ok(draftIssues(route, [field], pages, 'Option', roles).includes('branch_anchor_readonly'))
  field.options[0].value = '{{name}}'
  field.default_value = '{{name}}'
  assert.ok(draftIssues(route, [field], pages, 'Option', roles).includes('branch_anchor_readonly'))
})

test('stages checkbox grouping without changing the saved fields or positions', () => {
  const fields = ['individual', 'entity'].map((uuid, index) => ({
    uuid, name: uuid, type: 'checkbox', submitter_uuid: 'customer', preferences: {},
    areas: [{ attachment_uuid: 'form', page: 0, x: 0.1, y: 0.2 + index * 0.1, w: 0.1, h: 0.1 }]
  }))
  const original = JSON.parse(JSON.stringify(fields))
  const selections = [{ field_uuid: 'individual', value: 'Individual' }, { field_uuid: 'entity', value: 'Entity' }]
  let count = 0
  const staged = stageCheckboxGroup(fields, selections, 'Purchaser type', true, () => `new-${++count}`)
  assert.deepEqual(fields, original)
  assert.equal(staged.group.uuid, 'new-1')
  assert.deepEqual(staged.group.areas.map((area) => [area.y, area.option_uuid]), [[0.2, 'new-2'], [0.30000000000000004, 'new-3']])
  assert.deepEqual(staged.conversion.option_ids, ['new-2', 'new-3'])
  fields[1].submitter_uuid = 'other'
  assert.throws(() => stageCheckboxGroup(fields, selections, 'Purchaser type', true, () => 'unused'), /branch_group_incomplete/)
})
