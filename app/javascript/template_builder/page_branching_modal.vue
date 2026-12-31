<template>
  <div
    class="modal modal-open items-center !animate-none"
    role="dialog"
    aria-modal="true"
    aria-labelledby="page-branching-title"
    @keydown.esc.prevent="!saving && $emit('close')"
  >
    <div class="absolute inset-0" @click="!saving && $emit('close')" />
    <div class="modal-box relative w-full max-w-4xl max-h-[92vh] flex flex-col p-0">
      <div class="flex justify-between items-center border-b px-5 py-3">
        <h2 id="page-branching-title" class="font-semibold text-lg">{{ t('page_branching') }}</h2>
        <button type="button" class="btn btn-ghost btn-sm" :disabled="saving" :aria-label="t('branch_close')" @click="$emit('close')">&times;</button>
      </div>

      <div v-if="invalidSavedGraph" class="p-5" role="alert">
        {{ t('branch_invalid_saved') }}
      </div>
      <div v-else class="overflow-y-auto p-5">
      <fieldset :disabled="saving" class="space-y-6">
        <p class="text-sm text-base-content/70">{{ t('branch_intro') }}</p>

        <section v-if="checkboxFields.length >= 2 || conversion" class="space-y-3">
          <button v-if="checkboxFields.length >= 2 && !conversion && !grouping" type="button" class="btn btn-outline btn-sm" @click="startGrouping">
            {{ t('branch_group_button') }}
          </button>
          <div v-if="grouping && !conversion" class="rounded-lg border border-base-300 p-3 space-y-3">
            <p class="text-sm">{{ t('branch_group_help') }}</p>
            <label for="branch-group-name" class="block text-sm">{{ t('branch_group_name') }}</label>
            <input id="branch-group-name" v-model="groupName" class="input input-bordered input-sm w-full" type="text">
            <div v-for="field in checkboxFields" :key="field.uuid" class="flex flex-wrap gap-2 items-center">
              <label class="flex items-center gap-2 text-sm">
                <input v-model="selectedCheckboxes" class="checkbox checkbox-sm" type="checkbox" :value="field.uuid">
                {{ fieldLabelWithLocation(field) }}
              </label>
              <input v-if="selectedCheckboxes.includes(field.uuid)" v-model="groupLabels[field.uuid]" class="input input-bordered input-sm flex-1" type="text" :aria-label="`${fieldLabelWithLocation(field)} — ${t('branch_answer_label')}`">
            </div>
            <label class="flex items-center gap-2 text-sm"><input v-model="groupRequired" class="checkbox checkbox-sm" type="checkbox">{{ t('branch_group_required') }}</label>
            <p v-if="groupError" class="text-error text-sm" role="alert">{{ t(groupError) }}</p>
            <button type="button" class="btn btn-outline btn-sm" @click="stageGroup">{{ t('branch_group_use') }}</button>
          </div>
          <div v-if="conversion" class="flex flex-wrap items-center gap-3 text-sm">
            <span>{{ t('branch_group_staged') }}</span>
            <button type="button" class="btn btn-ghost btn-xs" @click="resetGroup">{{ t('branch_group_reset') }}</button>
          </div>

        </section>

        <section class="space-y-3 rounded-lg border border-base-300 p-4" aria-labelledby="branch-simple-title">
          <div class="flex flex-wrap justify-between gap-2 items-center">
            <h3 id="branch-simple-title" class="font-semibold">{{ t('branch_simple_title') }}</h3>
            <button type="button" class="btn btn-outline btn-sm" @click="togglePageLists">
              {{ t(simpleOpen ? 'branch_simple_hide' : 'branch_simple_show') }}
            </button>
          </div>
          <template v-if="simpleOpen">
            <p class="text-sm text-base-content/70">{{ t('branch_simple_help') }}</p>
            <p v-if="simpleReplacementOnly" class="text-sm text-base-content/70">{{ t('branch_simple_complex_route') }}</p>
            <label for="branch-simple-field" class="block text-sm font-medium">{{ t('branch_choose_question') }}</label>
            <select id="branch-simple-field" v-model="simpleField" class="select select-bordered w-full" @change="resetSimpleAnswers">
              <option value="">{{ t('branch_choose_question') }}</option>
              <option v-for="field in eligibleFields" :key="field.uuid" :value="field.uuid">{{ fieldLabelWithLocation(field) }}</option>
            </select>
            <template v-if="fieldFor(simpleField)">
              <div class="space-y-2">
                <h4 class="font-medium text-sm">{{ t('branch_simple_shared') }}</h4>
                <p class="text-xs text-base-content/70">{{ t('branch_simple_shared_help') }}</p>
                <div class="flex gap-2">
                  <select v-model="simpleSharedSelection" class="select select-bordered select-sm w-full" :aria-label="t('branch_choose_page_or_document')">
                    <option value="">{{ t('branch_choose_page_or_document') }}</option>
                    <optgroup :label="t('branch_documents')">
                      <option v-for="document in documents" :key="document.uuid" :value="documentKey(document)" :disabled="!hasAvailablePages(document, simpleShared)">{{ document.label }}</option>
                    </optgroup>
                    <optgroup :label="t('branch_pages')">
                      <option v-for="page in pages" :key="pageKey(page)" :value="pageKey(page)" :disabled="simpleShared.includes(pageKey(page))">{{ page.label }}</option>
                    </optgroup>
                  </select>
                  <button type="button" class="btn btn-outline btn-sm" :disabled="!simpleSharedSelection" @click="addSimpleShared">{{ t('branch_add_selected') }}</button>
                </div>
                <ol class="list-decimal list-inside space-y-1 text-sm">
                  <li v-for="(key, index) in simpleShared" :key="key" class="flex flex-wrap items-center gap-2">
                    <span class="grow">{{ index + 1 }}. {{ simplePageLabel(key) }}</span>
                    <button type="button" class="btn btn-ghost btn-xs" :disabled="index === 0" :aria-label="`${t('branch_simple_up')}: ${simplePageLabel(key)}`" @click="moveSimplePage(simpleShared, index, -1)">{{ t('branch_simple_up') }}</button>
                    <button type="button" class="btn btn-ghost btn-xs" :disabled="index === simpleShared.length - 1" :aria-label="`${t('branch_simple_down')}: ${simplePageLabel(key)}`" @click="moveSimplePage(simpleShared, index, 1)">{{ t('branch_simple_down') }}</button>
                    <button type="button" class="btn btn-ghost btn-xs" :aria-label="`${t('remove')}: ${simplePageLabel(key)}`" @click="removeSimplePage(simpleShared, index)">{{ t('remove') }}</button>
                  </li>
                </ol>
              </div>
              <div v-for="(option, index) in fieldFor(simpleField).options || []" :key="option.uuid" class="space-y-2 rounded border border-base-300 p-3">
                <h4 class="font-medium text-sm">{{ option.value || `${t('option')} ${index + 1}` }}</h4>
                <label class="flex items-center gap-2 text-sm">
                  <input v-model="simpleAnswers[option.uuid].finish" class="checkbox checkbox-sm" type="checkbox" @change="markSimpleChanged">
                  {{ t('branch_simple_finish_here') }}
                </label>
                <div class="flex gap-2">
                  <select v-model="simpleAnswers[option.uuid].selection" class="select select-bordered select-sm w-full" :disabled="simpleAnswers[option.uuid].finish" :aria-label="`${t('branch_choose_page_or_document')}: ${option.value || index + 1}`" @change="updateMatchSuggestion(option.uuid)">
                    <option value="">{{ t('branch_choose_page_or_document') }}</option>
                    <optgroup :label="t('branch_documents')">
                      <option v-for="document in documents" :key="document.uuid" :value="documentKey(document)" :disabled="!hasAvailablePages(document, [...simpleShared, ...simpleAnswers[option.uuid].pages])">{{ document.label }}</option>
                    </optgroup>
                    <optgroup :label="t('branch_pages')">
                      <option v-for="page in pages" :key="pageKey(page)" :value="pageKey(page)" :disabled="simpleShared.includes(pageKey(page)) || simpleAnswers[option.uuid].pages.includes(pageKey(page))">{{ page.label }}</option>
                    </optgroup>
                  </select>
                  <button type="button" class="btn btn-outline btn-sm" :disabled="simpleAnswers[option.uuid].finish || !simpleAnswers[option.uuid].selection" @click="addSimpleAnswerPage(option.uuid)">{{ t('branch_add_selected') }}</button>
                </div>
                <label v-if="isDocumentSelection(simpleAnswers[option.uuid].selection) && simpleShared.length" class="flex items-start gap-2 text-sm">
                  <input v-model="simpleAnswers[option.uuid].matchShared" class="checkbox checkbox-sm" type="checkbox" :disabled="simpleAnswers[option.uuid].finish">
                  <span>{{ t('branch_matching_use') }}</span>
                </label>
                <p v-if="simpleAnswers[option.uuid].matchShared && isDocumentSelection(simpleAnswers[option.uuid].selection)" class="text-xs text-base-content/70">{{ t('branch_matching_help') }}</p>
                <ul v-if="simpleAnswers[option.uuid].sharedReplacements.length" class="text-xs space-y-1">
                  <li v-for="(mapping, mappingIndex) in simpleAnswers[option.uuid].sharedReplacements" :key="pageKey(mapping.from)" class="flex items-center gap-2">
                    <span>{{ simplePageLabel(pageKey(mapping.from)) }} → {{ simplePageLabel(pageKey(mapping.to)) }}</span>
                    <button type="button" class="btn btn-ghost btn-xs" @click="removeSimpleReplacement(option.uuid, mappingIndex)">{{ t('remove') }}</button>
                  </li>
                </ul>
                <ol v-if="!simpleAnswers[option.uuid].finish" class="list-decimal list-inside space-y-1 text-sm">
                  <li v-for="(key, pageIndex) in simpleAnswers[option.uuid].pages" :key="key" class="flex flex-wrap items-center gap-2">
                    <span class="grow">{{ pageIndex + 1 }}. {{ simplePageLabel(key) }}</span>
                    <button type="button" class="btn btn-ghost btn-xs" :disabled="pageIndex === 0" :aria-label="`${t('branch_simple_up')}: ${simplePageLabel(key)}`" @click="moveSimplePage(simpleAnswers[option.uuid].pages, pageIndex, -1)">{{ t('branch_simple_up') }}</button>
                    <button type="button" class="btn btn-ghost btn-xs" :disabled="pageIndex === simpleAnswers[option.uuid].pages.length - 1" :aria-label="`${t('branch_simple_down')}: ${simplePageLabel(key)}`" @click="moveSimplePage(simpleAnswers[option.uuid].pages, pageIndex, 1)">{{ t('branch_simple_down') }}</button>
                    <button type="button" class="btn btn-ghost btn-xs" :aria-label="`${t('remove')}: ${simplePageLabel(key)}`" @click="removeSimplePage(simpleAnswers[option.uuid].pages, pageIndex)">{{ t('remove') }}</button>
                  </li>
                </ol>
              </div>
              <p v-if="simpleError" class="text-error text-sm" role="alert">{{ t(simpleError) }}</p>
              <div class="flex flex-wrap gap-2 items-center">
                <button type="button" class="btn btn-outline btn-sm" @click="applyPageLists">{{ t('branch_simple_apply') }}</button>
                <button v-if="simpleDirty" type="button" class="btn btn-ghost btn-sm" @click="discardPageLists">{{ t('branch_simple_discard') }}</button>
                <span class="text-xs text-base-content/70">{{ t('branch_simple_replace_help') }}</span>
              </div>
            </template>
          </template>
        </section>

        <details class="space-y-4 rounded-lg border border-base-300 p-4">
        <summary class="cursor-pointer font-semibold">{{ t('branch_detailed_editor') }}</summary>
        <section class="space-y-3" aria-labelledby="branch-questions-title">
          <h3 id="branch-questions-title" class="font-semibold">{{ t('branch_questions') }}</h3>
          <div class="flex flex-col sm:flex-row gap-2">
            <label class="sr-only" for="branch-field">{{ t('branch_choose_question') }}</label>
            <select id="branch-field" v-model="selectedField" class="select select-bordered w-full">
              <option value="">{{ t('branch_choose_question') }}</option>
              <option v-for="field in availableFields" :key="field.uuid" :value="field.uuid">{{ fieldLabelWithLocation(field) }}</option>
            </select>
            <button type="button" class="btn btn-outline" :disabled="!selectedField" @click="addSelectedQuestion">
              {{ t('branch_add_question') }}
            </button>
          </div>
          <p v-if="!eligibleFields.length" class="text-sm text-base-content/70">{{ t('branch_no_questions') }}</p>

          <div v-for="[id, node] in questionNodes" :key="id" class="rounded-lg border border-base-300 p-3 space-y-3">
            <div class="flex justify-between gap-3 items-start">
              <strong>{{ questionLabel(id, node) }}</strong>
              <button type="button" class="btn btn-ghost btn-xs" @click="removeStep(id)">{{ t('remove') }}</button>
            </div>
            <template v-if="fieldFor(node.field_uuid)">
              <div v-for="(option, index) in fieldFor(node.field_uuid).options || []" :key="option.uuid" class="grid sm:grid-cols-2 gap-2 items-center">
                <label :for="`branch-answer-${id}-${option.uuid}`" class="text-sm">{{ option.value || `${t('option')} ${index + 1}` }}</label>
                <select :id="`branch-answer-${id}-${option.uuid}`" v-model="node.choices[option.uuid]" class="select select-bordered select-sm w-full">
                  <option value="">{{ t('branch_choose_next') }}</option>
                  <option v-if="missingTarget(node.choices[option.uuid])" :value="node.choices[option.uuid]">{{ t('branch_missing_step') }}</option>
                  <option :value="null">{{ t('branch_finish') }}</option>
                  <option v-for="target in targets(id)" :key="target.id" :value="target.id">{{ target.label }}</option>
                </select>
              </div>
              <button v-if="staleChoices(node, fieldFor(node.field_uuid))" type="button" class="btn btn-outline btn-xs" @click="syncChoices(node, fieldFor(node.field_uuid))">
                {{ t('branch_update_answers') }}
              </button>
            </template>
            <p v-else class="text-sm text-error">{{ t('branch_missing_question') }}</p>
          </div>
        </section>

        <section class="space-y-3" aria-labelledby="branch-pages-title">
          <h3 id="branch-pages-title" class="font-semibold">{{ t('branch_pages') }}</h3>
          <div class="flex flex-col sm:flex-row gap-2">
            <label class="sr-only" for="branch-add-page">{{ t('branch_choose_page') }}</label>
            <select id="branch-add-page" v-model="selectedPage" class="select select-bordered w-full">
              <option value="">{{ t('branch_choose_page') }}</option>
              <option v-for="page in availablePages" :key="pageKey(page)" :value="pageKey(page)">{{ page.label }}</option>
            </select>
            <button type="button" class="btn btn-outline" :disabled="!selectedPage" @click="addSelectedPage">{{ t('branch_add_page') }}</button>
          </div>
          <label for="branch-start" class="block text-sm font-medium">{{ t('branch_start_page') }}</label>
          <select id="branch-start" v-model="draft.entry" class="select select-bordered w-full">
            <option :value="null">{{ t('branch_choose_start') }}</option>
            <option v-if="missingTarget(draft.entry)" :value="draft.entry">{{ t('branch_missing_step') }}</option>
            <option v-for="[id, node] in pageNodes" :key="id" :value="id">{{ pageNodeLabel(id, node) }}</option>
          </select>
          <div v-for="[id, node] in pageNodes" :key="id" class="rounded-lg border border-base-300 p-3 grid sm:grid-cols-[1fr_1fr_auto] gap-2 items-center">
            <label :for="`branch-after-${id}`" class="text-sm font-medium">{{ pageNodeLabel(id, node) }}</label>
            <select :id="`branch-after-${id}`" v-model="node.next" class="select select-bordered select-sm w-full">
              <option value="">{{ t('branch_choose_next') }}</option>
              <option v-if="missingTarget(node.next)" :value="node.next">{{ t('branch_missing_step') }}</option>
              <option :value="null">{{ t('branch_finish') }}</option>
              <option v-for="target in targets(id)" :key="target.id" :value="target.id">{{ target.label }}</option>
            </select>
            <button type="button" class="btn btn-ghost btn-xs" @click="removeStep(id)">{{ t('remove') }}</button>
          </div>
          <p class="text-xs text-base-content/70">{{ t('branch_remove_page_help') }}</p>
        </section>
        </details>

        <section class="space-y-3" aria-labelledby="branch-preview-title">
          <h3 id="branch-preview-title" class="font-semibold">{{ t('branch_preview') }}</h3>
          <div v-for="[id, node] in questionNodes" :key="id" class="grid sm:grid-cols-2 gap-2 items-center">
            <label :for="`branch-preview-${id}`" class="text-sm">{{ questionLabel(id, node) }}</label>
            <select :id="`branch-preview-${id}`" v-model="previewAnswers[node.field_uuid]" class="select select-bordered select-sm w-full">
              <option value="">{{ t('branch_choose_answer') }}</option>
              <option v-for="(option, index) in fieldFor(node.field_uuid)?.options || []" :key="option.uuid" :value="option.uuid">
                {{ option.value || `${t('option')} ${index + 1}` }}
              </option>
            </select>
          </div>
          <ol class="list-decimal list-inside text-sm space-y-1">
            <li v-for="(page, index) in preview.pages" :key="index">{{ pageLabel(page) }}</li>
          </ol>
          <template v-if="preview.outputPages">
            <h4 class="font-medium text-sm">{{ t('branch_preview_output') }}</h4>
            <ol class="list-decimal list-inside text-sm space-y-1">
              <li v-for="(page, index) in preview.outputPages" :key="index">{{ pageLabel(page) }}</li>
            </ol>
          </template>
          <p v-if="preview.pendingField" class="text-sm">{{ t('branch_preview_waiting') }} {{ fieldLabel(fieldFor(preview.pendingField)) }}</p>
          <p v-if="preview.error" class="text-sm text-error">{{ t(preview.error) }}</p>
          <p v-if="preview.complete" class="text-sm text-success">{{ t('branch_preview_end') }}</p>
        </section>

        <div v-if="issues.length" class="alert alert-warning text-sm" role="status">
          <div><strong>{{ t('branch_draft_issues') }}</strong><ul class="list-disc list-inside"><li v-for="issue in issues" :key="issue">{{ t(issue) }}</li></ul></div>
        </div>
        <div v-if="saveError" class="alert alert-error text-sm" role="alert">{{ saveError }}</div>
        <p v-if="simpleDirty" class="text-sm text-warning" role="status">{{ t('branch_simple_apply_or_discard') }}</p>
      </fieldset>
      </div>

      <div class="border-t p-4 flex flex-wrap justify-between gap-2">
        <button v-if="template.page_branching !== null && template.page_branching !== undefined" type="button" class="btn btn-ghost" :disabled="saving" @click="$emit('apply', { graph: null, conversion: null })">{{ t('branch_disable') }}</button>
        <span v-else />
        <div class="flex gap-2">
          <button type="button" class="btn btn-ghost" :disabled="saving" @click="$emit('close')">{{ t('cancel') }}</button>
          <button type="button" class="btn btn-neutral text-white" :disabled="invalidSavedGraph || saving || simpleDirty" @click="saveDraft">{{ t('branch_save_draft') }}</button>
        </div>
      </div>
    </div>
  </div>
