// Pure helpers for the branching editor. Server-side validation remains authoritative.
export function listDocuments (schema, documents) {
  const index = Object.fromEntries(documents.map((document) => [document.uuid, document]))
  const listedDocuments = schema.filter((item) => index[item.attachment_uuid])

  return listedDocuments.map((item, documentIndex) => {
    const document = index[item.attachment_uuid]
    const count = document.metadata?.pdf?.number_of_pages || document.preview_images?.length || 0
    // The names of two uploaded documents can be identical. Their position in
    // the existing document list keeps each page choice distinguishable.
    return { uuid: item.attachment_uuid, count, label: `${listedDocuments.length > 1 ? `${documentIndex + 1}. ` : ''}${item.name || 'Document'}` }
  }).filter((document) => document.count > 0)
}

export function listPages (schema, documents) {
  return listDocuments(schema, documents).flatMap((document) =>
    Array.from({ length: document.count }, (_, page) => ({
      attachment_uuid: document.uuid,
      page,
      label: `${document.label} — ${page + 1}`
    }))
  )
}

// A selection represents either one page or an entire document. Document
// expansion follows the source order and never introduces duplicate pages.
export function expandPageSelection (selection, pages, excluded = []) {
  let value
  try { value = JSON.parse(selection) } catch { return [] }
  if (!Array.isArray(value) || value.length !== 2) return []
  const isDocument = value[0] === 'document' && typeof value[1] === 'string'
  const blocked = new Set(excluded)
  return pages.filter((page) => isDocument
    ? page.attachment_uuid === value[1]
    : page.attachment_uuid === value[0] && page.page === value[1])
    .map((page) => JSON.stringify([page.attachment_uuid, page.page]))
    .filter((key) => {
      if (blocked.has(key)) return false
      blocked.add(key)
      return true
    })
}

// For the common two-version workflow, suggest using the selected version's
// corresponding shared pages. The creator can turn this off when the two
// documents are meant to be added together instead. Page count/position alone
// does not establish that pages match; the server checks their appearance.
export function suggestMatchingDocument (selection, pages, sharedKeys, selectedKeys) {
  if (!sharedKeys.length || selectedKeys.length || new Set(pages.map((page) => page.attachment_uuid)).size !== 2) return false
  let value
  try { value = JSON.parse(selection) } catch { return false }
  if (!Array.isArray(value) || value.length !== 2 || value[0] !== 'document' || typeof value[1] !== 'string') return false
  const lookup = new Map(pages.map((page) => [JSON.stringify([page.attachment_uuid, page.page]), page]))
  const shared = sharedKeys.map((key) => lookup.get(key))
  return shared.every((page) => page && page.attachment_uuid !== value[1] &&
    lookup.has(JSON.stringify([value[1], page.page])))
}

// When a creator explicitly says that a document contains the same shared
// pages, use its corresponding pages for output and add only its other pages.
export function expandMatchingDocument (selection, pages, sharedKeys, selectedKeys) {
  let value
  try { value = JSON.parse(selection) } catch { throw new Error('branch_matching_missing') }
  if (!Array.isArray(value) || value.length !== 2 || value[0] !== 'document' || typeof value[1] !== 'string') {
    throw new Error('branch_matching_missing')
  }
  const key = (page) => JSON.stringify([page.attachment_uuid, page.page])
  const lookup = new Map(pages.map((page) => [key(page), page]))
  const targets = []
  const sharedReplacements = sharedKeys.map((sourceKey) => {
    const from = lookup.get(sourceKey)
    const to = from && lookup.get(JSON.stringify([value[1], from.page]))
    if (!from || !to) throw new Error('branch_matching_missing')
    targets.push(key(to))
    return { from: { attachment_uuid: from.attachment_uuid, page: from.page },
      to: { attachment_uuid: to.attachment_uuid, page: to.page } }
  }).filter((mapping) => key(mapping.from) !== key(mapping.to))
  if (new Set(targets).size !== targets.length) throw new Error('branch_matching_missing')
  const existing = selectedKeys.filter((item) => !targets.includes(item))
  const additions = expandPageSelection(selection, pages, [...sharedKeys, ...targets, ...existing])
  return { pages: [...existing, ...additions], sharedReplacements }
}

