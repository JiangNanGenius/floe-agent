// SPDX-License-Identifier: MPL-2.0
import XCTest
import FloeLaTeXCore
import FloeLaTeXEngine

private struct PreflightFixtureEngine:LaTeXEngineRunning {
    func capabilities() async -> [LaTeXEngineCapability] {[.init(engine:.xeLaTeX,version:"preflight-fixture",bibliography:["BibTeX"],isLocal:true)]}
    func run(_ request:LaTeXEngineRequest,progress:@escaping @Sendable (String)->Void) async throws -> LaTeXEngineOutput {
        try FileManager.default.createDirectory(at:request.outputRoot,withIntermediateDirectories:true)
        let pdf=request.outputRoot.appendingPathComponent("main.pdf")
        try Data("%PDF-1.4\npreflight-fixture\n".utf8).write(to:pdf)
        return .init(pdf:pdf,version:"preflight-fixture",bundleDigest:String(repeating:"c",count:64))
    }
}

final class PreflightDiagnosticsFreshnessTests:XCTestCase,@unchecked Sendable {
    func testNonemptyProjectPreflightDiagnosticsAndBuildFreshnessAfterEditAndReopen() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("LaTeXStudio19-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        let main="""
        \\documentclass{article}
        \\usepackage{amsmath}
        \\usepackage[backend=bibtex]{biblatex}
        \\addbibresource{references.bib}
        \\begin{document}
        \\input{chapters/intro}
        \\end{document}
        """
        let intro="""
        \\section{引言}
        中文段落🙂用于测试 UTF-16 列定位。
        \\includegraphics{Assets/plot.png}
        \\cite{knuth1984}
        """
        let store=try LaTeXProjectStore.create(root:root.appendingPathComponent("Project"),owner:.init(kind:.space,id:UUID()),title:"论文",files:[
            "main.tex":Data(main.utf8),
            "chapters/intro.tex":Data(intro.utf8),
            "references.bib":Data("@book{knuth1984,title={TAOCP},author={Knuth},year={1984}}".utf8),
            "Assets/plot.png":Data([0x89,0x50,0x4E,0x47,0x0D,0x0A,0x1A,0x0A])
        ])
        let caps=[LaTeXEngineCapability(engine:.xeLaTeX,version:"test",bibliography:["BibTeX"],isLocal:true)]
        let inputs=try await store.textFiles()
        let ready=LaTeXDependencyPreflight.evaluate(manifest:inputs.manifest,textFiles:inputs.files,capabilities:caps,offline:false)
        XCTAssertTrue(ready.canCompileNow)
        XCTAssertTrue(ready.items.contains{$0.kind == .projectFile && $0.value == "Assets/plot.png" && $0.status == .ready})
        XCTAssertTrue(ready.items.contains{$0.kind == .texPackage && $0.value == "amsmath.sty" && $0.status == .needsDownload})

        // Edit the non-empty project: introduce a missing graphic, then reopen from disk.
        var broken=intro.replacingOccurrences(of:"\\cite{knuth1984}",with:"\\includegraphics{Assets/missing.png}\n\\cite{knuth1984}")
        _=try await store.apply([.put(path:"chapters/intro.tex",data:Data(broken.utf8))],expectedRevision:0)
        let reopened=try LaTeXProjectStore(root:store.root)
        let afterEdit=try await reopened.textFiles()
        XCTAssertEqual(afterEdit.manifest.revision,1)
        let offlineReport=LaTeXDependencyPreflight.evaluate(manifest:afterEdit.manifest,textFiles:afterEdit.files,capabilities:caps,offline:true)
        XCTAssertFalse(offlineReport.canCompileNow)
        let missing=try XCTUnwrap(offlineReport.blockingItems.first(where:{$0.status == .missingLocal && $0.value == "Assets/missing.png"}))
        XCTAssertEqual(missing.path,"chapters/intro.tex")
        XCTAssertEqual(missing.line,4)
        XCTAssertNotNil(offlineReport.validationError())
        // Restore the graphic and verify Biber is rejected as unsupported.
        broken=broken.replacingOccurrences(of:"\\includegraphics{Assets/missing.png}\n",with:"")
        _=try await reopened.apply([.put(path:"chapters/intro.tex",data:Data(broken.utf8))],expectedRevision:1)
        _=try await reopened.apply([.replace(path:"main.tex",range:.init(start:0,length:0),text:"\\PassOptionsToPackage{backend=biber}{biblatex}\n")],expectedRevision:2)
        let biberInputs=try await reopened.textFiles()
        let biberReport=LaTeXDependencyPreflight.evaluate(manifest:biberInputs.manifest,textFiles:biberInputs.files,capabilities:caps,offline:false)
        XCTAssertTrue(biberReport.blockingItems.contains(where:{$0.status == .unsupported && $0.value == "biber"}))

        // Log diagnostics: nested file stack, line/column, warnings with input lines.
        let log="""
        (./main.tex
        (./chapters/intro.tex
        ! Undefined control sequence.
        l.2 \\badmacro
        )
        ./main.tex:5:3: LaTeX Error: Something wrong.
        LaTeX Warning: Reference `fig:x' on page 1 undefined on input line 6.
        Overfull \\hbox (12.0pt too wide) in paragraph at lines 2--4
        )
        """
        let diagnostics=LaTeXLogParser.diagnostics(log,defaultPath:"main.tex")
        let nested=try XCTUnwrap(diagnostics.first(where:{$0.message == "Undefined control sequence."}))
        XCTAssertEqual(nested.path,"chapters/intro.tex");XCTAssertEqual(nested.line,2)
        let columned=try XCTUnwrap(diagnostics.first(where:{$0.message == "LaTeX Error: Something wrong."}))
        XCTAssertEqual(columned.path,"main.tex");XCTAssertEqual(columned.line,5);XCTAssertEqual(columned.column,3)
        let warning=try XCTUnwrap(diagnostics.first(where:{$0.message.contains("Reference `fig:x'")}))
        XCTAssertEqual(warning.path,"main.tex");XCTAssertEqual(warning.line,6)
        let overfull=try XCTUnwrap(diagnostics.first(where:{$0.message.contains("Overfull")}))
        XCTAssertEqual(overfull.path,"main.tex");XCTAssertEqual(overfull.line,2)
        // Absolute snapshot path resolves back to the project-relative path.
        let snapshotPath="/tmp/build/Snapshots/123E4567-E89B-12D3-A456-426614174000/chapters/intro.tex"
        XCTAssertEqual(LaTeXDiagnosticLocator.resolvePath(snapshotPath,in:biberInputs.manifest),"chapters/intro.tex")
        let utf16=try XCTUnwrap(LaTeXDiagnosticLocator.utf16Range(in:intro,line:2,column:7))
        XCTAssertEqual((intro as NSString).substring(from:utf16.location).first,"用")

        // Build freshness + verified PDF URL bound to revision AND fingerprint.
        let cleanMain=main
        _=try await reopened.apply([.put(path:"main.tex",data:Data(cleanMain.utf8))],expectedRevision:3)
        let service=try LaTeXBuildService(cacheRoot:root.appendingPathComponent("Cache"),engine:PreflightFixtureEngine())
        let start=try await service.start(store:reopened,expectedRevision:4)
        let completed=try await service.wait(start.id)
        XCTAssertTrue(completed.succeeded)
        let currentManifest=try await reopened.manifest()
        XCTAssertEqual(LaTeXBuildFreshness.evaluate(record:completed,manifest:currentManifest,dirty:false),.current)
        let verified=try await service.verifiedPDFURL(for:completed,store:reopened,expectedRevision:4)
        XCTAssertTrue(FileManager.default.fileExists(atPath:verified.path))

        _=try await reopened.apply([.put(path:"chapters/intro.tex",data:Data((broken+"\n% 新修订").utf8))],expectedRevision:4)
        let newerManifest=try await reopened.manifest()
        XCTAssertEqual(LaTeXBuildFreshness.evaluate(record:completed,manifest:newerManifest,dirty:false),.revisionMismatch(built:4,current:5))
        do {
            _=try await service.verifiedPDFURL(for:completed,store:reopened)
            XCTFail("Stale PDF export must be rejected after a source edit")
        } catch LaTeXError.revisionConflict {}
        // Tampering with the archived SourceManifest.json is also rejected.
        let archived=store.root.appendingPathComponent("Builds/"+completed.id.uuidString+"/SourceManifest.json")
        try Data("{}".utf8).write(to:archived)
        do {
            _=try await service.verifiedPDFURL(for:completed,store:reopened,expectedRevision:4)
            XCTFail("Tampered SourceManifest must be rejected")
        } catch LaTeXError.changedFile {}
    }
}