</template>

<script>
import { v4 } from 'uuid'
import { addQuestion, buildPageLists, createInitialRoute, draftIssues, expandMatchingDocument, expandPageSelection, listDocuments, listPages, previewRoute, readPageLists, stageCheckboxGroup, suggestMatchingDocument } from './page_branching_logic.mjs'

export default {
  name: 'PageBranchingModal',
  inject: ['t'],
  props: { template: { type: Object, required: true }, saving: { type: Boolean, default: false }, saveError: { type: String, default: '' } },
  emits: ['close', 'apply'],
  data () {
    const saved = this.template.page_branching
    const invalidSavedGraph = saved != null && (!saved || typeof saved !== 'object' || Array.isArray(saved) || !saved.nodes || typeof saved.nodes !== 'object' || Array.isArray(saved.nodes) || Object.values(saved.nodes).some((node) => !node || typeof node !== 'object' || !['page', 'choice'].includes(node.type) || (node.type === 'page' && (!node.page || typeof node.page !== 'object')) || (node.type === 'choice' && (!node.choices || typeof node.choices !== 'object' || Array.isArray(node.choices)))))
    const pages = listPages(this.template.schema, this.template.documents)
    const restored = !invalidSavedGraph && saved != null ? readPageLists(saved, this.template.fields, pages) : null
    const key = (page) => JSON.stringify([page.attachment_uuid, page.page])
    return {
      invalidSavedGraph,
      simpleOpen: saved == null || !!restored,
      simpleReplacementOnly: saved != null && !restored,
      simpleField: restored?.fieldUuid || '',
      simpleShared: (restored?.sharedPages || []).map(key),
      simpleSharedSelection: '',
      simpleAnswers: restored ? Object.fromEntries(Object.entries(restored.answers).map(([id, answer]) =>
        [id, { pages: answer.pages.map(key), selection: '', finish: answer.finish, matchShared: false, sharedReplacements: answer.sharedReplacements || [] }])) : {},
      simpleDirty: false,
      simpleError: '',
      draft: invalidSavedGraph ? null : (saved == null ? createInitialRoute(listPages(this.template.schema, this.template.documents), v4) : JSON.parse(JSON.stringify(saved))),
      draftFields: JSON.parse(JSON.stringify(this.template.fields)),
      grouping: false,
      selectedCheckboxes: [],
      groupLabels: {},
      groupName: '',
      groupRequired: true,
      groupError: '',
      conversion: null,
      draftBeforeConversion: null,
      selectedField: '',
      selectedPage: '',
      previewAnswers: {}
    }
  },
  computed: {
    pages () { return listPages(this.template.schema, this.template.documents) },
    documents () { return listDocuments(this.template.schema, this.template.documents) },
    pageNodes () { return Object.entries(this.draft?.nodes || {}).filter(([, node]) => node.type === 'page') },
    questionNodes () { return Object.entries(this.draft?.nodes || {}).filter(([, node]) => node.type === 'choice') },
    eligibleFields () { return this.draftFields.filter((field) => ['radio', 'select'].includes(field.type) && field.options?.length) },
    checkboxFields () { return this.draftFields.filter((field) => field.type === 'checkbox') },
    availableFields () { return this.eligibleFields },
    availablePages () { return this.pages.filter((page) => !this.pageNodes.some(([, node]) => this.pageKey(node.page) === this.pageKey(page))) },
    issues () { return this.draft ? draftIssues(this.draft, this.draftFields, this.pages, this.t('option'), this.template.submitters) : [] },
    preview () { return this.draft ? previewRoute(this.draft, this.previewAnswers) : { pages: [] } }
  },
  methods: {
    pageKey (page) { return JSON.stringify([page?.attachment_uuid, page?.page]) },
    documentKey (document) { return JSON.stringify(['document', document.uuid]) },
    isDocumentSelection (selection) {
      try { return JSON.parse(selection)?.[0] === 'document' } catch { return false }
    },
    hasAvailablePages (document, excluded) { return expandPageSelection(this.documentKey(document), this.pages, excluded).length > 0 },
    pageLabel (page) { return this.pages.find((item) => this.pageKey(item) === this.pageKey(page))?.label || this.t('branch_missing_page') },
    pageNodeLabel (id, node) {
      const matches = this.pageNodes.filter(([, item]) => this.pageKey(item.page) === this.pageKey(node.page))
      const label = this.pageLabel(node.page)
      return matches.length > 1 ? `${label} (${matches.findIndex(([key]) => key === id) + 1})` : label
    },
    fieldFor (id) { return this.draftFields.find((field) => field.uuid === id) },
    fieldLabel (field) { return field ? (field.title || field.description || field.name || this.t('branch_unnamed_question')) : this.t('branch_missing_question') },
    fieldLabelWithLocation (field) {
      const label = this.fieldLabel(field)
      const areas = Array.isArray(field?.areas) ? field.areas : []
      const keys = new Set(areas.map((area) => this.pageKey(area)))
      const locations = this.pages.filter((page) => keys.has(this.pageKey(page))).map((page) => page.label)
      return locations.length ? `${label} (${locations.join(', ')})` : label
    },
    simplePageLabel (key) { return this.pages.find((page) => this.pageKey(page) === key)?.label || this.t('branch_missing_page') },
    togglePageLists () {
      if (!this.simpleOpen && !this.simpleDirty) {
        const restored = readPageLists(this.draft, this.draftFields, this.pages)
        this.simpleField = restored?.fieldUuid || ''
        this.simpleShared = (restored?.sharedPages || []).map((page) => this.pageKey(page))
        this.simpleAnswers = restored ? Object.fromEntries(Object.entries(restored.answers).map(([id, answer]) =>
          [id, { pages: answer.pages.map((page) => this.pageKey(page)), selection: '', finish: answer.finish, matchShared: false, sharedReplacements: answer.sharedReplacements || [] }])) : {}
        this.simpleSharedSelection = ''
        this.simpleError = ''
        this.simpleReplacementOnly = !restored && Object.values(this.draft.nodes).some((node) => node.type === 'choice')
      }
      this.simpleOpen = !this.simpleOpen
    },
    resetSimpleAnswers () {
      const field = this.fieldFor(this.simpleField)
      const locations = new Set((field?.areas || []).map((area) => this.pageKey(area)))
      this.simpleShared = this.pages.filter((page) => locations.has(this.pageKey(page))).map((page) => this.pageKey(page))
      this.simpleAnswers = Object.fromEntries((field?.options || []).map((option) => [option.uuid, { pages: [], selection: '', finish: false, matchShared: false, sharedReplacements: [] }]))
      this.simpleSharedSelection = ''
      this.simpleError = ''
      this.simpleDirty = !!field
    },
    addSimpleShared () {
      this.simpleShared.push(...expandPageSelection(this.simpleSharedSelection, this.pages, this.simpleShared))
      this.simpleSharedSelection = ''
      this.markSimpleChanged()
    },
    updateMatchSuggestion (id) {
      const answer = this.simpleAnswers[id]
      answer.matchShared = suggestMatchingDocument(answer.selection, this.pages, this.simpleShared, answer.pages)
    },
    addSimpleAnswerPage (id) {
      const answer = this.simpleAnswers[id]
      try {
        if (answer.matchShared && this.isDocumentSelection(answer.selection)) {
          const matched = expandMatchingDocument(answer.selection, this.pages, this.simpleShared, answer.pages)
          answer.pages = matched.pages
          answer.sharedReplacements = matched.sharedReplacements
        } else {
          const additions = expandPageSelection(answer.selection, this.pages, [...this.simpleShared, ...answer.pages])
          // Replacing the entire destination document must also discard its
          // previous common-page mapping. Adding another page or document to
          // an existing path keeps that path's deliberate mapping intact.
          if (additions.length && !answer.pages.length && this.isDocumentSelection(answer.selection)) answer.sharedReplacements = []
          answer.pages.push(...additions)
        }
      } catch (error) {
        this.simpleError = error.message || 'branch_matching_missing'
        return
      }
      answer.selection = ''
      answer.matchShared = false
      this.markSimpleChanged()
    },
    moveSimplePage (list, index, direction) {
      const target = index + direction
      if (target < 0 || target >= list.length) return
      const [page] = list.splice(index, 1)
      list.splice(target, 0, page)
      this.markSimpleChanged()
    },
    removeSimplePage (list, index) {
      const [removed] = list.splice(index, 1)
      if (list === this.simpleShared) {
        Object.values(this.simpleAnswers).forEach((answer) => {
          answer.sharedReplacements = answer.sharedReplacements.filter((mapping) => this.pageKey(mapping.from) !== removed)
        })
      }
      this.markSimpleChanged()
    },
    removeSimpleReplacement (id, index) { this.simpleAnswers[id].sharedReplacements.splice(index, 1); this.markSimpleChanged() },
    markSimpleChanged () { this.simpleDirty = true; this.simpleError = '' },
    applyPageLists () {
      try {
        const field = this.fieldFor(this.simpleField)
        const find = (key) => this.pages.find((page) => this.pageKey(page) === key)
        const answers = Object.fromEntries((field?.options || []).map((option) => {
          const answer = this.simpleAnswers[option.uuid]
          return [option.uuid, { finish: answer.finish, pages: answer.finish ? [] : answer.pages.map(find),
            sharedReplacements: answer.sharedReplacements }]
        }))
        this.draft = buildPageLists(field, this.simpleShared.map(find), answers, this.pages, v4)
        this.simpleError = ''
        this.simpleDirty = false
        this.simpleReplacementOnly = false
        this.simpleOpen = false
        this.previewAnswers = {}
        return true
      } catch (error) {
        this.simpleError = error.message || 'branch_invalid_step'
        this.simpleOpen = true
        return false
      }
    },
    saveDraft () {
      if (this.simpleDirty) return
      this.$emit('apply', { graph: this.draft, conversion: this.conversion })
    },
    discardPageLists () {
      this.simpleField = ''
      this.simpleShared = []
      this.simpleSharedSelection = ''
      this.simpleAnswers = {}
      this.simpleDirty = false
      this.simpleError = ''
      this.simpleOpen = false
    },
    questionLabel (id, node) {
      const sameField = this.questionNodes.filter(([, item]) => item.field_uuid === node.field_uuid)
      const label = this.fieldLabel(this.fieldFor(node.field_uuid))
      return sameField.length > 1 ? `${label} (${sameField.findIndex(([key]) => key === id) + 1})` : label
    },
    missingTarget (id) { return id != null && id !== '' && !this.draft.nodes[id] },
    targets (excluded) {
      return Object.entries(this.draft.nodes).filter(([id]) => id !== excluded).map(([id, node]) => ({
        id,
        label: node.type === 'page' ? this.pageNodeLabel(id, node) : `${this.t('branch_question_label')} ${this.questionLabel(id, node)}`
      }))
    },
    staleChoices (node, field) {
      const optionIds = (field.options || []).map((option) => option.uuid)
      return Object.keys(node.choices || {}).length !== optionIds.length || optionIds.some((id) => !Object.prototype.hasOwnProperty.call(node.choices || {}, id))
    },
    syncChoices (node, field) {
      node.choices = Object.fromEntries((field.options || []).map((option) => [option.uuid, Object.prototype.hasOwnProperty.call(node.choices || {}, option.uuid) ? node.choices[option.uuid] : '']))
      if (node.output_overrides && typeof node.output_overrides === 'object' && !Array.isArray(node.output_overrides)) {
        node.output_overrides = Object.fromEntries((field.options || []).map((option) => [option.uuid, node.output_overrides[option.uuid] || []]))
      }
    },
    addSelectedQuestion () {
      const field = this.fieldFor(this.selectedField)
      if (field) this.draft = addQuestion(this.draft, field, v4)
      this.selectedField = ''
    },
    startGrouping () {
      this.groupLabels = Object.fromEntries(this.checkboxFields.map((field) => [field.uuid, field.description || field.title || field.name || '']))
      this.grouping = true
    },
    stageGroup () {
      try {
        const selections = this.selectedCheckboxes.map((id) => ({ field_uuid: id, value: this.groupLabels[id] }))
        const staged = stageCheckboxGroup(this.draftFields, selections, this.groupName, this.groupRequired, v4)
        this.draftBeforeConversion = JSON.parse(JSON.stringify(this.draft))
        this.draftFields = staged.fields
        this.draft = addQuestion(this.draft, staged.group, v4)
        this.conversion = staged.conversion
        this.simpleField = staged.group.uuid
        this.resetSimpleAnswers()
        this.simpleOpen = true
        this.groupError = ''
      } catch (error) {
        this.groupError = error.message || 'branch_group_incomplete'
      }
    },
    resetGroup () {
      if (this.simpleField === this.conversion?.field_id) this.discardPageLists()
      this.draft = this.draftBeforeConversion
      this.draftFields = JSON.parse(JSON.stringify(this.template.fields))
      this.conversion = null
      this.draftBeforeConversion = null
      this.groupError = ''
    },
    addSelectedPage () {
      const page = this.pages.find((item) => this.pageKey(item) === this.selectedPage)
      if (page) this.draft.nodes[v4()] = { type: 'page', page: { attachment_uuid: page.attachment_uuid, page: page.page }, next: null }
      this.selectedPage = ''
    },
    removeStep (id) { delete this.draft.nodes[id] }
  }
}
</script>