export function createInitialRoute (pages, newId) {
  const nodes = {}
  const ids = pages.map(() => newId())
  pages.forEach((page, index) => {
    nodes[ids[index]] = {
      type: 'page',
      page: { attachment_uuid: page.attachment_uuid, page: page.page },
      next: ids[index + 1] || null
    }
  })
  return { entry: ids[0] || null, nodes }
}

export function addQuestion (graph, field, newId) {
  const copy = JSON.parse(JSON.stringify(graph))
  const id = newId()
  const locations = new Set((field.areas || []).map((area) => JSON.stringify([area.attachment_uuid, area.page])))
  const pageId = locations.size === 1 && Object.keys(copy.nodes).find((key) => {
    const node = copy.nodes[key]
    return node.type === 'page' && locations.has(JSON.stringify([node.page.attachment_uuid, node.page.page]))
  })
  const previous = pageId ? copy.nodes[pageId].next : ''
  const choices = Object.fromEntries((field.options || []).map((option) => [option.uuid, previous]))
  copy.nodes[id] = { type: 'choice', field_uuid: field.uuid, choices }
  if (pageId) copy.nodes[pageId].next = id
  return copy
}

function sharedOutputMappings (mappings, sharedPages, answerPages, availablePages) {
  if (!Array.isArray(mappings)) throw new Error('branch_simple_answer_required')
  const key = (page) => JSON.stringify([page?.attachment_uuid, page?.page])
  const shared = new Set(sharedPages.map(key))
  const available = new Set(availablePages.map(key))
  const fromKeys = new Set()
  const normalized = mappings.map((mapping) => {
    if (!mapping || Object.keys(mapping).sort().join(',') !== 'from,to' ||
        !shared.has(key(mapping.from)) || !available.has(key(mapping.to)) || fromKeys.has(key(mapping.from))) {
      throw new Error('branch_simple_answer_required')
    }
    fromKeys.add(key(mapping.from))
    return {
      from: { attachment_uuid: mapping.from.attachment_uuid, page: mapping.from.page },
      to: { attachment_uuid: mapping.to.attachment_uuid, page: mapping.to.page }
    }
  })
  const lookup = new Map(normalized.map((mapping) => [key(mapping.from), mapping.to]))
  const output = [...sharedPages.map((page) => lookup.get(key(page)) || page), ...answerPages]
  if (new Set(output.map(key)).size !== output.length) throw new Error('branch_simple_answer_required')
  return normalized
}

