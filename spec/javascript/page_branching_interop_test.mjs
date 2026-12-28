import test from 'node:test'
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { addQuestion, buildPageLists, createInitialRoute, draftIssues, listPages, previewRoute } from '../../app/javascript/template_builder/page_branching_logic.mjs'

function serverCheck (graph, fields, documents, answers) {
  const ruby = `require 'json'; require './lib/branching/route'; data = JSON.parse(STDIN.read); begin; route = Branching::Route.new(data['graph'], fields: data['fields'], documents: data['documents']); puts JSON.generate({ 'result' => route.resolve(data['answers']) }); rescue Branching::InvalidRoute => error; puts JSON.generate({ 'error' => error.message }); end`
  const result = spawnSync('ruby', ['-e', ruby], { input: JSON.stringify({ graph, fields, documents, answers }), encoding: 'utf8' })
  assert.equal(result.status, 0, result.stderr)
  return JSON.parse(result.stdout)
}

function serverOutputCheck (graph, fields, documents, answers) {
  const ruby = `require 'json'; require './lib/branching/output_pages'; data = JSON.parse(STDIN.read); begin; result = Branching::OutputPages.call(graph: data['graph'], fields: data['fields'], documents: data['documents'], answers: data['answers']); puts JSON.generate({ 'result' => result }); rescue Branching::InvalidRoute => error; puts JSON.generate({ 'error' => error.message }); end`
  const result = spawnSync('ruby', ['-e', ruby], { input: JSON.stringify({ graph, fields, documents, answers }), encoding: 'utf8' })
  assert.equal(result.status, 0, result.stderr)
  return JSON.parse(result.stdout)
}

test('editor routes resolve the same selected pages as the server route engine', () => {
  const pages = listPages([{ attachment_uuid: 'form', name: 'Form' }], [
    { uuid: 'form', metadata: { pdf: { number_of_pages: 4 } }, preview_images: [] }
  ])
  const field = {
    uuid: 'type', type: 'radio',
    options: [{ uuid: 'individual', value: 'Individual' }, { uuid: 'entity', value: 'Entity' }],
    areas: [{ attachment_uuid: 'form', page: 0, x: 0.1, y: 0.1, w: 0.1, h: 0.1 }]
  }
  let index = 0
  const route = addQuestion(createInitialRoute(pages, () => `node-${++index}`), field, () => `node-${++index}`)
  route.nodes['node-5'].choices.entity = 'node-3'
  route.nodes['node-2'].next = 'node-4'
  assert.deepEqual(draftIssues(route, [field], pages), [])

  for (const answer of ['individual', 'entity']) {
    const answers = { type: answer }
    const server = serverCheck(route, [field], { form: 4 }, answers)
    assert.deepEqual(server.result.pages, previewRoute(route, answers).pages)
    assert.equal(server.result.pending_field, null)
  }

  field.areas[0].h = 0
  assert.ok(draftIssues(route, [field], pages).includes('branch_invalid_area'))
  assert.equal(serverCheck(route, [field], { form: 4 }, {}).error, 'Anchor has an invalid area')
})

test('page-list routes agree with the server for alternate documents and independent endings', () => {
  const pages = listPages([{ attachment_uuid: 'form', name: 'Questionnaire' }, { attachment_uuid: 'variant', name: 'Other signature' }], [
    { uuid: 'form', metadata: { pdf: { number_of_pages: 4 } } },
    { uuid: 'variant', metadata: { pdf: { number_of_pages: 4 } } }
  ])
  const field = { uuid: 'type', type: 'radio', options: [
    { uuid: 'individual', value: 'Individual' }, { uuid: 'entity', value: 'Entity' }, { uuid: 'stop', value: 'Stop' }
  ], areas: [{ attachment_uuid: 'form', page: 0, x: 0.1, y: 0.1, w: 0.1, h: 0.1 }] }
  let index = 0
  const route = buildPageLists(field, [pages[0]], {
    individual: { pages: [pages[1], pages[3]], finish: false },
    entity: { pages: [pages[2], pages[7]], finish: false },
    stop: { pages: [], finish: true }
  }, pages, () => `page-list-${++index}`)
  assert.deepEqual(draftIssues(route, [field], pages), [])
  for (const answer of ['individual', 'entity', 'stop']) {
    const answers = { type: answer }
    const server = serverCheck(route, [field], { form: 4, variant: 4 }, answers)
    assert.deepEqual(server.result.pages, previewRoute(route, answers).pages)
    assert.equal(server.result.pending_field, null)
  }
})

test('editor and server agree on displayed and physical pages for matched documents', () => {
  const pages = listPages([{ attachment_uuid: 'ssn', name: 'SSN' }, { attachment_uuid: 'tin', name: 'TIN' }], [
    { uuid: 'ssn', metadata: { pdf: { number_of_pages: 4 } } },
    { uuid: 'tin', metadata: { pdf: { number_of_pages: 4 } } }
  ])
  const field = { uuid: 'type', type: 'radio', options: [
    { uuid: 'individual', value: 'Individual' }, { uuid: 'entity', value: 'Entity' }
  ], areas: [{ attachment_uuid: 'ssn', page: 0, x: 0.1, y: 0.1, w: 0.1, h: 0.1 }] }
  let index = 0
  const route = buildPageLists(field, [pages[0]], {
    individual: { pages: [pages[1], pages[3]], finish: false },
    entity: { pages: [pages[6], pages[7]], finish: false, sharedReplacements: [{ from: pages[0], to: pages[4] }] }
  }, pages, () => `matched-${++index}`)
  for (const answer of ['individual', 'entity']) {
    const answers = { type: answer }
    const client = previewRoute(route, answers)
    const server = serverOutputCheck(route, [field], { ssn: 4, tin: 4 }, answers)
    assert.deepEqual(server.result.pages, client.pages)
    assert.deepEqual(server.result.output_pages, client.outputPages)
    assert.equal(server.result.pending_field, null)
  }
})

test('editor and server reject anchors that are missing coordinates or lie outside the page', () => {
  const pages = listPages([{ attachment_uuid: 'form', name: 'Form' }], [
    { uuid: 'form', metadata: { pdf: { number_of_pages: 2 } } }
  ])
  const field = { uuid: 'type', type: 'radio', options: [
    { uuid: 'individual', value: 'Individual' }, { uuid: 'entity', value: 'Entity' }
  ], areas: [{ attachment_uuid: 'form', page: 0, x: 0.1, y: 0.1, w: 0.2, h: 0.1 }] }
  let index = 0
  const answers = { individual: { pages: [pages[1]], finish: false }, entity: { pages: [], finish: true } }
  const route = buildPageLists(field, [pages[0]], answers, pages, () => `geometry-${++index}`)
  const valid = { ...field.areas[0] }
  for (const invalid of [{ x: undefined }, { y: undefined }, { x: -0.1 }, { y: -0.1 }, { x: 0.9 }, { y: 0.95 }]) {
    field.areas[0] = { ...valid, ...invalid }
    assert.ok(draftIssues(route, [field], pages).includes('branch_invalid_area'))
    assert.throws(() => buildPageLists(field, [pages[0]], answers, pages, () => `geometry-${++index}`), /branch_invalid_area/)
    assert.equal(serverCheck(route, [field], { form: 2 }, {}).error, 'Anchor has an invalid area')
  }
  field.areas[0] = valid
  assert.deepEqual(draftIssues(route, [field], pages), [])
  assert.equal(serverCheck(route, [field], { form: 2 }, {}).result.pending_field, 'type')
})
