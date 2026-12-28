# frozen_string_literal: true

require 'hexapdf'
require_relative '../../../lib/branching/page_assembler'

RSpec.describe Branching::PageAssembler do
  def document(widths)
    HexaPDF::Document.new.tap { |doc| widths.each { |width| doc.pages.add([0, 0, width, 200]) } }
  end

  def source(id, page)
    { 'attachment_uuid' => id, 'page' => page }
  end

  def nested_font_document(different_font: false, invoked: true)
    doc = HexaPDF::Document.new
    page = doc.pages.add
    page.canvas.font('Helvetica', size: 20).text('temporary', at: [40, 700])
    font_name, font = page.resources[:Font].each.first
    other = doc.pages.add
    other.canvas.font('Times', size: 20).text('Excluded page', at: [40, 700])
    nested_font = different_font ? other.resources[:Font].each.first.last : font
    inner = doc.add({ Type: :XObject, Subtype: :Form, BBox: [0, 0, 400, 800],
                      Resources: { Font: { font_name => nested_font } } },
                    stream: "BT /#{font_name} 20 Tf 40 700 Td (Selected nested text) Tj ET\n")
    outer = doc.add({ Type: :XObject, Subtype: :Form, BBox: [0, 0, 400, 800],
                      Resources: { XObject: { Inner: inner } } }, stream: "q /Inner Do Q\n")
    page.resources[:XObject] ||= {}
    page.resources[:XObject][:Outer] = outer
    page.contents = invoked ? "q /Outer Do Q\n" : "q Q\n"
    bytes = StringIO.new
    doc.write(bytes, validate: false)
    HexaPDF::Document.new(io: StringIO.new(bytes.string))
  end

  it 'assembles pages from different documents in the selected order' do
    result = described_class.call(documents: { 'a' => document([100, 110, 120]), 'b' => document([130, 140]) },
                                  pages: [source('a', 0), source('b', 1), source('a', 2)])
    expect(result.pages.map { |page| page.box.width }).to eq([100, 140, 120])
  end

  it 'rejects missing, malformed, out-of-range and empty selections' do
    docs = { 'a' => document([100]) }
    [[], [source('missing', 0)], [source('a', 1)], [source('a', -1)], [source('a', '0')], [nil]].each do |pages|
      expect { described_class.call(documents: docs, pages: pages) }.to raise_error(Branching::InvalidRoute)
    end
  end

  it 'keeps selected page metadata and shared resources without adding another page' do
    doc = document([100, 100])
    page = doc.pages[0]
    shared = "q\n0 0 10 10 re f\nQ\n"
    doc.pages[1].contents = shared
    page.resources[:XObject] =
      { Shared: doc.add({ Type: :XObject, Subtype: :Form, BBox: [0, 0, 10, 10] }, stream: shared) }
    page.contents = 'q /Shared Do Q'
    page[:Metadata] = doc.add({ Type: :Metadata, Subtype: :XML }, stream: '<fictional/>')
    page[:PieceInfo] = { Fictional: { Private: 'selected-page data' } }

    result = described_class.call(documents: { 'a' => doc }, pages: [source('a', 0)])
    expect(result.pages.size).to eq(1)
    expect(result.pages[0][:Metadata].stream).to eq('<fictional/>')
    expect(result.pages[0][:PieceInfo][:Fictional][:Private]).to eq('selected-page data')
    expect(result.pages[0].resources[:XObject][:Shared].stream).to eq(shared)
  end

  it 'still rejects a selected page referencing an omitted page object' do
    doc = document([100, 100])
    doc.pages[0][:ExtraPage] = doc.pages[1]

    expect { described_class.call(documents: { 'a' => doc }, pages: [source('a', 0)]) }
      .to raise_error(Branching::InvalidRoute, /excluded PDF page/)
  end

  it 'preserves an external link on a selected page' do
    doc = document([100, 110])
    page = doc.pages[0]
    page[:Annots] = [doc.add({ Type: :Annot, Subtype: :Link, Rect: [0, 0, 20, 20], P: page,
                               A: { S: :URI, URI: 'https://example.invalid/fictional' } })]

    result = described_class.call(documents: { 'a' => doc }, pages: [source('a', 0)])
    link = result.pages[0][:Annots].first
    expect(result.pages.size).to eq(1)
    expect(link[:A][:URI]).to eq('https://example.invalid/fictional')
  end

  it 'preserves selected-page markup and its appearance without adding omitted pages' do
    doc = document([100, 110])
    page = doc.pages[0]
    appearance = doc.add({ Type: :XObject, Subtype: :Form, BBox: [0, 0, 20, 20], Resources: {} },
                         stream: 'q 1 1 0 rg 0 0 20 20 re f Q')
    page[:Annots] = [doc.add({ Type: :Annot, Subtype: :Highlight, Rect: [0, 0, 20, 20],
                               QuadPoints: [0, 20, 20, 20, 0, 0, 20, 0],
                               Contents: 'Fictional highlight', P: page, AP: { N: appearance } })]

    result = described_class.call(documents: { 'a' => doc }, pages: [source('a', 0)])
    markup = result.pages[0][:Annots].first
    expect(result.pages.size).to eq(1)
    expect(markup[:Subtype]).to eq(:Highlight)
    expect(markup[:Contents]).to eq('Fictional highlight')
    expect(markup[:AP][:N].stream).to include('20 20 re f')
    expect(doc.pages.size).to eq(2)
  end

  it 'rejects markup that references an omitted page object' do
    doc = document([100, 110])
    doc.pages[0][:Annots] = [doc.add({ Type: :Annot, Subtype: :Highlight, Rect: [0, 0, 20, 20], P: doc.pages[1] })]

    expect { described_class.call(documents: { 'a' => doc }, pages: [source('a', 0)]) }
      .to raise_error(Branching::InvalidRoute, /excluded PDF page/)
  end

  it 'preserves editable field names when selected pages come from one source' do
    doc = document([100, 110])
    field = doc.acro_form(create: true).create_text_field('purchaser_name')
    field.create_widget(doc.pages[0], Rect: [5, 5, 80, 20])

    result = described_class.call(documents: { 'a' => doc }, pages: [source('a', 0)], preserve_forms: true)
    restored = result.acro_form.field_by_name('purchaser_name')
    expect(restored).not_to be_nil
    restored.field_value = 'Fictional purchaser'
    expect(restored.field_value).to eq('Fictional purchaser')
  end

  it 'preserves direct links between selected pages when their order changes' do
    doc = document([100, 110, 120])
    first, _, third = doc.pages.to_a
    first[:Annots] = [doc.add({ Type: :Annot, Subtype: :Link, Rect: [0, 0, 20, 20], Dest: [third, :Fit] })]
    third[:Annots] =
      [doc.add({ Type: :Annot, Subtype: :Link, Rect: [0, 0, 20, 20], A: { S: :GoTo, D: [first, :Fit] } })]

    result = described_class.call(documents: { 'a' => doc }, pages: [source('a', 2), source('a', 0)])
    pages = result.pages.to_a
    expect(pages[0][:Annots].first[:A][:D][0].oid).to eq(pages[1].oid)
    expect(pages[1][:Annots].first[:Dest][0].oid).to eq(pages[0].oid)
  end

  it 'resolves named internal links to selected output pages without changing the source' do
    doc = document([100, 110, 120])
    first, _, third = doc.pages.to_a
    doc.destinations.add('third', [third, :XYZ, 5, 100, 1])
    first[:Annots] = [doc.add({ Type: :Annot, Subtype: :Link, Rect: [0, 0, 20, 20], Dest: 'third' })]
    data = StringIO.new
    doc.write(data, validate: false)
    doc = HexaPDF::Document.new(io: StringIO.new(data.string))

    result = described_class.call(documents: { 'a' => doc }, pages: [source('a', 2), source('a', 0)])
    destination = result.pages[1][:Annots].first[:Dest]
    expect(destination[0].oid).to eq(result.pages[0].oid)
    expect(destination.to_a.drop(1)).to eq([:XYZ, 5, 100, 1])
    expect(doc.pages[0][:Annots].first[:Dest]).to eq('third')
    omitted_result = described_class.call(documents: { 'a' => doc }, pages: [source('a', 0)])
    expect(omitted_result.pages[0][:Annots].first[:Dest]).to be_nil
    expect(doc.pages[0][:Annots].first[:Dest]).to eq('third')
  end

  it 'keeps the appearance of a link to an omitted page but removes its destination' do
    doc = document([100, 110])
    appearance = doc.add({ Type: :XObject, Subtype: :Form, BBox: [0, 0, 20, 20], Resources: {} },
                         stream: 'q 0 0 20 20 re S Q')
    doc.pages[0][:Annots] = [doc.add({ Type: :Annot, Subtype: :Link, Rect: [0, 0, 20, 20],
                                       Dest: [doc.pages[1], :Fit], AP: { N: appearance } })]

    result = described_class.call(documents: { 'a' => doc }, pages: [source('a', 0)])
    link = result.pages[0][:Annots].first
    expect(result.pages.size).to eq(1)
    expect(link[:Dest]).to be_nil
    expect(link[:AP][:N].stream).to include('20 20 re S')
    expect(doc.pages[0][:Annots].first[:Dest][0].oid).to eq(doc.pages[1].oid)
  end

  it 'rejects links with additional actions' do
    doc = document([100])
    doc.pages[0][:Annots] = [doc.add({ Type: :Annot, Subtype: :Link, Rect: [0, 0, 20, 20],
                                       A: { S: :URI, URI: 'https://example.invalid/',
                                            Next: { S: :JavaScript, JS: 'fictional' } } })]

    expect { described_class.call(documents: { 'a' => doc }, pages: [source('a', 0)]) }
      .to raise_error(Branching::InvalidRoute, /unsupported annotations/)
  end

  it 'retains text using the page font inside drawn nested forms' do
    result = described_class.call(documents: { 'a' => nested_font_document }, pages: [source('a', 0)])
    page = result.pages[0]
    inner = page.resources[:XObject][:Outer][:Resources][:XObject][:Inner]

    expect(result.pages.size).to eq(1)
    expect(inner.stream).to include('Selected nested text')
    expect(inner[:Resources][:Font].each.first.last.oid).to eq(page.resources[:Font].each.first.last.oid)
  end

  it 'keeps a drawn nested form when the page has an unused font with the same resource name' do
    doc = nested_font_document(different_font: true)

    result = described_class.call(documents: { 'a' => doc }, pages: [source('a', 0)])
    inner = result.pages[0].resources[:XObject][:Outer][:Resources][:XObject][:Inner]
    expect(inner.stream).to include('Selected nested text')
    expect(inner[:Resources][:Font].each.first.last[:BaseFont]).to eq(:'Times-Roman')
  end

  it 'accepts an unused page font referenced only by an undrawn form' do
    doc = nested_font_document(invoked: false)

    result = described_class.call(documents: { 'a' => doc }, pages: [source('a', 0)])
    expect(result.pages.size).to eq(1)
  end
end