// Build one choice with an explicit shared prefix and ordered pages per
// answer. Identical suffixes share nodes; routes may also end independently.
export function buildPageLists (field, sharedPages, answers, availablePages, newId) {
  const options = Array.isArray(field?.options) ? field.options : []
  const optionIds = options.map((option) => option?.uuid)
  if (!field?.uuid || !['radio', 'select'].includes(field.type) || !optionIds.length ||
      optionIds.some((id) => typeof id !== 'string' || !id) || new Set(optionIds).size !== optionIds.length) {
    throw new Error('branch_simple_question_required')
  }
  const key = (page) => JSON.stringify([page?.attachment_uuid, page?.page])
  const available = new Set(availablePages.map(key))
  const validList = (pages) => Array.isArray(pages) && pages.every((page) => available.has(key(page))) &&
    new Set(pages.map(key)).size === pages.length
  if (!validList(sharedPages) || !sharedPages.length) throw new Error('branch_simple_shared_required')
  const shared = new Set(sharedPages.map(key))
  const availableOptions = new Set()
  for (const area of field.areas || []) {
    if (!validFieldArea(area)) throw new Error('branch_invalid_area')
    if (!shared.has(key(area))) continue
    if (area.option_uuid) availableOptions.add(area.option_uuid)
    else optionIds.forEach((id) => availableOptions.add(id))
  }
  if (optionIds.some((id) => !availableOptions.has(id))) throw new Error('branch_simple_anchor_missing')

  const overrides = {}
  for (const id of optionIds) {
    const answer = answers?.[id]
    if (!answer || !validList(answer.pages) || (!answer.finish && !answer.pages.length) ||
        (answer.finish && answer.pages.length) || answer.pages.some((page) => shared.has(key(page)))) {
      throw new Error('branch_simple_answer_required')
    }
    overrides[id] = sharedOutputMappings(Object.prototype.hasOwnProperty.call(answer, 'sharedReplacements') ? answer.sharedReplacements : [],
      sharedPages, answer.pages, availablePages)
  }

  const nodes = {}
  const suffixes = new Map()
  const append = (pages, destination) => {
    let next = destination
    for (const page of [...pages].reverse()) {
      const suffix = JSON.stringify([key(page), next])
      let id = suffixes.get(suffix)
      if (!id) {
        id = newId()
        if (typeof id !== 'string' || !id || Object.prototype.hasOwnProperty.call(nodes, id)) throw new Error('branch_invalid_step')
        nodes[id] = { type: 'page', page: { attachment_uuid: page.attachment_uuid, page: page.page }, next }
        suffixes.set(suffix, id)
      }
      next = id
    }
    return next
  }
  const choices = Object.fromEntries(optionIds.map((id) => [id, append(answers[id].pages, null)]))
  const choiceId = newId()
  if (typeof choiceId !== 'string' || !choiceId || Object.prototype.hasOwnProperty.call(nodes, choiceId)) throw new Error('branch_invalid_step')
  nodes[choiceId] = { type: 'choice', field_uuid: field.uuid, choices }
  if (Object.values(overrides).some((mappings) => mappings.length)) nodes[choiceId].output_overrides = overrides
  return { entry: append(sharedPages, choiceId), nodes }
}

// Only restore routes that can be represented without losing information.
// More complex graphs remain editable in the detailed route editor.
export function readPageLists (graph, fields, availablePages) {
  if (!graph?.entry || !graph.nodes || typeof graph.nodes !== 'object') return null
  const nodes = graph.nodes
  const pageKey = (page) => JSON.stringify([page?.attachment_uuid, page?.page])
  const available = new Set(availablePages.map(pageKey))
  const reached = new Set()
  const sharedPages = []
  const sharedKeys = new Set()
  let id = graph.entry
  while (id && nodes[id]?.type === 'page') {
    const page = nodes[id].page
    const key = pageKey(page)
    if (reached.has(id) || !available.has(key) || sharedKeys.has(key) || !Object.prototype.hasOwnProperty.call(nodes[id], 'next')) return null
    reached.add(id)
    sharedPages.push(page)
    sharedKeys.add(key)
    id = nodes[id].next
  }
  const choice = nodes[id]
  if (!sharedPages.length || !choice || choice.type !== 'choice') return null
  reached.add(id)
  const field = fields.find((item) => item.uuid === choice.field_uuid && ['radio', 'select'].includes(item.type))
  const options = Array.isArray(field?.options) ? field.options : []
  const optionIds = options.map((option) => option?.uuid)
  if (!optionIds.length || optionIds.some((option) => typeof option !== 'string' || !option) ||
      new Set(optionIds).size !== optionIds.length || !choice.choices || Array.isArray(choice.choices) ||
      typeof choice.choices !== 'object' || Object.keys(choice.choices).length !== optionIds.length ||
      optionIds.some((option) => !Object.prototype.hasOwnProperty.call(choice.choices, option))) return null
  const overrides = choice.output_overrides
  const hasOverrides = Object.prototype.hasOwnProperty.call(choice, 'output_overrides')
  if (hasOverrides && (!overrides || Array.isArray(overrides) || typeof overrides !== 'object' ||
      Object.keys(overrides).length !== optionIds.length || optionIds.some((option) => !Object.prototype.hasOwnProperty.call(overrides, option)))) return null

  const answerEntries = []
  for (const option of optionIds) {
    const pages = []
    const pathNodes = new Set()
    const pathKeys = new Set(sharedKeys)
    let next = choice.choices[option]
    while (next !== null) {
      const node = nodes[next]
      if (!next || !node || node.type !== 'page' || pathNodes.has(next) || !Object.prototype.hasOwnProperty.call(node, 'next')) return null
      const key = pageKey(node.page)
      if (!available.has(key) || pathKeys.has(key)) return null
      pathNodes.add(next)
      pathKeys.add(key)
      reached.add(next)
      pages.push(node.page)
      next = node.next
    }
    const answer = { pages, finish: pages.length === 0 }
    if (hasOverrides) {
      try { answer.sharedReplacements = sharedOutputMappings(overrides[option], sharedPages, pages, availablePages) } catch { return null }
    }
    answerEntries.push([option, answer])
  }
  if (reached.size !== Object.keys(nodes).length) return null
  return { fieldUuid: field.uuid, sharedPages, answers: Object.fromEntries(answerEntries) }
}

