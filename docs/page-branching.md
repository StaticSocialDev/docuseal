# Page branching in the test build

Page branching lets a template creator choose a single-choice field and specify the pages that follow each answer. A route may finish at the end of its selected pages. Existing templates without branching keep the normal DocuSeal workflow.

This implementation is still being verified. Production-mode signing of branched submissions is guarded by default. The switches described in [the fictional preview guide](../deploy/branch-preview.md) are for isolated tests with fictional information, not a production deployment.

## Two PDFs with a common page

1. Add both PDFs to a template and place the purchaser's single-choice field on a page available before the branch. Existing checkboxes can be combined into a single-choice field in the branching editor.
2. Open **Page branching**, select that field, and choose the shared pages shown before the answer.
3. For each answer, add the document or pages that follow it. Adding a document adds its remaining pages; remove pages that do not belong to that answer.
4. When adding the first destination document in a two-document template, the editor suggests **Use the matching shared pages from this document in the finished PDF** if corresponding page positions exist. The copies must match in appearance and field placement. Turn the option off if the document should follow the original shared pages instead, or select it manually in other cases.
5. Apply the page lists, preview each answer, save the branching draft, and save the template. Review the finished PDF paths and field locations before sending a test request.

The first completed signer locks the selected route. Before completion, a signer can switch answers and return to an earlier path; after final completion, unused path answers are removed from the active submission. The selected output is assembled from the configured pages; choosing matching shared pages allows the final PDF to use the chosen document's copy of a common page.

The page-matching preflight compares bounded-resolution renderings and page geometry. It cannot prove every field or underlying PDF property is identical. Common markup such as highlights and text notes is retained on selected pages. A link to an omitted page keeps its appearance but is inactive in the finished PDF; links to selected pages remain active. Some other annotation types and links are not supported. Review the generated result for the documents in use. Selecting a path does not renumber printed text in the original document.

## Verification and release status

Fictional two-signer tests have exercised both example document paths from the saved preview's editor through signing and selected PDF generation. They also checked answer restoration and final cleanup of the unused path. The reviewer signature placement in that fixture was artificial, and no external email was sent. Real email delivery, recovery across separate sites, and production release remain open. The preview does not supply a production backup or failover guarantee.

Focused editor-logic tests can be run from the repository root with:

```sh
node --test spec/javascript/page_branching_logic_test.mjs
```

The broader Ruby and integration checks require the application's configured test dependencies and database; passing the editor-logic tests alone does not establish signing or release readiness.
