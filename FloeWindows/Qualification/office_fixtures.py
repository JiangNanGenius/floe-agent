# SPDX-License-Identifier: MPL-2.0
"""Small, synthetic OOXML packages for the isolated Windows workbench smoke test."""
from pathlib import Path
from xml.etree import ElementTree
from zipfile import ZIP_DEFLATED, ZipFile

SCHEMA = "http://schemas.openxmlformats.org/"
R = SCHEMA + "officeDocument/2006/relationships"
S = SCHEMA + "spreadsheetml/2006/main"
W = SCHEMA + "wordprocessingml/2006/main"
P = SCHEMA + "presentationml/2006/main"
A = SCHEMA + "drawingml/2006/main"


def link(kind, part):
    return (f'<Relationships xmlns="{SCHEMA}package/2006/relationships">'
            f'<Relationship Id="rId1" Target="{part}" Type="{R}/{kind}"/></Relationships>')


def build(folder):
    folder.mkdir()
    originals = {}

    def make(name, entries, rels=None):
        types = (f'<Types xmlns="{SCHEMA}package/2006/content-types">'
                 '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
                 '<Default Extension="xml" ContentType="application/xml"/>')
        with ZipFile(folder / name, "x", ZIP_DEFLATED) as package:
            package.writestr("_rels/.rels", link("officeDocument", next(iter(entries))))
            for path, (kind, xml) in entries.items():
                mime = "application/vnd.openxmlformats-officedocument." + kind + "+xml"
                types += f'<Override PartName="/{path}" ContentType="{mime}"/>'
                package.writestr(path, xml)
            for path, xml in (rels or {}).items():
                package.writestr(path, xml)
            package.writestr("[Content_Types].xml", types + "</Types>")
        originals[name] = (folder / name).read_bytes()

    make("Report.docx", {"word/document.xml": ("wordprocessingml.document.main",
        f'<w:document xmlns:w="{W}"><w:body><w:p><w:r><w:t>Report draft</w:t></w:r></w:p></w:body></w:document>')})
    make("Costs.xlsx", {
        "xl/workbook.xml": ("spreadsheetml.sheet.main",
            f'<workbook xmlns="{S}" xmlns:r="{R}"><sheets><sheet name="Costs" sheetId="1" r:id="rId1"/></sheets></workbook>'),
        "xl/worksheets/sheet1.xml": ("spreadsheetml.worksheet",
            f'<worksheet xmlns="{S}"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>Cost draft</t></is></c></row></sheetData></worksheet>')},
        {"xl/_rels/workbook.xml.rels": link("worksheet", "worksheets/sheet1.xml")})
    make("Plan.pptx", {
        "ppt/presentation.xml": ("presentationml.presentation.main",
            f'<p:presentation xmlns:p="{P}" xmlns:r="{R}"><p:sldIdLst><p:sldId id="256" r:id="rId1"/></p:sldIdLst></p:presentation>'),
        "ppt/slides/slide1.xml": ("presentationml.slide",
            f'<p:sld xmlns:p="{P}" xmlns:a="{A}"><p:cSld><p:spTree><p:sp><p:nvSpPr><p:cNvPr id="2" name="Title"/>'
            '<p:cNvSpPr/><p:nvPr/></p:nvSpPr><p:spPr/><p:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r>'
            '<a:t>Plan draft</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld></p:sld>')},
        {"ppt/_rels/presentation.xml.rels": link("slide", "slides/slide1.xml")})
    return originals


def verify(folder, originals):
    assert len(list(folder.iterdir())) == 6
    for name, data in originals.items():
        source = folder / name
        assert source.read_bytes() == data
        copy = source.with_name(source.stem + " - 副本" + source.suffix)
        with ZipFile(copy) as archive:
            assert archive.testzip() is None
            texts = [text for item in archive.namelist() if item.endswith(".xml")
                     for text in ElementTree.fromstring(archive.read(item)).itertext()]
            assert texts.count("Reviewed " + source.stem) == 1
        print("PASS original unchanged and copy independently reopened", source.suffix)