// Prepare a local preview; the server repeats validation and performs the
// actual conversion atomically when the creator saves the draft.
export function stageCheckboxGroup (fields, selections, name, required, newId) {
  if (!Array.isArray(selections) || selections.length < 2 || !name?.trim()) throw new Error('branch_group_incomplete')
  const ids = selections.map((item) => item.field_uuid)
  const labels = selections.map((item) => item.value?.trim())
  if (new Set(ids).size !== ids.length || labels.some((label) => !label) || new Set(labels.map((label) => label.toLowerCase())).size !== labels.length) {
    throw new Error('branch_group_incomplete')
  }
  const selected = ids.map((id) => fields.find((field) => field.uuid === id))
  if (selected.some((field) => field?.type !== 'checkbox' || !field.areas?.length) ||
      new Set(selected.map((field) => field.submitter_uuid)).size !== 1) throw new Error('branch_group_incomplete')

  const fieldId = newId()
  const optionIds = selections.map(() => newId())
  const group = {
    uuid: fieldId, submitter_uuid: selected[0].submitter_uuid, name: name.trim(), type: 'radio', required,
    preferences: {}, options: labels.map((value, index) => ({ uuid: optionIds[index], value })),
    areas: selected.flatMap((field, index) => field.areas.map((area) => ({ ...area, option_uuid: optionIds[index] })))
  }
  const first = fields.findIndex((field) => ids.includes(field.uuid))
  const remaining = JSON.parse(JSON.stringify(fields.filter((field) => !ids.includes(field.uuid))))
  remaining.splice(first, 0, group)
  return {
    fields: remaining, group,
    conversion: { field_id: fieldId, option_ids: optionIds, name: name.trim(), required,
      selections: selections.map((item, index) => ({ field_uuid: item.field_uuid, value: labels[index] })) }
  }
}

export function previewRoute (graph, answers) {
  if (!graph?.entry || !graph.nodes) return { pages: [], error: 'branch_choose_start' }
  const pages = []
  const outputPages = []
  let hasOverrides = false
  const replaced = new Map()
  const result = (extra) => ({ pages, ...(hasOverrides ? { outputPages } : {}), ...extra })
  const seen = new Set()
  let id = graph.entry

  while (id !== null) {
    if (!id || !graph.nodes[id]) return result({ error: 'branch_missing_step' })
    if (seen.has(id)) return result({ error: 'branch_cycle' })
    seen.add(id)
    const node = graph.nodes[id]
    if (node.type === 'page') {
      pages.push(node.page)
      outputPages.push(node.page)
      id = node.next
    } else if (node.type === 'choice') {
      const answer = answers[node.field_uuid]
      if (!answer) return result({ pendingField: node.field_uuid })
      if (!Object.prototype.hasOwnProperty.call(node.choices || {}, answer)) return result({ error: 'branch_missing_choice' })
      if (Object.prototype.hasOwnProperty.call(node, 'output_overrides')) {
        hasOverrides = true
        const mappings = node.output_overrides?.[answer]
        if (!Array.isArray(mappings)) return result({ error: 'branch_matching_missing' })
        for (const mapping of mappings) {
          const matches = pages.map((page, index) => JSON.stringify([page?.attachment_uuid, page?.page]) ===
            JSON.stringify([mapping?.from?.attachment_uuid, mapping?.from?.page]) ? index : -1).filter((index) => index >= 0)
          if (matches.length !== 1 || !mapping?.to?.attachment_uuid || !Number.isInteger(mapping.to.page)) {
            return result({ error: 'branch_matching_missing' })
          }
          const fromKey = JSON.stringify([mapping.from.attachment_uuid, mapping.from.page])
          const toKey = JSON.stringify([mapping.to.attachment_uuid, mapping.to.page])
          if (replaced.has(fromKey) && replaced.get(fromKey) !== toKey) return result({ error: 'branch_matching_duplicate' })
          replaced.set(fromKey, toKey)
          outputPages[matches[0]] = mapping.to
        }
      }
      id = node.choices[answer]
    } else {
      return result({ error: 'branch_invalid_step' })
    }
  }

  if (replaced.size && new Set(outputPages.map((page) => JSON.stringify([page.attachment_uuid, page.page]))).size !== outputPages.length) {
    return result({ error: 'branch_matching_duplicate' })
  }
  return result({ complete: true })
}

// These checks help the creator repair a draft. The server must revalidate it.
export function draftIssues (graph, fields, pages, optionWord = 'Option', roles = null) {
  if (!graph?.entry || !graph.nodes?.[graph.entry]) return ['branch_choose_start']
  const nodes = graph.nodes
  const fieldIndex = Object.fromEntries(fields.map((field) => [field.uuid, field]))
  const pageKeys = new Set(pages.map((page) => JSON.stringify([page.attachment_uuid, page.page])))
  const edges = {}
  const issues = new Set()

  for (const [id, node] of Object.entries(nodes)) {
    if (node?.type === 'page') {
      if (!pageKeys.has(JSON.stringify([node.page?.attachment_uuid, node.page?.page]))) issues.add('branch_missing_page')
      edges[id] = [node.next]
    } else if (node?.type === 'choice') {
      const field = fieldIndex[node.field_uuid]
      const options = Array.isArray(field?.options) ? field.options : []
      const optionIds = options.map((option) => option.uuid)
      if (!field || !['radio', 'select'].includes(field.type) || !optionIds.length || optionIds.some((key) => typeof key !== 'string' || !key) || new Set(optionIds).size !== optionIds.length) {
        issues.add('branch_missing_question')
      }
      if (field && Array.isArray(roles)) {
        const owners = roles.filter((role) => role.uuid === field.submitter_uuid)
        if (owners.length !== 1) issues.add('branch_anchor_owner_missing')
        else if (owners[0].is_viewer) issues.add('branch_anchor_viewer')
      }
      // Static defaults that match an option can be resolved by the server
      // when it creates the request. Dynamic defaults remain uncertain here.
      const literalDefault = typeof field?.default_value === 'string' && field.default_value.trim() &&
        !/\{\{?\w+\}\}?/.test(field.default_value) && options.some((option) => option.value === field.default_value)
      if (field?.readonly === true && !literalDefault) issues.add('branch_anchor_readonly')
      const labels = options.map((option, index) => typeof option.value === 'string' && option.value.trim() ? option.value : `${optionWord} ${index + 1}`)
      if (new Set(labels).size !== labels.length) issues.add('branch_ambiguous_answers')
      if (!node.choices || Array.isArray(node.choices) || typeof node.choices !== 'object' || Object.keys(node.choices).length !== optionIds.length || optionIds.some((key) => !Object.prototype.hasOwnProperty.call(node.choices, key))) {
        issues.add('branch_missing_choice')
      }
      if ((field?.areas || []).some((area) => !validFieldArea(area) || (area.option_uuid && !optionIds.includes(area.option_uuid)))) {
        issues.add('branch_invalid_area')
      }
      edges[id] = Object.values(node.choices || {})
    } else {
      issues.add('branch_invalid_step')
      edges[id] = []
    }
    if (edges[id].some((target) => target !== null && (!target || !Object.prototype.hasOwnProperty.call(nodes, target)))) issues.add('branch_missing_step')
    edges[id] = edges[id].filter((target) => target !== null && Object.prototype.hasOwnProperty.call(nodes, target))
  }

  const indegree = Object.fromEntries(Object.keys(nodes).map((id) => [id, 0]))
  Object.values(edges).flat().forEach((id) => { indegree[id] += 1 })
  const ready = Object.keys(indegree).filter((id) => indegree[id] === 0)
  const order = []
  while (ready.length) {
    const id = ready.pop()
    order.push(id)
    edges[id].forEach((target) => { if (--indegree[target] === 0) ready.push(target) })
  }
  if (order.length !== Object.keys(nodes).length) issues.add('branch_cycle')

  const reached = new Set()
  const remaining = [graph.entry]
  while (remaining.length) {
    const id = remaining.pop()
    if (reached.has(id)) continue
    reached.add(id)
    remaining.push(...(edges[id] || []))
  }
  if (reached.size !== Object.keys(nodes).length) issues.add('branch_unreachable_step')

  // Only calculate preceding anchor areas for a complete, acyclic graph.
  if (issues.size === 0) {
    const availability = { [graph.entry]: new Set() }
    for (const id of order) {
      const node = nodes[id]
      const available = new Set(availability[id])
      if (node.type === 'page') {
        for (const field of fields.filter((item) => ['radio', 'select'].includes(item.type))) {
          for (const area of field.areas || []) {
            if (area.attachment_uuid !== node.page.attachment_uuid || area.page !== node.page.page || !validFieldArea(area)) continue
            const options = area.option_uuid ? [area.option_uuid] : (field.options || []).map((option) => option.uuid)
            options.forEach((option) => available.add(JSON.stringify([field.uuid, option])))
          }
        }
      } else {
        const field = fieldIndex[node.field_uuid]
        if (field.options.some((option) => !available.has(JSON.stringify([field.uuid, option.uuid])))) issues.add('branch_anchor_unavailable')
      }
      for (const target of edges[id]) {
        availability[target] = availability[target]
          ? new Set([...availability[target]].filter((value) => available.has(value)))
          : new Set(available)
      }
    }
  }

  // Check the same actual answer combinations as the server. An earlier
  // answer can be used again after paths rejoin, so treating every later
  // choice as independent can incorrectly flag an impossible route.
  if (issues.size === 0) {
    const allowedRoles = roles ? new Set(roles.filter((role) => !role.is_viewer).map((role) => role.uuid)) : null
    const signatures = fields.filter((field) => field.type === 'signature' && field.required && !field.readonly &&
      Array.isArray(field.areas) && field.areas.length && (!allowedRoles || allowedRoles.has(field.submitter_uuid)))
    const owners = new Set(signatures.map((field) => field.submitter_uuid))
    const pending = [{}]
    let resolutions = 0
    while (pending.length) {
      if (++resolutions > 512) { issues.add('branch_too_many_routes'); break }
      const answers = pending.pop()
      const result = previewRoute(graph, answers)
      if (result.pendingField) {
        for (const option of fieldIndex[result.pendingField].options) pending.push({ ...answers, [result.pendingField]: option.uuid })
        continue
      }
      if (!result.complete) { if (result.error) issues.add(result.error); break }
      if (result.outputPages?.some((page) => !pageKeys.has(JSON.stringify([page.attachment_uuid, page.page])))) {
        issues.add('branch_missing_page')
        break
      }
      const selected = new Set(result.pages.map((page) => JSON.stringify([page.attachment_uuid, page.page])))
      for (const owner of owners) {
        const activeAreas = signatures.filter((field) => field.submitter_uuid === owner)
          .flatMap((field) => field.areas)
          .filter((area) => area && selected.has(JSON.stringify([area.attachment_uuid, area.page])))
        if (!activeAreas.length) issues.add('branch_missing_signature')
        if (activeAreas.some((area) => !validFieldArea(area))) issues.add('branch_invalid_signature_area')
      }
    }
  }

  return [...issues]
}

function validFieldArea (area) {
  if (!area || typeof area !== 'object') return false
  const { x, y, w, h } = area
  return [x, y, w, h].every(Number.isFinite) && x >= 0 && y >= 0 && w > 0 && h > 0 &&
    x + w <= 1 + 1e-9 && y + h <= 1 + 1e-9
}
